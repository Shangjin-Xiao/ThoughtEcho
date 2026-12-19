part of '../note_list_view.dart';

/// 空闲预热：趁列表静止，把「卡片第一次滑进视口才会做」的测量提前算好。
///
/// 前几轮已经证明，记录页的卡顿 100% 落在**第一次**上：往回滑全是已建好的卡片
/// 时 `frameJank=0`、`avgFrame` 不到 3ms；一旦有新卡片进场，同样的滑动就掉帧。
/// 而新卡片的首次布局里有三件事跟「什么时候做」无关，只跟内容和布局宽度有关：
///
/// 1. 折叠判定（`TextPainter.layout` 或一次 `plan()`）—— 日志里的 `expandMiss+`；
/// 2. 折叠正文排版（`CollapsedRichTextMetrics.plan`）—— 日志里的 `planMiss+`；
/// 3. 缩略图/通栏图的解码 —— 日志里 `imageCache` 那一行的 `Δimg+`。
///
/// 它们的结果都进按内容指纹做键的缓存，所以完全可以在用户没在滑的时候先算好。
/// 预热**不建任何 widget、不碰 element 树**：卡片建出来时照旧走自己那条路，
/// 只是查表命中。
///
/// 让路规则很硬：只要列表在滚、手指按在屏幕上、或正在自动滚动，这一轮直接放弃
/// 并改期。每一轮还有 [NoteListViewState._idleWarmupBudgetMicros] 的时间预算，
/// 到点就停在当前游标，下一轮接着来 —— 一次暖满 120 条会在空闲帧里堆出一个
/// 一百多毫秒的长任务，用户正好这时开始滑就白优化了。
extension _NoteListWarmupExtension on NoteListViewState {
  void _scheduleIdleLayoutWarmup({
    Duration delay = const Duration(milliseconds: 400),
  }) {
    if (!mounted) return;
    _idleWarmupDeferrals = 0;
    _idleWarmupTimer?.cancel();
    if (!widget.isActive) {
      _pendingIdleWarmupOnActive = true;
      return;
    }
    _pendingIdleWarmupOnActive = false;
    _idleWarmupTimer = Timer(delay, _runIdleWarmupTick);
  }

  /// 设置里有三项参与预热算出来的缓存键：媒体版式、加粗优先、精确时间。改了任何
  /// 一项，此前暖的键就全作废。
  ///
  /// 光把它们放进失效判据不够 —— **还得有人把那一轮 tick 触发起来**。第一轮走完
  /// 之后定时器链就停了；不挂这个监听的话，用户改完设置要等到下一次数据事件或者
  /// 滚动停止才会重暖，中间滑过去的每张卡片都要现算。列表自己没有 `select` 这三项，
  /// `didChangeDependencies` 不会因它们触发，所以直接挂监听。
  ///
  /// 无关设置（主题、AI 配置）也会把 tick 排起来，但那一轮进去发现设置没变、游标也
  /// 满着，几乎不花钱。
  void _attachSettingsWarmupListener() {
    final settings = _readSettingsServiceOrNull();
    if (identical(settings, _warmupSettingsSource)) return;
    _warmupSettingsSource?.removeListener(_onWarmupSettingsChanged);
    _warmupSettingsSource = settings;
    settings?.addListener(_onWarmupSettingsChanged);
  }

  void _onWarmupSettingsChanged() {
    if (!mounted) return;
    _scheduleIdleLayoutWarmup();
  }

  /// 列表内容整体换过（搜索、筛选、排序）时重开一轮。
  ///
  /// 追加分页不需要调用它：游标记的是「暖过几条」，长度一变长，下一轮自然接着
  /// 暖新来的那几条（见 [SpreadFromAnchorCursor.next]）。
  void _resetIdleLayoutWarmup() {
    _restartIdleLayoutWarmupPass();
  }

  /// 重开一轮预热，锚点等到真的开始暖的时候再取 —— 那时候的滚动位置才是准的。
  void _restartIdleLayoutWarmupPass() {
    _idleWarmupPass.restart(anchor: 0, length: 0);
  }

  void _runIdleWarmupTick() {
    if (!mounted) return;
    if (!widget.isActive) {
      _pendingIdleWarmupOnActive = true;
      return;
    }

    final quotes = _quotes;
    if (quotes.isEmpty) return;

    // 布局宽度由真实卡片回填；一张都还没建出来时等下一轮。
    final width = QuoteItemWidget.lastCollapsedContentWidth;
    if (width == null || !width.isFinite || width <= 0) {
      _deferIdleLayoutWarmup();
      return;
    }
    // 「暖完了没有」要等下面确认宽度和版式都没变才能判断，所以先不早退。
    if (isListScrolling.value ||
        isListDragActive.value ||
        _isUserScrolling ||
        _isAutoScrolling) {
      // 滚动停下来时 _scheduleScrollEndSettledWork 会重新排一轮，
      // 所以这里的改期只是兜底，用完次数就放手。
      _deferIdleLayoutWarmup();
      return;
    }

    final settings = _readSettingsServiceOrNull();
    if (settings == null) return;
    final mediaStyle = settings.noteCardMediaStyle;
    final prioritizeBoldContent = settings.prioritizeBoldContentInCollapse;
    final showExactTime = settings.showExactTime;

    // 宽度或**任何参与缓存键的设置**变了（旋屏、分屏、切换媒体版式、改加粗优先、
    // 改精确时间显示）说明此前暖的键全作废，从头再来。
    // 图片的去重集合也要一起清：`imageProviderFor` 的解码尺寸就是按这两样算的，
    // 只按 source 记「暖过了」的话，换了尺寸的那张永远等不到预热。
    //
    // **缓存代号变了也一样要重来**。App 进后台时 `main.dart` 会把测量缓存整排清掉，
    // 而游标停在列表末尾 —— 只看宽度和版式的话，回到前台后这一轮直接判定「暖完了」
    // 然后去撑缓存区，缓存却是空的：接下来每张卡片滑进来都要现算折叠判定和折叠排版，
    // 也就是「不是冷启动也卡」。Flutter 自己的 imageCache 在后台同样会被清，
    // 所以 precache 的去重集合跟着一起清，否则那些图永远等不到第二次预解码。
    final cacheGeneration = QuoteContent.cacheGeneration;
    final settingsKey = (
      mediaStyle: mediaStyle,
      prioritizeBoldContent: prioritizeBoldContent,
      showExactTime: showExactTime,
    );
    if (_idleWarmupWidth != width ||
        _idleWarmupSettings != settingsKey ||
        _idleWarmupCacheGeneration != cacheGeneration) {
      if (_idleWarmupCacheGeneration != cacheGeneration &&
          _idleWarmupCacheGeneration != null) {
        _idleWarmupRewarms++;
      }
      _idleWarmupWidth = width;
      _idleWarmupSettings = settingsKey;
      _idleWarmupCacheGeneration = cacheGeneration;
      _restartIdleLayoutWarmupPass();
      _idleWarmupPrecachedKeys.clear();
    }

    // 锚点在「这一轮第一条都还没暖」的时候取：此刻列表是静止的，视口就是用户
    // 正看着的地方。中途取会被分页追加带偏，太早取（重开那一刻）又可能还没滚到位。
    if (_idleWarmupPass.emitted == 0) {
      _idleWarmupPass.restart(
        anchor: _estimatedScrollCenterIndex(),
        length: quotes.length,
      );
    }

    // 预热**自己**做掉了多少测量，按这一轮的未命中增量记账。`items` 只数循环转了
    // 几圈，键对不上时它照样涨得很好看 —— 这两个增量才是「预热真的算过东西」的
    // 证据，也是这一轮定位问题时最想要却没有的那个数。
    final expandMissesBefore = QuoteContent.debugExpansionMissCount;
    final planMissesBefore = CollapsedRichTextPlanCache.missCount;

    final tagMap = _obtainTagMap();
    final stopwatch = Stopwatch()..start();
    while (stopwatch.elapsedMicroseconds <
        NoteListViewState._idleWarmupBudgetMicros) {
      final index = _idleWarmupPass.next(quotes.length);
      if (index == null) break;
      final quote = quotes[index];
      final warmupResult = QuoteItemWidget.warmCollapsedMeasurements(
        context: context,
        quote: quote,
        contentMaxWidth: width,
        mediaStyle: mediaStyle,
        prioritizeBoldContent: prioritizeBoldContent,
        showExactTime: showExactTime,
        tagMap: tagMap,
        selectedTagIds: widget.selectedTagIds,
      );
      _warmCollapsedMediaImage(
        quote: quote,
        mediaStyle: mediaStyle,
        contentMaxWidth: width,
        thumbnailSize: warmupResult.thumbnailSize,
        preResolvedMedia: warmupResult.media,
      );
      _idleWarmupWarmedItems++;
    }

    _idleWarmupExpandMisses +=
        QuoteContent.debugExpansionMissCount - expandMissesBefore;
    _idleWarmupPlanMisses +=
        CollapsedRichTextPlanCache.missCount - planMissesBefore;

    if (_idleWarmupPass.emitted < quotes.length) {
      _scheduleIdleLayoutWarmup(
        delay: const Duration(milliseconds: 16),
      );
      return;
    }

    // 测量都暖完了，接着把缓存区往外撑一级。
    if (_growIdleCacheExtent()) {
      _scheduleIdleLayoutWarmup(
        delay: const Duration(milliseconds: 16),
      );
    }
  }

  /// 静止期把滚动缓存区往外撑一级，返回是否真的撑了。
  ///
  /// 预热能把「量」提前，但卡片的**挂载**（构造 widget、建 element 与
  /// RenderObject）只有 Viewport 在它进入缓存区时才会做 —— 而那一刻正好在滚动帧
  /// 里。把缓存区在静止期一级一级撑大，这批挂载就落进空闲帧；下一次滑过去时它们
  /// 已经是现成的，和日志里 `built=0` 的那两段回滑一个待遇。
  ///
  /// **一次只撑一级**：每撑一级都要跑一次布局并把新进缓存区的那几张卡片建出来，
  /// 一次撑到位就是一个上百毫秒的长任务，用户正好这时开始滑就白优化了。
  bool _growIdleCacheExtent() {
    if (_idleCacheExtentBoostNotifier.value >=
        NoteListViewState._maxIdleCacheExtentBoostPx) {
      return false;
    }

    // 贴着底部时不撑。还没建出来的尾部条目是靠已建条目的平均高度估出来的
    // （`SliverMultiBoxAdaptorElement._extrapolateMaxScrollOffset`），多建几条就
    // 会改变 maxScrollExtent；人正好停在底部时那点变化会把偏移夹一下，看着就是
    // 「列表自己抖了一下」—— 这块代码为这件事返过好几次工，不要再招惹它。
    final position = _safeScrollPosition;
    if (position != null &&
        position.hasContentDimensions &&
        position.maxScrollExtent - position.pixels <=
            position.viewportDimension) {
      return false;
    }

    _idleCacheExtentBoostNotifier.value = (_idleCacheExtentBoostNotifier.value +
            NoteListViewState._idleCacheExtentStepPx)
        .clamp(0.0, NoteListViewState._maxIdleCacheExtentBoostPx);
    return true;
  }

  /// 这一轮什么都没暖成，改期重试；连续多次都没进展就彻底放手，
  /// 等下一个外部触发（滚动停止、数据事件）重新起头。
  void _deferIdleLayoutWarmup() {
    if (_idleWarmupDeferrals >= NoteListViewState._maxIdleWarmupDeferrals) {
      return;
    }
    final deferrals = _idleWarmupDeferrals + 1;
    _scheduleIdleLayoutWarmup();
    _idleWarmupDeferrals = deferrals;
  }

  /// 提前解码折叠卡片上的那张图。
  ///
  /// 解码本身在后台线程，但「解完 → 回调 → 重绘 → 上传纹理」这一串的头尾都落在
  /// 滚动帧里；日志里每个下滑 session 都带着 `Δimg+7`、`Δimg+17`。提前解好之后
  /// 卡片建出来就是 `imageCache` 命中，`Image` 内部那条
  /// 「命中即同步解析、不延迟」的路径直接出图。
  ///
  /// 解码尺寸必须和渲染侧一致，所以 provider 由两种版式各自的
  /// `imageProviderFor` 给，见那两处的说明。缩略图的边长按正文高度分档，
  /// [thumbnailSize] 就是刚才那趟折叠排版算出来的那一档；为 null 说明这条笔记
  /// 根本不画缩略图，那就没什么可预解的。
  void _warmCollapsedMediaImage({
    required Quote quote,
    required String mediaStyle,
    required double contentMaxWidth,
    required double? thumbnailSize,
    DeltaMediaSummary? preResolvedMedia,
  }) {
    if (mediaStyle == NoteCardMediaStyle.inline) return;
    if (quote.deltaContent == null || quote.editSource != 'fullscreen') return;

    final bool isBanner = mediaStyle == NoteCardMediaStyle.banner;
    if (!isBanner && thumbnailSize == null) return;

    final media = preResolvedMedia ?? DeltaMediaCache.of(quote.deltaContent);
    final source = media.firstImageSource;
    if (source == null || source.isEmpty) return;
    // 去重键要**带上解码尺寸**：同一张图出现在两条长短不同的笔记里，就是两个
    // imageCache 键；只按 source 记「暖过了」的话，另一档永远等不到预热。
    final String precacheKey = isBanner ? source : '$thumbnailSize|$source';
    if (!_idleWarmupPrecachedKeys.add(precacheKey)) return;
    // 上限只是防止长列表把这个集合撑大；imageCache 自己有 LRU 兜底。
    if (_idleWarmupPrecachedKeys.length >
        NoteListViewState._idleWarmupPrecacheTrackLimit) {
      _idleWarmupPrecachedKeys.remove(_idleWarmupPrecachedKeys.first);
    }

    final provider = isBanner
        ? CollapsedMediaBanner.imageProviderFor(
            context,
            media,
            width: contentMaxWidth,
          )
        : CollapsedMediaThumbnail.imageProviderFor(
            context,
            media,
            size: thumbnailSize!,
          );
    if (provider == null) return;

    // 失败静默：文件可能已被删除或路径失效，卡片自己的 errorBuilder 会处理。
    _idleWarmupPrecachedImages++;
    unawaited(
      precacheImage(provider, context, onError: (_, __) {}),
    );
  }

  SettingsService? _readSettingsServiceOrNull() {
    try {
      return context.read<SettingsService>();
    } catch (_) {
      return null;
    }
  }
}
