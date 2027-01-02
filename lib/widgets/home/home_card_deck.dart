import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../controllers/home_card_deck_controller.dart';
import '../../gen_l10n/app_localizations.dart';
import '../../models/home_card_slot.dart';
import '../../theme/theme_style.dart';

/// 构建某个槽位的卡片内容。
///
/// 返回的组件应当是**不带外边距**、撑满给定盒子的卡片外壳：卡片组统一负责
/// 外边距、露边几何、拖拽与翻页动效。[isActive] 为 true 表示它是最前面那张。
typedef HomeCardSlotBuilder = Widget Function(
  BuildContext context,
  HomeCardSlotDescriptor slot,
  bool isActive,
);

/// 首页顶部可循环翻页的卡片组。
///
/// - 只有一张卡时，与原来的每日一言外边距完全一致，不画任何露边。
/// - 两张及以上时，前卡居中，左右两侧各露出一道纸边：缩放 0.945 的背景卡外缘
///   恰好落在「今日思考」卡片的左右边线上。三张以上为真实的上一张 / 下一张；
///   两张时另一张真实卡片露在一侧，另一侧由一张同材质的纸边衬底补齐对称。
/// - 横向拖拽：前卡带轻微旋转跟手，下一张从背后缩放升起；松手越过 22% 卡宽或
///   快速甩动即「掀起—抛出—收回」翻到下一张，否则回弹。
/// - 轻触露出的纸边、键盘左右方向键、宽屏悬停箭头都能循环翻页。
/// - 不画任何底部圆点或指示条。
class HomeCardDeck extends StatefulWidget {
  const HomeCardDeck({
    super.key,
    required this.controller,
    required this.slotBuilder,
    this.onAcceptLocationCue,
    this.onActiveSlotChanged,
    this.enableKeyboardNavigation = true,
  });

  final HomeCardDeckController controller;
  final HomeCardSlotBuilder slotBuilder;

  /// 用户点击卡片内「故地重游」提示并翻到回忆卡后回调（控制器已先行处理）。
  final VoidCallback? onAcceptLocationCue;

  /// 用户通过拖拽、点按纸边、键盘或箭头完成一次翻页后回调新的前卡槽位。
  final ValueChanged<HomeCardSlotId>? onActiveSlotChanged;

  /// 是否响应键盘左右方向键翻页（桌面端）。
  final bool enableKeyboardNavigation;

  /// 与 `DailyQuoteView` / `HomeDailyPromptPanel` 一致的水平外边距。
  static double horizontalMarginFor(Size screen) {
    if (screen.width > 600) return 16.0;
    return screen.height < 550 ? 8.0 : 12.0;
  }

  /// 与 `DailyQuoteView` 一致的垂直外边距。
  static double verticalMarginFor(Size screen) =>
      screen.height < 550 ? 4.0 : 8.0;

  @override
  State<HomeCardDeck> createState() => HomeCardDeckState();
}

/// 卡片组状态；可通过 `GlobalKey<HomeCardDeckState>` 调用 [animateToSlot]。
class HomeCardDeckState extends State<HomeCardDeck>
    with TickerProviderStateMixin {
  static const double _peekScale = 0.945;
  static const double _peekInnerOpacity = 0.18;
  static const double _commitFraction = 0.22;
  static const double _flickVelocity = 420;
  static const double _flipPhaseSplit = 0.42;
  static const Duration _flipDuration = Duration(milliseconds: 480);
  static const Duration _settleDuration = Duration(milliseconds: 260);
  static const Duration _nudgeDelay = Duration(milliseconds: 650);

  static const Curve _exitCurve = Cubic(0.25, 0.46, 0.45, 0.94);
  static const Curve _springCurve = Cubic(0.22, 1, 0.36, 1);

  late final AnimationController _motion = AnimationController(vsync: this);
  late final AnimationController _nudge = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 920),
  );
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );

  late final Animation<double> _nudgeValue = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween(begin: 0.0, end: 1.0)
          .chain(CurveTween(curve: Curves.easeOutCubic)),
      weight: 34,
    ),
    TweenSequenceItem(tween: ConstantTween(1.0), weight: 10),
    TweenSequenceItem(
      tween: Tween(begin: 1.0, end: 0.0).chain(CurveTween(curve: _springCurve)),
      weight: 56,
    ),
  ]).animate(_nudge);

  final ValueNotifier<double> _dragOffset = ValueNotifier<double>(0);
  final ValueNotifier<bool> _hovering = ValueNotifier<bool>(false);
  final FocusNode _focusNode = FocusNode(debugLabel: 'HomeCardDeck');

  late final Listenable _frame = Listenable.merge([
    _motion,
    _nudgeValue,
    _pulse,
    _dragOffset,
  ]);

  _MotionKind _motionKind = _MotionKind.none;
  double _settleFrom = 0;
  _FlipState? _flip;
  bool _dragging = false;

  /// 两张卡时，另一张真实卡片露在哪一侧（+1 右 / -1 左）。
  int _twoCardOtherSide = 1;

  Timer? _nudgeTimer;
  bool _nudgeRunning = false;

  HomeMemoryLocationCue? _lastCue;

  /// 最近一次布局得到的前卡宽度，用于拖拽阈值换算。
  double _cardWidth = 320;

  HomeCardDeckController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onControllerChanged);
    _motion.addStatusListener(_onMotionStatus);
    _nudge.addStatusListener(_onNudgeStatus);
    _lastCue = _controller.pendingLocationCue;
    if (_lastCue != null) _twoCardOtherSide = -1;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncPulse();
      _maybeScheduleNudge();
    });
  }

  @override
  void didUpdateWidget(covariant HomeCardDeck oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      _abortMotion(markNudgePlayed: false);
      _lastCue = widget.controller.pendingLocationCue;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _syncPulse();
        _maybeScheduleNudge();
      });
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerChanged);
    _nudgeTimer?.cancel();
    _motion.dispose();
    _nudge.dispose();
    _pulse.dispose();
    _dragOffset.dispose();
    _hovering.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // 公开 API
  // ---------------------------------------------------------------------------

  /// 以翻页动效切换到指定槽位（槽位不可见或已在前面时直接返回）。
  void animateToSlot(HomeCardSlotId id) {
    final slots = _controller.visibleSlots;
    final target = slots.indexWhere((slot) => slot.id == id);
    final active = _controller.activeIndex;
    if (target < 0 || active < 0 || target == active) return;
    _startFlip(
      _directionToward(target, slots.length, active),
      targetIndex: target,
      commit: () => _controller.selectSlot(id),
    );
  }

  /// 翻到下一张（前卡向左抛出）。
  void showNext() => _startFlip(-1);

  /// 翻到上一张（前卡向右抛出）。
  void showPrevious() => _startFlip(1);

  // ---------------------------------------------------------------------------
  // 控制器与动画状态
  // ---------------------------------------------------------------------------

  void _onControllerChanged() {
    if (!mounted) return;
    final slots = _controller.visibleSlots;
    final flip = _flip;
    if (flip != null && !_hasSameSlotIds(flip.slots, slots)) {
      _abortMotion();
    }

    final cue = _controller.pendingLocationCue;
    if (cue != null && _lastCue == null && slots.length == 2) {
      // 故地重游提示出现：两张卡时让回忆卡露在左侧，与提示的「去看看」呼应。
      final active = _controller.activeSlotId;
      if (active != HomeCardSlotId.memory) _twoCardOtherSide = -1;
    }
    _lastCue = cue;

    setState(() {});
    _syncPulse();
    _maybeScheduleNudge();
  }

  void _onMotionStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed) return;
    if (_motionKind == _MotionKind.flip) {
      _finishFlip();
    } else if (_motionKind == _MotionKind.settle) {
      _motionKind = _MotionKind.none;
      _dragOffset.value = 0;
    }
  }

  void _onNudgeStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) {
      _nudgeRunning = false;
      _nudge.value = 0;
      _controller.markNudgePeekPlayed();
    }
  }

  void _abortMotion({bool markNudgePlayed = true}) {
    _motion.stop();
    _motionKind = _MotionKind.none;
    _flip = null;
    _dragging = false;
    _dragOffset.value = 0;
    _cancelNudge(markPlayed: markNudgePlayed);
  }

  void _cancelNudge({bool markPlayed = true}) {
    final hadPendingOrRunning = _nudgeTimer != null || _nudgeRunning;
    _nudgeTimer?.cancel();
    _nudgeTimer = null;
    if (_nudgeRunning) {
      _nudgeRunning = false;
      _nudge.stop();
      _nudge.value = 0;
    }
    if (markPlayed && hadPendingOrRunning) {
      _controller.markNudgePeekPlayed();
    }
  }

  bool get _reduceMotion => MediaQuery.disableAnimationsOf(context);

  void _maybeScheduleNudge() {
    if (!_controller.shouldPlayNudgePeek) return;
    if (_nudgeTimer != null || _nudgeRunning) return;
    if (_controller.visibleSlots.length < 2) return;
    if (_reduceMotion) {
      _controller.markNudgePeekPlayed();
      return;
    }
    _nudgeTimer = Timer(_nudgeDelay, () {
      _nudgeTimer = null;
      if (!mounted || !_controller.shouldPlayNudgePeek) return;
      if (_controller.visibleSlots.length < 2) return;
      if (_dragging || _motionKind != _MotionKind.none) {
        _controller.markNudgePeekPlayed();
        return;
      }
      _nudgeRunning = true;
      _nudge.forward(from: 0);
    });
  }

  /// 故地重游提示存在、且回忆卡正露在一侧时，让那道纸边轻轻「呼吸」。
  void _syncPulse() {
    final shouldPulse = !_reduceMotion &&
        _controller.pendingLocationCue != null &&
        _controller.visibleSlots.length >= 2 &&
        _controller.activeSlotId != HomeCardSlotId.memory &&
        _controller.visibleSlots.any((s) => s.id == HomeCardSlotId.memory);
    if (shouldPulse && !_pulse.isAnimating) {
      _pulse.repeat(reverse: true);
    } else if (!shouldPulse && (_pulse.isAnimating || _pulse.value != 0)) {
      _pulse.stop();
      _pulse.value = 0;
    }
  }

  /// 翻到 [target] 时前卡该朝哪边抛出（+1 向右露出左边那张，-1 向左）。
  int _directionToward(int target, int n, int active) {
    if (n == 2) return -_twoCardOtherSide;
    return target == (active - 1 + n) % n ? 1 : -1;
  }

  void _startFlip(
    int dir, {
    double startDx = 0,
    int? targetIndex,
    VoidCallback? commit,
  }) {
    if (_flip != null) return;
    final slots = _controller.visibleSlots;
    final n = slots.length;
    final from = _controller.activeIndex;
    if (n < 2 || from < 0) return;
    final to = targetIndex ?? (dir < 0 ? (from + 1) % n : (from - 1 + n) % n);
    if (to == from) {
      _settle(startDx);
      return;
    }

    _cancelNudge();
    _dragging = false;
    final doCommit =
        commit ?? (dir < 0 ? _controller.cycleNext : _controller.cyclePrevious);

    if (_reduceMotion) {
      _dragOffset.value = 0;
      if (n == 2) _twoCardOtherSide = dir;
      doCommit();
      _notifyActiveChanged();
      return;
    }

    _flip = _FlipState(
      slots: List<HomeCardSlotDescriptor>.of(slots),
      from: from,
      to: to,
      dir: dir,
      startDx: startDx,
    );
    _motionKind = _MotionKind.flip;
    _dragOffset.value = 0;
    HapticFeedback.selectionClick();
    // 先提交给控制器：首页其它区域（如今日思考）能和翻页同步响应；
    // 动画期间的布局只读快照，不受控制器状态变化影响。
    doCommit();
    _motion
      ..duration = _flipDuration
      ..forward(from: 0);
    setState(() {});
  }

  void _finishFlip() {
    final flip = _flip;
    _flip = null;
    _motionKind = _MotionKind.none;
    if (flip != null && flip.slots.length == 2) {
      _twoCardOtherSide = flip.dir;
    }
    if (!mounted) return;
    setState(() {});
    _syncPulse();
    _notifyActiveChanged();
  }

  void _notifyActiveChanged() {
    final id = _controller.activeSlotId;
    if (id != null) widget.onActiveSlotChanged?.call(id);
  }

  void _settle(double fromDx) {
    if (fromDx.abs() < 0.5 || _reduceMotion) {
      _motionKind = _MotionKind.none;
      _dragOffset.value = 0;
      return;
    }
    _settleFrom = fromDx;
    _motionKind = _MotionKind.settle;
    _motion
      ..duration = _settleDuration
      ..forward(from: 0);
  }

  // ---------------------------------------------------------------------------
  // 手势
  // ---------------------------------------------------------------------------

  bool get _canInteract =>
      _controller.visibleSlots.length >= 2 && _flip == null;

  void _onDragStart(DragStartDetails details) {
    if (!_canInteract) return;
    _cancelNudge();
    if (_motionKind == _MotionKind.settle) {
      _motion.stop();
      _dragOffset.value = _currentSettleDx();
      _motionKind = _MotionKind.none;
    }
    _dragging = true;
  }

  void _onDragUpdate(DragUpdateDetails details) {
    if (!_dragging) return;
    final limit = _cardWidth * 1.1;
    _dragOffset.value =
        (_dragOffset.value + details.delta.dx).clamp(-limit, limit);
  }

  bool _hasSameSlotIds(
    List<HomeCardSlotDescriptor> a,
    List<HomeCardSlotDescriptor> b,
  ) {
    if (a.length != b.length) return false;
    final ids = <HomeCardSlotId>{for (final slot in a) slot.id};
    if (ids.length != b.length) return false;
    for (final slot in b) {
      if (!ids.contains(slot.id)) return false;
    }
    return true;
  }

  void _onDragEnd(DragEndDetails details) {
    if (!_dragging) return;
    _dragging = false;
    final dx = _dragOffset.value;
    final velocity = details.primaryVelocity ?? 0;
    final passedDistance =
        _cardWidth > 0 && dx.abs() > _cardWidth * _commitFraction;
    final flicked = velocity.abs() > _flickVelocity &&
        (dx.abs() < 1 || velocity.sign == dx.sign);
    if (passedDistance || flicked) {
      final dir = dx.abs() >= 1 ? dx.sign.toInt() : velocity.sign.toInt();
      if (dir != 0) {
        _startFlip(dir, startDx: dx);
        return;
      }
    }
    _settle(dx);
  }

  void _onDragCancel() {
    if (!_dragging) return;
    _dragging = false;
    _settle(_dragOffset.value);
  }

  double _currentSettleDx() =>
      _settleFrom * (1 - Curves.easeOutCubic.transform(_motion.value));

  void _acceptLocationCue() {
    final slots = _controller.visibleSlots;
    final n = slots.length;
    final active = _controller.activeIndex;
    final memoryIndex = slots.indexWhere((s) => s.id == HomeCardSlotId.memory);
    void commit() {
      _controller.acceptLocationCue();
      widget.onAcceptLocationCue?.call();
    }

    if (n < 2 || active < 0 || memoryIndex < 0 || memoryIndex == active) {
      commit();
      return;
    }
    _startFlip(
      _directionToward(memoryIndex, n, active),
      targetIndex: memoryIndex,
      commit: commit,
    );
  }

  // ---------------------------------------------------------------------------
  // 姿态计算
  // ---------------------------------------------------------------------------

  _Pose _restPose(int side, _DeckGeometry g) {
    if (side == 0) return _Pose.front;
    return _Pose(
      tx: side * g.peekOffset,
      scale: _peekScale,
      inner: _peekInnerOpacity,
      z: 8,
    );
  }

  _Pose _hiddenPose() =>
      const _Pose(scale: _peekScale, inner: 0, z: 0, opacity: 0);

  /// 拖拽中（或回弹中）位移为 [dx] 时，相对前卡位于 [side] 的卡片姿态。
  _Pose _dragPose(int side, double dx, _DeckGeometry g) {
    if (dx.abs() < 0.5) return _restPose(side, g);
    final p = math.min(1.0, dx.abs() / (g.cardWidth * 0.73));
    final incomingSide = dx < 0 ? 1 : -1;
    if (side == 0) {
      final rotDeg = (dx / g.cardWidth * 9.8).clamp(-8.8, 8.8);
      return _Pose(
        tx: dx,
        ty: math.min(14, dx.abs() * 0.042),
        rot: rotDeg * math.pi / 180,
        scale: 1 - 0.035 * p,
        opacity: math.max(0.55, 1 - 0.4 * p),
        inner: 1,
        z: 12,
      );
    }
    if (side == incomingSide) {
      return _Pose(
        tx: side * g.peekOffset * (1 - p),
        scale: _peekScale + (1 - _peekScale) * p,
        inner: _peekInnerOpacity + (1 - _peekInnerOpacity) * p,
        z: 9,
      );
    }
    return _Pose(
      tx: side * g.peekOffset * (1 - 2 * p),
      scale: _peekScale,
      inner: _peekInnerOpacity * math.max(0, 1 - p * 1.4),
      z: 6,
    );
  }

  int _restingSide(int index, int active, int n, double dx, bool nudging) {
    if (index == active) return 0;
    if (n == 2) {
      if (dx < -0.5 || nudging) return 1;
      if (dx > 0.5) return -1;
      return _twoCardOtherSide;
    }
    if (index == (active + 1) % n) return 1;
    if (index == (active - 1 + n) % n) return -1;
    return 2; // 隐藏在前卡正后方
  }

  _Pose _poseDuringFlip(int index, _FlipState f, double t, _DeckGeometry g) {
    final n = f.slots.length;
    if (index == f.from) {
      final start = _dragPose(0, f.startDx, g);
      final exit = _Pose(
        tx: f.dir * g.cardWidth * 1.02,
        ty: 18,
        rot: f.dir * 8.2 * math.pi / 180,
        scale: 0.94,
        opacity: 0.4,
        inner: 0.86,
        z: 12,
      );
      if (t < _flipPhaseSplit) {
        return _Pose.lerp(
                start, exit, _exitCurve.transform(t / _flipPhaseSplit))
            .withZ(12);
      }
      final tuck = _restPose(f.dir, g);
      final u = (t - _flipPhaseSplit) / (1 - _flipPhaseSplit);
      return _Pose.lerp(exit, tuck, _springCurve.transform(u)).withZ(8);
    }

    final u = _springCurve.transform(math.min(1.0, t / 0.55));
    if (index == f.to) {
      final startSide = _restingSide(index, f.from, n, f.startDx, false);
      final start =
          startSide == 2 ? _hiddenPose() : _dragPose(startSide, f.startDx, g);
      return _Pose.lerp(start, _Pose.front, u).withZ(10);
    }

    final startSide = _restingSide(index, f.from, n, f.startDx, false);
    final endSide = _restingSide(index, f.to, n, 0, false);
    final start =
        startSide == 2 ? _hiddenPose() : _dragPose(startSide, f.startDx, g);
    final end = endSide == 2 ? _hiddenPose() : _restPose(endSide, g);
    return _Pose.lerp(start, end, u).withZ(6);
  }

  // ---------------------------------------------------------------------------
  // 构建
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final hMargin = HomeCardDeck.horizontalMarginFor(screen);
    final vMargin = HomeCardDeck.verticalMarginFor(screen);

    final flip = _flip;
    final slots = flip?.slots ?? _controller.visibleSlots;
    if (slots.isEmpty) return const SizedBox.shrink();

    final controllerActive = _controller.activeIndex;
    final frontIndex =
        flip?.to ?? (controllerActive < 0 ? 0 : controllerActive);

    if (slots.length == 1) {
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: hMargin, vertical: vMargin),
        child: Stack(
          fit: StackFit.expand,
          children: [
            widget.slotBuilder(context, slots.first, true),
            if (_shouldShowCue(slots, 0)) _buildCuePillLayer(context),
          ],
        ),
      );
    }

    // 卡片内容只在卡片组本身重建时生成一次；动画逐帧只改变换，不重建卡片。
    final slotWidgets = <Widget>[
      for (var i = 0; i < slots.length; i++)
        RepaintBoundary(
          child: widget.slotBuilder(context, slots[i], i == frontIndex),
        ),
    ];
    final cueLayer =
        _shouldShowCue(slots, frontIndex) ? _buildCuePillLayer(context) : null;

    Widget deck = LayoutBuilder(
      builder: (context, constraints) {
        final width =
            constraints.maxWidth.isFinite ? constraints.maxWidth : screen.width;
        final height =
            constraints.maxHeight.isFinite ? constraints.maxHeight : 360.0;
        final geometry = _DeckGeometry.resolve(
          width: width,
          height: height,
          hMargin: hMargin,
          vMargin: vMargin,
          wide: screen.width > 600,
          peekScale: _peekScale,
        );
        _cardWidth = geometry.cardWidth;

        return AnimatedBuilder(
          animation: _frame,
          builder: (context, _) => _buildStack(
            context,
            geometry: geometry,
            slots: slots,
            slotWidgets: slotWidgets,
            frontIndex: frontIndex,
            cueLayer: cueLayer,
            wide: screen.width > 600,
          ),
        );
      },
    );

    deck = GestureDetector(
      behavior: HitTestBehavior.translucent,
      dragStartBehavior: DragStartBehavior.down,
      onHorizontalDragStart: _onDragStart,
      onHorizontalDragUpdate: _onDragUpdate,
      onHorizontalDragEnd: _onDragEnd,
      onHorizontalDragCancel: _onDragCancel,
      child: deck,
    );

    deck = MouseRegion(
      onEnter: (_) => _hovering.value = true,
      onExit: (_) => _hovering.value = false,
      child: Listener(
        onPointerDown: (event) {
          if (event.kind == PointerDeviceKind.mouse ||
              event.kind == PointerDeviceKind.trackpad) {
            _focusNode.requestFocus();
          }
        },
        child: deck,
      ),
    );

    if (widget.enableKeyboardNavigation) {
      deck = CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{
          const SingleActivator(LogicalKeyboardKey.arrowLeft): showPrevious,
          const SingleActivator(LogicalKeyboardKey.arrowRight): showNext,
        },
        child: Focus(focusNode: _focusNode, child: deck),
      );
    }

    return deck;
  }

  bool _shouldShowCue(List<HomeCardSlotDescriptor> slots, int frontIndex) {
    if (_controller.pendingLocationCue == null) return false;
    if (frontIndex < 0 || frontIndex >= slots.length) return false;
    return slots[frontIndex].id != HomeCardSlotId.memory;
  }

  Widget _buildCuePillLayer(BuildContext context) {
    final cue = _controller.pendingLocationCue;
    return Positioned(
      left: 12,
      right: 12,
      bottom: 10,
      child: Center(
        child: _LocationCuePill(
          cue: cue,
          onAccept: _acceptLocationCue,
          onDismiss: _controller.dismissLocationCue,
        ),
      ),
    );
  }

  Widget _buildStack(
    BuildContext context, {
    required _DeckGeometry geometry,
    required List<HomeCardSlotDescriptor> slots,
    required List<Widget> slotWidgets,
    required int frontIndex,
    required Widget? cueLayer,
    required bool wide,
  }) {
    final n = slots.length;
    final flip = _flip;
    final t = _motion.value;

    double dx;
    if (_motionKind == _MotionKind.settle) {
      dx = _currentSettleDx();
    } else {
      dx = _dragOffset.value;
    }
    final nudgeV = _nudgeRunning ? _nudgeValue.value : 0.0;
    final nudging = _nudgeRunning;
    final pulseV = Curves.easeInOut.transform(_pulse.value);
    final cueActive = _controller.pendingLocationCue != null;

    final entries = <_CardEntry>[];
    for (var i = 0; i < n; i++) {
      _Pose pose;
      var side = 0;
      if (flip != null) {
        pose = _poseDuringFlip(i, flip, t, geometry);
      } else {
        side = _restingSide(i, frontIndex, n, dx, nudging);
        pose = side == 2 ? _hiddenPose() : _dragPose(side, dx, geometry);
        if (nudging && dx.abs() < 0.5) {
          if (side == 0) {
            pose = _Pose(
              tx: -20 * nudgeV,
              ty: 20 * nudgeV * 0.08,
              rot: -1.8 * nudgeV * math.pi / 180,
              z: 10,
            );
          } else if (side == 1) {
            pose = _Pose(
              tx: geometry.peekOffset - 10 * nudgeV,
              scale: _peekScale + 0.023 * nudgeV,
              inner: _peekInnerOpacity + 0.18 * nudgeV,
              z: 8,
            );
          }
        }
        if (cueActive &&
            pulseV > 0 &&
            slots[i].id == HomeCardSlotId.memory &&
            (side == 1 || side == -1) &&
            dx.abs() < 0.5 &&
            !nudging) {
          pose = pose.copyWith(tx: pose.tx + side * 3 * pulseV);
        }
      }
      entries.add(_CardEntry(index: i, pose: pose));
    }

    // 两张卡时的对称纸边衬底。
    _Pose? backingPose;
    if (n == 2) {
      int backSide;
      double backZ = 7;
      if (flip != null) {
        backSide = -flip.dir;
      } else if (dx < -0.5 || nudging) {
        backSide = -1;
        if (dx.abs() >= 0.5) backZ = 6;
      } else if (dx > 0.5) {
        backSide = 1;
        backZ = 6;
      } else {
        backSide = -_twoCardOtherSide;
      }
      backingPose = _restPose(backSide, geometry).copyWith(inner: 0, z: backZ);
    }

    entries.sort((a, b) => a.pose.z.compareTo(b.pose.z));

    final children = <Widget>[];
    if (backingPose != null && backingPose.z <= (entries.first.pose.z)) {
      children.add(_buildBacking(context, geometry, backingPose));
    }
    for (final entry in entries) {
      children.add(
        _buildCard(
          context,
          key: ValueKey<HomeCardSlotId>(slots[entry.index].id),
          geometry: geometry,
          pose: entry.pose,
          child: slotWidgets[entry.index],
          isFront: entry.index == frontIndex,
          cueLayer: entry.index == frontIndex ? cueLayer : null,
        ),
      );
    }
    if (backingPose != null && backingPose.z > entries.first.pose.z) {
      // 衬底插到所有 z 大于它的卡片之前。
      final insertAt = entries.indexWhere((e) => e.pose.z > backingPose!.z);
      final backing = _buildBacking(context, geometry, backingPose);
      if (insertAt < 0) {
        children.add(backing);
      } else {
        children.insert(insertAt, backing);
      }
    }

    // 两侧露边的点按热区（也是读屏可达的上一张 / 下一张按钮）。
    final l10n = AppLocalizations.of(context);
    final gutter = geometry.frontInset;
    final interactive = flip == null;
    children
      ..add(
        Positioned(
          left: 0,
          top: geometry.vMargin,
          bottom: geometry.vMargin,
          width: gutter,
          child: _EdgeTapZone(
            label: l10n.homeCardPrevSemantics,
            onTap: interactive ? showPrevious : null,
          ),
        ),
      )
      ..add(
        Positioned(
          right: 0,
          top: geometry.vMargin,
          bottom: geometry.vMargin,
          width: gutter,
          child: _EdgeTapZone(
            label: l10n.homeCardNextSemantics,
            onTap: interactive ? showNext : null,
          ),
        ),
      );

    if (wide) {
      children
        ..add(
          Positioned(
            left: gutter - 16,
            top: 0,
            bottom: 0,
            child: Center(
              child: _HoverChevron(
                hovering: _hovering,
                icon: Icons.chevron_left,
                tooltip: l10n.homeCardPrevSemantics,
                onTap: showPrevious,
              ),
            ),
          ),
        )
        ..add(
          Positioned(
            right: gutter - 16,
            top: 0,
            bottom: 0,
            child: Center(
              child: _HoverChevron(
                hovering: _hovering,
                icon: Icons.chevron_right,
                tooltip: l10n.homeCardNextSemantics,
                onTap: showNext,
              ),
            ),
          ),
        );
    }

    return Stack(clipBehavior: Clip.none, children: children);
  }

  Widget _buildCard(
    BuildContext context, {
    required Key key,
    required _DeckGeometry geometry,
    required _Pose pose,
    required Widget child,
    required bool isFront,
    required Widget? cueLayer,
  }) {
    final veilAlpha = (1 - pose.inner).clamp(0.0, 1.0);

    Widget card = Stack(
      fit: StackFit.expand,
      children: [
        IgnorePointer(ignoring: !isFront || _flip != null, child: child),
        if (veilAlpha > 0.01)
          IgnorePointer(child: _PaperVeil(alpha: veilAlpha)),
        if (cueLayer != null) cueLayer,
      ],
    );

    if (pose.opacity < 0.999) {
      card = Opacity(opacity: pose.opacity.clamp(0.0, 1.0), child: card);
    }

    return Positioned(
      key: key,
      left: geometry.frontInset,
      top: geometry.vMargin,
      width: geometry.cardWidth,
      height: geometry.cardHeight,
      child: Transform(
        alignment: Alignment.center,
        transform: pose.matrix,
        child: card,
      ),
    );
  }

  Widget _buildBacking(
    BuildContext context,
    _DeckGeometry geometry,
    _Pose pose,
  ) {
    final theme = Theme.of(context);
    final shapeTokens = AppShapeTokens.of(context);
    return Positioned(
      key: const ValueKey<String>('home-card-deck-backing'),
      left: geometry.frontInset,
      top: geometry.vMargin,
      width: geometry.cardWidth,
      height: geometry.cardHeight,
      child: IgnorePointer(
        child: Transform(
          alignment: Alignment.center,
          transform: pose.matrix,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: AppSurfaceTokens.of(context).card,
              borderRadius: BorderRadius.circular(shapeTokens.cardRadius),
              boxShadow: shapeTokens.lowShadow,
              border: Border.all(
                color: shapeTokens.borderWidth > 0
                    ? theme.colorScheme.outlineVariant
                    : theme.colorScheme.outline.withValues(alpha: 0.08),
                width:
                    shapeTokens.borderWidth > 0 ? shapeTokens.borderWidth : 1,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

enum _MotionKind { none, settle, flip }

class _FlipState {
  const _FlipState({
    required this.slots,
    required this.from,
    required this.to,
    required this.dir,
    required this.startDx,
  });

  final List<HomeCardSlotDescriptor> slots;
  final int from;
  final int to;

  /// 前卡抛出方向：-1 向左（下一张）、+1 向右（上一张）。
  final int dir;
  final double startDx;
}

class _CardEntry {
  const _CardEntry({required this.index, required this.pose});

  final int index;
  final _Pose pose;
}

/// 卡片组几何：前卡居中，背景卡缩放后外缘与「今日思考」的左右边线对齐。
class _DeckGeometry {
  const _DeckGeometry({
    required this.cardWidth,
    required this.cardHeight,
    required this.frontInset,
    required this.vMargin,
    required this.peekOffset,
  });

  factory _DeckGeometry.resolve({
    required double width,
    required double height,
    required double hMargin,
    required double vMargin,
    required bool wide,
    required double peekScale,
  }) {
    // 露出的纸边宽度：窄屏 8px、宽屏 12px。
    final visibleStrip = wide ? 12.0 : 8.0;
    final frontInset = hMargin + visibleStrip;
    final cardWidth = math.max(0.0, width - frontInset * 2);
    final cardHeight = math.max(0.0, height - vMargin * 2);
    // 背景卡缩放后外缘落在 hMargin 上：width/2 - offset - cardWidth*s/2 = hMargin。
    final peekOffset =
        math.max(0.0, width / 2 - hMargin - cardWidth * peekScale / 2);
    return _DeckGeometry(
      cardWidth: cardWidth,
      cardHeight: cardHeight,
      frontInset: frontInset,
      vMargin: vMargin,
      peekOffset: peekOffset,
    );
  }

  final double cardWidth;
  final double cardHeight;
  final double frontInset;
  final double vMargin;
  final double peekOffset;
}

/// 一张卡片在某一帧的视觉姿态。
class _Pose {
  const _Pose({
    this.tx = 0,
    this.ty = 0,
    this.rot = 0,
    this.scale = 1,
    this.opacity = 1,
    this.inner = 1,
    this.z = 10,
  });

  static const _Pose front = _Pose(z: 10);

  final double tx;
  final double ty;

  /// 弧度。
  final double rot;
  final double scale;
  final double opacity;

  /// 卡片内容的可见度（背景露边约 0.18，前卡 1.0）。
  final double inner;
  final double z;

  Matrix4 get matrix => Matrix4.translationValues(tx, ty, 0)
    ..multiply(Matrix4.rotationZ(rot))
    ..multiply(Matrix4.diagonal3Values(scale, scale, 1));

  _Pose withZ(double value) => copyWith(z: value);

  _Pose copyWith({
    double? tx,
    double? ty,
    double? rot,
    double? scale,
    double? opacity,
    double? inner,
    double? z,
  }) {
    return _Pose(
      tx: tx ?? this.tx,
      ty: ty ?? this.ty,
      rot: rot ?? this.rot,
      scale: scale ?? this.scale,
      opacity: opacity ?? this.opacity,
      inner: inner ?? this.inner,
      z: z ?? this.z,
    );
  }

  static _Pose lerp(_Pose a, _Pose b, double t) {
    return _Pose(
      tx: lerpDouble(a.tx, b.tx, t)!,
      ty: lerpDouble(a.ty, b.ty, t)!,
      rot: lerpDouble(a.rot, b.rot, t)!,
      scale: lerpDouble(a.scale, b.scale, t)!,
      opacity: lerpDouble(a.opacity, b.opacity, t)!,
      inner: lerpDouble(a.inner, b.inner, t)!,
      z: t < 0.5 ? a.z : b.z,
    );
  }
}

/// 覆盖在背景卡上的同色纸面：把内容压到约 18% 可见，并重描一道发丝边，
/// 让露边读成安静的信纸边缘而不是一团文字噪点。不触发离屏合成。
class _PaperVeil extends StatelessWidget {
  const _PaperVeil({required this.alpha});

  final double alpha;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shapeTokens = AppShapeTokens.of(context);
    final surface = AppSurfaceTokens.of(context).card;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: surface.withValues(alpha: surface.a * alpha),
        borderRadius: BorderRadius.circular(shapeTokens.cardRadius),
        border: Border.all(
          color: (shapeTokens.borderWidth > 0
                  ? theme.colorScheme.outlineVariant
                  : theme.colorScheme.outline.withValues(alpha: 0.08))
              .withValues(
            alpha: (shapeTokens.borderWidth > 0
                    ? theme.colorScheme.outlineVariant.a
                    : 0.08) *
                alpha,
          ),
          width: shapeTokens.borderWidth > 0 ? shapeTokens.borderWidth : 1,
        ),
      ),
    );
  }
}

class _EdgeTapZone extends StatelessWidget {
  const _EdgeTapZone({required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: MouseRegion(
        cursor: onTap == null ? MouseCursor.defer : SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
        ),
      ),
    );
  }
}

/// 宽屏悬停时淡入的翻页箭头；静止时完全隐形且不拦截点击。
class _HoverChevron extends StatelessWidget {
  const _HoverChevron({
    required this.hovering,
    required this.icon,
    required this.tooltip,
    required this.onTap,
  });

  final ValueListenable<bool> hovering;
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shapeTokens = AppShapeTokens.of(context);
    return ValueListenableBuilder<bool>(
      valueListenable: hovering,
      builder: (context, visible, _) {
        return IgnorePointer(
          ignoring: !visible,
          child: AnimatedOpacity(
            opacity: visible ? 1 : 0,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            child: ExcludeSemantics(
              child: Tooltip(
                message: tooltip,
                child: Material(
                  color: theme.colorScheme.surfaceContainerHigh,
                  shape: CircleBorder(
                    side: BorderSide(
                      color: theme.colorScheme.outlineVariant,
                      width: shapeTokens.borderWidth > 0
                          ? shapeTokens.borderWidth
                          : 0.5,
                    ),
                  ),
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: onTap,
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: Icon(
                        icon,
                        size: 20,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 卡片底部内衬里的「故地重游」细线小药丸：不占用卡片外的任何纵向空间。
class _LocationCuePill extends StatelessWidget {
  const _LocationCuePill({
    required this.cue,
    required this.onAccept,
    required this.onDismiss,
  });

  final HomeMemoryLocationCue? cue;
  final VoidCallback onAccept;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final shapeTokens = AppShapeTokens.of(context);
    final l10n = AppLocalizations.of(context);
    final place = cue?.placeLabel?.trim();
    final label = place != null && place.isNotEmpty
        ? l10n.homeMemoryRevisitCue(place)
        : l10n.homeMemoryRevisitCueGeneric;
    final muted = colorScheme.onSurfaceVariant;
    final radius = BorderRadius.circular(shapeTokens.buttonRadius);
    final textStyle = theme.textTheme.labelMedium?.copyWith(color: muted);

    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
      builder: (context, v, child) => Opacity(
        opacity: v,
        child:
            Transform.translate(offset: Offset(0, 6 * (1 - v)), child: child),
      ),
      child: Material(
        color: colorScheme.surfaceContainerHigh,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: BorderSide(
            color: colorScheme.outlineVariant,
            width: shapeTokens.borderWidth > 0 ? shapeTokens.borderWidth : 0.5,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Semantics(
                button: true,
                label: label,
                onTap: onAccept,
                excludeSemantics: true,
                child: InkWell(
                  onTap: onAccept,
                  child: Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 2, 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.location_on_outlined,
                          size: 14,
                          color: colorScheme.primary,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            label,
                            style: textStyle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Icon(Icons.chevron_right, size: 14, color: muted),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Semantics(
              button: true,
              label: l10n.homeMemoryDismissCue,
              onTap: onDismiss,
              excludeSemantics: true,
              child: InkWell(
                onTap: onDismiss,
                child: Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(4, 6, 8, 6),
                  child: Icon(Icons.close, size: 14, color: muted),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
