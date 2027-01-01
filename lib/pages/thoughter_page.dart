import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';

import '../gen_l10n/app_localizations.dart';
import '../models/ai_model_metadata.dart';
import '../models/ai_provider_settings.dart';
import '../models/ai_task.dart';
import '../models/thoughter_entry.dart';
import '../models/ai_insight_workflow_options.dart';
import '../models/chat_message.dart' as app_chat;
import '../models/chat_message.dart' show MessageState;
import '../models/chat_session.dart';
import '../models/note_tag.dart';
import '../models/quote_model.dart';
import '../models/rich_text_edit.dart';
import '../models/weather_data.dart' show WeatherCodeMapper;
import '../services/agent_service.dart'
    show
        AgentErrorEvent,
        AgentEvent,
        AgentModelSelectedEvent,
        AgentNoteContext,
        AgentReasoningDeltaEvent,
        AgentResponseEvent,
        AgentService,
        AgentTextDeltaEvent,
        AgentThinkingEvent,
        AgentToolCallResultEvent,
        AgentToolCallStartEvent;
import '../services/agent_tool.dart'
    show AgentFailureType, AgentRequestException, AgentResponse;
import '../models/note_proposal_artifact.dart';
import '../services/agent_memory_service.dart';
import '../services/ai_service.dart';
import '../services/agent_tools/ask_user_tool.dart';
import '../services/agent_tools/propose_note_edit_tool.dart';
import '../services/chat_session_service.dart';
import '../services/biometric_service.dart';
import '../services/database_service.dart';
import '../services/location_service.dart';
import '../services/settings_service.dart';
import '../services/weather_service.dart';
import '../utils/ai_language_resolver.dart';
import '../utils/ai_smart_result_utils.dart';
import '../utils/ai_request_helper.dart';
import '../utils/agent_history_builder.dart';
import '../utils/app_logger.dart';
import '../utils/app_scroll_behavior.dart';
import '../utils/aptabase_helper.dart';
import '../utils/note_proposal_applier.dart';
import '../utils/quill_delta_builder.dart';
import '../utils/quill_structured_edit.dart';
import '../utils/report_period_labels.dart';
import '../utils/report_period_utils.dart';
import '../utils/string_utils.dart';
import '../utils/time_utils.dart';
import '../widgets/ai/thoughter_onboarding_dialog.dart';
import '../widgets/ai/ai_workflow_cards.dart';
import '../widgets/ai/ask_user_card.dart';
import '../widgets/ai/note_proposal_card.dart';
import '../widgets/ai/thinking_widget.dart';
import '../widgets/ai/tool_progress_panel.dart';
import 'thoughter/session_history_page.dart';
import '../widgets/add_note_dialog.dart';
import '../widgets/add_note_dialog_parts.dart' show TagSelectionSection;
import '../widgets/app_snackbar.dart';
import 'note_full_editor_page.dart';
import '../theme/theme_style.dart';

part 'thoughter/thoughter_session.dart';
part 'thoughter/thoughter_workflow.dart';
part 'thoughter/thoughter_agent.dart';
part 'thoughter/thoughter_quick_edit.dart';
part 'thoughter/thoughter_ui.dart';

class ThoughterPage extends StatefulWidget {
  final Quote? quote;
  final String? initialQuestion;
  final ThoughterNoteAction? initialNoteAction;
  final ChatSession? session;
  final ThoughterEntrySource? entrySource;
  final String? exploreGuideSummary;

  /// 开场白：作为 Thoughter 的第一句显示，并且**进入模型上下文**。
  ///
  /// 和 [exploreGuideSummary] 的区别：后者是 `includedInContext: false` 的
  /// 系统提示，只给用户看，模型收不到。当调用方手上已经有一段现成的正文
  /// （每日提示、周期洞察）想让对话从它开始时，用这个参数——既不用再花一次
  /// 生成，模型也确实知道开场说了什么。
  final String? openingMessage;

  /// 开场白来自哪种业务场景（周期洞察 / 今日思考提示），用于把周期元数据一并落库，
  /// 让后续切换模型或跨轮对话依然知道「这段 / 这条」指哪段时间。
  final ThoughterOpeningSource? openingSource;

  /// 洞察工作流要总结哪一段时间：周期（`week` / `month` / `year`）和落在
  /// 那个周期里的任意一天。
  ///
  /// 探索页可以翻到别的周、别的月，翻到哪里就该总结哪里。之前助手页把这
  /// 两个值当成不存在，一律按「本周 + 今天」跑——用户在探索页翻到上周再
  /// 点进来，读到的还是本周。不传时保持原样：本周期 + 今天。
  final String? insightPeriod;
  final DateTime? insightDate;

  const ThoughterPage({
    super.key,
    this.quote,
    this.initialQuestion,
    this.initialNoteAction,
    this.session,
    this.entrySource,
    this.exploreGuideSummary,
    this.openingMessage,
    this.openingSource,
    this.insightPeriod,
    this.insightDate,
  });

  @override
  State<ThoughterPage> createState() => _ThoughterPageState();
}

class _ThoughterPageState extends State<ThoughterPage>
    with WidgetsBindingObserver {
  final TextEditingController _textController = TextEditingController();
  final FocusNode _inputFocusNode = FocusNode();
  final ScrollController _scrollController = ScrollController();
  final List<app_chat.ChatMessage> _messages = [];
  final Uuid _uuid = const Uuid();

  bool _isLoading = false;
  String? _currentSessionId;

  /// [_messages] 当前反映的是哪个会话。
  ///
  /// 和 [_currentSessionId] 不是一回事：切会话时先把 id 换掉，消息要等
  /// 一次异步读库才跟上，中间这段两者是错位的。清理空会话靠"这个会话有没有
  /// 用户消息"来判断，读的正是 [_messages]——错位期间那份列表还是上一个会话的，
  /// 拿它去决定删谁会删错人（连点两下历史就能复现）。
  /// 只有两者相等时那个判断才成立，见 [_ThoughterSession._cleanupEmptySession]。
  String? _messagesSessionId;

  /// 会话加载的代次。异步读库返回时如果已经不是最新一次加载，结果直接丢掉，
  /// 否则慢的那次会覆盖快的那次。
  int _sessionLoadGeneration = 0;

  /// 会话建立前就已产生、但需要落库的消息（开场白、卡片消息）。
  final List<app_chat.ChatMessage> _pendingPersistMessages = [];

  /// 记录由笔记快捷动作（润色/续写/分析）触发的用户消息对应的动作类型，
  /// 供重生成与会话重建时恢复绑定笔记语言偏好。
  final Map<String, ThoughterNoteAction> _messageNoteActions =
      <String, ThoughterNoteAction>{};
  StreamSubscription<String>? _streamSubscription;
  late ChatSessionService _chatSessionService;
  AgentService? _agentService;
  late AIService _aiService;
  late SettingsService _settingsService;
  bool _settingsReady = false;

  /// 进入页面的一次性提示是否已经走完。自动发起的首轮请求要等它。
  Future<void> _entryNoticesDone = Future<void>.value();
  late ThoughterPageMode _currentMode;
  String _selectedInsightType = 'comprehensive';
  String _selectedInsightStyle = 'professional';

  /// 洞察工作流的时间范围，见 [ThoughterPage.insightPeriod]。
  late final String _insightPeriod = widget.insightPeriod ?? 'week';
  late final DateTime _insightDate = widget.insightDate ?? DateTime.now();

  bool _enableThinking = true; // 是否启用思考模式（仅支持的模型显示）

  bool _isInputFocused = false;

  /// 软键盘是否弹起过。用来区分「键盘收完了」和「键盘还没开始弹」——
  /// 两种状态下 viewInsets.bottom 都是 0（见 _onKeyboardMetricsChanged）。
  bool _softKeyboardWasOpen = false;

  /// 标签表的 id → NoteTag 映射。提案卡里的 artifact 只带 id 和名字，
  /// 图标要从这里取——和笔记卡片用的是同一份数据（见 quote_item_widget 的 tagMap）。
  Map<String, NoteTag> _tagMap = const <String, NoteTag>{};
  StreamSubscription<List<NoteTag>>? _tagSubscription;

  /// 上一次布局时消息区的可用高度，用于识别键盘/输入框正在挤压列表
  /// （见 _onMessageViewportHeightChanged）。
  double _lastMessageViewportHeight = 0;
  bool _isDisposed = false;
  bool _agentListenerAttached = false;
  bool _chatSessionListenerAttached = false;
  bool _handlingRemoteSessionCheck = false;
  Future<String?>? _rebuildingDeletedSessionFuture;
  final Map<String, ({String replacementSessionId, int maxOriginGeneration})>
      _replacedDeletedSessionIds =
      <String, ({String replacementSessionId, int maxOriginGeneration})>{};
  bool _settingsListenerAttached = false;
  int _agentRequestGeneration = 0;
  Timer? _agentStatusDismissTimer;
  StreamSubscription<AgentEvent>? _agentEventSubscription;
  Completer<AskUserResponse>? _pendingAskUserCompleter;
  String? _pendingAskUserMessageId;
  String? _pendingAskUserSessionId;
  int? _pendingAskUserGeneration;
  app_chat.ChatMessage? _pendingAskUserMessage;
  Future<String?>? _pendingAskUserInitialPersistFuture;

  // ==================== 性能优化：流式 UI 更新节流 ====================
  /// 流式文本 UI 的刷新间隔上限：一个窗口内最多落地一次。
  static const Duration _kStreamThrottleInterval = Duration(milliseconds: 50);

  Timer? _streamThrottleTimer;
  String? _pendingUpdateId;
  String _pendingContent = '';
  bool _pendingIsLoading = false;
  String? _pendingMetaJson;
  app_chat.MessageState? _pendingState;
  List<String>? _pendingThinkingChunks;

  /// 节流写入流式正文。
  ///
  /// 前沿立即落地、后沿按窗口收：原来是纯后沿节流，第一个 token 到手也要
  /// 再等满 50ms 才上屏，而它正是用户唯一在等的那一下——占位的"正在生成…"
  /// 换成真正的第一句。后面的 chunk 仍然每 50ms 才合并落地一次，刷新频率
  /// 没有变高。
  void _scheduleStreamUpdate(
    String id,
    String content, {
    required bool isLoading,
    String? metaJson,
    app_chat.MessageState? state,
    List<String>? thinkingChunks,
  }) {
    _pendingUpdateId = id;
    _pendingContent = content;
    _pendingIsLoading = isLoading;
    _pendingMetaJson = metaJson;
    _pendingState = state;
    _pendingThinkingChunks = thinkingChunks;

    // 窗口里：攒着，等窗口到点一起落地
    if (_streamThrottleTimer?.isActive ?? false) return;

    _flushStreamUpdate();
    _armStreamThrottleWindow();
  }

  /// 开一个节流窗口。窗口到点时若期间攒下了新内容就落地并续一个窗口，
  /// 没有就自然停下——流结束后不会留着一个空转的定时器。
  void _armStreamThrottleWindow() {
    _streamThrottleTimer = Timer(_kStreamThrottleInterval, () {
      _streamThrottleTimer = null;
      if (_pendingUpdateId == null) return;
      _flushStreamUpdate();
      _armStreamThrottleWindow();
    });
  }

  void _flushStreamUpdate() {
    final id = _pendingUpdateId;
    if (id == null) {
      _cancelStreamUpdate();
      return;
    }
    final content = _pendingContent;
    final isLoading = _pendingIsLoading;
    final metaJson = _pendingMetaJson;
    final state = _pendingState;
    final thinkingChunks = _pendingThinkingChunks;
    // 先清空待写内容再落盘：_updateMessage 会把还没落地的节流写作废，
    // 而这次 flush 正是在落地它，不能被自己清掉又当成"还没写"。
    _cancelStreamUpdate();
    _updateMessage(
      id,
      content,
      isLoading: isLoading,
      metaJson: metaJson,
      state: state,
      thinkingChunks: thinkingChunks,
    );
  }

  void _cancelStreamUpdate() {
    _streamThrottleTimer?.cancel();
    _streamThrottleTimer = null;
    _pendingUpdateId = null;
  }
  // ==================== 性能优化结束 ====================

  // ==================== 性能优化：Agent 工具进度更新节流 ====================
  Timer? _toolProgressThrottleTimer;
  String? _pendingToolProgressMsgId;
  List<ToolProgressItem>? _pendingToolItems;
  bool _pendingToolProgressInProgress = false;
  String? _pendingToolProgressThinkingText;
  String? _pendingToolProgressModelLabel;
  String? _pendingToolProgressSessionId;
  int? _pendingToolProgressGeneration;

  void _scheduleToolProgressUpdate(
    String msgId,
    List<ToolProgressItem> items, {
    required bool inProgress,
    String? thinkingText,
    String? modelLabel,
    String? preferredSessionId,
    int? originGeneration,
  }) {
    _pendingToolProgressMsgId = msgId;
    _pendingToolItems = items;
    _pendingToolProgressInProgress = inProgress;
    _pendingToolProgressThinkingText = thinkingText;
    if (modelLabel != null && modelLabel.trim().isNotEmpty) {
      _pendingToolProgressModelLabel = modelLabel.trim();
    }
    _pendingToolProgressSessionId = preferredSessionId;
    _pendingToolProgressGeneration = originGeneration;

    if (_toolProgressThrottleTimer?.isActive ?? false) return;

    _toolProgressThrottleTimer = Timer(const Duration(milliseconds: 50), () {
      _flushToolProgressUpdate();
    });
  }

  void _flushToolProgressUpdate() {
    final msgId = _pendingToolProgressMsgId;
    final items = _pendingToolItems;
    if (msgId == null || items == null) {
      _cancelToolProgressUpdate();
      return;
    }
    final inProgress = _pendingToolProgressInProgress;
    final thinkingText = _pendingToolProgressThinkingText;
    final modelLabel = _pendingToolProgressModelLabel;
    final preferredSessionId = _pendingToolProgressSessionId;
    final originGeneration = _pendingToolProgressGeneration;
    // 同 _flushStreamUpdate：落地前先摘掉待写状态。
    _cancelToolProgressUpdate();
    _updateToolProgressMessage(
      msgId,
      items,
      inProgress: inProgress,
      thinkingText: thinkingText,
      modelLabel: modelLabel,
      preferredSessionId: preferredSessionId,
      originGeneration: originGeneration,
    );
  }

  void _cancelToolProgressUpdate() {
    _toolProgressThrottleTimer?.cancel();
    _toolProgressThrottleTimer = null;
    _pendingToolProgressMsgId = null;
    _pendingToolProgressModelLabel = null;
    _pendingToolProgressSessionId = null;
    _pendingToolProgressGeneration = null;
  }
  // ==================== 性能优化结束 ====================

  // ==================== 性能优化：_scrollToBottom 节流 ====================
  Timer? _scrollThrottleTimer;
  int _scrollRequestGeneration = 0;
  bool _autoScrollEnabled = true;
  bool _showScrollToBottom = false;

  /// 对话区上 / 下缘有没有内容被盖住。渐隐只在真的遮住东西时才出现，
  /// 见 [_ThoughterUI._scheduleEdgeFadeUpdate]。
  bool _contentHiddenAbove = false;
  bool _contentHiddenBelow = false;

  /// 帧末那次渐隐复算有没有排上队。滚动和内容变长会在同一帧里各打一次通知，
  /// 靠它合成一次。
  bool _edgeFadeUpdateScheduled = false;
  // ==================== 性能优化结束 ====================

  // ==================== 性能优化：MarkdownStyleSheet 缓存 ====================
  MarkdownStyleSheet? _cachedMarkdownStyleSheet;
  SyntaxHighlighter? _cachedCodeBlockHighlighter;
  ThemeData? _cachedMarkdownTheme;
  Color? _cachedMarkdownTextColor;
  // ==================== 性能优化结束 ====================

  ThoughterEntrySource get _entrySource =>
      widget.entrySource ??
      (widget.quote != null
          ? ThoughterEntrySource.note
          : ThoughterEntrySource.explore);

  ThoughterEntryConfig get _entryConfig =>
      ThoughterEntryConfig(source: _entrySource);

  bool get _hasBoundNote => widget.quote != null;
  String? get _boundNoteId {
    final id = widget.quote?.id?.trim();
    if (id == null || id.isEmpty) {
      return null;
    }
    return id;
  }

  bool get _isAgentMode => _currentMode == ThoughterPageMode.agent;

  /// 检查当前 Thoughter 任务绑定的模型是否支持思考/推理模式
  bool get _currentModelSupportsThinking {
    if (!_settingsReady) return false;
    final provider = _settingsService.multiAISettings.resolveProviderForTask(
      AITask.agent,
    );
    return provider?.supportsThinking ?? false;
  }

  @override
  void initState() {
    super.initState();
    AptabaseHelper.trackPageView('thoughter');
    _initStateImpl();
  }

  @override
  void dispose() {
    _disposeImpl();
    super.dispose();
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    _onKeyboardMetricsChanged();
  }

  @override
  Widget build(BuildContext context) {
    return _buildPage(context);
  }

  void _appendCardMessage({
    required String type,
    required String content,
    required Map<String, dynamic> meta,
  }) {
    final message = app_chat.ChatMessage(
      id: _uuid.v4(),
      content: content,
      isUser: false,
      role: 'assistant',
      timestamp: DateTime.now(),
      includedInContext: false,
      metaJson: jsonEncode(<String, dynamic>{'type': type, ...meta}),
    );
    _appendMessage(message, persist: true);
  }

  /// 仅供测试：读取当前消息列表，用于断言开场白是否进入了上下文。
  @visibleForTesting
  List<app_chat.ChatMessage> get debugMessagesForTest =>
      List.unmodifiable(_messages);

  /// 仅供测试：直接发起一次会话切换。
  ///
  /// 切会话的竞态（读库还没回来又切走）只在两次调用重叠时才出现，走历史页
  /// 那条 UI 路径没法把两次切换叠在一起。
  @visibleForTesting
  Future<void> debugLoadSessionForTest(String sessionId) =>
      _loadSession(sessionId);

  @visibleForTesting
  void debugCancelPendingAskUserForTest() => _cancelPendingAskUser();

  @visibleForTesting
  Future<void> debugStartNewChatForTest() => _startNewChat();

  Future<String?>? _appendMessage(
    app_chat.ChatMessage message, {
    bool persist = false,
    String? preferredSessionId,
    int? originGeneration,
  }) {
    _setState(() {
      _messages.add(message);
    });
    Future<String?>? persistFuture;
    if (persist) {
      final effectiveGeneration = originGeneration ?? _sessionLoadGeneration;
      final sessionId = preferredSessionId ??
          (effectiveGeneration == _sessionLoadGeneration
              ? _currentSessionId
              : null);
      if (sessionId != null) {
        persistFuture = _persistMessageSafely(
          message,
          preferredSessionId: sessionId,
          originGeneration: effectiveGeneration,
        );
        unawaited(persistFuture);
      } else if (effectiveGeneration == _sessionLoadGeneration) {
        // 会话要到首条用户消息才建。挂起等 _ensureSessionCreated 补写，
        // 否则开场白这类先于会话出现的消息会被静默丢掉。
        _pendingPersistMessages.add(message);
      }
    }
    _scrollToBottom();
    return persistFuture;
  }

  void _updateMessage(
    String id,
    String newContent, {
    required bool isLoading,
    String? metaJson,
    app_chat.MessageState? state,
    List<String>? thinkingChunks,
    String? preferredSessionId,
    int? originGeneration,
  }) {
    // 直接写覆盖节流队列里还没落地的那次更新。否则一次「定稿」写完 isLoading=false
    // 之后，50ms 内攒下的旧快照会晚一步落地，把 isLoading 又推回 true——正文末尾
    // 的流式光标从此不灭，操作行也不出现。
    _cancelStreamUpdate();
    _setState(() {
      final idx = _messages.indexWhere((m) => m.id == id);
      if (idx == -1) return;
      final oldMsg = _messages[idx];
      final updatedMsg = oldMsg.copyWith(
        content: newContent,
        isLoading: isLoading,
        metaJson: metaJson,
        state: state ?? oldMsg.state,
        thinkingChunks: thinkingChunks,
      );
      _messages[idx] = updatedMsg;
      final effectiveGeneration = originGeneration ?? _sessionLoadGeneration;
      final sessionId = preferredSessionId ??
          (effectiveGeneration == _sessionLoadGeneration
              ? _currentSessionId
              : null);
      if (!isLoading && sessionId != null) {
        unawaited(
          _persistMessageSafely(
            updatedMsg,
            preferredSessionId: sessionId,
            originGeneration: effectiveGeneration,
          ),
        );
      }
      // 这里不碰 _isLoading：单条消息定稿 ≠ 这一轮结束。Agent 一轮里可能定稿
      // 多条消息（旁白、工具面板、最终回答），任何一条把整页判成「不在生成」，
      // 等待光标就会灭掉、停止键变回发送，而后面还有内容要等。一轮的开关归
      // 发起方管：_finishLoading。
    });
    _scrollToBottom();
  }

  void _finishLoading() {
    if (!mounted) return;
    _setState(() {
      _isLoading = false;
    });
  }

  void _setState(VoidCallback fn) {
    if (!mounted || _isDisposed) return;
    setState(fn);
  }

  /// 性能优化：缓存 MarkdownStyleSheet 与代码块高亮器，避免每帧重建
  MarkdownStyleSheet _getMarkdownStyleSheet(
    ThemeData theme,
    Color bubbleTextColor,
  ) {
    if (_cachedMarkdownStyleSheet != null &&
        _cachedMarkdownTheme == theme &&
        _cachedMarkdownTextColor == bubbleTextColor) {
      return _cachedMarkdownStyleSheet!;
    }
    _cachedMarkdownTheme = theme;
    _cachedMarkdownTextColor = bubbleTextColor;
    _cachedMarkdownStyleSheet = buildThoughterMarkdownStyleSheet(
      theme,
      bubbleTextColor,
    );
    _cachedCodeBlockHighlighter = _PlainCodeBlockHighlighter(
      _buildThoughterCodeBlockTextStyle(theme),
    );
    return _cachedMarkdownStyleSheet!;
  }

  SyntaxHighlighter _getCodeBlockHighlighter(ThemeData theme) {
    _getMarkdownStyleSheet(theme, theme.colorScheme.onSurface);
    return _cachedCodeBlockHighlighter!;
  }

  void _cancelPendingAskUser({
    String? targetMessageId,
    String? targetSessionId,
    bool updateUi = true,
  }) {
    final msgId = targetMessageId ?? _pendingAskUserMessageId;
    final isTargetPending = msgId != null && msgId == _pendingAskUserMessageId;
    app_chat.ChatMessage? updated;
    if (msgId != null) {
      final idx = _messages.indexWhere((m) => m.id == msgId);
      if (idx != -1) {
        final rawMeta = _messages[idx].metaJson;
        Map<String, dynamic> meta = {};
        if (rawMeta != null) {
          try {
            meta = Map<String, dynamic>.from(jsonDecode(rawMeta) as Map);
          } catch (_) {}
        }
        final updatedMeta = {...meta, 'isCompleted': true, 'isCancelled': true};
        updated = _messages[idx].copyWith(metaJson: jsonEncode(updatedMeta));
        _messages[idx] = updated;
      } else if (isTargetPending && _pendingAskUserMessage != null) {
        final rawMeta = _pendingAskUserMessage!.metaJson;
        Map<String, dynamic> meta = {};
        if (rawMeta != null) {
          try {
            meta = Map<String, dynamic>.from(jsonDecode(rawMeta) as Map);
          } catch (_) {}
        }
        final updatedMeta = {...meta, 'isCompleted': true, 'isCancelled': true};
        updated = _pendingAskUserMessage!.copyWith(
          metaJson: jsonEncode(updatedMeta),
        );
      }
    }

    // 会话校验与消息持久化：与 UI 更新严格分开，即使在页面退出销毁路径中也把取消元数据落入既有原会话
    final effectiveGeneration =
        (isTargetPending ? _pendingAskUserGeneration : null) ??
            _sessionLoadGeneration;
    final effectiveSessionId = targetSessionId ??
        (isTargetPending ? _pendingAskUserSessionId : null) ??
        (_messagesSessionId == _currentSessionId ? _currentSessionId : null);
    final initialPersistFuture =
        isTargetPending ? _pendingAskUserInitialPersistFuture : null;
    if (effectiveSessionId != null && updated != null) {
      unawaited(
        _persistCancelledAskUserMessage(
          updated,
          sessionId: effectiveSessionId,
          originGeneration: effectiveGeneration,
          allowLiveRebuild: updateUi && mounted && !_isDisposed,
          initialPersistFuture: initialPersistFuture,
        ),
      );
    }

    final shouldClearCompleter =
        targetMessageId == null || targetMessageId == _pendingAskUserMessageId;
    if (shouldClearCompleter) {
      if (_pendingAskUserCompleter != null &&
          !_pendingAskUserCompleter!.isCompleted) {
        _pendingAskUserCompleter!.complete(AskUserResponse.cancelled());
      }
      _pendingAskUserCompleter = null;
      _pendingAskUserMessageId = null;
      _pendingAskUserSessionId = null;
      _pendingAskUserGeneration = null;
      _pendingAskUserMessage = null;
      _pendingAskUserInitialPersistFuture = null;
    }

    // UI 更新：销毁路径或非挂载时安全跳过
    if (updateUi && mounted && !_isDisposed && updated != null) {
      _setState(() {});
    }
  }

  /// Stop the current generation - cancels the stream subscription
  void _stopGenerating() {
    _agentRequestGeneration++;
    _agentService?.requestStop();
    _agentEventSubscription?.cancel();
    _agentEventSubscription = null;
    _streamSubscription?.cancel();
    _streamSubscription = null;
    _cancelStreamUpdate();
    _cancelToolProgressUpdate();
    _agentStatusDismissTimer?.cancel();
    _cancelPendingAskUser();
    _finishLoading();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).agentErrorCancelled),
        ),
      );
    }
  }

  void _onScrollPositionChanged() {
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    final distanceFromBottom = position.maxScrollExtent - position.pixels;
    if (distanceFromBottom <= 80) {
      _setAutoScrollEnabled(true);
    } else if (!_autoScrollEnabled && !_showScrollToBottom) {
      _setState(() {
        _showScrollToBottom = true;
      });
    }
  }

  void _setAutoScrollEnabled(bool enabled) {
    if (!enabled) {
      // 用户主动上滑时立即作废已排队的自动滚底回调，避免和手势抢占。
      _scrollRequestGeneration++;
    }
    if (_autoScrollEnabled == enabled &&
        _showScrollToBottom == (!enabled && _isLoading)) {
      return;
    }
    _setState(() {
      _autoScrollEnabled = enabled;
      _showScrollToBottom = !enabled && _isLoading;
    });
  }

  void _resumeAutoScroll() {
    _scrollToBottom(force: true);
  }

  void _animateScrollToBottom({
    required int requestGeneration,
    int remainingPasses = 1,
    Duration duration = const Duration(milliseconds: 240),
  }) {
    if (!mounted ||
        !_autoScrollEnabled ||
        requestGeneration != _scrollRequestGeneration ||
        !_scrollController.hasClients) {
      return;
    }
    final position = _scrollController.position;
    final target = position.maxScrollExtent;
    if ((target - position.pixels).abs() <= 1.0) {
      return;
    }
    // 使用单调缓动 animateTo 替代直接 jumpTo：避免动态高度 Markdown/卡片
    // 尚未测量完成时被直接甩到估算的空白区域后再回弹。
    unawaited(
      _scrollController
          .animateTo(target, duration: duration, curve: Curves.easeOutCubic)
          .then((_) {
        if (!mounted ||
            !_autoScrollEnabled ||
            requestGeneration != _scrollRequestGeneration ||
            !_scrollController.hasClients ||
            remainingPasses <= 1) {
          return;
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted ||
              !_autoScrollEnabled ||
              requestGeneration != _scrollRequestGeneration ||
              !_scrollController.hasClients) {
            return;
          }
          final updatedPosition = _scrollController.position;
          final remaining =
              updatedPosition.maxScrollExtent - updatedPosition.pixels;
          if (remaining > 1.0) {
            _animateScrollToBottom(
              requestGeneration: requestGeneration,
              remainingPasses: remainingPasses - 1,
              duration: const Duration(milliseconds: 120),
            );
          }
        });
      }),
    );
  }

  void _scrollToBottom({bool force = false, bool bypassThrottle = false}) {
    if (!_autoScrollEnabled && !force) {
      if (_isLoading && !_showScrollToBottom) {
        _setState(() {
          _showScrollToBottom = true;
        });
      }
      return;
    }
    if (!force &&
        !bypassThrottle &&
        (_scrollThrottleTimer?.isActive ?? false)) {
      return;
    }
    if (force || bypassThrottle) {
      _scrollThrottleTimer?.cancel();
    } else {
      _scrollThrottleTimer = Timer(const Duration(milliseconds: 200), () {});
    }

    final requestGeneration = ++_scrollRequestGeneration;
    if (force && (!_autoScrollEnabled || _showScrollToBottom)) {
      _setState(() {
        _autoScrollEnabled = true;
        _showScrollToBottom = false;
      });
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          requestGeneration != _scrollRequestGeneration ||
          !_scrollController.hasClients) {
        return;
      }

      if (force) {
        // 隐藏底部按钮或保留键盘可能改变视口高度，待本轮布局落稳后平滑贴底。
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _animateScrollToBottom(
            requestGeneration: requestGeneration,
            remainingPasses: 3,
            duration: const Duration(milliseconds: 180),
          );
        });
      } else {
        _animateScrollToBottom(
          requestGeneration: requestGeneration,
          remainingPasses: bypassThrottle ? 3 : 1,
          duration: const Duration(milliseconds: 250),
        );
      }
    });
  }
}

const double _kMarkdownBodyLineHeight = 1.65;
const double _kMarkdownHeadingLineHeight = 1.35;
const double _kMarkdownCodeBlockLineHeight = 1.5;
const double _kMarkdownDefaultBodySize = 16.0;
const double _kMarkdownInlineCodeScale = 0.85;

final Map<String, MarkdownPaddingBuilder> _kThoughterMarkdownPaddingBuilders = {
  'hr': _MarkdownHrPaddingBuilder(),
};

/// 给 Markdown 分割线补足上下呼吸感，避免贴紧上一段或下一节标题。
class _MarkdownHrPaddingBuilder extends MarkdownPaddingBuilder {
  _MarkdownHrPaddingBuilder();

  @override
  EdgeInsets getPadding() => const EdgeInsets.symmetric(vertical: 6);
}

/// 围栏代码块（`<pre><code>`）使用不带行内底色的等宽样式，避免
/// `MarkdownStyleSheet.code.backgroundColor` 在代码块容器里画出一行行色条。
class _PlainCodeBlockHighlighter extends SyntaxHighlighter {
  _PlainCodeBlockHighlighter(this.style);

  final TextStyle? style;

  @override
  TextSpan format(String source) => TextSpan(text: source, style: style);
}

TextStyle _buildThoughterCodeBlockTextStyle(ThemeData theme) {
  final bodySize =
      theme.textTheme.bodyLarge?.fontSize ?? _kMarkdownDefaultBodySize;
  return (theme.textTheme.bodySmall ?? const TextStyle()).copyWith(
    color: theme.colorScheme.onSurfaceVariant,
    fontFamily: 'monospace',
    fontSize: bodySize * _kMarkdownInlineCodeScale,
    height: _kMarkdownCodeBlockLineHeight,
  );
}

/// 构建 Thoughter 对话页的 Markdown 样式表。
///
/// 标题与行内加粗字重统一从 [AppTypographyTokens] 相对正文推导
/// （`headingWeight` = 正文 +200，`emphasisWeight` = 正文 +300），
/// 避免纸墨 / 素笺等衬线风格把 `bodyLarge` 抬到 `w600` 后，硬编码 `w600`
/// 导致标题与加粗全部塌陷成与正文同重。
@visibleForTesting
MarkdownStyleSheet buildThoughterMarkdownStyleSheet(
  ThemeData theme,
  Color bubbleTextColor, {
  TargetPlatform? platform,
}) {
  final typographyTokens = theme.extension<AppTypographyTokens>() ??
      AppTypographyTokens.fromForm(ThemeStyleForm.material);
  final shapeTokens = theme.extension<AppShapeTokens>() ??
      AppShapeTokens.fromForm(ThemeStyleForm.material, theme.brightness);
  final compensated =
      (platform ?? defaultTargetPlatform) == TargetPlatform.android;
  final headingWeight = typographyTokens.headingWeight(
    compensated: compensated,
  );
  final emphasisWeight = typographyTokens.emphasisWeight(
    compensated: compensated,
  );

  // 正文按 bodyLarge 排，长回复才读得下去；字号随风格 readingFontScale 自然缩放。
  final body = theme.textTheme.bodyLarge?.copyWith(
    color: bubbleTextColor,
    height: _kMarkdownBodyLineHeight,
  );
  final bodySize = body?.fontSize ?? _kMarkdownDefaultBodySize;

  // 标题按正文等比派生（不写死绝对字号），确保衬线放大到 17sp 后 h4–h6
  // 也不会出现与正文同大或倒挂；字重从标题令牌抬高两档与正文拉开主次。
  TextStyle heading(double scale, {Color? color}) =>
      (theme.textTheme.titleMedium ?? const TextStyle()).copyWith(
        color: color ?? bubbleTextColor,
        fontSize: bodySize * scale,
        fontWeight: headingWeight,
        height: _kMarkdownHeadingLineHeight,
      );

  // 行内代码从 bodySmall（无衬线常规字重）派生，避免继承衬线 bodyMedium 的
  // w500 字重与宽行高，使底色块干净克制且保留原生文本选中/复制能力。
  final inlineCode = (theme.textTheme.bodySmall ?? const TextStyle()).copyWith(
    color: theme.colorScheme.onSurfaceVariant,
    fontFamily: 'monospace',
    fontSize: bodySize * _kMarkdownInlineCodeScale,
    backgroundColor: theme.colorScheme.surfaceContainerHighest.withValues(
      alpha: 0.65,
    ),
  );

  return MarkdownStyleSheet.fromTheme(theme).copyWith(
    p: body,
    h1: heading(1.38),
    h1Padding: const EdgeInsets.only(top: 12, bottom: 2),
    h2: heading(1.24),
    h2Padding: const EdgeInsets.only(top: 10, bottom: 2),
    h3: heading(1.12),
    h3Padding: const EdgeInsets.only(top: 8),
    h4: heading(1.06),
    h4Padding: const EdgeInsets.only(top: 6),
    h5: heading(1.0),
    h5Padding: const EdgeInsets.only(top: 6),
    h6: heading(1.0, color: theme.colorScheme.onSurfaceVariant),
    h6Padding: const EdgeInsets.only(top: 6),
    blockSpacing: 10.0,
    blockquote: body?.copyWith(color: theme.colorScheme.onSurfaceVariant),
    // AI 回过头来引用你写过的句子时，那几行得看得出是引文。默认的引用块
    // 只是缩进一点、颜色淡一点，混在正文里读起来像作者突然换了个语气；
    // 左边一条细线把它划出来，和开场白用的是同一个记号。
    blockquoteDecoration: BoxDecoration(
      border: Border(
        left: BorderSide(
          color: theme.colorScheme.primary.withValues(alpha: 0.45),
          width: 2,
        ),
      ),
    ),
    // 竖线宽 2 + 间隔 12，和开场白那条竖线到正文的距离对齐
    // （见 _buildOpeningMessage：Container(width: 2) + margin right 12）。
    blockquotePadding: const EdgeInsets.fromLTRB(12, 4, 0, 4),
    listBullet: body?.copyWith(color: theme.colorScheme.onSurfaceVariant),
    listIndent: 20.0,
    listBulletPadding: const EdgeInsets.only(right: 6),
    // 仅覆盖 fontWeight，完整继承所在段落 / 标题 / 引文的字号、字体族与前景色。
    strong: TextStyle(fontWeight: emphasisWeight),
    tableHead: body?.copyWith(fontWeight: headingWeight),
    horizontalRuleDecoration: BoxDecoration(
      border: Border(
        top: BorderSide(
          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.7),
          width: 1.0,
        ),
      ),
    ),
    code: inlineCode,
    codeblockPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
    codeblockDecoration: BoxDecoration(
      // 回复正文已经直接铺在 surface 上，代码块要用更高一级的容器色
      // 才分得出层次；surfaceContainerLow 在浅色下几乎和背景同色。
      color: theme.colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(shapeTokens.inputRadius),
      border: Border.all(
        color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
      ),
    ),
  );
}
