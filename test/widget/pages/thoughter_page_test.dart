import 'dart:convert';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/thoughter_entry.dart';
import 'package:thoughtecho/models/ai_model_metadata.dart';
import 'package:thoughtecho/models/ai_provider_settings.dart';
import 'package:thoughtecho/models/ai_task.dart';
import 'package:thoughtecho/models/chat_message.dart' as app_chat;
import 'package:thoughtecho/models/chat_session.dart';
import 'package:thoughtecho/models/multi_ai_settings.dart';
import 'package:thoughtecho/models/note_proposal_artifact.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/pages/thoughter_page.dart';
import 'package:thoughtecho/theme/app_theme.dart';
import 'package:thoughtecho/theme/theme_style.dart';
import 'package:thoughtecho/pages/note_full_editor_page.dart';
import 'package:thoughtecho/services/agent_tools/propose_note_edit_tool.dart';
import 'package:thoughtecho/services/agent_service.dart';
import 'package:thoughtecho/services/agent_tool.dart';
import 'package:thoughtecho/services/agent_tools/ask_user_tool.dart';
import 'package:thoughtecho/services/ai_service.dart';
import 'package:thoughtecho/services/chat_session_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/weather_service.dart';
import 'package:thoughtecho/utils/agent_history_builder.dart';
import 'package:thoughtecho/widgets/ai/experimental_badge.dart';
import 'package:thoughtecho/widgets/ai/note_proposal_card.dart';
import 'package:thoughtecho/widgets/ai/tool_progress_panel.dart';

import '../../test_harness.dart';

Quote _buildQuote() => Quote(
      id: 'note-1',
      content: '今天的笔记内容',
      date: DateTime(2026, 4, 5).toIso8601String(),
    );

/// 结果卡片的 key 绑定了消息 ID（ai_workflow_result_smart_result_{id}），
/// 用前缀匹配定位，避免测试依赖具体消息 ID。
Finder _smartResultCardKey() => find.byWidgetPredicate(
      (widget) =>
          widget.key is ValueKey<String> &&
          (widget.key! as ValueKey<String>)
              .value
              .startsWith('ai_workflow_result_smart_result'),
    );

/// 提案卡片同理（ai_workflow_result_note_proposal_{id}）。
Finder _noteProposalCardKey() => find.byWidgetPredicate(
      (widget) =>
          widget.key is ValueKey<String> &&
          (widget.key! as ValueKey<String>)
              .value
              .startsWith('ai_workflow_result_note_proposal'),
    );

class _InMemoryChatSessionService extends ChatSessionService {
  _InMemoryChatSessionService() : super(openOwnDatabase: false);

  final Map<String, ChatSession> _sessions = <String, ChatSession>{};
  final Map<String, List<app_chat.ChatMessage>> _messages =
      <String, List<app_chat.ChatMessage>>{};
  int _sessionSeq = 0;

  @override
  Future<void> init() async {}

  void seedSession(
    ChatSession session,
    List<app_chat.ChatMessage> messages,
  ) {
    _sessions[session.id] = session;
    _messages[session.id] = List<app_chat.ChatMessage>.from(messages);
  }

  @override
  Future<ChatSession?> tryCreateSession({
    required String sessionType,
    String? noteId,
    required String title,
  }) async {
    final gate = createSessionGate;
    if (gate != null) {
      await gate.future;
    }
    if (failCreateSession) {
      return null;
    }
    return createSession(
      sessionType: sessionType,
      noteId: noteId,
      title: title,
    );
  }

  @override
  Future<ChatSession> createSession({
    required String sessionType,
    String? noteId,
    required String title,
  }) async {
    final gate = createSessionGate;
    if (gate != null) {
      await gate.future;
    }
    final now = DateTime.now();
    final session = ChatSession(
      id: 'session-${_sessionSeq++}',
      sessionType: sessionType,
      noteId: noteId,
      title: title,
      createdAt: now,
      lastActiveAt: now,
    );
    _sessions[session.id] = session;
    return session;
  }

  Completer<void>? createSessionGate;
  bool failCreateSession = false;
  final List<String> tryAddMessageSessionIds = <String>[];
  bool Function(app_chat.ChatMessage message)? shouldFailTryAddMessage;

  @override
  Future<ChatSession?> getLatestSessionForNote(String noteId) async {
    final candidates = _sessions.values
        .where((session) => session.noteId == noteId)
        .toList(growable: false);
    if (candidates.isEmpty) {
      return null;
    }
    candidates.sort((a, b) => b.lastActiveAt.compareTo(a.lastActiveAt));
    return candidates.first;
  }

  @override
  Future<void> addMessage(
      String sessionId, app_chat.ChatMessage message) async {
    // 真实 SQLite 表中 chat_messages.id 是全局主键：写入新 session_id 会迁移该消息所属会话。
    for (final entry in _messages.entries) {
      if (entry.key != sessionId) {
        entry.value.removeWhere((m) => m.id == message.id);
      }
    }
    final list =
        _messages.putIfAbsent(sessionId, () => <app_chat.ChatMessage>[]);
    final existingIdx = list.indexWhere((m) => m.id == message.id);
    if (existingIdx >= 0) {
      list[existingIdx] = message;
    } else {
      list.add(message);
    }
  }

  @override
  Future<bool> tryAddMessage(
    String sessionId,
    app_chat.ChatMessage message,
  ) async {
    tryAddMessageSessionIds.add(sessionId);
    if (simulateWriteFailure ||
        !_sessions.containsKey(sessionId) ||
        (shouldFailTryAddMessage?.call(message) ?? false)) {
      return false;
    }
    await addMessage(sessionId, message);
    return true;
  }

  @override
  Future<bool> tryUpdateExistingMessage(
    String sessionId,
    app_chat.ChatMessage message,
  ) async {
    if (simulateWriteFailure || !_sessions.containsKey(sessionId)) {
      return false;
    }
    final list = _messages[sessionId];
    if (list == null) return false;
    final existingIdx = list.indexWhere((m) => m.id == message.id);
    if (existingIdx < 0) {
      return false;
    }
    list[existingIdx] = message;
    return true;
  }

  @override
  Future<bool?> sessionExists(String sessionId) async {
    if (simulateReadFailure) return null;
    final gate = loadGates[sessionId];
    if (gate != null) await gate.future;
    return _sessions.containsKey(sessionId);
  }

  @override
  Future<void> updateSessionTitle(String sessionId, String title) async {
    final session = _sessions[sessionId];
    if (session == null) return;
    _sessions[sessionId] = session.copyWith(title: title);
  }

  @override
  Future<List<app_chat.ChatMessage>> getMessages(String sessionId) async {
    final gate = loadGates[sessionId];
    if (gate != null) await gate.future;
    // 真实实现读失败时把异常吞掉、返回空列表——这正是"读不出来"会被误当成
    // "空会话"的根源，替身必须照做，否则复现不出那个 bug。
    if (simulateReadFailure) return <app_chat.ChatMessage>[];
    return List<app_chat.ChatMessage>.from(
      _messages[sessionId] ?? const <app_chat.ChatMessage>[],
    );
  }

  /// 落库消息（按会话），用于断言开场白确实写进了库。
  Map<String, List<app_chat.ChatMessage>> get storedMessages => _messages;

  /// 现存会话，用于断言"没说过话的会话不该被记一笔"。
  List<ChatSession> get sessions => _sessions.values.toList(growable: false);

  /// 被删掉的会话 id，按删除顺序。竞态用例靠它确认删的是哪一个。
  final List<String> deletedSessionIds = <String>[];

  /// 读某个会话消息前先卡住，用来把"读库还没回来"这段时间拉长。
  final Map<String, Completer<void>> loadGates = <String, Completer<void>>{};

  @override
  Future<void> deleteSession(String sessionId) async {
    deletedSessionIds.add(sessionId);
    _sessions.remove(sessionId);
    _messages.remove(sessionId);
  }

  @override
  Future<bool> deleteEmptySession(String sessionId) async {
    if (!_sessions.containsKey(sessionId)) return false;
    final hasUserMsg = _messages[sessionId]?.any((m) => m.isUser) ?? false;
    if (hasUserMsg) return false;
    deletedSessionIds.add(sessionId);
    _sessions.remove(sessionId);
    _messages.remove(sessionId);
    return true;
  }

  /// 模拟远端同步删除会话并广播变更通知。
  void simulateRemoteDeleteSession(String sessionId) {
    _sessions.remove(sessionId);
    _messages.remove(sessionId);
    notifyListeners();
  }

  /// 模拟远端同步删除某条历史消息（例如会话清空截止线或单条消息墓碑），同时父会话因更新消息仍然保留。
  void simulateRemoteDeleteMessage(
    String sessionId,
    String messageId, {
    app_chat.ChatMessage? survivingNewerMessage,
  }) {
    final list = _messages[sessionId];
    list?.removeWhere((m) => m.id == messageId);
    if (survivingNewerMessage != null) {
      (list ?? _messages.putIfAbsent(sessionId, () => <app_chat.ChatMessage>[]))
          .add(survivingNewerMessage);
    }
    notifyListeners();
  }

  /// 模拟消息落库失败（例如磁盘满或数据库写锁异常）。
  bool simulateWriteFailure = false;

  /// 模拟数据库临时读不出来。
  ///
  /// 要跟真实实现的降级方式一致才有意义：`getMessages` 读失败时**返回空列表**
  /// （它把异常吞了），而 `sessionHasUserMessages` 返回 null。两者一起模拟，
  /// "读失败"和"真的是空的"在 getMessages 那条路上才真正长得一模一样——
  /// 只让新方法失败的话，旧实现照样能从 getMessages 拿到数据，测试就废了。
  bool simulateReadFailure = false;

  @override
  Future<bool?> sessionHasUserMessages(String sessionId) async {
    if (simulateReadFailure) return null;
    final gate = loadGates[sessionId];
    if (gate != null) await gate.future;
    return _messages[sessionId]?.any((msg) => msg.isUser) ?? false;
  }

  @override
  Future<List<ChatSession>> getAllSessions({
    int limit = 50,
    int offset = 0,
  }) async {
    // 排序和分页都对齐真实实现（`is_pinned DESC, last_active_at DESC`
    // 加 limit/offset），否则将来有人写分页或置顶的断言会在替身上假通过。
    final all = _sessions.values.toList()
      ..sort((a, b) {
        if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
        return b.lastActiveAt.compareTo(a.lastActiveAt);
      });
    return all.skip(offset).take(limit).toList();
  }

  @override
  Future<List<ChatSession>> getAgentSessions() async {
    final agentSessions = _sessions.values
        .where((session) => session.sessionType == 'agent')
        .toList()
      ..sort((a, b) => b.lastActiveAt.compareTo(a.lastActiveAt));
    return agentSessions;
  }

  @override
  Future<Map<String, ChatSessionOverview>> getSessionOverviews(
    List<String> sessionIds,
  ) async {
    return <String, ChatSessionOverview>{
      for (final id in sessionIds)
        id: ChatSessionOverview(
          messageCount: _messages[id]?.length ?? 0,
          snippet: _messages[id]?.isNotEmpty == true
              ? _messages[id]!.last.content
              : '',
        ),
    };
  }
}

class _PendingInitChatSessionService extends _InMemoryChatSessionService {
  final Completer<void> initCompleter = Completer<void>();

  @override
  Future<void> init() => initCompleter.future;
}

class _FakeAIService extends AIService {
  _FakeAIService({required super.settingsService});

  int askQuestionCalls = 0;
  int summarizeCalls = 0;
  int generalConversationCalls = 0;

  @override
  Stream<String> streamPolishText(String content) => Stream.value('已润色内容');

  @override
  Stream<String> streamContinueText(String content) => Stream.value('续写内容');

  @override
  Stream<String> streamSummarizeNote(Quote quote, {List<String>? tagNames}) {
    summarizeCalls++;
    return Stream.value('深度分析结果');
  }

  @override
  Stream<String> streamAnalyzeSource(String content) => Stream.value(
      '{"author":"作者A","work":"作品B","confidence":"高","explanation":"来源分析结果"}');

  @override
  Stream<String> streamGenerateInsights(
    List<Quote> quotes, {
    String analysisType = 'comprehensive',
    String analysisStyle = 'professional',
    String? customPrompt,
    DateTime? rangeStart,
    DateTime? rangeEnd,
    String? periodLabel,
    bool? enableThinking,
    void Function(String thinkingContent)? onThinking,
  }) =>
      Stream.value('智能洞察结果');

  @override
  Stream<String> streamAskQuestion(
    Quote quote,
    String question, {
    bool? enableThinking,
    List<app_chat.ChatMessage>? history,
    Function(String)? onThinking,
  }) {
    askQuestionCalls++;
    return Stream.value('笔记问答结果');
  }

  @override
  Stream<String> streamGeneralConversation(
    String question, {
    bool? enableThinking,
    List<app_chat.ChatMessage>? history,
    String? systemContext,
    Function(String)? onThinking,
  }) {
    generalConversationCalls++;
    return Stream.value('普通对话结果');
  }

  bool echoFirstMessageAsTitle = false;

  @override
  Future<String> generateSessionTitle(
    String firstMessage, {
    AITask task = AITask.sessionTitle,
    String? boundNoteSnippet,
    bool preferBoundNoteLanguage = false,
  }) async {
    if (echoFirstMessageAsTitle) {
      return '标题:$firstMessage';
    }
    return super.generateSessionTitle(firstMessage, task: task);
  }
}

class _FakeAgentService extends AgentService {
  _FakeAgentService({
    required super.settingsService,
    this.simulateToolProgress = false,
    this.simulateAskUser = false,
    this.emitSmartResultCard = false,
    this.proposalMetadata = const <String, Object?>{},
    this.responseContent = 'Agent 响应',
    this.reasoningChunks = const <String>[],
    this.responseChunks = const <String>[],
    this.responseChunkDelay = const Duration(milliseconds: 12),
    this.preToolText,
    this.toolProgressDelay = const Duration(milliseconds: 12),
    this.postToolDelay = Duration.zero,
    this.toolName = 'search_notes',
    Map<String, Object?>? toolArguments,
    this.toolResult = '搜索结果',
    this.mockModelLabel,
    this.error,
  })  : effectiveToolArguments = Map<String, Object?>.unmodifiable(
          toolArguments ?? const <String, Object?>{},
        ),
        super(tools: const []);

  final Map<String, Object?> effectiveToolArguments;

  int runCount = 0;
  int stopRequestCount = 0;
  final bool simulateToolProgress;
  final bool simulateAskUser;
  final bool emitSmartResultCard;
  AskUserPromptHandler? askUserHandler;

  @override
  void setAskUserHandler(AskUserPromptHandler? handler) {
    askUserHandler = handler;
  }

  /// 提案 artifact 的 metadata，用来构造带标签的提案。
  final Map<String, Object?> proposalMetadata;
  final String responseContent;

  /// 正文之前的推理增量，用来复现「思考完了转圈不停」那条时序。
  final List<String> reasoningChunks;
  final List<String> responseChunks;
  final Duration responseChunkDelay;
  final String? preToolText;
  final Duration toolProgressDelay;
  final Duration postToolDelay;
  final String toolName;
  final String toolResult;
  final String? mockModelLabel;
  final Object? error;
  AgentNoteContext? lastNoteContext;
  List<app_chat.ChatMessage>? lastHistory;
  bool _mockIsRunning = false;
  String _mockStatusKey = '';
  bool stopRequested = false;
  final Set<Timer> _pendingTimers = <Timer>{};
  final Set<Completer<void>> _pendingWaits = <Completer<void>>{};
  final StreamController<AgentEvent> _eventController =
      StreamController<AgentEvent>.broadcast(sync: true);

  @override
  Stream<AgentEvent> get events => _eventController.stream;

  @override
  bool get isRunning => _mockIsRunning;

  @override
  String get currentStatusKey => _mockStatusKey;

  void _setMockState({
    required bool isRunning,
    required String statusKey,
  }) {
    _mockIsRunning = isRunning;
    _mockStatusKey = statusKey;
    notifyListeners();
  }

  bool _fakeDisposed = false;

  @override
  void requestStop() {
    stopRequestCount++;
    stopRequested = true;
    _cancelPendingTimers();
    _mockIsRunning = false;
    _mockStatusKey = '';
    // 与真实 AgentService.requestStop 一致：同步期间（如路由 pop 卸载 finalizeTree）不直接同步触发
    // 顶层 InheritedProvider 重建，改为微任务异步通知，避免锁树期间 markNeedsBuild 报错。
    scheduleMicrotask(() {
      if (!_fakeDisposed) {
        notifyListeners();
      }
    });
  }

  Future<void> _delay(Duration duration) {
    // 已经停了就不要再排新的定时器：取消放行等待方之后，runAgent 会从
    // await 处继续往下跑到下一个 _delay，那个 Timer 建在 widget 树销毁之后，
    // flutter_test 会以 "A Timer is still pending" 报错。
    if (stopRequested) return Future<void>.value();
    final completer = Completer<void>();
    late final Timer timer;
    timer = Timer(duration, () {
      _pendingTimers.remove(timer);
      _pendingWaits.remove(completer);
      completer.complete();
    });
    _pendingTimers.add(timer);
    _pendingWaits.add(completer);
    return completer.future;
  }

  /// 取消要把等待方也放出来：只 cancel 掉 Timer 的话，`await _delay(...)` 的
  /// Completer 永远不完成，runAgent 停在 await 上不返回，stopRequested 之后
  /// 的那些提前返回分支一个都跑不到。
  void _cancelPendingTimers() {
    for (final timer in _pendingTimers) {
      timer.cancel();
    }
    _pendingTimers.clear();
    for (final completer in _pendingWaits) {
      if (!completer.isCompleted) completer.complete();
    }
    _pendingWaits.clear();
  }

  @override
  Future<AgentResponse> runAgent({
    required String userMessage,
    List<app_chat.ChatMessage>? history,
    AgentNoteContext? noteContext,
    ThoughterNoteAction? noteAction,
  }) async {
    runCount++;
    stopRequested = false;
    lastNoteContext = noteContext;
    lastHistory =
        history == null ? null : List<app_chat.ChatMessage>.from(history);
    _setMockState(isRunning: true, statusKey: 'agentThinking');

    if (mockModelLabel != null) {
      _emitEvent(AgentModelSelectedEvent(mockModelLabel!));
    }

    if (error != null) {
      _setMockState(isRunning: false, statusKey: '');
      throw error!;
    }

    if (simulateAskUser && askUserHandler != null) {
      final promptFuture = askUserHandler!(
        AskUserRequest.single(
          toolCallId: 'call_ask_mock',
          question: '模拟提问：请选择',
          options: ['选项1', '选项2'],
        ),
      );
      final response = await promptFuture;
      if (stopRequested || response.isCancelled) {
        _setMockState(isRunning: false, statusKey: '');
        return AgentResponse(content: '提问已取消');
      }
    }

    if (simulateToolProgress) {
      _emitEvent(AgentThinkingEvent());
      if (preToolText != null) {
        _emitEvent(AgentTextDeltaEvent(preToolText!));
      }
      final toolCallId = 'tool-call-1';
      _emitEvent(
        AgentToolCallStartEvent(
          toolCallId: toolCallId,
          toolName: toolName,
          arguments: effectiveToolArguments.isEmpty
              ? <String, Object?>{'query': userMessage}
              : effectiveToolArguments,
        ),
      );
      await _delay(toolProgressDelay);
      if (stopRequested) {
        _setMockState(isRunning: false, statusKey: '');
        return AgentResponse(content: '');
      }
      _emitEvent(
        AgentToolCallResultEvent(
          toolCallId: toolCallId,
          toolName: toolName,
          result: toolResult,
          isError: false,
        ),
      );
      await _delay(postToolDelay);
    }

    for (final chunk in reasoningChunks) {
      _emitEvent(AgentReasoningDeltaEvent(chunk));
      await _delay(const Duration(milliseconds: 12));
      if (stopRequested) {
        _setMockState(isRunning: false, statusKey: '');
        return AgentResponse(content: '');
      }
    }

    // 真实协议：agent 通过 propose_note_edit 工具产出 NoteProposalArtifact，
    // 页面据 response.artifacts 渲染提案卡（死工具 propose_edit 已删除）。
    final toolExecutions = emitSmartResultCard
        ? <ToolExecution>[
            ToolExecution(
              call: ToolCall(
                id: 'tool-call-2',
                name: 'propose_note_edit',
                arguments: const <String, Object?>{'note_id': 'note-1'},
              ),
              result: ToolResult(
                toolCallId: 'tool-call-2',
                content: '提案已生成',
                artifact: NoteProposalArtifact(
                  action: NoteProposalAction.edit,
                  proposalTitle: '润色结果',
                  reason: '',
                  noteId: 'note-1',
                  resultKind: NoteDocumentKind.plain,
                  content: '这是可应用的新内容',
                  documentOps: null,
                  metadata: proposalMetadata,
                  changes: const <NoteProposalChange>[],
                ),
              ),
            ),
          ]
        : const <ToolExecution>[];
    final toolCalls =
        toolExecutions.map((execution) => execution.call).toList();

    for (final chunk in responseChunks) {
      _emitEvent(AgentTextDeltaEvent(chunk));
      await _delay(responseChunkDelay);
    }
    await _delay(const Duration(milliseconds: 12));
    if (stopRequested) {
      _setMockState(isRunning: false, statusKey: '');
      return AgentResponse(content: '');
    }
    _emitEvent(
      AgentResponseEvent(
        content: responseContent.replaceAll(
          '''
```smart_result
{"type":"smart_result","title":"润色结果","content":"这是可应用的新内容"}
```
''',
          '',
        ),
        toolCalls: toolCalls,
        modelLabel: mockModelLabel,
      ),
    );
    _setMockState(isRunning: false, statusKey: '');
    return AgentResponse(
      content: responseContent,
      toolCalls: toolCalls,
      toolExecutions: toolExecutions,
      modelLabel: mockModelLabel,
    );
  }

  void _emitEvent(AgentEvent event) {
    // 关掉之后还 add 会抛 "Cannot add event after closing"。放行等待方之后
    // runAgent 会从 await 处继续跑，谁先到达这里并不由本类决定，所以这里兜一道。
    if (_eventController.isClosed) return;
    _eventController.add(event);
  }

  @override
  void dispose() {
    // 顺序和语义都要和 requestStop 对齐：先立起停止标志，再放行等待方。
    // 只 cancel 不置标志的话，恢复执行的 runAgent 会一路穿过所有
    // `if (stopRequested)` 守卫，然后往已经关闭的控制器里发事件。
    _fakeDisposed = true;
    stopRequested = true;
    _cancelPendingTimers();
    _eventController.close();
    super.dispose();
  }
}

class _ControllableAgentService extends AgentService {
  _ControllableAgentService({
    required super.settingsService,
    required this.responses,
  }) : super(tools: const <AgentTool>[]);

  final List<Completer<AgentResponse>> responses;
  final StreamController<AgentEvent> _eventController =
      StreamController<AgentEvent>.broadcast();
  int runCount = 0;
  bool _mockIsRunning = false;

  @override
  Stream<AgentEvent> get events => _eventController.stream;

  @override
  bool get isRunning => _mockIsRunning;

  @override
  void requestStop() {
    _mockIsRunning = false;
    notifyListeners();
  }

  @override
  Future<AgentResponse> runAgent({
    required String userMessage,
    List<app_chat.ChatMessage>? history,
    AgentNoteContext? noteContext,
    ThoughterNoteAction? noteAction,
  }) {
    _mockIsRunning = true;
    notifyListeners();
    return responses[runCount++].future.whenComplete(() {
      _mockIsRunning = false;
      notifyListeners();
    });
  }

  @override
  void dispose() {
    unawaited(_eventController.close());
    super.dispose();
  }
}

/// 只提供标签流的假数据库：提案卡要靠它把 tag_ids 还原成带图标的标签。
class _TagOnlyDatabaseService extends DatabaseService {
  _TagOnlyDatabaseService(this._tags) : super.forTesting();

  final List<NoteTag> _tags;

  @override
  Stream<List<NoteTag>> watchTags() => Stream<List<NoteTag>>.value(_tags);

  @override
  Future<List<NoteTag>> getTags() async => _tags;
}

class _ProposalDatabaseService extends _TagOnlyDatabaseService {
  _ProposalDatabaseService(this.note) : super([]);

  Quote? note;
  int updates = 0;

  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async =>
      note?.id == id ? note : null;

  @override
  Future<QuoteUpdateResult> updateQuote(Quote quote) async {
    updates++;
    note = quote;
    return QuoteUpdateResult.updated;
  }
}

Future<Widget> _buildHarness({
  required SettingsService settingsService,
  required ChatSessionService chatSessionService,
  _FakeAIService? aiService,
  AgentService? agentService,
  DatabaseService? databaseService,
  ThemeData? theme,
  required Widget child,
}) async {
  final effectiveAgentService =
      agentService ?? _FakeAgentService(settingsService: settingsService);
  final effectiveAiService =
      aiService ?? _FakeAIService(settingsService: settingsService);

  return MultiProvider(
    providers: [
      ChangeNotifierProvider<SettingsService>.value(value: settingsService),
      ChangeNotifierProvider<ChatSessionService>.value(
          value: chatSessionService),
      ChangeNotifierProvider<AgentService>.value(value: effectiveAgentService),
      ChangeNotifierProvider<AIService>.value(value: effectiveAiService),
      ChangeNotifierProvider<LocationService>(
        create: (_) => LocationService(),
      ),
      ChangeNotifierProvider<WeatherService>(
        create: (_) => WeatherService(),
      ),
      if (databaseService != null)
        ChangeNotifierProvider<DatabaseService>.value(value: databaseService),
    ],
    child: MaterialApp(
      locale: const Locale('zh'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: theme ?? ThemeData(splashFactory: InkRipple.splashFactory),
      home: child,
    ),
  );
}

Future<void> _submitInput(WidgetTester tester, String text) async {
  await tester.enterText(find.byType(TextField).last, text);
  await tester.pump();
  final sendButtonFinder = find.byKey(
    const ValueKey('ai_assistant_send_button'),
  );
  final effectiveSendFinder = sendButtonFinder.evaluate().isNotEmpty
      ? sendButtonFinder
      : find.widgetWithIcon(IconButton, Icons.arrow_upward).last;
  final sendButton = tester.widget<IconButton>(effectiveSendFinder);
  sendButton.onPressed?.call();
  await tester.pump();
  await tester.pumpAndSettle();
}

/// 推完一轮 Agent。事件订阅的 cancel 要在真实事件循环里才会完成，光靠 pump
/// 推不动这一轮的收尾（最终回答、操作行都排在它后面）。
Future<void> _settleAgentTurn(WidgetTester tester) async {
  for (var i = 0; i < 3; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
}

AppLocalizations _l10n(WidgetTester tester) {
  return AppLocalizations.of(tester.element(find.byType(ThoughterPage)));
}

/// 读出对话区上下缘渐隐当前的不透明度。
///
/// 渐隐是私有 widget，按它渲染出的 `Align` 对齐方向区分上下，比依赖它们在
/// Stack 里的先后顺序稳——那个顺序改一下测试就悄悄测错对象了。
({double top, double bottom}) _edgeFadeOpacities(WidgetTester tester) {
  double? top;
  double? bottom;
  final fades = find
      .byWidgetPredicate(
          (widget) => widget.runtimeType.toString() == '_EdgeFade')
      .evaluate()
      .toList();
  for (final element in fades) {
    final scope = find.byWidget(element.widget);
    final alignment = tester
        .widget<Align>(
          find.descendant(of: scope, matching: find.byType(Align)).first,
        )
        .alignment;
    final opacity = tester
        .widget<AnimatedOpacity>(
          find
              .descendant(of: scope, matching: find.byType(AnimatedOpacity))
              .first,
        )
        .opacity;
    if (alignment == Alignment.topCenter) {
      top = opacity;
    } else {
      bottom = opacity;
    }
  }
  return (top: top ?? -1, bottom: bottom ?? -1);
}

void main() {
  group('ThoughterPage', () {
    late SettingsService settingsService;
    late _InMemoryChatSessionService chatSessionService;

    setUp(() async {
      await TestHarness.initialize();
      settingsService = await SettingsService.create();
      await settingsService.setDontShowAgentExperimentalNotice(true);
      // 记忆提示同理：这些用例测的是会话行为，不是首次进入的引导。留着它会挡住
      // 自动发起的首轮请求（那一轮刻意要等提示关掉）。
      await settingsService.setAgentMemoryNoticeShown(true);
      await settingsService.setThoughterOnboardingVersion(
        SettingsService.currentThoughterOnboardingVersion,
      );
      chatSessionService = _InMemoryChatSessionService();
      // 等待 AI 响应时列表末尾有一枚一直闪的光标，pumpAndSettle 永远等不到
      // 静止。打开"减弱动态效果"把它定住——真机上这项设置本来也该定住它。
      TestWidgetsFlutterBinding
              .instance.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
    });

    tearDown(() async {
      TestWidgetsFlutterBinding.instance.platformDispatcher
          .clearAccessibilityFeaturesTestValue();
      await TestHarness.tearDown();
    });

    const localAuthChannel = MethodChannel('plugins.flutter.io/local_auth');

    Future<_ProposalDatabaseService> restoreProposal(
      WidgetTester tester, {
      bool saved = false,
      bool hidden = true,
    }) async {
      final original = _buildQuote();
      final artifact = NoteProposalArtifact(
        action: NoteProposalAction.edit,
        proposalTitle: '示例修改',
        reason: '示例理由',
        noteId: original.id,
        originalKind: NoteDocumentKind.plain,
        resultKind: NoteDocumentKind.plain,
        content: '提案正文',
        documentOps: null,
        metadata: const {},
        changes: const [],
        baseRevision: ProposeNoteEditTool.revisionForQuote(original),
      );
      // The proposal predates hiding the note and changing its private metadata.
      final database = _ProposalDatabaseService(original.copyWith(
        tagIds: hidden ? [DatabaseService.hiddenTagId] : [],
        sourceAuthor: '当前私密作者',
      ));
      final now = DateTime.now();
      final session = ChatSession(
        id: 'protected-proposal-session',
        sessionType: 'agent',
        title: '示例会话',
        createdAt: now,
        lastActiveAt: now,
      );
      chatSessionService.seedSession(session, [
        app_chat.ChatMessage(
          id: 'protected-proposal',
          role: 'assistant',
          isUser: false,
          content: '',
          timestamp: now,
          metaJson: jsonEncode({
            'type': NoteProposalArtifact.typeName,
            'artifact': artifact.toJson(),
            if (saved) 'saved_note_id': original.id,
          }),
        ),
      ]);
      await tester.pumpWidget(await _buildHarness(
        settingsService: settingsService,
        chatSessionService: chatSessionService,
        databaseService: database,
        child: ThoughterPage(session: session),
      ));
      await tester.pumpAndSettle();
      return database;
    }

    for (final action in ['view', 'editor', 'quick edit', 'accept']) {
      testWidgets(
          'protected proposal $action waits for authentication and denies cancellation',
          (tester) async {
        await settingsService.setRequireBiometricForHidden(true);
        final authentication = Completer<bool>();
        var authCalls = 0;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(localAuthChannel, (call) async {
          if (call.method == 'authenticate') {
            authCalls++;
            return authentication.future;
          }
          if (call.method == 'getAvailableBiometrics') return ['fingerprint'];
          return true;
        });
        addTearDown(() => TestDefaultBinaryMessengerBinding
            .instance.defaultBinaryMessenger
            .setMockMethodCallHandler(localAuthChannel, null));
        final database = await restoreProposal(tester, saved: action == 'view');
        final card =
            tester.widget<NoteProposalCard>(find.byType(NoteProposalCard));
        Future<void>? pending;
        await tester.runAsync(() async {
          switch (action) {
            case 'view':
              card.onViewNote!(database.note!.id!);
            case 'editor':
              pending = card.onOpenInEditor();
            case 'quick edit':
              pending = card.onQuickEdit!(const NoteProposalQuickEdit(
                content: '',
                author: null,
                source: null,
                tagIds: [],
              ));
            case 'accept':
              pending = card.onApply();
          }
          await Future<void>.delayed(Duration.zero);
        });
        expect(authCalls, 1);
        expect(database.updates, 0);
        expect(find.byType(NoteFullEditorPage), findsNothing);
        expect(find.text('当前私密作者'), findsNothing);

        authentication.complete(false);
        await tester.runAsync(() async => await pending);
        await tester.pumpAndSettle();
        expect(database.updates, 0);
        expect(database.note!.content, _buildQuote().content);
        expect(find.byType(NoteFullEditorPage), findsNothing);
        expect(find.text('当前私密作者'), findsNothing);
      });
    }

    for (final scenario in [
      (hidden: false, protection: true, authCalls: 0),
      (hidden: true, protection: false, authCalls: 0),
      (hidden: true, protection: true, authCalls: 1),
    ]) {
      testWidgets('proposal acceptance respects hidden-note policy $scenario',
          (tester) async {
        await settingsService.setRequireBiometricForHidden(scenario.protection);
        var authCalls = 0;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(localAuthChannel, (call) async {
          if (call.method == 'authenticate') authCalls++;
          if (call.method == 'getAvailableBiometrics') return ['fingerprint'];
          return true;
        });
        addTearDown(() => TestDefaultBinaryMessengerBinding
            .instance.defaultBinaryMessenger
            .setMockMethodCallHandler(localAuthChannel, null));
        final database = await restoreProposal(tester, hidden: scenario.hidden);
        final card =
            tester.widget<NoteProposalCard>(find.byType(NoteProposalCard));
        final result = await tester.runAsync(card.onApply);
        await tester.pumpAndSettle();
        expect(result, database.note!.id);
        expect(authCalls, scenario.authCalls);
        expect(database.updates, 1);
        expect(database.note!.content, '提案正文');
        expect(database.note!.tagIds.contains(DatabaseService.hiddenTagId),
            scenario.hidden);
        expect(
            chatSessionService
                .storedMessages.values.single.last.parsedMeta?['saved_note_id'],
            database.note!.id);
      });
    }

    testWidgets('explore entry defaults to agent without mode toggle',
        (tester) async {
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: const ThoughterPage(
            key: ValueKey('explore_default_page'),
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);
      expect(find.text(l10n.aiModeChat), findsNothing);
      expect(find.text(l10n.aiModeAgent), findsNothing);
      expect(find.widgetWithText(ActionChip, '/润色'), findsNothing);
    });

    // 每日提示 / 周期洞察这类「手上已有正文」的入口，用 openingMessage 开场：
    // 既是对话第一句，也必须进模型上下文——exploreGuideSummary 是
    // includedInContext: false，只显示不入参，模型收不到。
    testWidgets('openingMessage opens the chat and enters model context',
        (tester) async {
      const opening = '午后多云，适合把最近的焦虑写下来。';
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: const ThoughterPage(
            key: ValueKey('opening_message_page'),
            entrySource: ThoughterEntrySource.explore,
            openingMessage: opening,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 第一句就是传进来的正文
      expect(find.text(opening), findsOneWidget);

      final state = tester.state(find.byType(ThoughterPage));
      final messages =
          (state as dynamic).debugMessagesForTest as List<app_chat.ChatMessage>;
      expect(messages, isNotEmpty);
      final first = messages.first;
      expect(first.content, opening);
      expect(first.isUser, isFalse);
      // 关键断言：必须进上下文，否则模型不知道开场说了什么
      expect(first.includedInContext, isTrue);
    });

    // 首次进入时的一次性提示会告知「Thoughter 会记住你」，并给一个当场关掉的
    // 出口。自动发起的首轮请求必须等它——那一轮没人按发送键，抢在提示前跑的话，
    // 用户点「先不要记」时记忆已经读写完了。
    testWidgets('initialQuestion waits for the entry onboarding before running',
        (tester) async {
      await settingsService.setDontShowAgentExperimentalNotice(false);
      await settingsService.setAgentMemoryNoticeShown(false);
      await settingsService.setThoughterOnboardingVersion(0);
      final agentService = _FakeAgentService(settingsService: settingsService);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            key: ValueKey('initial_question_notice_page'),
            entrySource: ThoughterEntrySource.explore,
            initialQuestion: '帮我看看最近写了什么',
          ),
        ),
      );
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);
      // 引导还开着：一轮都不许跑
      expect(find.text(l10n.thoughterOnboardingWelcomeTitle), findsOneWidget);
      expect(agentService.runCount, 0);

      await tester
          .tap(find.byKey(const ValueKey('thoughter_onboarding.skip_button')));
      await tester.pumpAndSettle();
      await _settleAgentTurn(tester);

      expect(find.text(l10n.thoughterOnboardingWelcomeTitle), findsNothing);
      expect(settingsService.hasCompletedThoughterOnboarding, isTrue);
      expect(agentService.runCount, 1);
    });

    // 会话是延迟创建的（首条用户消息才建），开场白比会话早出生。
    // 它必须被补写进库，否则用户杀掉重进这个会话，第一句连同上下文一起消失。
    testWidgets('openingMessage is persisted once the session gets created',
        (tester) async {
      const opening = '午后多云，适合把最近的焦虑写下来。';
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: const ThoughterPage(
            key: ValueKey('opening_message_persist_page'),
            entrySource: ThoughterEntrySource.explore,
            openingMessage: opening,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 还没说话：不该凭空建出一个空会话来占「最近对话」的位置
      expect(chatSessionService.storedMessages, isEmpty);

      await _submitInput(tester, '那我从哪儿写起？');

      expect(chatSessionService.storedMessages, hasLength(1));
      final persisted = chatSessionService.storedMessages.values.single;
      expect(persisted.first.content, opening);
      expect(persisted.first.includedInContext, isTrue);
      // 顺序不能倒：开场白必须排在用户第一句之前
      expect(persisted[1].content, '那我从哪儿写起？');
      expect(persisted[1].isUser, isTrue);
    });

    testWidgets('does not offer attachments that Agent cannot consume',
        (tester) async {
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.widgetWithIcon(IconButton, Icons.add), findsNothing);
    });

    testWidgets('hides the unsupported thinking toggle in Agent mode',
        (tester) async {
      const provider = AIProviderSettings(
        id: 'openai',
        name: 'OpenAI',
        apiUrl: 'https://api.openai.com/v1/chat/completions',
        model: 'o3-mini',
      );
      await settingsService.saveMultiAISettings(
        const MultiAISettings(
          providers: [provider],
          currentProviderId: 'openai',
        ),
      );
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '触发重建');
      await tester.pump();

      expect(find.byIcon(Icons.lightbulb), findsNothing);
      expect(find.byIcon(Icons.lightbulb_outline), findsNothing);
    });

    test(
        'thinking flag mapping handles off, explicit, auto, and preserves custom model override on re-enable',
        () {
      expect(resolveThoughterThinkingFlag(null), isFalse);

      const reasoningAuto = AIProviderSettings(
        id: 'openai',
        name: 'OpenAI',
        apiUrl: 'https://api.openai.com/v1',
        model: 'o3-mini',
      );
      expect(resolveThoughterThinkingFlag(reasoningAuto), isTrue);

      const nonReasoningAuto = AIProviderSettings(
        id: 'openai_4o',
        name: 'OpenAI 4o',
        apiUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o-mini',
      );
      expect(resolveThoughterThinkingFlag(nonReasoningAuto), isFalse);

      final explicitOff = reasoningAuto.copyWith(
        thinkingLevel: AIThinkingLevel.off,
      );
      expect(resolveThoughterThinkingFlag(explicitOff), isFalse);

      final explicitHigh = nonReasoningAuto.copyWith(
        thinkingLevel: AIThinkingLevel.high,
      );
      expect(resolveThoughterThinkingFlag(explicitHigh), isTrue);

      // Uncataloged custom model with legacy enableThinking: true
      const customLocal = AIProviderSettings(
        id: 'custom_local',
        name: 'Custom Local',
        apiUrl: 'http://localhost:11434/v1',
        model: 'my-custom-model',
        enableThinking: true,
      );
      expect(resolveThoughterThinkingFlag(customLocal), isTrue);

      final toggledOff = applyThoughterThinkingToggle(customLocal, false);
      expect(toggledOff.thinkingLevel, AIThinkingLevel.off);
      expect(toggledOff.enableThinking, isFalse);
      expect(resolveThoughterThinkingFlag(toggledOff), isFalse);

      final toggledBackOn = applyThoughterThinkingToggle(toggledOff, true);
      expect(toggledBackOn.thinkingLevel, isNull);
      expect(toggledBackOn.enableThinking, isTrue);
      expect(toggledBackOn.supportsThinking, isTrue);
      expect(resolveThoughterThinkingFlag(toggledBackOn), isTrue);

      // Preserves explicit thinkingLevel when re-enabling
      final explicitPreserved = applyThoughterThinkingToggle(
        reasoningAuto.copyWith(thinkingLevel: AIThinkingLevel.high),
        true,
      );
      expect(explicitPreserved.thinkingLevel, AIThinkingLevel.high);
      expect(explicitPreserved.enableThinking, isTrue);

      // Known non-reasoning catalog model keeps auto instead of clearing to null
      final catalogNonReasoning = nonReasoningAuto.copyWith(
        modelMetadata: const AIModelMetadata(reasoning: false),
        thinkingLevel: AIThinkingLevel.off,
      );
      final nonReasoningToggledOn =
          applyThoughterThinkingToggle(catalogNonReasoning, true);
      expect(nonReasoningToggledOn.thinkingLevel, AIThinkingLevel.auto);
      expect(nonReasoningToggledOn.supportsThinking, isFalse);
      expect(resolveThoughterThinkingFlag(nonReasoningToggledOn), isFalse);

      // Explicit user override still allows clearing to null when re-enabling
      final overriddenNonReasoning = catalogNonReasoning.copyWith(
        supportsThinkingOverride: true,
      );
      final overriddenToggledOn =
          applyThoughterThinkingToggle(overriddenNonReasoning, true);
      expect(overriddenToggledOn.thinkingLevel, isNull);
      expect(overriddenToggledOn.supportsThinking, isTrue);
      expect(resolveThoughterThinkingFlag(overriddenToggledOn), isTrue);
    });

    testWidgets('note entry keeps note context and defaults to agent',
        (tester) async {
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: ThoughterPage(
            key: const ValueKey('note_default_page'),
            entrySource: ThoughterEntrySource.note,
            quote: _buildQuote(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);
      expect(find.text(l10n.aiModeChat), findsNothing);
      expect(find.text(l10n.aiModeAgent), findsNothing);
      // 笔记上下文横幅已移除，标题也不再按入口分叉显示「问笔记」；
      // 笔记身份是否真的送到 Agent 由下一条测试覆盖
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text(l10n.aiAssistantLabel),
        ),
        findsOneWidget,
      );
    });

    // 笔记入口默认接着上次聊。这条不变量曾经悄悄失效：恢复分支上带着
    // !_isAgentMode，而入口配置只允许 agent 一种模式，条件恒为假，
    // 每次点「问 Thoughter」都从白纸开始。
    testWidgets('note entry resumes the latest session for that note',
        (tester) async {
      final now = DateTime(2026, 7, 30, 9);
      chatSessionService.seedSession(
        ChatSession(
          id: 'note-session-1',
          sessionType: 'agent',
          noteId: 'note-1',
          title: '上次聊过的',
          createdAt: now,
          lastActiveAt: now,
        ),
        <app_chat.ChatMessage>[
          app_chat.ChatMessage(
            id: 'm1',
            content: '上次我们聊到哪儿了',
            isUser: true,
            role: 'user',
            timestamp: now,
          ),
          app_chat.ChatMessage(
            id: 'm2',
            content: '聊到你想把这条笔记拆成两段',
            isUser: false,
            role: 'assistant',
            timestamp: now,
          ),
        ],
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: ThoughterPage(
            key: const ValueKey('note_resume_page'),
            entrySource: ThoughterEntrySource.note,
            quote: _buildQuote(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('聊到你想把这条笔记拆成两段'), findsOneWidget);
    });

    // 开场白过去用单个换行 +「•」手写列表：Markdown 会把相邻行并进同一段，
    // 四条问题在窄屏上挤成一坨。必须用空行 + `- ` 列表让它们各自成行。
    testWidgets(
        'note entry welcome keeps suggested questions as separate lines',
        (tester) async {
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: ThoughterPage(
            entrySource: ThoughterEntrySource.note,
            quote: _buildQuote(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);
      final lines = l10n.aiAssistantWelcome.split('\n');
      final bulletLines = lines.where((line) => line.startsWith('- '));
      expect(bulletLines.length, 4);
      // 列表前必须有空行与段落分开，否则 Markdown 仍会把列表并进上一段。
      final questionsIndex = lines.indexOf(bulletLines.first);
      expect(questionsIndex, greaterThan(0));
      expect(lines[questionsIndex - 1], isEmpty);
    });

    testWidgets('note entry sends structured note identity to Agent',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
      );
      await settingsService.setNoteAiAssistantMode(ThoughterPageMode.agent);
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: ThoughterPage(
            entrySource: ThoughterEntrySource.note,
            quote: _buildQuote(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _submitInput(tester, '帮我找出表达不清楚的地方');

      expect(agentService.runCount, 1);
      expect(agentService.lastNoteContext?.noteId, 'note-1');
      expect(agentService.lastNoteContext?.content, '今天的笔记内容');
      expect(
          agentService.lastNoteContext?.documentKind, NoteDocumentKind.plain);
      expect(agentService.lastNoteContext?.documentRevision, isNotEmpty);
    });

    testWidgets(
        'explore entry renders guide summary welcome as first system message',
        (tester) async {
      const insight = '这本月你用心记录了3天，4篇文字承载着日常感悟。'
          '午后书写、雨相伴，「随记」是你的思绪主线。';
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
            exploreGuideSummary: insight,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.textContaining('这本月你用心记录了3天'),
        findsOneWidget,
      );
      expect(find.textContaining('「随记」是你的思绪主线'), findsOneWidget);
    });

    testWidgets('remembered mode is isolated between explore and note entry',
        (tester) async {
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );
      await settingsService.setNoteAiAssistantMode(
        ThoughterPageMode.noteChat,
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: const ThoughterPage(
            key: ValueKey('explore_memory_page'),
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);
      expect(find.text(l10n.aiModeAgent), findsNothing);
      expect(find.text(l10n.aiModeChat), findsNothing);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: ThoughterPage(
            key: const ValueKey('note_memory_page'),
            entrySource: ThoughterEntrySource.note,
            quote: _buildQuote(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final noteL10n = _l10n(tester);
      expect(find.text(noteL10n.aiModeChat), findsNothing);
      expect(find.text(noteL10n.aiModeAgent), findsNothing);
    });

    testWidgets('dragging messages keeps the focused input keyboard active',
        (tester) async {
      final now = DateTime.now();
      final session = ChatSession(
        id: 'scroll-session',
        sessionType: 'general',
        title: '滚动测试',
        createdAt: now,
        lastActiveAt: now,
      );
      chatSessionService.seedSession(
        session,
        List<app_chat.ChatMessage>.generate(
          30,
          (index) => app_chat.ChatMessage(
            id: 'history-$index',
            role: 'assistant',
            isUser: false,
            content: '历史消息 $index：一段足以占据单行高度的内容',
            timestamp: now,
          ),
        ),
      );
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
            session: session,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final inputFinder = find.byType(TextField).last;
      await tester.tap(inputFinder);
      await tester.pump();
      final inputFocusNode = tester.widget<TextField>(inputFinder).focusNode!;
      expect(inputFocusNode.hasFocus, isTrue);

      final listContext = tester.element(find.byType(ListView));
      final listController =
          tester.widget<ListView>(find.byType(ListView)).controller!;
      ScrollUpdateNotification(
        metrics: listController.position,
        context: listContext,
        scrollDelta: -1,
        dragDetails: DragUpdateDetails(globalPosition: Offset.zero),
      ).dispatch(listContext);
      await tester.pump();

      expect(inputFocusNode.hasFocus, isTrue);
    });

    testWidgets('keyboard animation keeps the last message above the keyboard',
        (tester) async {
      final now = DateTime.now();
      final session = ChatSession(
        id: 'keyboard-session',
        sessionType: 'general',
        title: '键盘遮挡测试',
        createdAt: now,
        lastActiveAt: now,
      );
      chatSessionService.seedSession(
        session,
        List<app_chat.ChatMessage>.generate(
          30,
          (index) => app_chat.ChatMessage(
            id: 'history-$index',
            role: 'assistant',
            isUser: false,
            content: '历史消息 $index：一段足以占据单行高度的内容',
            timestamp: now,
          ),
        ),
      );
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
            session: session,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byType(TextField).last);
      await tester.pump();

      final listController =
          tester.widget<ListView>(find.byType(ListView)).controller!;
      // 键盘是逐帧上推的：每一帧长高后都应重新贴底，否则最后一条被吃掉
      for (final inset in <double>[120, 240, 360]) {
        tester.view.viewInsets = FakeViewPadding(
          bottom: inset * tester.view.devicePixelRatio,
        );
        await tester.pump();
        await tester.pump();
        expect(
          listController.position.pixels,
          moreOrLessEquals(listController.position.maxScrollExtent, epsilon: 1),
          reason: '键盘高度 $inset 时列表没有贴底',
        );
      }
    });

    testWidgets(
        'scroll-to-bottom reaches the latest extent while input focused',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        responseContent: '回答完成',
        responseChunks: <String>[
          List<String>.filled(80, '第一批流式内容').join('\n'),
          List<String>.filled(30, '随后到达的新内容').join('\n'),
        ],
        responseChunkDelay: const Duration(milliseconds: 1000),
      );
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).last, '生成较长回答');
      await tester.pump();
      final inputFocusNode =
          tester.widget<TextField>(find.byType(TextField).last).focusNode!;
      final sendButton = find.byKey(
        const ValueKey('ai_assistant_send_button'),
      );
      final effectiveSendButton = sendButton.evaluate().isNotEmpty
          ? sendButton
          : find.widgetWithIcon(IconButton, Icons.arrow_upward).last;
      tester.widget<IconButton>(effectiveSendButton).onPressed?.call();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final listContext = tester.element(find.byType(ListView));
      final listController =
          tester.widget<ListView>(find.byType(ListView)).controller!;
      ScrollUpdateNotification(
        metrics: listController.position,
        context: listContext,
        scrollDelta: -1,
        dragDetails: DragUpdateDetails(globalPosition: Offset.zero),
      ).dispatch(listContext);
      await tester.pump();
      final bottomButton = find.byKey(
        const ValueKey('ai_assistant_scroll_to_bottom'),
      );
      expect(bottomButton, findsOneWidget);
      expect(inputFocusNode.hasFocus, isTrue);

      tester.widget<IconButton>(bottomButton).onPressed?.call();
      await tester.pump();
      await tester.pump();
      // 逐帧步进检查：向下箭头平滑滚到底部过程中不应越过 maxScrollExtent 跳进空白区
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          listController.position.pixels,
          lessThanOrEqualTo(listController.position.maxScrollExtent + 1),
        );
      }
      expect(
        listController.position.pixels,
        moreOrLessEquals(
          listController.position.maxScrollExtent,
          epsilon: 1,
        ),
      );
      expect(inputFocusNode.hasFocus, isTrue);
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets(
        'agent tool progress remains briefly after completion without placeholder',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateToolProgress: true,
      );
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '帮我做一次分析');
      await tester.pump();
      final sendButtonFinder =
          find.byKey(const ValueKey('ai_assistant_send_button'));
      final effectiveSendFinder = sendButtonFinder.evaluate().isNotEmpty
          ? sendButtonFinder
          : find.widgetWithIcon(IconButton, Icons.arrow_upward).last;
      tester.widget<IconButton>(effectiveSendFinder).onPressed?.call();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      expect(find.text('...'), findsNothing);

      await tester.pump(const Duration(milliseconds: 500));
      final l10n = _l10n(tester);
      final completedHeaderFinder =
          find.textContaining(l10n.executedNOperations(1));
      expect(completedHeaderFinder, findsOneWidget);
      final completedPanelFinder = find.ancestor(
        of: completedHeaderFinder,
        matching: find.byType(ToolProgressPanel),
      );
      expect(completedPanelFinder, findsWidgets);
    });

    testWidgets(
        'tool spinner stops at result and panel is folded before final answer',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateToolProgress: true,
        toolProgressDelay: const Duration(milliseconds: 20),
        postToolDelay: const Duration(milliseconds: 300),
        responseChunks: const <String>['正式回答开始'],
        responseChunkDelay: const Duration(milliseconds: 300),
      );
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '查询后回答');
      await tester.pump();
      final sendButtonFinder =
          find.byKey(const ValueKey('ai_assistant_send_button'));
      final effectiveSendFinder = sendButtonFinder.evaluate().isNotEmpty
          ? sendButtonFinder
          : find.widgetWithIcon(IconButton, Icons.arrow_upward).last;
      tester.widget<IconButton>(effectiveSendFinder).onPressed?.call();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      final panel = find.byType(ToolProgressPanel);
      expect(panel, findsOneWidget);
      expect(
        find.descendant(
          of: panel,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsNothing,
      );
      expect(find.text('搜索结果'), findsNothing);

      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('正式回答开始'), findsOneWidget);
      expect(find.text('搜索结果'), findsNothing);
      await tester.pump(const Duration(milliseconds: 400));
    });

    testWidgets('agent response renders chunks before generation completes',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        responseContent: '第一段第二段',
        responseChunks: const <String>['第一段', '第二段'],
        responseChunkDelay: const Duration(milliseconds: 200),
      );
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '请流式回答');
      await tester.pump();
      final sendButtonFinder =
          find.byKey(const ValueKey('ai_assistant_send_button'));
      final effectiveSendFinder = sendButtonFinder.evaluate().isNotEmpty
          ? sendButtonFinder
          : find.widgetWithIcon(IconButton, Icons.arrow_upward).last;
      tester.widget<IconButton>(effectiveSendFinder).onPressed?.call();

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));

      expect(find.textContaining('第一段'), findsOneWidget);
      expect(find.textContaining('第一段第二段'), findsNothing);

      await tester.pump(const Duration(milliseconds: 400));
      expect(find.textContaining('第一段第二段'), findsOneWidget);
    });

    // 发送键贴在文字右边，单行时要坐在那一行的中线上。系统大字体会把输入行
    // 撑高而按钮不变，居中量得跟着 textScaler 走，否则字越大偏得越远。
    testWidgets('send button stays centred on the input line at any text scale',
        (tester) async {
      Future<double> centreOffsetAt(double scale) async {
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: await _buildHarness(
              settingsService: settingsService,
              chatSessionService: chatSessionService,
              child: const ThoughterPage(
                entrySource: ThoughterEntrySource.explore,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final field = tester.getRect(find.byType(TextField).last);
        final button = tester.getRect(
          find.byKey(const ValueKey('ai_assistant_send_button')),
        );
        return (button.center.dy - field.center.dy).abs();
      }

      // 1 像素的余量留给行高取整
      expect(await centreOffsetAt(1.0), lessThan(1.0));
      expect(await centreOffsetAt(2.0), lessThan(1.0));
    });

    // 工具跑完之后模型继续想，是一轮里很常见的一段。这段时间没有工具在跑：
    // 折叠行不能还顶着刚跑完那枚工具的名字，思考也该记在那枚工具下面而不是
    // 并进开头那坨。
    testWidgets('post-tool thinking is labelled and filed under its tool',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateToolProgress: true,
        toolProgressDelay: const Duration(milliseconds: 20),
        // 推理增量走 50ms 节流，够长才等得到那一帧落地
        reasoningChunks: const <String>[
          '结果',
          '有点',
          '意外，',
          '再',
          '想',
          '想。',
        ],
        responseChunks: const <String>['我的结论是'],
      );
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 不能用 _submitInput：它以 pumpAndSettle 收尾，而转圈是个永不停的动画。
      await tester.enterText(find.byType(TextField).last, '帮我看看');
      await tester.pump();
      tester
          .widget<IconButton>(
            find.byKey(const ValueKey('ai_assistant_send_button')),
          )
          .onPressed
          ?.call();
      await tester.pump();

      bool panelInProgress() {
        final panel = find.byType(ToolProgressPanel);
        return panel.evaluate().isNotEmpty &&
            tester.widget<ToolProgressPanel>(panel).inProgress;
      }

      // 先等工具跑完（转圈停下）
      var toolDone = false;
      for (var i = 0; i < 12 && !toolDone; i++) {
        await tester.pump(const Duration(milliseconds: 10));
        toolDone = find.byType(ToolProgressPanel).evaluate().isNotEmpty &&
            !panelInProgress();
      }
      expect(toolDone, isTrue);

      // 再等推理增量把它重新点亮：这就是"工具调用完 AI 又想了一轮"
      var thinkingAfterTool = false;
      for (var i = 0; i < 12 && !thinkingAfterTool; i++) {
        await tester.pump(const Duration(milliseconds: 10));
        thinkingAfterTool = panelInProgress();
      }
      expect(thinkingAfterTool, isTrue);

      final l10n = _l10n(tester);
      expect(find.text(l10n.aiThinking), findsOneWidget);
      expect(find.textContaining(l10n.agentSearchingNotesForQuery('')),
          findsNothing);

      await _settleAgentTurn(tester);

      // 抽屉里这段思考跟在那枚工具后面
      await tester.tap(
        find.descendant(
          of: find.byType(ToolProgressPanel),
          matching: find.byType(InkWell),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('结果有点意外，再想想。'), findsOneWidget);
    });

    testWidgets('agent keeps pre-tool narration as a normal message',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateToolProgress: true,
        preToolText: '让我先看看最近的记录。',
        toolProgressDelay: const Duration(milliseconds: 160),
      );
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '帮我看看我最近都写了什么内容');
      await tester.pump();
      final sendButtonFinder =
          find.byKey(const ValueKey('ai_assistant_send_button'));
      final effectiveSendFinder = sendButtonFinder.evaluate().isNotEmpty
          ? sendButtonFinder
          : find.widgetWithIcon(IconButton, Icons.arrow_upward).last;
      tester.widget<IconButton>(effectiveSendFinder).onPressed?.call();

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));

      final l10n = _l10n(tester);
      expect(
          find.text(l10n.agentReviewingRecentNotes), findsAtLeastNWidgets(1));
      await tester.pump(const Duration(milliseconds: 220));
      final completedHeader = find.textContaining(l10n.executedNOperations(1));
      expect(completedHeader, findsOneWidget);
      final narration = find.textContaining('让我先看看最近的记录。');
      expect(narration, findsOneWidget);
      expect(
        find.ancestor(of: narration, matching: find.byType(ToolProgressPanel)),
        findsNothing,
      );
    });

    // AI 先说一句、再调工具、最后给结论，是一轮不是两轮。每段正文各挂一行
    // 复制/重试会把一轮从中间切开。
    testWidgets('one agent turn shows a single action row', (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateToolProgress: true,
        preToolText: '让我先看看最近的记录。',
        responseContent: '你最近写的多是深夜的自省。',
        toolProgressDelay: const Duration(milliseconds: 40),
      );
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _submitInput(tester, '帮我看看我最近都写了什么内容');
      await _settleAgentTurn(tester);

      // 两段正文都在
      expect(find.textContaining('让我先看看最近的记录。'), findsOneWidget);
      expect(find.textContaining('你最近写的多是深夜的自省。'), findsOneWidget);
      // 但操作行只有一行，且挂在收尾那条后面
      expect(find.byIcon(Icons.content_copy_outlined), findsOneWidget);
      expect(find.byIcon(Icons.refresh), findsOneWidget);
    });

    // 开场白是调用方塞进来的引子，不是模型对着用户说的一轮回答：
    // 重试无从谈起（它前面没有提问），也不该长得和 AI 回复一样。
    testWidgets('opening message carries no copy or regenerate actions',
        (tester) async {
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
            openingMessage: '午后多云，适合把最近的焦虑写下来。',
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('午后多云'), findsOneWidget);
      expect(find.byIcon(Icons.content_copy_outlined), findsNothing);
      expect(find.byIcon(Icons.refresh), findsNothing);
    });

    // 流式消息要收到第一个 token 才建出来。在那之前（发出提问、工具在跑）
    // 对话流末尾必须有光标顶着，否则看起来像没反应。
    testWidgets('waiting for the first token shows a cursor', (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateToolProgress: true,
        toolProgressDelay: const Duration(milliseconds: 400),
      );
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _submitInput(tester, '帮我看看我最近都写了什么内容');
      await tester.pump(const Duration(milliseconds: 40));

      // 工具还在跑，一个 token 都没到：末尾得有光标顶着，且具备独立绘制图层隔离
      final waitingCursor = find.byKey(const ValueKey('ai_assistant_waiting'));
      expect(waitingCursor, findsOneWidget);
      final waitingBoundary = find.descendant(
        of: waitingCursor,
        matching: find.byType(RepaintBoundary),
      );
      expect(waitingBoundary, findsOneWidget);
      final renderRepaintBoundary =
          tester.renderObject<RenderRepaintBoundary>(waitingBoundary);
      expect(renderRepaintBoundary.isRepaintBoundary, isTrue);

      await _settleAgentTurn(tester);
      // 回答落定后不该还留着光标，图层平稳释放
      expect(waitingCursor, findsNothing);
      expect(waitingBoundary, findsNothing);
    });

    // 一轮里 AI 常常先说一句旁白、再调工具，工具跑完到最终回答之间还要等很久。
    // 这段等待期一样不能空着，光标要一直顶到最终回答的第一个字。
    testWidgets('cursor stays through the wait after tools finish',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateToolProgress: true,
        preToolText: '我看看你最近写了什么。',
        toolProgressDelay: const Duration(milliseconds: 20),
        postToolDelay: const Duration(milliseconds: 400),
      );
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _submitInput(tester, '帮我看看我最近都写了什么内容');
      // 工具已经跑完、最终回答还没开始的那段空窗
      await tester.pump(const Duration(milliseconds: 120));

      final waitingCursor = find.byKey(const ValueKey('ai_assistant_waiting'));
      expect(waitingCursor, findsOneWidget);
      final waitingBoundary = find.descendant(
        of: waitingCursor,
        matching: find.byType(RepaintBoundary),
      );
      expect(waitingBoundary, findsOneWidget);
      final renderRepaintBoundary =
          tester.renderObject<RenderRepaintBoundary>(waitingBoundary);
      expect(renderRepaintBoundary.isRepaintBoundary, isTrue);
      // 这一轮还没结束，按钮得还是「停止」
      expect(find.byIcon(Icons.stop_rounded), findsOneWidget);

      await _settleAgentTurn(tester);
      expect(waitingCursor, findsNothing);
      expect(waitingBoundary, findsNothing);
    });

    testWidgets('thinking spinner stops once the answer starts streaming',
        (tester) async {
      // 回归：推理增量走 50ms 节流，正文第一个 token 走直接写。直接写没有作废
      // 队列里那条旧快照时，它会晚一步落地把 inProgress 顶回 true——思考早就
      // 结束了，转圈却一直转到整段回答生成完。
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        reasoningChunks: const <String>['先想', '一下'],
        responseChunks: const <String>['开始回答'],
        responseChunkDelay: const Duration(milliseconds: 600),
      );
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 不能用 _submitInput：它以 pumpAndSettle 收尾，而转圈是个永不停的动画。
      await tester.enterText(find.byType(TextField).last, '你怎么看');
      await tester.pump();
      tester
          .widget<IconButton>(
            find.byKey(const ValueKey('ai_assistant_send_button')),
          )
          .onPressed
          ?.call();
      await tester.pump();

      // 推理阶段：面板出现且在转
      for (var i = 0;
          i < 20 && find.byType(ToolProgressPanel).evaluate().isEmpty;
          i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(
        tester
            .widget<ToolProgressPanel>(find.byType(ToolProgressPanel))
            .inProgress,
        isTrue,
      );

      // 正文已经开始流，且已越过 50ms 节流窗口。这一轮还没结束（回答的下一段
      // 要 600ms 后才来），但思考已经结束了，面板不该还在转。
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.textContaining('开始回答'), findsOneWidget);
      expect(find.byIcon(Icons.stop_rounded), findsOneWidget);
      expect(
        tester
            .widget<ToolProgressPanel>(find.byType(ToolProgressPanel))
            .inProgress,
        isFalse,
      );

      await _settleAgentTurn(tester);
    });

    testWidgets('agent tool panel shows human summary instead of raw payload',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateToolProgress: true,
        toolProgressDelay: const Duration(milliseconds: 160),
        toolName: 'search_notes',
        toolArguments: const <String, Object?>{'query': '露营'},
        toolResult:
            '{"notes":[{"id":"n1","content_preview":"周末去露营"}],"pagination":{"offset":0,"limit":10,"next_offset":1,"has_more":true,"total_count":2},"summary":"找到 1 条匹配笔记（总计 2 条，可分页查看）"}',
      );
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '帮我找露营记录');
      await tester.pump();
      final sendButtonFinder =
          find.byKey(const ValueKey('ai_assistant_send_button'));
      final effectiveSendFinder = sendButtonFinder.evaluate().isNotEmpty
          ? sendButtonFinder
          : find.widgetWithIcon(IconButton, Icons.arrow_upward).last;
      tester.widget<IconButton>(effectiveSendFinder).onPressed?.call();

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));

      final l10n = _l10n(tester);
      await tester.pump(const Duration(milliseconds: 220));
      expect(
        find.textContaining(l10n.agentSearchingNotesForQuery('露营')),
        findsAtLeastNWidgets(1),
      );
      final completedHeaderFinder =
          find.textContaining(l10n.executedNOperations(1));
      expect(completedHeaderFinder, findsOneWidget);
      await tester.tap(completedHeaderFinder);
      await tester.pumpAndSettle();

      expect(
          find.text(l10n.agentFoundMatchingNotesWithMore(2)), findsOneWidget);
      expect(find.textContaining('"notes":['), findsNothing);
      expect(find.textContaining('content_preview'), findsNothing);
    });

    // 从历史恢复的消息本来就是完成态，不必把一整轮 agent 跑到底。
    void seedAnsweredSession(_InMemoryChatSessionService service) {
      final now = DateTime(2026, 8, 1, 10);
      service.seedSession(
        ChatSession(
          id: 'note-session-actions',
          sessionType: 'agent',
          noteId: 'note-1',
          title: '聊过的',
          createdAt: now,
          lastActiveAt: now,
        ),
        <app_chat.ChatMessage>[
          app_chat.ChatMessage(
            id: 'm-user',
            content: '帮我做一次分析',
            isUser: true,
            role: 'user',
            timestamp: now,
          ),
          app_chat.ChatMessage(
            id: 'm-tools',
            content: '',
            isUser: false,
            role: 'assistant',
            timestamp: now,
            metaJson: jsonEncode(<String, Object?>{
              'type': 'tool_progress',
              'inProgress': false,
              'items': <Map<String, Object?>>[
                <String, Object?>{
                  'toolCallId': 'tc-1',
                  'toolName': 'search_notes',
                  'status': 'completed',
                  'result': '找到 2 条笔记',
                },
              ],
            }),
          ),
          app_chat.ChatMessage(
            id: 'm-answer',
            content: '第一次回答',
            isUser: false,
            role: 'assistant',
            timestamp: now,
          ),
        ],
      );
    }

    testWidgets('completed reply offers copy, regenerate and process actions',
        (tester) async {
      seedAnsweredSession(chatSessionService);
      await settingsService.setNoteAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: _FakeAgentService(settingsService: settingsService),
          child: ThoughterPage(
            entrySource: ThoughterEntrySource.note,
            quote: _buildQuote(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);
      expect(find.byTooltip(l10n.copy), findsOneWidget);
      expect(find.byTooltip(l10n.regenerate), findsOneWidget);

      // 「查看过程」走的是折叠行同一个抽屉
      final processAction = find.byTooltip(l10n.viewToolProcess);
      expect(processAction, findsOneWidget);
      await tester.tap(processAction);
      await tester.pumpAndSettle();
      expect(find.text('找到 2 条笔记'), findsOneWidget);
    });

    // 只思考、一个工具都没调的那一轮：过程记录里只有推理文本
    void seedThinkingOnlySession(_InMemoryChatSessionService service) {
      final now = DateTime(2026, 8, 1, 10);
      service.seedSession(
        ChatSession(
          id: 'note-session-thinking-only',
          sessionType: 'agent',
          noteId: 'note-1',
          title: '只想了想',
          createdAt: now,
          lastActiveAt: now,
        ),
        <app_chat.ChatMessage>[
          app_chat.ChatMessage(
            id: 'm-user',
            content: '你怎么看',
            isUser: true,
            role: 'user',
            timestamp: now,
          ),
          app_chat.ChatMessage(
            id: 'm-thinking',
            content: '',
            isUser: false,
            role: 'assistant',
            timestamp: now,
            metaJson: jsonEncode(<String, Object?>{
              'type': 'tool_progress',
              'inProgress': false,
              'items': <Map<String, Object?>>[],
              'thinkingText': '先想清楚再回答',
            }),
          ),
          app_chat.ChatMessage(
            id: 'm-answer',
            content: '我的看法是这样',
            isUser: false,
            role: 'assistant',
            timestamp: now,
          ),
        ],
      );
    }

    testWidgets('thinking-only turn still exposes its process under the reply',
        (tester) async {
      seedThinkingOnlySession(chatSessionService);
      await settingsService.setNoteAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: _FakeAgentService(settingsService: settingsService),
          child: ThoughterPage(
            entrySource: ThoughterEntrySource.note,
            quote: _buildQuote(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);
      // 思考和工具调用是同一段过程，入口只有「查看过程」一个：这一轮只想了想，
      // 一样从这里翻回去看。
      final processAction = find.byTooltip(l10n.viewToolProcess);
      expect(processAction, findsOneWidget);

      await tester.tap(processAction);
      await tester.pumpAndSettle();
      expect(find.text('先想清楚再回答'), findsOneWidget);
      // 一个工具都没调，不该报「执行了 0 个操作」
      expect(find.text(l10n.executedNOperations(0)), findsNothing);
    });

    testWidgets('regenerating drops the old answer and re-asks the question',
        (tester) async {
      seedAnsweredSession(chatSessionService);
      await settingsService.setNoteAiAssistantMode(ThoughterPageMode.agent);
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        responseChunks: const <String>['第二次回答'],
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: ThoughterPage(
            entrySource: ThoughterEntrySource.note,
            quote: _buildQuote(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(agentService.runCount, 0);
      expect(find.textContaining('第一次回答'), findsOneWidget);

      final l10n = _l10n(tester);
      await tester.tap(find.byTooltip(l10n.regenerate));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      // 用户那条提问必须留着——removeRange 差一位就会把问题一起删掉
      expect(agentService.runCount, 1);
      expect(find.text('帮我做一次分析'), findsOneWidget);
      // 旧回答和它那一轮的工具进度一起被清掉，换成新生成的
      expect(find.textContaining('第一次回答'), findsNothing);
      expect(find.textContaining('第二次回答'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('agent stop button interrupts pending tool run',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateToolProgress: true,
        toolProgressDelay: const Duration(milliseconds: 300),
        responseContent: '这段回复不应该出现',
      );
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final l10n = _l10n(tester);

      await tester.enterText(find.byType(TextField), '帮我看看最近写了什么');
      await tester.pump();
      final sendButtonFinder =
          find.byKey(const ValueKey('ai_assistant_send_button'));
      final effectiveSendFinder = sendButtonFinder.evaluate().isNotEmpty
          ? sendButtonFinder
          : find.widgetWithIcon(IconButton, Icons.arrow_upward).last;
      tester.widget<IconButton>(effectiveSendFinder).onPressed?.call();

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(find.byIcon(Icons.stop_rounded).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 420));

      expect(agentService.stopRequested, isTrue);
      expect(find.text(l10n.agentErrorCancelled), findsOneWidget);
      expect(find.text('这段回复不应该出现'), findsNothing);
      expect(find.byIcon(Icons.arrow_upward), findsAtLeastNWidgets(1));
    });

    testWidgets('a stopped run cannot clear a newer Agent run', (tester) async {
      final firstResponse = Completer<AgentResponse>();
      final secondResponse = Completer<AgentResponse>();
      final agentService = _ControllableAgentService(
        settingsService: settingsService,
        responses: [firstResponse, secondResponse],
      );
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'first request');
      await tester.pump();
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.arrow_upward).last,
          )
          .onPressed
          ?.call();
      await tester.pump(const Duration(milliseconds: 40));
      await tester.tap(find.byIcon(Icons.stop_rounded).last);
      await tester.pump();

      await tester.enterText(find.byType(TextField), 'second request');
      await tester.pump();
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.arrow_upward).last,
          )
          .onPressed
          ?.call();
      await tester.pump();
      expect(agentService.runCount, 2);

      firstResponse.complete(AgentResponse(content: 'stale response'));
      await tester.pump();
      expect(find.byIcon(Icons.stop_rounded), findsAtLeastNWidgets(1));
    });

    testWidgets('disposing an Agent page stops its pending run',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateToolProgress: true,
        toolProgressDelay: const Duration(milliseconds: 300),
      );
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), '帮我看看最近写了什么');
      await tester.pump();
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.arrow_upward).last,
          )
          .onPressed
          ?.call();
      await tester.pump(const Duration(milliseconds: 40));

      await tester.pumpWidget(const SizedBox.shrink());

      expect(agentService.stopRequested, isTrue);
      await tester.pump(const Duration(milliseconds: 320));
    });

    testWidgets('Agent failure never displays raw exception details',
        (tester) async {
      const secretUrl = 'https://token:secret@example.test/path';
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        error: StateError(secretUrl),
      );
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _submitInput(tester, '开始请求');

      expect(find.byType(SnackBar), findsOneWidget);
      expect(find.textContaining(secretUrl), findsNothing);
    });

    testWidgets('Agent missing API key gives actionable localized guidance',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        error: const AgentRequestException(
          AgentFailureType.missingApiKey,
          providerName: 'OpenAI',
        ),
      );
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _submitInput(tester, '开始请求');

      expect(find.text('请先为 OpenAI 配置 API 密钥，然后重试。'), findsOneWidget);
    });

    testWidgets('Agent timeout gives localized retry guidance', (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        error: const AgentRequestException(AgentFailureType.timeout),
      );
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _submitInput(tester, '开始请求');

      expect(find.text('请求超时，请检查网络后重试。'), findsOneWidget);
    });

    testWidgets('agent structured smart result renders apply card',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        responseContent: '''
这是润色建议说明。
''',
        emitSmartResultCard: true,
      );
      await settingsService.setNoteAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: ThoughterPage(
            entrySource: ThoughterEntrySource.note,
            quote: _buildQuote(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _submitInput(tester, '请润色这段文字');
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 220));
      });
      await tester.pump();
      await tester.pumpAndSettle();

      expect(agentService.runCount, 1);
      expect(find.text('这是可应用的新内容', findRichText: true), findsOneWidget);
      expect(
        _noteProposalCardKey(),
        findsOneWidget,
      );
    });

    testWidgets('proposal card tags carry the icon from the tag table',
        (tester) async {
      // artifact 里只有 id 和一个过时的名字，图标和最新名字都得从标签表来。
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        responseContent: '这是提案说明。',
        emitSmartResultCard: true,
        proposalMetadata: const <String, Object?>{
          'tag_ids': <String>['tag-1'],
          'tag_names': <String>['旧名字'],
        },
      );
      await settingsService.setNoteAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          databaseService: _TagOnlyDatabaseService([
            NoteTag(id: 'tag-1', name: '读书', iconName: '📚'),
          ]),
          child: ThoughterPage(
            entrySource: ThoughterEntrySource.note,
            quote: _buildQuote(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _submitInput(tester, '请润色这段文字');
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 220));
      });
      await tester.pump();
      await tester.pumpAndSettle();

      expect(_noteProposalCardKey(), findsOneWidget);
      expect(find.text('📚'), findsOneWidget);
      expect(find.text('读书'), findsOneWidget);
      expect(find.text('旧名字'), findsNothing);
    });

    testWidgets('does not render a suggestion card from text-only smart result',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        responseContent: '''
```smart_result
{"title":"未验证建议","content":"不应可应用"}
```
''',
      );
      await settingsService.setNoteAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: ThoughterPage(
            entrySource: ThoughterEntrySource.note,
            quote: _buildQuote(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _submitInput(tester, '请润色这段文字');
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 220));
      });
      await tester.pumpAndSettle();

      expect(
        _smartResultCardKey(),
        findsNothing,
      );
    });

    testWidgets('new smart result card remains visible at the latest extent',
        (tester) async {
      final now = DateTime.now();
      final session = ChatSession(
        id: 'smart-result-scroll-session',
        sessionType: 'agent',
        noteId: 'note-1',
        title: '建议卡片滚动测试',
        createdAt: now,
        lastActiveAt: now,
      );
      chatSessionService.seedSession(
        session,
        List<app_chat.ChatMessage>.generate(
          24,
          (index) => app_chat.ChatMessage(
            id: 'smart-history-$index',
            role: 'assistant',
            isUser: false,
            content: '历史消息 $index：用于填满滚动区域',
            timestamp: now,
          ),
        ),
      );
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        responseContent: '这是润色建议说明。',
        emitSmartResultCard: true,
      );
      await settingsService.setNoteAiAssistantMode(ThoughterPageMode.agent);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: ThoughterPage(
            entrySource: ThoughterEntrySource.note,
            quote: _buildQuote(),
            session: session,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _submitInput(tester, '请润色这段文字');
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 220));
      });
      await tester.pump();
      await tester.pumpAndSettle();

      final controller =
          tester.widget<ListView>(find.byType(ListView)).controller!;
      expect(agentService.runCount, 1);
      expect(
        _noteProposalCardKey(),
        findsOneWidget,
      );
      expect(
        controller.position.pixels,
        moreOrLessEquals(controller.position.maxScrollExtent, epsilon: 1),
      );
    });

    testWidgets(
        'auto shows 4-page onboarding for new user and persists completion',
        (WidgetTester tester) async {
      await settingsService.setDontShowAgentExperimentalNotice(false);
      await settingsService.setAgentMemoryNoticeShown(false);
      await settingsService.setThoughterOnboardingVersion(0);
      final agentService = _FakeAgentService(settingsService: settingsService);

      final harness = await _buildHarness(
        settingsService: settingsService,
        chatSessionService: chatSessionService,
        agentService: agentService,
        child: const ThoughterPage(
          entrySource: ThoughterEntrySource.explore,
        ),
      );

      await tester.pumpWidget(harness);
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);
      expect(find.byType(Dialog), findsOneWidget);
      expect(find.text('1 / 4'), findsOneWidget);
      expect(find.text(l10n.thoughterOnboardingWelcomeTitle), findsOneWidget);

      final nextBtn =
          find.byKey(const ValueKey('thoughter_onboarding.primary_button'));
      await tester.tap(nextBtn);
      await tester.pumpAndSettle();
      expect(find.text('2 / 4'), findsOneWidget);
      expect(find.text(l10n.thoughterOnboardingWebTitle), findsOneWidget);

      await tester.tap(nextBtn);
      await tester.pumpAndSettle();
      expect(find.text('3 / 4'), findsOneWidget);
      expect(find.text(l10n.thoughterOnboardingMemoryTitle), findsWidgets);

      await tester.tap(nextBtn);
      await tester.pumpAndSettle();
      expect(find.text('4 / 4'), findsOneWidget);
      expect(find.text(l10n.thoughterOnboardingDreamingTitle), findsWidgets);
      expect(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.byType(ExperimentalBadge),
        ),
        findsWidgets,
      );

      await tester.tap(nextBtn);
      await tester.pumpAndSettle();

      expect(find.byType(Dialog), findsNothing);
      expect(settingsService.hasCompletedThoughterOnboarding, isTrue);
    });

    testWidgets(
        'auto shows 3-page upgrade onboarding for legacy user and hides ExperimentalBadge in AppBar',
        (WidgetTester tester) async {
      await settingsService.setDontShowAgentExperimentalNotice(true);
      await settingsService.setThoughterOnboardingVersion(0);
      final agentService = _FakeAgentService(settingsService: settingsService);

      final harness = await _buildHarness(
        settingsService: settingsService,
        chatSessionService: chatSessionService,
        agentService: agentService,
        child: const ThoughterPage(
          entrySource: ThoughterEntrySource.explore,
        ),
      );

      await tester.pumpWidget(harness);
      await tester.pumpAndSettle();

      final l10n = _l10n(tester);
      expect(find.byType(Dialog), findsOneWidget);
      expect(find.text('1 / 3'), findsOneWidget);
      expect(find.text(l10n.thoughterOnboardingUpgradeTitle), findsOneWidget);

      final nextBtn =
          find.byKey(const ValueKey('thoughter_onboarding.primary_button'));
      await tester.tap(nextBtn);
      await tester.pumpAndSettle();
      expect(find.text('2 / 3'), findsOneWidget);
      expect(find.text(l10n.thoughterOnboardingWebTitle), findsOneWidget);

      await tester.tap(nextBtn);
      await tester.pumpAndSettle();
      expect(find.text('3 / 3'), findsOneWidget);
      expect(find.text(l10n.thoughterOnboardingDreamingTitle), findsWidgets);

      await tester.tap(nextBtn);
      await tester.pumpAndSettle();

      expect(find.byType(Dialog), findsNothing);
      expect(settingsService.hasCompletedThoughterOnboarding, isTrue);
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byType(ExperimentalBadge),
        ),
        findsNothing,
      );
    });

    // 「新建对话」以前直接调 _createNewSession，于是按钮本身就往 chat_sessions
    // 写了一条没有任何消息的记录。服务层的清扫会跳过 5 分钟内新建的会话，
    // 而用户点完新建马上翻历史，看到的正是这 5 分钟。
    testWidgets('new chat button does not persist an empty session',
        (tester) async {
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: const ThoughterPage(
            key: ValueKey('new_chat_empty_session_page'),
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 说过一句话，会话才建出来
      await _submitInput(tester, '第一段对话');
      await _settleAgentTurn(tester);
      expect(chatSessionService.sessions, hasLength(1));

      // 点「新建对话」：这一下本身不该再写一条记录
      await tester.tap(find.byIcon(Icons.add_comment_outlined));
      await tester.pumpAndSettle();
      expect(
        chatSessionService.sessions,
        hasLength(1),
        reason: '按钮本身不该建会话，要等首条用户消息',
      );

      // 开口之后才记第二笔
      await _submitInput(tester, '第二段对话');
      await _settleAgentTurn(tester);
      expect(chatSessionService.sessions, hasLength(2));
    });

    // 切会话时 id 先换、消息要等一次异步读库才跟上，中间这段两者是错位的。
    // _cleanupEmptySession 靠"_messages 里有没有用户消息"判断当前会话空不空，
    // 错位期间那份列表还是上一个会话的，拿它去决定删谁会删错人。
    testWidgets(
        'rapid session switching keeps both sessions and discards the stale load',
        (tester) async {
      final older = ChatSession(
        id: 'session-older',
        sessionType: 'agent',
        title: '更早的一段',
        createdAt: DateTime(2026, 8, 1),
        lastActiveAt: DateTime(2026, 8, 1),
      );
      final newer = ChatSession(
        id: 'session-newer',
        sessionType: 'agent',
        title: '较新的一段',
        createdAt: DateTime(2026, 8, 2),
        lastActiveAt: DateTime(2026, 8, 2),
      );
      app_chat.ChatMessage userMessage(String id, String content) =>
          app_chat.ChatMessage(
            id: id,
            content: content,
            isUser: true,
            role: 'user',
            timestamp: DateTime(2026, 8, 2),
          );
      chatSessionService.seedSession(older, [userMessage('m-1', '早先说的话')]);
      chatSessionService.seedSession(newer, [userMessage('m-2', '后来说的话')]);

      // 卡住第一次读库，制造"id 已经换了、消息还没跟上"的那段窗口
      final gate = Completer<void>();
      chatSessionService.loadGates[older.id] = gate;

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: const ThoughterPage(
            key: ValueKey('session_switch_race_page'),
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state(find.byType(ThoughterPage)) as dynamic;
      // 第一次切换卡在读库里
      final firstLoad = state.debugLoadSessionForTest(older.id) as Future<void>;
      await tester.pump();
      // 还没等它回来就切到另一段
      final secondLoad =
          state.debugLoadSessionForTest(newer.id) as Future<void>;
      await tester.pump();

      gate.complete();
      await tester.runAsync(() => Future.wait<void>([firstLoad, secondLoad]));
      await tester.pumpAndSettle();

      expect(
        chatSessionService.deletedSessionIds,
        isEmpty,
        reason: '两段都有用户消息，一条都不该被当成空会话删掉',
      );
      // 慢的那次读库回来时已经过期，不该把内容盖回去
      final messages = state.debugMessagesForTest as List<app_chat.ChatMessage>;
      expect(messages.map((m) => m.content), contains('后来说的话'));
      expect(messages.map((m) => m.content), isNot(contains('早先说的话')));
    });

    // getMessages 在读失败时返回空列表，和"这个会话真的是空的"长得一模一样。
    // 清理逻辑必须走 sessionHasUserMessages —— 它读不出来时返回 null，
    // 那种情况下宁可把会话留着（服务层清扫会兜底），也不能删掉一整段对话。
    testWidgets('a failed lookup never deletes the session it could not read',
        (tester) async {
      final existing = ChatSession(
        id: 'session-unreadable',
        sessionType: 'agent',
        title: '读不出来的一段',
        createdAt: DateTime(2026, 8, 1),
        lastActiveAt: DateTime(2026, 8, 1),
      );
      chatSessionService.seedSession(existing, [
        app_chat.ChatMessage(
          id: 'm-1',
          content: '这段话不能丢',
          isUser: true,
          role: 'user',
          timestamp: DateTime(2026, 8, 1),
        ),
      ]);
      // 让"有没有用户消息"这一问读不出来
      chatSessionService.simulateReadFailure = true;

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: const ThoughterPage(
            key: ValueKey('unreadable_session_page'),
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state(find.byType(ThoughterPage)) as dynamic;
      // 走进"_messages 和 _currentSessionId 对不上号"那条分支：
      // 加载卡住时再切走，清理只能靠读库确认。
      final gate = Completer<void>();
      chatSessionService.loadGates[existing.id] = gate;
      final pending =
          state.debugLoadSessionForTest(existing.id) as Future<void>;
      await tester.pump();
      final second = state.debugLoadSessionForTest('session-does-not-exist')
          as Future<void>;
      await tester.pump();

      gate.complete();
      await tester.runAsync(() => Future.wait<void>([pending, second]));
      await tester.pumpAndSettle();

      expect(
        chatSessionService.deletedSessionIds,
        isNot(contains(existing.id)),
        reason: '读不出来 ≠ 里面是空的，不能凭一次读库失败删掉整段对话',
      );
      expect(chatSessionService.storedMessages[existing.id], isNotNull);
    });

    // 渐隐只在那个方向真的藏着内容时才出现。一直挂着的话，内容顶到头时
    // 上缘那层正好压在第一行字上——会话开头那句最该看清，反倒被弄淡了。
    testWidgets('edge fades only show on the side that has hidden content',
        (tester) async {
      final now = DateTime(2026, 8, 1);
      final session = ChatSession(
        id: 'edge-fade-session',
        sessionType: 'agent',
        title: '够长的一段',
        createdAt: now,
        lastActiveAt: now,
      );
      chatSessionService.seedSession(
        session,
        List<app_chat.ChatMessage>.generate(
          30,
          (index) => app_chat.ChatMessage(
            id: 'fade-$index',
            role: 'assistant',
            isUser: false,
            content: '历史消息 $index：一段足以占据单行高度的内容',
            timestamp: now,
          ),
        ),
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: ThoughterPage(
            key: const ValueKey('edge_fade_page'),
            entrySource: ThoughterEntrySource.explore,
            session: session,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final controller =
          tester.widget<ListView>(find.byType(ListView)).controller!;
      expect(
        controller.position.maxScrollExtent,
        greaterThan(0),
        reason: '这个用例要的是内容超出一屏，否则两侧都不该有渐隐，测不到东西',
      );

      // 显式滚到底再断言：打开会话时的自动贴底会差几十像素（ListView.builder
      // 懒构建，跳过去之后 maxScrollExtent 又长了一截），那时底部渐隐亮着本来
      // 就是对的。这个用例要测的是渐隐跟不跟得住位置，不是自动贴底准不准。
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(controller.position.extentAfter, lessThanOrEqualTo(2));

      var opacities = _edgeFadeOpacities(tester);
      expect(opacities.top, 1, reason: '上面还有内容被顶栏盖住');
      expect(opacities.bottom, 0, reason: '已经到底，下面没有东西可藏');

      // 滚到最顶：反过来
      controller.jumpTo(0);
      await tester.pumpAndSettle();
      opacities = _edgeFadeOpacities(tester);
      expect(opacities.top, 0, reason: '第一行字不该被自己的渐隐弄淡');
      expect(opacities.bottom, 1, reason: '下面还有没露出来的内容');
    });

    // 内容没超出一屏时两侧都不该出现——这是上一个用例的边界情形，
    // 也是最容易被"渐隐一直挂着"的实现蒙混过去的一种。
    testWidgets('edge fades stay hidden when the conversation fits on screen',
        (tester) async {
      final now = DateTime(2026, 8, 1);
      final session = ChatSession(
        id: 'short-session',
        sessionType: 'agent',
        title: '很短的一段',
        createdAt: now,
        lastActiveAt: now,
      );
      chatSessionService.seedSession(session, [
        app_chat.ChatMessage(
          id: 'short-1',
          role: 'assistant',
          isUser: false,
          content: '就一句话',
          timestamp: now,
        ),
      ]);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: ThoughterPage(
            key: const ValueKey('short_conversation_page'),
            entrySource: ThoughterEntrySource.explore,
            session: session,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final controller =
          tester.widget<ListView>(find.byType(ListView)).controller!;
      expect(controller.position.maxScrollExtent, 0);

      final opacities = _edgeFadeOpacities(tester);
      expect(opacities.top, 0);
      expect(opacities.bottom, 0);
    });

    // 键盘收起后输入框必须退出聚焦态：Android 的返回键和下滑手势只收键盘、
    // 不动焦点，输入框会一直亮着描边停在聚焦时的样子，看上去就是缩不回去。
    testWidgets('soft keyboard dismissal releases composer focus',
        (tester) async {
      addTearDown(tester.view.resetViewInsets);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: const ThoughterPage(
            key: ValueKey('composer_focus_keyboard_page'),
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final composer = find.byType(TextField).last;
      await tester.tap(composer);
      await tester.pumpAndSettle();
      final focusNode = tester.widget<TextField>(composer).focusNode!;
      expect(focusNode.hasFocus, isTrue);

      // 键盘弹起：焦点保持
      tester.view.viewInsets = FakeViewPadding(
        bottom: 300 * tester.view.devicePixelRatio,
      );
      await tester.pumpAndSettle();
      expect(focusNode.hasFocus, isTrue);

      // 键盘收起（返回键）：焦点跟着放掉
      tester.view.viewInsets = const FakeViewPadding(bottom: 0);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(focusNode.hasFocus, isFalse);
    });

    testWidgets(
        'ask_user message loaded into session renders AskUserCard correctly',
        (tester) async {
      final now = DateTime(2026, 7, 30, 9);
      final session = ChatSession(
        id: 'ask-session-1',
        sessionType: 'agent',
        title: '测试提问会话',
        createdAt: now,
        lastActiveAt: now,
      );

      // 包含两个提问卡片：
      // 1. 已完成并带有已选选项与自定义回复
      // 2. 未完成的遗留提问（重新进入会话时应展示为已取消，而非已确认）
      chatSessionService.seedSession(session, [
        app_chat.ChatMessage(
          id: 'ask-msg-1',
          content: '请选择分类',
          isUser: false,
          role: 'assistant',
          timestamp: now,
          metaJson: jsonEncode({
            'type': 'ask_user',
            'question': '请选择分类',
            'header': '分类确认',
            'options': ['工作', '生活'],
            'multiSelect': false,
            'isCompleted': true,
            'isCancelled': false,
            'selectedOptions': ['工作'],
            'customText': '下周规划',
          }),
        ),
        app_chat.ChatMessage(
          id: 'ask-msg-2',
          content: '请确认是否发布',
          isUser: false,
          role: 'assistant',
          timestamp: now,
          metaJson: jsonEncode({
            'type': 'ask_user',
            'question': '请确认是否发布',
            'options': ['发布', '草稿'],
            'multiSelect': false,
            'isCompleted': false,
            'isCancelled': false,
            'selectedOptions': <String>[],
            'customText': null,
          }),
        ),
      ]);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: ThoughterPage(
            key: const ValueKey('ask_user_history_page'),
            entrySource: ThoughterEntrySource.explore,
            session: session,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 验证第一个已完成卡片
      expect(find.text('分类确认'), findsOneWidget);
      expect(find.text('请选择分类'), findsOneWidget);
      expect(find.text('工作'), findsOneWidget);
      expect(find.text('自定义回复：下周规划'), findsOneWidget);

      // 验证第二个未完成卡片在会话加载态下自动作为已取消态呈现，绝不呈现为已确认
      expect(find.text('请确认是否发布'), findsOneWidget);
      expect(find.text('已取消选择'), findsOneWidget);
    });

    testWidgets(
        'ask_user cards keep alive only when pending and release when completed or historical',
        (tester) async {
      final now = DateTime.now();
      final session = ChatSession(
        id: 'keepalive-session-1',
        sessionType: 'agent',
        title: 'KeepAlive 测试会话',
        createdAt: now,
        lastActiveAt: now,
      );

      chatSessionService.seedSession(session, [
        app_chat.ChatMessage(
          id: 'completed_ask_user',
          role: 'assistant',
          isUser: false,
          content: '',
          timestamp: now,
          metaJson: jsonEncode({
            'type': 'ask_user',
            'toolCallId': 'call_completed',
            'question': '历史问题？',
            'options': ['A', 'B'],
            'multiSelect': false,
            'isCompleted': true,
            'isCancelled': false,
            'selectedOptions': ['A'],
          }),
        ),
      ]);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: ThoughterPage(
            key: const ValueKey('keepalive_test_page'),
            entrySource: ThoughterEntrySource.explore,
            session: session,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 历史/已完成的 ask_user 卡片不保持 keepAlive，节约离屏内存
      final item = tester.widget<StatefulWidget>(
        find.byKey(const ValueKey('msg_keepalive_completed_ask_user')),
      );
      expect((item as dynamic).keepAlive, isFalse);
    });

    testWidgets(
        'second ask_user request explicitly cancels the first pending card',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateAskUser: true,
      );
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );

      final now = DateTime(2026, 8, 3);
      final session = ChatSession(
        id: 'ask-user-supersede-session',
        sessionType: 'agent',
        title: '提问顶替会话',
        createdAt: now,
        lastActiveAt: now,
      );
      chatSessionService.seedSession(session, []);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: ThoughterPage(
            key: const ValueKey('ask_user_supersede_page'),
            entrySource: ThoughterEntrySource.explore,
            session: session,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 第一轮提问进入 pending
      await _submitInput(tester, '第一轮提问');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      expect(find.text('模拟提问：请选择'), findsOneWidget);
      expect(agentService.askUserHandler, isNotNull);

      // 第二个提问到达并顶掉第一个：旧卡片必须显式取消并持久化，
      // 而不是被覆盖后只靠 UI 派生状态兜底
      final secondFuture = agentService.askUserHandler!(
        AskUserRequest.single(
          toolCallId: 'call_ask_second',
          question: '第二个提问：请选择',
          options: ['选项A', '选项B'],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));

      expect(find.text('第二个提问：请选择'), findsOneWidget);
      expect(find.text('已取消选择'), findsOneWidget);

      final stored = await chatSessionService.getMessages(session.id);
      expect(
        stored.any((m) {
          final meta = m.parsedMeta;
          return meta != null &&
              meta['type'] == 'ask_user' &&
              meta['question'] == '模拟提问：请选择' &&
              meta['isCompleted'] == true &&
              meta['isCancelled'] == true;
        }),
        isTrue,
      );

      // 收尾：取消第二个提问，避免挂起的 completer 泄漏到后续用例
      final state = tester.state(find.byType(ThoughterPage)) as dynamic;
      state.debugCancelPendingAskUserForTest();
      await tester.pump();
      final secondResponse = await secondFuture;
      expect(secondResponse.isCancelled, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'subsequent new chats and dispose continue to stop running agent even after first new chat',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateToolProgress: true,
        toolProgressDelay: const Duration(milliseconds: 300),
      );
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            key: ValueKey('multi_new_chat_page'),
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      Future<void> sendQuery(String text) async {
        await tester.enterText(find.byType(TextField), text);
        await tester.pump();
        final sendFinder =
            find.byKey(const ValueKey('ai_assistant_send_button'));
        tester.widget<IconButton>(sendFinder).onPressed?.call();
        await tester.pump(const Duration(milliseconds: 40));
      }

      // 第一轮请求：启动运行中 Agent
      await sendQuery('第一轮提问');

      // 第一次新建对话：应触发 requestStop
      await tester.tap(find.byIcon(Icons.add_comment_outlined));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 320));
      expect(agentService.stopRequestCount, 1);

      // 第二轮请求（新对话中）：验证 Agent 停止能力未失效
      agentService.stopRequested = false;
      await sendQuery('第二轮提问');

      // 第二次新建对话：必须仍能触发 requestStop，绝不因 _agentListenerAttached 被置为 false 而跳过
      await tester.tap(find.byIcon(Icons.add_comment_outlined));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 320));
      expect(agentService.stopRequestCount, 2);

      // 第三轮请求
      agentService.stopRequested = false;
      await sendQuery('第三轮提问');

      // 退出/销毁页面：仍能正确调用 requestStop
      await tester.pumpWidget(const SizedBox.shrink());
      expect(agentService.stopRequestCount, 3);
      await tester.pump(const Duration(milliseconds: 320));
    });

    testWidgets(
        'disposing page during pending ask_user does not trigger setState after dispose',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateAskUser: true,
      );
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            key: ValueKey('dispose_ask_user_page'),
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _submitInput(tester, '请向我提问');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));

      expect(find.text('模拟提问：请选择'), findsOneWidget);

      // 销毁页面，验证未抛出 setState() called after dispose 异常
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
      expect(agentService.stopRequested, isTrue);
    });

    testWidgets(
        'switching sessions during pending ask_user saves card to source session instead of target session',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateAskUser: true,
      );
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );

      final sessionA = ChatSession(
        id: 'session-A',
        sessionType: 'agent',
        title: '会话A',
        createdAt: DateTime(2026, 8, 1),
        lastActiveAt: DateTime(2026, 8, 1),
      );
      final sessionB = ChatSession(
        id: 'session-B',
        sessionType: 'agent',
        title: '会话B',
        createdAt: DateTime(2026, 8, 2),
        lastActiveAt: DateTime(2026, 8, 2),
      );

      chatSessionService.seedSession(sessionA, []);
      chatSessionService.seedSession(sessionB, [
        app_chat.ChatMessage(
          id: 'b-msg-1',
          content: '会话B的消息',
          isUser: true,
          role: 'user',
          timestamp: DateTime(2026, 8, 2),
        ),
      ]);

      // 卡住 sessionB 的加载，让 _loadSession 停在读库阶段（_currentSessionId 换成 B，_messages 还是 A）
      final gateB = Completer<void>();
      chatSessionService.loadGates[sessionB.id] = gateB;

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: ThoughterPage(
            key: const ValueKey('switch_session_ask_user_page'),
            entrySource: ThoughterEntrySource.explore,
            session: sessionA,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 在会话 A 中发起提问
      await _submitInput(tester, '在会话A中提问');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));

      expect(find.text('模拟提问：请选择'), findsOneWidget);

      // 开始切到会话 B，但因为 gateB 未放行，处于异步加载中
      final state = tester.state(find.byType(ThoughterPage)) as dynamic;
      final loadBFuture =
          state.debugLoadSessionForTest(sessionB.id) as Future<void>;
      await tester.pump();

      // 在加载未完成的空档期，取消提问
      state.debugCancelPendingAskUserForTest();
      await tester.pump();

      // 放行会话 B 加载并等待完成
      gateB.complete();
      await tester.runAsync(() => loadBFuture);
      await tester.pumpAndSettle();

      // 验证：提问卡片更新到了会话 A（所属会话），而不是被串写进会话 B
      final messagesA = await chatSessionService.getMessages(sessionA.id);
      expect(
        messagesA.any((m) {
          final meta = m.parsedMeta;
          return meta != null &&
              meta['type'] == 'ask_user' &&
              meta['isCancelled'] == true;
        }),
        isTrue,
      );

      final messagesB = await chatSessionService.getMessages(sessionB.id);
      expect(
        messagesB.any((m) {
          final meta = m.parsedMeta;
          return meta != null && meta['type'] == 'ask_user';
        }),
        isFalse,
      );
    });

    testWidgets(
        'cancelling ask_user after target session fully loaded still saves cancelled card to source session',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateAskUser: true,
      );
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );

      final sessionA = ChatSession(
        id: 'session-A-loaded',
        sessionType: 'agent',
        title: '会话A已载入',
        createdAt: DateTime(2026, 8, 1),
        lastActiveAt: DateTime(2026, 8, 1),
      );
      final sessionB = ChatSession(
        id: 'session-B-loaded',
        sessionType: 'agent',
        title: '会话B已载入',
        createdAt: DateTime(2026, 8, 2),
        lastActiveAt: DateTime(2026, 8, 2),
      );

      chatSessionService.seedSession(sessionA, []);
      chatSessionService.seedSession(sessionB, [
        app_chat.ChatMessage(
          id: 'b-msg-loaded',
          content: '会话B的已有内容',
          isUser: true,
          role: 'user',
          timestamp: DateTime(2026, 8, 2),
        ),
      ]);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: ThoughterPage(
            key: const ValueKey('switch_session_post_loaded_page'),
            entrySource: ThoughterEntrySource.explore,
            session: sessionA,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 在会话 A 中发起提问
      await _submitInput(tester, '在会话A中发起提问');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));

      expect(find.text('模拟提问：请选择'), findsOneWidget);

      final state = tester.state(find.byType(ThoughterPage)) as dynamic;
      // 会话 B 完全加载完成（此时 _messages 已经被清空并填入会话 B 的消息）
      final loadBFuture =
          state.debugLoadSessionForTest(sessionB.id) as Future<void>;
      await tester.runAsync(() => loadBFuture);
      await tester.pumpAndSettle();

      expect(find.text('会话B的已有内容'), findsOneWidget);

      // 在会话 B 已经完全加载完毕后取消旧提问
      state.debugCancelPendingAskUserForTest();
      await tester.pump();

      // 验证：提问卡片依然通过 _pendingAskUserMessage 成功将取消状态写入会话 A
      final messagesA = await chatSessionService.getMessages(sessionA.id);
      expect(
        messagesA.any((m) {
          final meta = m.parsedMeta;
          return meta != null &&
              meta['type'] == 'ask_user' &&
              meta['isCancelled'] == true;
        }),
        isTrue,
      );

      final messagesB = await chatSessionService.getMessages(sessionB.id);
      expect(
        messagesB.any((m) {
          final meta = m.parsedMeta;
          return meta != null && meta['type'] == 'ask_user';
        }),
        isFalse,
      );
    });

    testWidgets(
        'disposing ThoughterPage before initial post-frame initialization completes does not throw LateInitializationError',
        (tester) async {
      final agentService = _FakeAgentService(settingsService: settingsService);
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            key: ValueKey('dispose_before_post_frame_page'),
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
        phase: EnginePhase.build,
      );

      // 在首帧异步初始化/postFrameCallback 运行前立即销毁页面
      await tester.pumpWidget(const SizedBox.shrink());

      expect(tester.takeException(), isNull);
      expect(find.byType(ThoughterPage), findsNothing);
    });

    testWidgets(
        'disposing ThoughterPage while database initialization is pending does not throw LateInitializationError',
        (tester) async {
      final pendingChatService = _PendingInitChatSessionService();
      final agentService = _FakeAgentService(settingsService: settingsService);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: pendingChatService,
          agentService: agentService,
          child: const ThoughterPage(
            key: ValueKey('dispose_while_db_init_pending_page'),
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );

      // 首帧已完成渲染，但 _chatSessionService.init() 仍在挂起；此时立即销毁页面
      await tester.pumpWidget(const SizedBox.shrink());

      expect(tester.takeException(), isNull);
      expect(find.byType(ThoughterPage), findsNothing);

      // 释放 pending init，避免未完成的 Future 泄漏
      pendingChatService.initCompleter.complete();
      await tester.pump();
    });

    testWidgets(
        'switching sessions during running agent calls requestStop and prevents cross-session contamination',
        (tester) async {
      final sessionA = await chatSessionService.createSession(
        sessionType: 'agent',
        title: '会话 A',
      );
      final sessionB = await chatSessionService.createSession(
        sessionType: 'agent',
        title: '会话 B',
      );

      final agentService = _FakeAgentService(
        settingsService: settingsService,
        emitSmartResultCard: true,
        proposalMetadata: {'title': '会话A提议'},
        responseChunks: const ['回答片段1', '回答片段2'],
        responseChunkDelay: const Duration(milliseconds: 50),
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: ThoughterPage(
            key: const ValueKey('session_switch_agent_stop_page'),
            session: sessionA,
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final initialStopCount = agentService.stopRequestCount;

      // 在会话 A 中发送消息，启动 Agent
      await tester.enterText(find.byType(TextField), '在会话A中提问');
      await tester.tap(find.byIcon(Icons.arrow_upward));
      await tester.pump();

      expect(agentService.stopRequestCount, equals(initialStopCount));

      // 切换到会话 B
      final pageState = tester.state(find.byType(ThoughterPage)) as dynamic;
      unawaited(pageState.debugLoadSessionForTest(sessionB.id) as Future<void>);
      await tester.pump();

      // 验证在 _loadSession 执行第一步即调用了 requestStop
      expect(agentService.stopRequestCount, greaterThan(initialStopCount));

      await tester.pumpAndSettle();

      // 检查会话 B 中绝对不含会话 A 的增量回答或卡片
      final messagesB = await chatSessionService.getMessages(sessionB.id);
      expect(
        messagesB.any(
            (m) => m.content.contains('回答片段') || m.content.contains('在会话A中提问')),
        isFalse,
      );
      expect(
        messagesB.any((m) {
          final meta = m.parsedMeta;
          return meta != null && meta['type'] == NoteProposalArtifact.typeName;
        }),
        isFalse,
      );
    });

    testWidgets(
        'remote sync deleting active session resets stale session state and persists next message into a new session',
        (tester) async {
      final agentService = _FakeAgentService(settingsService: settingsService);
      final staleSession = ChatSession(
        id: 'session-remote-deleted',
        sessionType: 'agent',
        title: '即将被远端同步删除的会话',
        createdAt: DateTime(2026, 9, 1),
        lastActiveAt: DateTime(2026, 9, 1),
      );
      chatSessionService.seedSession(staleSession, <app_chat.ChatMessage>[
        app_chat.ChatMessage(
          id: 'old-seeded-msg',
          content: '旧会话中的历史消息',
          isUser: true,
          role: 'user',
          timestamp: DateTime(2026, 9, 1),
        ),
      ]);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: ThoughterPage(
            key: const ValueKey('remote_deleted_active_session_page'),
            entrySource: ThoughterEntrySource.explore,
            session: staleSession,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('旧会话中的历史消息'), findsOneWidget);

      // 模拟后台同步删除了当前打开的会话并通知监听者
      chatSessionService.simulateRemoteDeleteSession(staleSession.id);
      await tester.pumpAndSettle();
      expect(find.text('旧会话中的历史消息'), findsNothing);

      // 用户继续发送新消息：应自动新建有效会话并正常持久化对话
      await _submitInput(tester, '远端删除后继续提问');
      await _settleAgentTurn(tester);
      await tester.pumpAndSettle();

      expect(chatSessionService.sessions, hasLength(1));
      final replacementSession = chatSessionService.sessions.single;
      expect(replacementSession.id, isNot(equals(staleSession.id)));
      final savedMsgs =
          await chatSessionService.getMessages(replacementSession.id);
      expect(
        savedMsgs.any((m) => m.isUser && m.content == '远端删除后继续提问'),
        isTrue,
      );
      expect(savedMsgs.any((m) => !m.isUser && m.content.isNotEmpty), isTrue);
    });

    testWidgets(
        'message persistence failure rolls back unsaved bubble, restores draft input, and shows error SnackBar',
        (tester) async {
      final agentService = _FakeAgentService(settingsService: settingsService);
      final liveSession = await chatSessionService.createSession(
        sessionType: 'agent',
        title: '写库失败回滚测试会话',
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: ThoughterPage(
            key: const ValueKey('persist_failure_rollback_page'),
            entrySource: ThoughterEntrySource.explore,
            session: liveSession,
          ),
        ),
      );
      await tester.pumpAndSettle();

      chatSessionService.simulateWriteFailure = true;
      await _submitInput(tester, '写库失败待恢复的草稿文本');
      await tester.pumpAndSettle();

      expect(find.byType(SnackBar), findsOneWidget);
      final textField = tester.widget<TextField>(find.byType(TextField));
      expect(textField.controller?.text, '写库失败待恢复的草稿文本');
      expect(await chatSessionService.getMessages(liveSession.id), isEmpty);
    });

    testWidgets(
        'concurrent remote session deletion during active Agent turn shares a single rebuild and keeps all messages unified',
        (tester) async {
      final responseGate = Completer<AgentResponse>();
      final agentService = _ControllableAgentService(
        settingsService: settingsService,
        responses: <Completer<AgentResponse>>[responseGate],
      );
      final activeSession = ChatSession(
        id: 'session-deleted-mid-turn',
        sessionType: 'agent',
        title: '流式回复途中被远端删除的会话',
        createdAt: DateTime(2026, 9, 2, 10),
        lastActiveAt: DateTime(2026, 9, 2, 10),
      );
      chatSessionService.seedSession(activeSession, <app_chat.ChatMessage>[
        app_chat.ChatMessage(
          id: 'seed-history-user',
          content: '前序提问内容',
          isUser: true,
          role: 'user',
          timestamp: DateTime(2026, 9, 2, 10),
        ),
        app_chat.ChatMessage(
          id: 'seed-history-assistant',
          content: '前序回答内容',
          isUser: false,
          role: 'assistant',
          timestamp: DateTime(2026, 9, 2, 10, 1),
        ),
      ]);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: ThoughterPage(
            key: const ValueKey('concurrent_rebuild_single_flight_page'),
            entrySource: ThoughterEntrySource.explore,
            session: activeSession,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 发起新一轮提问，进入 _isLoading 流式等待阶段
      await tester.enterText(find.byType(TextField), '本轮追问内容');
      await tester.pump();
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.arrow_upward).last,
          )
          .onPressed
          ?.call();
      await tester.pump();
      expect(agentService.runCount, 1);

      // 挂起 createSession，使监听器触发的重建与后续多条消息的 _persistMessageSafely 同时并发汇合
      final createGate = Completer<void>();
      chatSessionService.createSessionGate = createGate;

      // 1) 远端删除当前会话（触发监听器 _verifyCurrentSessionStillExists -> _rebuildDeletedCurrentSession）
      chatSessionService.simulateRemoteDeleteSession(activeSession.id);
      await tester.pump();

      // 2) 在重建尚未返回前，Agent 同时返回带结构化提案卡与最终回答的响应（触发多次并发 _persistMessageSafely）
      responseGate.complete(
        AgentResponse(
          content: '本轮完整助手回复',
          toolCalls: <ToolCall>[
            ToolCall(
              id: 'tool-call-concurrent-1',
              name: 'propose_note_edit',
              arguments: const <String, Object?>{'note_id': 'note-1'},
            ),
          ],
          toolExecutions: <ToolExecution>[
            ToolExecution(
              call: ToolCall(
                id: 'tool-call-concurrent-1',
                name: 'propose_note_edit',
                arguments: const <String, Object?>{'note_id': 'note-1'},
              ),
              result: ToolResult(
                toolCallId: 'tool-call-concurrent-1',
                content: '提案已生成',
                artifact: NoteProposalArtifact(
                  action: NoteProposalAction.edit,
                  proposalTitle: '并发重建提案',
                  reason: '',
                  noteId: 'note-1',
                  resultKind: NoteDocumentKind.plain,
                  content: '并发重建期间产出的提案正文',
                  documentOps: null,
                  metadata: const <String, Object?>{},
                  changes: const <NoteProposalChange>[],
                ),
              ),
            ),
          ],
        ),
      );
      // 推进真实事件循环使 runAgent 后的 eventSubscription.cancel() 完成，
      // 让助手文本气泡与提案卡片两条 _persistMessageSafely 同时汇入仍在挂起的单飞重建任务
      await _settleAgentTurn(tester);

      // 放行会话创建，所有并发路径应共享同一次单飞重建并落入唯一新会话
      chatSessionService.createSessionGate = null;
      createGate.complete();
      await _settleAgentTurn(tester);
      await tester.pumpAndSettle();

      expect(
        chatSessionService.sessions,
        hasLength(1),
        reason: '监听器与多条消息保存重试必须共享同一次会话重建，绝不能拆出多个会话',
      );
      final rebuiltSession = chatSessionService.sessions.single;
      expect(rebuiltSession.id, isNot(equals(activeSession.id)));

      final persistedMsgs =
          await chatSessionService.getMessages(rebuiltSession.id);
      expect(
        persistedMsgs.any((m) => m.id == 'seed-history-user'),
        isTrue,
      );
      expect(
        persistedMsgs.any((m) => m.id == 'seed-history-assistant'),
        isTrue,
      );
      expect(
        persistedMsgs.any((m) => m.isUser && m.content == '本轮追问内容'),
        isTrue,
      );
      expect(
        persistedMsgs.any((m) => !m.isUser && m.content == '本轮完整助手回复'),
        isTrue,
      );
      expect(
        persistedMsgs.any(
          (m) => m.parsedMeta?['type'] == NoteProposalArtifact.typeName,
        ),
        isTrue,
      );
    });

    testWidgets(
        'switching session or tapping New Chat while deleted-session rebuild is in flight never leaks old replies into target chat',
        (tester) async {
      // 场景 A：重建挂起期间切换到另一历史会话 S2，旧会话在途回复落入重建后的独立会话，绝不污染 S2
      final responseGateA = Completer<AgentResponse>();
      final agentServiceA = _ControllableAgentService(
        settingsService: settingsService,
        responses: <Completer<AgentResponse>>[responseGateA],
      );
      final sessionS1 = ChatSession(
        id: 'session-s1-deleted-mid-flight',
        sessionType: 'agent',
        title: '会话 S1',
        createdAt: DateTime(2026, 9, 3, 9),
        lastActiveAt: DateTime(2026, 9, 3, 9),
      );
      final sessionS2 = ChatSession(
        id: 'session-s2-target-history',
        sessionType: 'agent',
        title: '会话 S2',
        createdAt: DateTime(2026, 9, 3, 8),
        lastActiveAt: DateTime(2026, 9, 3, 8),
      );
      chatSessionService.seedSession(sessionS1, <app_chat.ChatMessage>[
        app_chat.ChatMessage(
          id: 's1-seed-user',
          content: 'S1 历史提问',
          isUser: true,
          role: 'user',
          timestamp: DateTime(2026, 9, 3, 9),
        ),
      ]);
      chatSessionService.seedSession(sessionS2, <app_chat.ChatMessage>[
        app_chat.ChatMessage(
          id: 's2-seed-user',
          content: 'S2 原有消息',
          isUser: true,
          role: 'user',
          timestamp: DateTime(2026, 9, 3, 8),
        ),
      ]);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentServiceA,
          child: ThoughterPage(
            key: const ValueKey('switch_during_rebuild_page'),
            entrySource: ThoughterEntrySource.explore,
            session: sessionS1,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'S1 本轮提问');
      await tester.pump();
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.arrow_upward).last,
          )
          .onPressed
          ?.call();
      await tester.pump();

      final createGateA = Completer<void>();
      chatSessionService.createSessionGate = createGateA;

      chatSessionService.simulateRemoteDeleteSession(sessionS1.id);
      await tester.pump();

      responseGateA.complete(
        AgentResponse(content: 'S1 迟到的回复正文'),
      );
      await _settleAgentTurn(tester);

      // 重建仍在挂起期间，用户切换到历史会话 S2
      final pageStateA = tester.state(find.byType(ThoughterPage)) as dynamic;
      unawaited(
        pageStateA.debugLoadSessionForTest(sessionS2.id) as Future<void>,
      );
      await tester.pump();

      // 放行 S1 的后台重建
      chatSessionService.createSessionGate = null;
      createGateA.complete();
      await _settleAgentTurn(tester);
      await tester.pumpAndSettle();

      final msgsInS2 = await chatSessionService.getMessages(sessionS2.id);
      expect(
        msgsInS2.map((m) => m.content).toList(),
        <String>['S2 原有消息'],
        reason: 'S1 在途回复绝不能串写进用户切换过去的历史会话 S2',
      );
      final rebuiltForS1 =
          chatSessionService.sessions.singleWhere((s) => s.id != sessionS2.id);
      final msgsInRebuiltS1 =
          await chatSessionService.getMessages(rebuiltForS1.id);
      expect(
        msgsInRebuiltS1.any((m) => m.content == 'S1 迟到的回复正文'),
        isTrue,
      );

      // 场景 B：重建挂起期间点击「新建对话」，旧回复不污染空白新对话且不覆盖新对话的后续提问
      final responseGateB = Completer<AgentResponse>();
      final responseGateNewChat = Completer<AgentResponse>();
      final agentServiceB = _ControllableAgentService(
        settingsService: settingsService,
        responses: <Completer<AgentResponse>>[
          responseGateB,
          responseGateNewChat,
        ],
      );
      final sessionS3 = ChatSession(
        id: 'session-s3-deleted-before-new-chat',
        sessionType: 'agent',
        title: '会话 S3',
        createdAt: DateTime(2026, 9, 3, 10),
        lastActiveAt: DateTime(2026, 9, 3, 10),
      );
      chatSessionService.seedSession(sessionS3, <app_chat.ChatMessage>[
        app_chat.ChatMessage(
          id: 's3-seed-user',
          content: 'S3 历史提问',
          isUser: true,
          role: 'user',
          timestamp: DateTime(2026, 9, 3, 10),
        ),
      ]);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentServiceB,
          child: ThoughterPage(
            key: const ValueKey('new_chat_during_rebuild_page'),
            entrySource: ThoughterEntrySource.explore,
            session: sessionS3,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'S3 本轮提问');
      await tester.pump();
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.arrow_upward).last,
          )
          .onPressed
          ?.call();
      await tester.pump();

      final createGateB = Completer<void>();
      chatSessionService.createSessionGate = createGateB;
      chatSessionService.simulateRemoteDeleteSession(sessionS3.id);
      await tester.pump();

      responseGateB.complete(
        AgentResponse(content: 'S3 迟到的回复正文'),
      );
      await _settleAgentTurn(tester);

      // 重建挂起期间点击「新建对话」
      final pageStateB = tester.state(find.byType(ThoughterPage)) as dynamic;
      unawaited(pageStateB.debugStartNewChatForTest() as Future<void>);
      await tester.pump();

      chatSessionService.createSessionGate = null;
      createGateB.complete();
      await _settleAgentTurn(tester);
      await tester.pumpAndSettle();

      expect(find.text('S3 迟到的回复正文'), findsNothing);

      // 用户在空白新对话中发起全新提问，应创建独立新会话且不含 S3 消息
      responseGateNewChat.complete(
        AgentResponse(content: '全新对话回复'),
      );
      await _submitInput(tester, '全新对话首问');
      await _settleAgentTurn(tester);
      await tester.pumpAndSettle();

      final newChatSession = chatSessionService.sessions.singleWhere(
        (s) =>
            s.id != sessionS2.id &&
            s.id != rebuiltForS1.id &&
            chatSessionService.storedMessages[s.id]!
                .any((m) => m.content == '全新对话首问'),
      );
      final newChatMsgs =
          await chatSessionService.getMessages(newChatSession.id);
      expect(
        newChatMsgs.any((m) => m.content.contains('S3')),
        isFalse,
        reason: '空白新对话创建的会话绝不能混入上一轮 S3 的任何消息',
      );
    });

    testWidgets(
        'accepting note proposal while deleted-session rebuild is in flight preserves saved_note_id in rebuilt session',
        (tester) async {
      await settingsService.setRequireBiometricForHidden(false);
      final original = _buildQuote();
      final artifact = NoteProposalArtifact(
        action: NoteProposalAction.edit,
        proposalTitle: '重建期间待保存提案',
        reason: '验证重建迁移保留最新已保存状态',
        noteId: original.id,
        originalKind: NoteDocumentKind.plain,
        resultKind: NoteDocumentKind.plain,
        content: '重建期间确认应用的提案正文',
        documentOps: null,
        metadata: const <String, Object?>{},
        changes: const <NoteProposalChange>[],
        baseRevision: ProposeNoteEditTool.revisionForQuote(original),
      );
      final database = _ProposalDatabaseService(original);
      final responseGate = Completer<AgentResponse>();
      final agentService = _ControllableAgentService(
        settingsService: settingsService,
        responses: <Completer<AgentResponse>>[responseGate],
      );
      final session = ChatSession(
        id: 'proposal-save-during-rebuild-session',
        sessionType: 'agent',
        title: '含提案卡的活跃会话',
        createdAt: DateTime(2026, 9, 4, 10),
        lastActiveAt: DateTime(2026, 9, 4, 10),
      );
      chatSessionService.seedSession(session, <app_chat.ChatMessage>[
        app_chat.ChatMessage(
          id: 'seed-user-before-proposal',
          role: 'user',
          isUser: true,
          content: '帮我润色笔记',
          timestamp: DateTime(2026, 9, 4, 10),
        ),
        app_chat.ChatMessage(
          id: 'proposal-msg-1',
          role: 'assistant',
          isUser: false,
          content: '',
          timestamp: DateTime(2026, 9, 4, 10, 1),
          metaJson: jsonEncode(<String, Object?>{
            'type': NoteProposalArtifact.typeName,
            'artifact': artifact.toJson(),
          }),
        ),
      ]);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          databaseService: database,
          child: ThoughterPage(
            key: const ValueKey('proposal_save_mid_rebuild_page'),
            session: session,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 发起下一轮追问进入 _isLoading，随后远端删除会话并在 _createNewSession 处挂起
      await tester.enterText(find.byType(TextField), '顺便总结一下要点');
      await tester.pump();
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.arrow_upward).last,
          )
          .onPressed
          ?.call();
      await tester.pump();

      final createGate = Completer<void>();
      chatSessionService.createSessionGate = createGate;
      chatSessionService.simulateRemoteDeleteSession(session.id);
      await tester.pump();

      // 此时 messagesSnapshot 已在快照点采集（尚无 saved_note_id），用户在等待期间点击保存提案卡
      final card =
          tester.widget<NoteProposalCard>(find.byType(NoteProposalCard));
      final savedNoteId = await tester.runAsync(card.onApply);
      await tester.pump();
      expect(savedNoteId, original.id);

      // 完成本轮回复并放行会话重建
      responseGate.complete(AgentResponse(content: '要点总结已完成'));
      chatSessionService.createSessionGate = null;
      createGate.complete();
      await _settleAgentTurn(tester);
      await tester.pumpAndSettle();

      expect(chatSessionService.sessions, hasLength(1));
      final rebuiltSession = chatSessionService.sessions.single;
      final migratedMsgs =
          await chatSessionService.getMessages(rebuiltSession.id);
      final migratedProposal =
          migratedMsgs.singleWhere((m) => m.id == 'proposal-msg-1');
      expect(
        migratedProposal.parsedMeta?['saved_note_id'],
        original.id,
        reason: '重建迁移必须采用最新的已保存提案状态，不能被旧快照覆盖回未保存',
      );
      expect(migratedProposal.parsedMeta?['applied'], isTrue);
    });

    testWidgets(
        'popping ThoughterPage with a persisted pending ask_user persists isCancelled metadata and preserves history record',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateAskUser: true,
      );
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );
      final session = ChatSession(
        id: 'pop-with-pending-ask-user-session',
        sessionType: 'agent',
        title: '退出取消澄清会话',
        createdAt: DateTime(2026, 9, 5, 10),
        lastActiveAt: DateTime(2026, 9, 5, 10),
      );
      chatSessionService.seedSession(session, const <app_chat.ChatMessage>[]);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  key: const ValueKey('open_thoughter_route_btn'),
                  onPressed: () {
                    Navigator.of(ctx).push(
                      MaterialPageRoute<void>(
                        builder: (_) => ThoughterPage(
                          key: const ValueKey('routed_ask_user_page'),
                          entrySource: ThoughterEntrySource.explore,
                          session: session,
                        ),
                      ),
                    );
                  },
                  child: const Text('打开对话'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('open_thoughter_route_btn')));
      await tester.pumpAndSettle();

      await _submitInput(tester, '请发起一个澄清问题');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));

      expect(find.text('模拟提问：请选择'), findsOneWidget);

      final beforePopMsgs = await chatSessionService.getMessages(session.id);
      final pendingAskBeforePop = beforePopMsgs.singleWhere(
        (m) => m.parsedMeta?['type'] == 'ask_user',
      );
      expect(pendingAskBeforePop.parsedMeta?['isCompleted'], isFalse);
      expect(pendingAskBeforePop.parsedMeta?['isCancelled'], isFalse);
      expect(
        AgentHistoryBuilder.build(beforePopMsgs)
            .any((m) => m.content.contains('用户取消了选择')),
        isFalse,
        reason: '未完成且未取消的挂起澄清卡在落库前会被 AgentHistoryBuilder 省略',
      );

      // 不回答直接返回上一页触发 dispose()
      Navigator.of(tester.element(find.byType(ThoughterPage))).pop();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final afterPopMsgs = await chatSessionService.getMessages(session.id);
      final cancelledAskAfterPop = afterPopMsgs.singleWhere(
        (m) => m.parsedMeta?['type'] == 'ask_user',
      );
      expect(
        cancelledAskAfterPop.parsedMeta?['isCompleted'],
        isTrue,
        reason: '退出页面时必须把挂起澄清卡的完成态持久化回原会话',
      );
      expect(
        cancelledAskAfterPop.parsedMeta?['isCancelled'],
        isTrue,
        reason: '退出页面时必须把挂起澄清卡的已取消元数据持久化回原会话',
      );
      final rebuiltHistory = AgentHistoryBuilder.build(afterPopMsgs);
      expect(
        rebuiltHistory.any(
          (m) =>
              m.content.contains(AgentHistoryBuilder.askUserHeader) &&
              m.content.contains('用户取消了选择'),
        ),
        isTrue,
        reason: '用户重进会话继续对话时，AgentHistoryBuilder 应向模型保留已取消澄清记录',
      );
    });

    testWidgets(
        'reopening a sync-restored original session saves fresh messages, card updates, and title to original session while keeping deleted-instance writes in replacement',
        (tester) async {
      await settingsService.setRequireBiometricForHidden(false);
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );
      final originalQuote = _buildQuote();
      final proposalArtifact = NoteProposalArtifact(
        action: NoteProposalAction.edit,
        proposalTitle: '恢复会话中的提案卡',
        reason: '验证恢复原会话后保存卡片不会迁移到旧替换会话',
        noteId: originalQuote.id,
        originalKind: NoteDocumentKind.plain,
        resultKind: NoteDocumentKind.plain,
        content: '恢复原会话后应用的笔记内容',
        documentOps: null,
        metadata: const <String, Object?>{},
        changes: const <NoteProposalChange>[],
        baseRevision: ProposeNoteEditTool.revisionForQuote(originalQuote),
      );
      final database = _ProposalDatabaseService(originalQuote);
      final aiService = _FakeAIService(settingsService: settingsService)
        ..echoFirstMessageAsTitle = true;
      final responseGateDeletedInstance = Completer<AgentResponse>();
      final responseGateRestoredSession = Completer<AgentResponse>();
      final agentService = _ControllableAgentService(
        settingsService: settingsService,
        responses: <Completer<AgentResponse>>[
          responseGateDeletedInstance,
          responseGateRestoredSession,
        ],
      );

      final sessionA = ChatSession(
        id: 'sync-restorable-session-a',
        sessionType: 'agent',
        title: '初始会话A',
        createdAt: DateTime(2026, 9, 6, 9),
        lastActiveAt: DateTime(2026, 9, 6, 9),
      );
      chatSessionService.seedSession(
        sessionA,
        <app_chat.ChatMessage>[
          app_chat.ChatMessage(
            id: 'a-seed-user-1',
            role: 'user',
            isUser: true,
            content: '会话A首轮历史提问',
            timestamp: DateTime(2026, 9, 6, 9),
          ),
        ],
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          aiService: aiService,
          agentService: agentService,
          databaseService: database,
          child: ThoughterPage(
            key: const ValueKey('sync_restored_session_routing_page'),
            session: sessionA,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1) 在原会话 A（代次 G1）发起生成，随后同步删除 A，并在重建新会话 B 处挂起
      await tester.enterText(find.byType(TextField), 'G1 删除前追问');
      await tester.pump();
      tester
          .widget<IconButton>(
            find.widgetWithIcon(IconButton, Icons.arrow_upward).last,
          )
          .onPressed
          ?.call();
      await tester.pump();

      final rebuildCreateGate = Completer<void>();
      chatSessionService.createSessionGate = rebuildCreateGate;
      chatSessionService.simulateRemoteDeleteSession(sessionA.id);
      await tester.pump();

      // G1 的 Agent 回复先一步完成：其持久化将等待 rebuildCreateGate 并在完成后路由至替换会话 B
      responseGateDeletedInstance.complete(
        AgentResponse(content: 'G1 归属被删实例的回复'),
      );
      await _settleAgentTurn(tester);

      // 2) 模拟另一台设备用更新消息复活了原会话 A（内含待操作提案卡且尚无用户消息以便同时验证标题落点）
      chatSessionService.seedSession(
        sessionA.copyWith(title: '云端复活后的会话A'),
        <app_chat.ChatMessage>[
          app_chat.ChatMessage(
            id: 'restored-a-proposal-msg',
            role: 'assistant',
            isUser: false,
            content: '',
            timestamp: DateTime(2026, 9, 6, 10),
            metaJson: jsonEncode(<String, Object?>{
              'type': NoteProposalArtifact.typeName,
              'artifact': proposalArtifact.toJson(),
            }),
          ),
        ],
      );

      // 用户从历史列表重新打开复活后的原会话 A（进入新代次 G2）
      final pageState = tester.state(find.byType(ThoughterPage)) as dynamic;
      await (pageState.debugLoadSessionForTest(sessionA.id) as Future<void>);
      await tester.pumpAndSettle();

      // 放行 G1 的后台分离重建：G1 在途写必须进入替换会话 B，绝不污染复活后的 A
      chatSessionService.createSessionGate = null;
      rebuildCreateGate.complete();
      await _settleAgentTurn(tester);
      await tester.pumpAndSettle();

      final replacementB = chatSessionService.sessions.singleWhere(
        (s) => s.id != sessionA.id,
      );
      final msgsInB = await chatSessionService.getMessages(replacementB.id);
      expect(
        msgsInB.any((m) => m.content == 'G1 归属被删实例的回复'),
        isTrue,
        reason: '被删会话实例 G1 的在途写仍应落入替换会话 B',
      );

      // 3) 在重新打开的原会话 A 中保存提案卡并发送全新追问：消息、卡片状态和标题均须落入 A 而非 B
      final restoredCard =
          tester.widget<NoteProposalCard>(find.byType(NoteProposalCard));
      final appliedNoteId = await tester.runAsync(restoredCard.onApply);
      await tester.pump();
      expect(appliedNoteId, originalQuote.id);

      responseGateRestoredSession.complete(
        AgentResponse(content: '复活原会话A中的新回复'),
      );
      await _submitInput(tester, '复活原会话A中的新提问');
      await _settleAgentTurn(tester);
      await tester.pumpAndSettle();

      final msgsInRestoredA = await chatSessionService.getMessages(sessionA.id);
      expect(
        msgsInRestoredA.map((m) => m.id),
        contains('restored-a-proposal-msg'),
        reason: '在复活后的原会话 A 中编辑/应用卡片消息，不得把该消息迁移到旧替换会话 B',
      );
      expect(
        msgsInRestoredA
            .singleWhere((m) => m.id == 'restored-a-proposal-msg')
            .parsedMeta?['applied'],
        isTrue,
      );
      expect(
        msgsInRestoredA.any((m) => m.content == '复活原会话A中的新提问'),
        isTrue,
        reason: '复活原会话 A 中的新提问必须保存在 A 中，而非旧替换会话 B',
      );
      expect(
        msgsInRestoredA.any((m) => m.content == '复活原会话A中的新回复'),
        isTrue,
        reason: '复活原会话 A 中的新回复必须保存在 A 中，而非旧替换会话 B',
      );
      expect(
        msgsInRestoredA.any((m) => m.content == 'G1 归属被删实例的回复'),
        isFalse,
      );

      final updatedSessionA = chatSessionService.sessions.singleWhere(
        (s) => s.id == sessionA.id,
      );
      final updatedReplacementB = chatSessionService.sessions.singleWhere(
        (s) => s.id == replacementB.id,
      );
      expect(
        updatedSessionA.title,
        '标题:复活原会话A中的新提问',
        reason: '标题更新目标必须与实际写入会话一致（原会话 A）',
      );
      expect(updatedReplacementB.title, '标题:会话A首轮历史提问');
    });

    testWidgets(
        'popping ThoughterPage after sync deletes pending ask_user message in surviving session does not resurrect deleted message',
        (tester) async {
      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateAskUser: true,
      );
      await settingsService.setExploreAiAssistantMode(
        ThoughterPageMode.agent,
      );
      final session = ChatSession(
        id: 'surviving-session-deleted-ask-user',
        sessionType: 'agent',
        title: '远端删除单条澄清消息但保留会话',
        createdAt: DateTime(2026, 9, 7, 10),
        lastActiveAt: DateTime(2026, 9, 7, 10),
      );
      chatSessionService.seedSession(session, const <app_chat.ChatMessage>[]);

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  key: const ValueKey('open_deleted_ask_user_route_btn'),
                  onPressed: () {
                    Navigator.of(ctx).push(
                      MaterialPageRoute<void>(
                        builder: (_) => ThoughterPage(
                          key: const ValueKey('deleted_ask_user_routed_page'),
                          entrySource: ThoughterEntrySource.explore,
                          session: session,
                        ),
                      ),
                    );
                  },
                  child: const Text('打开对话'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey('open_deleted_ask_user_route_btn')),
      );
      await tester.pumpAndSettle();

      await _submitInput(tester, '发起一个稍后会被远端删除的澄清');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      expect(find.text('模拟提问：请选择'), findsOneWidget);

      final beforeSyncMsgs = await chatSessionService.getMessages(session.id);
      final askUserMsg = beforeSyncMsgs.singleWhere(
        (m) => m.parsedMeta?['type'] == 'ask_user',
      );

      // 模拟后台同步：对端通过清空截止线或消息墓碑删除了该 ask_user 消息，但凭借另一条更新消息保留了父会话
      chatSessionService.simulateRemoteDeleteMessage(
        session.id,
        askUserMsg.id,
        survivingNewerMessage: app_chat.ChatMessage(
          id: 'peer-newer-surviving-msg',
          role: 'user',
          isUser: true,
          content: '另一台设备保留会话的新消息',
          timestamp: DateTime(2026, 9, 7, 11),
        ),
      );
      await tester.pump();

      // 用户直接返回退出页面触发 dispose -> _cancelPendingAskUser
      Navigator.of(tester.element(find.byType(ThoughterPage))).pop();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final afterPopMsgs = await chatSessionService.getMessages(session.id);
      expect(
        afterPopMsgs.any((m) => m.id == askUserMsg.id),
        isFalse,
        reason: '已被同步删除的挂起 ask_user 消息绝不能因退出页面回写取消状态而被重新插入复活',
      );
      expect(
        afterPopMsgs.any((m) => m.id == 'peer-newer-surviving-msg'),
        isTrue,
      );
    });

    testWidgets(
        'AppBar renders clean single-row title without model switcher pill',
        (tester) async {
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);
      await settingsService.saveMultiAISettings(
        const MultiAISettings(
          providers: [
            AIProviderSettings(
              id: 'p_default',
              name: 'Default Flash',
              apiUrl: 'https://open.bigmodel.cn/api/paas/v4',
              model: 'glm-4-flash',
              providerSlug: 'zhipuai',
            ),
            AIProviderSettings(
              id: 'p_agent_pro',
              name: 'Claude Sonnet',
              apiUrl: 'https://openrouter.ai/api/v1',
              model: 'anthropic/claude-sonnet-4-5',
              providerSlug: 'openrouter',
            ),
          ],
          currentProviderId: 'p_default',
        ),
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: const ThoughterPage(
            key: ValueKey('thoughter_clean_appbar_test'),
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final l10n = _l10n(tester);

      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text(l10n.aiAssistantLabel),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byType(ExperimentalBadge),
        ),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('thoughter_model_switcher')),
        findsNothing,
      );
      expect(find.text('glm-4-flash'), findsNothing);
      expect(find.text('anthropic/claude-sonnet-4-5'), findsNothing);
    });

    testWidgets(
        'tool progress sheet shows actual turn model attribution and persists across reload while plain text stream stays clean',
        (tester) async {
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);
      await settingsService.saveMultiAISettings(
        const MultiAISettings(
          providers: [
            AIProviderSettings(
              id: 'p_default',
              name: 'Default Flash',
              apiUrl: 'https://open.bigmodel.cn/api/paas/v4',
              model: 'glm-4-flash',
            ),
          ],
          currentProviderId: 'p_default',
        ),
      );

      final agentService = _FakeAgentService(
        settingsService: settingsService,
        simulateToolProgress: true,
        mockModelLabel: 'Fallback Pro · claude-sonnet-4-5',
        responseContent: '这是整理后的洞察补充',
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: const ThoughterPage(
            key: ValueKey('thoughter_model_footer_live'),
            entrySource: ThoughterEntrySource.explore,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _submitInput(tester, '查一下我最近的想法');
      await _settleAgentTurn(tester);
      await tester.pumpAndSettle();
      final l10n = _l10n(tester);

      // Main message stream never displays model footer directly
      expect(
        find.byKey(const ValueKey('tool_progress_model_footer')),
        findsNothing,
      );

      // Open tool process sheet -> displays actual fallback model label
      await tester.tap(find.byTooltip(l10n.viewToolProcess));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('tool_progress_model_footer')),
        findsOneWidget,
      );
      expect(
        find.text(
          l10n.toolProgressModelUsed('Fallback Pro · claude-sonnet-4-5'),
        ),
        findsOneWidget,
      );

      // Close sheet and verify modelLabel was persisted in SQLite metaJson
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();

      final savedSession = chatSessionService.sessions.single;
      final savedMessages =
          chatSessionService.storedMessages[savedSession.id] ?? const [];
      final progressMsg = savedMessages.firstWhere(
        (m) => m.parsedMeta?['type'] == 'tool_progress',
      );
      expect(
        progressMsg.parsedMeta?['modelLabel'],
        'Fallback Pro · claude-sonnet-4-5',
      );

      // Remount ThoughterPage loading the persisted session -> footer still shows
      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          child: ThoughterPage(
            key: const ValueKey('thoughter_model_footer_reloaded'),
            entrySource: ThoughterEntrySource.explore,
            session: savedSession,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip(l10n.viewToolProcess));
      await tester.pumpAndSettle();

      expect(
        find.text(
          l10n.toolProgressModelUsed('Fallback Pro · claude-sonnet-4-5'),
        ),
        findsOneWidget,
      );
    });

    testWidgets(
        'periodic insight opening message preserves quote UI while persisting opening_context metadata and forwarding structured history',
        (tester) async {
      await settingsService.setExploreAiAssistantMode(ThoughterPageMode.agent);
      await settingsService.saveMultiAISettings(
        const MultiAISettings(
          providers: [
            AIProviderSettings(
              id: 'p_main',
              name: 'Main Service',
              apiUrl: 'https://api.openai.com/v1',
              model: 'gpt-4o',
            ),
          ],
          currentProviderId: 'p_main',
        ),
      );

      final agentService = _FakeAgentService(
        settingsService: settingsService,
        responseContent: '第一点背后其实是你对节奏变化的敏感。',
      );

      await tester.pumpWidget(
        await _buildHarness(
          settingsService: settingsService,
          chatSessionService: chatSessionService,
          agentService: agentService,
          child: ThoughterPage(
            key: const ValueKey('thoughter_opening_context_test'),
            entrySource: ThoughterEntrySource.explore,
            openingMessage: '本周你在深夜记录了三次灵感。',
            openingSource: ThoughterOpeningSource.periodicInsight,
            insightPeriod: 'week',
            insightDate: DateTime(2026, 4, 8),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Quote block UI shows the opening text cleanly without XML tags
      expect(find.text('本周你在深夜记录了三次灵感。'), findsOneWidget);
      expect(find.textContaining('<opening_context'), findsNothing);

      // Follow up with coreference ("展开说说这条")
      await _submitInput(tester, '展开说说这条');
      await _settleAgentTurn(tester);
      await tester.pumpAndSettle();

      // Verify persisted opening message carries structured opening_context metadata
      final savedSessionId = chatSessionService.sessions.single.id;
      final savedMessages =
          chatSessionService.storedMessages[savedSessionId] ?? const [];
      final openingStored = savedMessages.first;
      expect(openingStored.content, '本周你在深夜记录了三次灵感。');
      expect(openingStored.parsedMeta?['type'], 'opening_context');
      expect(openingStored.parsedMeta?['source'], 'periodic_insight');
      expect(openingStored.parsedMeta?['period'], 'week');
      expect(openingStored.parsedMeta?['rangeStart'], '2026-04-06');
      expect(openingStored.parsedMeta?['rangeEnd'], '2026-04-12');

      // Verify AgentService received the opening message with opening_context metadata in history
      expect(agentService.lastHistory, isNotNull);
      expect(
        agentService.lastHistory!.first.parsedMeta?['type'],
        'opening_context',
      );
      expect(
        agentService.lastHistory!.first.parsedMeta?['source'],
        'periodic_insight',
      );
    });

    testWidgets(
      '重建已删除会话失败时清理死会话引用且后续恢复后不再尝试写入死会话',
      (tester) async {
        final firstResponseGate = Completer<AgentResponse>();
        final secondResponseGate = Completer<AgentResponse>();
        final agentService = _ControllableAgentService(
          settingsService: settingsService,
          responses: <Completer<AgentResponse>>[
            firstResponseGate,
            secondResponseGate,
          ],
        );
        final now = DateTime(2026, 4, 20, 10, 0);
        final deadSession = ChatSession(
          id: 'session-dead-rebuild-fail',
          sessionType: 'agent',
          title: '待被远端删除的会话',
          createdAt: now,
          lastActiveAt: now,
        );
        chatSessionService.seedSession(deadSession, <app_chat.ChatMessage>[
          app_chat.ChatMessage(
            id: 'seed-u1',
            content: '第一句历史',
            isUser: true,
            timestamp: now,
          ),
        ]);

        await tester.pumpWidget(
          await _buildHarness(
            settingsService: settingsService,
            chatSessionService: chatSessionService,
            agentService: agentService,
            child: ThoughterPage(
              key: const ValueKey('rebuild_deleted_session_fail_page'),
              entrySource: ThoughterEntrySource.explore,
              session: deadSession,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 发起提问进入 _isLoading 状态
        await tester.enterText(find.byType(TextField), '触发重建失败的提问');
        await tester.pump();
        tester
            .widget<IconButton>(
              find.widgetWithIcon(IconButton, Icons.arrow_upward).last,
            )
            .onPressed
            ?.call();
        await tester.pump();
        expect(agentService.runCount, 1);

        // 让 createSession 失败，再模拟远端删除当前会话触发 _rebuildDeletedCurrentSession
        chatSessionService.failCreateSession = true;
        chatSessionService.simulateRemoteDeleteSession(deadSession.id);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // 结束本轮回复，确认未抛未捕获异常且未创建出新会话
        firstResponseGate.complete(
          AgentResponse(content: '本轮回复', toolCalls: const []),
        );
        await _settleAgentTurn(tester);
        await tester.pumpAndSettle();
        expect(chatSessionService.sessions, isEmpty);

        // 恢复 createSession 并清空写入记录；发送下一条消息时不应再向 deadSession.id 发起写入，
        // 而应直接创建全新会话并成功落库。
        chatSessionService.failCreateSession = false;
        chatSessionService.tryAddMessageSessionIds.clear();

        await tester.enterText(find.byType(TextField), '恢复后的新提问');
        await tester.pump();
        tester
            .widget<IconButton>(
              find.widgetWithIcon(IconButton, Icons.arrow_upward).last,
            )
            .onPressed
            ?.call();
        await tester.pump();
        secondResponseGate.complete(
          AgentResponse(content: '恢复后的回复', toolCalls: const []),
        );
        await _settleAgentTurn(tester);
        await tester.pumpAndSettle();

        expect(
          chatSessionService.tryAddMessageSessionIds,
          isNot(contains(deadSession.id)),
          reason: '重建失败后应已清空死会话引用，后续不得再反复写入死会话',
        );
        expect(chatSessionService.sessions, hasLength(1));
        final recoveredSession = chatSessionService.sessions.single;
        expect(recoveredSession.id, isNot(equals(deadSession.id)));
        final savedMessages =
            await chatSessionService.getMessages(recoveredSession.id);
        expect(
          savedMessages.any((m) => m.isUser && m.content == '恢复后的新提问'),
          isTrue,
        );
        expect(
          savedMessages.any((m) => !m.isUser && m.content == '恢复后的回复'),
          isTrue,
        );
      },
    );

    testWidgets(
      '_flushPendingPersistMessages 写入返回 false 时按原序回填队列并在下次重建冲刷成功落库',
      (tester) async {
        final agentService = _FakeAgentService(
          settingsService: settingsService,
          responseContent: '收到开场上下文',
        );
        var failOpeningOnce = true;
        chatSessionService.shouldFailTryAddMessage = (message) {
          if (failOpeningOnce &&
              message.parsedMeta?['type'] == 'opening_context') {
            failOpeningOnce = false;
            return true;
          }
          return false;
        };

        await tester.pumpWidget(
          await _buildHarness(
            settingsService: settingsService,
            chatSessionService: chatSessionService,
            agentService: agentService,
            child: ThoughterPage(
              key: const ValueKey('pending_flush_failure_restore_page'),
              entrySource: ThoughterEntrySource.explore,
              openingMessage: '挂起待补写的开场洞察',
              openingSource: ThoughterOpeningSource.periodicInsight,
              insightPeriod: 'week',
              insightDate: DateTime(2026, 4, 8),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 首轮发送：创建会话并首次 _flushPendingPersistMessages，但开场消息写入返回 false（应被回填进队列）
        await _submitInput(tester, '第一句追问');
        await _settleAgentTurn(tester);
        await tester.pumpAndSettle();

        expect(chatSessionService.sessions, hasLength(1));
        final firstSession = chatSessionService.sessions.single;
        final firstSaved =
            await chatSessionService.getMessages(firstSession.id);
        expect(
          firstSaved.any((m) => m.content == '挂起待补写的开场洞察'),
          isFalse,
          reason: '首次冲刷模拟返回 false，开场消息暂未落库',
        );

        // 远端删除首会话并继续发送，触发 _rebuildDeletedCurrentSession -> 再次 _flushPendingPersistMessages
        chatSessionService.simulateRemoteDeleteSession(firstSession.id);
        await tester.pump();
        await _submitInput(tester, '第二句追问');
        await _settleAgentTurn(tester);
        await tester.pumpAndSettle();

        expect(chatSessionService.sessions, hasLength(1));
        final secondSession = chatSessionService.sessions.single;
        final secondSaved =
            await chatSessionService.getMessages(secondSession.id);
        expect(
          secondSaved.any((m) => m.content == '挂起待补写的开场洞察'),
          isTrue,
          reason: '失败回填到 _pendingPersistMessages 的挂起消息应在后续冲刷中成功落库不丢失',
        );
      },
    );

    group('Markdown 排版与字重层级', () {
      List<TextSpan> collectTextSpans(InlineSpan span) {
        final result = <TextSpan>[];
        span.visitChildren((child) {
          if (child is TextSpan) {
            result.add(child);
          }
          return true;
        });
        if (span is TextSpan) {
          result.add(span);
        }
        return result;
      }

      test('纸墨与素笺风格下标题与加粗字重严格高于正文，且字号随正文等比递增', () async {
        for (final style in const [ThemeStyle.paper, ThemeStyle.plain]) {
          final appTheme = AppTheme();
          await appTheme.setThemeStyle(style);
          for (final theme in [
            appTheme.createLightThemeData(locale: const Locale('zh')),
            appTheme.createDarkThemeData(locale: const Locale('zh')),
          ]) {
            final sheet = buildThoughterMarkdownStyleSheet(
              theme,
              theme.colorScheme.onSurface,
              platform: TargetPlatform.android,
            );
            final bodyWeight = sheet.p!.fontWeight!;
            final bodySize = sheet.p!.fontSize!;

            expect(bodyWeight, FontWeight.w600);
            expect(sheet.h1!.fontWeight, FontWeight.w800);
            expect(sheet.h2!.fontWeight, FontWeight.w800);
            expect(sheet.h3!.fontWeight, FontWeight.w800);
            expect(sheet.h4!.fontWeight, FontWeight.w800);
            expect(sheet.h5!.fontWeight, FontWeight.w800);
            expect(sheet.h6!.fontWeight, FontWeight.w800);
            expect(sheet.tableHead!.fontWeight, FontWeight.w800);

            // strong 仅覆盖字重（w900），不携带 fontSize / color，避免在标题或引文内覆写上下文样式。
            expect(sheet.strong!.fontWeight, FontWeight.w900);
            expect(sheet.strong!.fontSize, isNull);
            expect(sheet.strong!.color, isNull);

            // 标题字号按正文（17sp）等比放大，杜绝 h4-h6 与正文倒挂。
            expect(sheet.h1!.fontSize!, greaterThan(sheet.h2!.fontSize!));
            expect(sheet.h2!.fontSize!, greaterThan(sheet.h3!.fontSize!));
            expect(sheet.h3!.fontSize!, greaterThan(sheet.h4!.fontSize!));
            expect(sheet.h4!.fontSize!, greaterThan(bodySize));
            expect(sheet.h5!.fontSize!, greaterThanOrEqualTo(bodySize));

            // 标题上边距大于下边距（就近原则），分割线为 1px 细线。
            expect(sheet.h1Padding!.top, greaterThan(sheet.h1Padding!.bottom));
            expect(sheet.h2Padding!.top, greaterThan(sheet.h2Padding!.bottom));
            final hrDecoration =
                sheet.horizontalRuleDecoration! as BoxDecoration;
            expect(hrDecoration.border!.top.width, 1.0);

            final codeDecoration = sheet.codeblockDecoration! as BoxDecoration;
            expect(
              codeDecoration.borderRadius,
              BorderRadius.circular(style.form.inputRadius),
            );
          }
        }
      });

      test('Material 与回退系统衬线语言下保持 +200 标题 / +300 加粗字重差', () async {
        final appTheme = AppTheme();
        await appTheme.setThemeStyle(ThemeStyle.material);
        final rawMaterialTheme =
            appTheme.createLightThemeData(locale: const Locale('zh'));
        final materialTheme = ThemeData.localize(
          rawMaterialTheme,
          rawMaterialTheme.typography.geometryThemeFor(ScriptCategory.dense),
        );

        final iosSheet = buildThoughterMarkdownStyleSheet(
          materialTheme,
          materialTheme.colorScheme.onSurface,
          platform: TargetPlatform.iOS,
        );
        expect(iosSheet.h2!.fontWeight, FontWeight.w600);
        expect(iosSheet.strong!.fontWeight, FontWeight.w700);

        final androidSheet = buildThoughterMarkdownStyleSheet(
          materialTheme,
          materialTheme.colorScheme.onSurface,
          platform: TargetPlatform.android,
        );
        expect(androidSheet.h2!.fontWeight, FontWeight(550));
        expect(androidSheet.strong!.fontWeight, FontWeight(650));

        // 日文回退到系统衬线体（bodyWeightFloor 归零），加粗回落到 w700、标题回落到 w600。
        await appTheme.setThemeStyle(ThemeStyle.paper);
        final jaTheme =
            appTheme.createLightThemeData(locale: const Locale('ja'));
        final jaSheet = buildThoughterMarkdownStyleSheet(
          jaTheme,
          jaTheme.colorScheme.onSurface,
          platform: TargetPlatform.android,
        );
        expect(jaSheet.h3!.fontWeight, FontWeight.w600);
        expect(jaSheet.strong!.fontWeight, FontWeight.w700);
      });

      testWidgets('纸墨主题下渲染的 AI 回复里标题、行内加粗与引文加粗均正确生效', (tester) async {
        final appTheme = AppTheme();
        await appTheme.setThemeStyle(ThemeStyle.paper);
        final paperTheme =
            appTheme.createLightThemeData(locale: const Locale('zh'));

        final agentService = _FakeAgentService(
          settingsService: settingsService,
          responseContent:
              '### 2. 加粗文字\n\n支持 **重点加粗** 与 *斜体* 以及 `code_token`。\n\n> 引文里的 **强调词** 应保留引文色。',
        );

        await tester.pumpWidget(
          await _buildHarness(
            settingsService: settingsService,
            chatSessionService: chatSessionService,
            agentService: agentService,
            theme: paperTheme,
            child: const ThoughterPage(
              entrySource: ThoughterEntrySource.explore,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _submitInput(tester, '测试 Markdown 排版');
        await _settleAgentTurn(tester);
        await tester.pumpAndSettle();

        final markdownBodies =
            tester.widgetList<MarkdownBody>(find.byType(MarkdownBody)).toList();
        expect(markdownBodies, isNotEmpty);
        final replyBody = markdownBodies.last;
        expect(replyBody.styleSheet!.p!.fontWeight, FontWeight.w600);
        expect(replyBody.styleSheet!.h3!.fontWeight, FontWeight.w800);
        expect(replyBody.styleSheet!.strong!.fontWeight, FontWeight.w900);

        final allSpans = <TextSpan>[];
        for (final st
            in tester.widgetList<SelectableText>(find.byType(SelectableText))) {
          if (st.textSpan != null) {
            allSpans.addAll(collectTextSpans(st.textSpan!));
          }
        }
        final headingSpan = allSpans.firstWhere((s) => s.text == '2. 加粗文字');
        final boldSpan = allSpans.firstWhere((s) => s.text == '重点加粗');
        final quoteBoldSpan = allSpans.firstWhere((s) => s.text == '强调词');

        expect(headingSpan.style?.fontWeight, FontWeight.w800);
        expect(boldSpan.style?.fontWeight, FontWeight.w900);
        expect(quoteBoldSpan.style?.fontWeight, FontWeight.w900);
        expect(
          quoteBoldSpan.style?.color,
          paperTheme.colorScheme.onSurfaceVariant,
        );
      });

      testWidgets(
          'AI 回复与开场白中的 Markdown 链接在 canLaunchUrl 为 false 时仍直接调用 launchUrl 且拦截非法协议',
          (tester) async {
        const channel = MethodChannel('plugins.flutter.io/url_launcher');
        final launchedUrls = <String>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (MethodCall call) async {
          if (call.method == 'canLaunch' || call.method == 'canLaunchUrl') {
            return false;
          }
          if (call.method == 'launch' || call.method == 'launchUrl') {
            final args = call.arguments;
            if (args is Map && args['url'] is String) {
              launchedUrls.add(args['url'] as String);
            }
            return true;
          }
          return false;
        });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
        });

        final agentService = _FakeAgentService(
          settingsService: settingsService,
          responseContent:
              '查看 [网页版用户手册](https://note.shangjinyun.cn/zh/user-guide.html) 了解更多。',
        );

        await tester.pumpWidget(
          await _buildHarness(
            settingsService: settingsService,
            chatSessionService: chatSessionService,
            agentService: agentService,
            child: const ThoughterPage(
              entrySource: ThoughterEntrySource.explore,
              openingMessage: '欢迎查看 [快速开始](https://note.shangjinyun.cn/zh/)',
            ),
          ),
        );
        await tester.pumpAndSettle();

        final openingMarkdown =
            tester.widget<MarkdownBody>(find.byType(MarkdownBody).first);
        expect(openingMarkdown.onTapLink, isNotNull);
        openingMarkdown.onTapLink!(
          '快速开始',
          'https://note.shangjinyun.cn/zh/',
          '',
        );
        await tester.pump();

        // 非法协议应被拦截
        openingMarkdown.onTapLink!('危险链接', 'javascript:alert(1)', '');
        await tester.pump();

        await _submitInput(tester, '用户手册在哪里');
        await _settleAgentTurn(tester);
        await tester.pumpAndSettle();

        final replyMarkdown =
            tester.widget<MarkdownBody>(find.byType(MarkdownBody).last);
        replyMarkdown.onTapLink!(
          '网页版用户手册',
          'https://note.shangjinyun.cn/zh/user-guide.html',
          '',
        );
        await tester.pump();

        expect(
          launchedUrls,
          equals([
            'https://note.shangjinyun.cn/zh/',
            'https://note.shangjinyun.cn/zh/user-guide.html',
          ]),
        );
      });
    });
  });
}
