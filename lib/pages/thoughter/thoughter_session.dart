part of '../thoughter_page.dart';

/// 解析 Thoughter 思考开关状态（供会话初始化、设置联动与回归测试共用）。
@visibleForTesting
bool resolveThoughterThinkingFlag(AIProviderSettings? provider) {
  if (provider == null) return false;
  final level = provider.effectiveThinkingLevel;
  if (level == AIThinkingLevel.off) return false;
  if (level.isExplicit) return true;
  return provider.supportsThinking;
}

/// 将 Thoughter 思考开关切换应用到服务商配置，保留显式档位并兼容旧版未收录自定义模型覆写。
@visibleForTesting
AIProviderSettings applyThoughterThinkingToggle(
  AIProviderSettings provider,
  bool enabled,
) {
  return provider.copyWith(
    enableThinking: enabled,
    thinkingLevel: enabled
        ? (provider.thinkingLevel == null ||
                provider.thinkingLevel == AIThinkingLevel.auto ||
                provider.thinkingLevel == AIThinkingLevel.off
            ? (provider.modelMetadata?.reasoning == false &&
                    provider.supportsThinkingOverride != true
                ? AIThinkingLevel.auto
                : null)
            : provider.thinkingLevel)
        : AIThinkingLevel.off,
  );
}

extension _ThoughterSession on _ThoughterPageState {
  void _initStateImpl() {
    _currentMode = _entryConfig.defaultMode;
    _inputFocusNode.addListener(_onInputFocusChanged);
    _inputFocusNode.onKeyEvent = _handleComposerKey;
    WidgetsBinding.instance.addObserver(this);
    _scrollController.addListener(_onScrollPositionChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // 探索摘要不依赖数据库或 AI 服务，先显示，避免初始化异常吞掉首条消息。
      if (_messages.isEmpty &&
          widget.exploreGuideSummary?.trim().isNotEmpty == true) {
        _addWelcomeMessage();
      }
      _subscribeTagMap();
      _initServicesAndLoad();
    });
  }

  /// 订阅标签表，供提案卡把 tag_ids 还原成带图标的标签。
  /// 用流而不是一次性 getTags：会话中途新建/改名/换图标的标签也能跟上。
  void _subscribeTagMap() {
    try {
      _tagSubscription = context.read<DatabaseService>().watchTags().listen((
        tags,
      ) {
        if (!mounted) return;
        _setState(() {
          _tagMap = {for (final tag in tags) tag.id: tag};
        });
      }, onError: (Object e) => logDebug('标签流出错，提案卡标签退回纯文字: $e'));
    } catch (e) {
      // 拿不到 DatabaseService 时退回 artifact 自带的名字，不影响对话本身。
      logDebug('订阅标签表失败，提案卡标签退回纯文字: $e');
    }
  }

  void _disposeImpl() {
    _isDisposed = true;
    _agentRequestGeneration++;
    _agentStatusDismissTimer?.cancel();
    _agentEventSubscription?.cancel();
    _cancelPendingAskUser(updateUi: false);
    final agentService = _agentService;
    if (agentService != null) {
      agentService.setAskUserHandler(null);
      agentService.requestStop();
      if (_agentListenerAttached) {
        agentService.removeListener(_onAgentServiceChanged);
        _agentListenerAttached = false;
      }
    }
    if (_chatSessionListenerAttached) {
      _chatSessionService.removeListener(_onChatSessionServiceChanged);
      _chatSessionListenerAttached = false;
    }
    if (_settingsListenerAttached) {
      _settingsService.removeListener(_onSettingsServiceChanged);
      _settingsListenerAttached = false;
    }
    _streamSubscription?.cancel();
    _tagSubscription?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _inputFocusNode.removeListener(_onInputFocusChanged);
    _scrollController.removeListener(_onScrollPositionChanged);
    _inputFocusNode.dispose();
    _textController.dispose();
    _scrollController.dispose();

    // 清理性能优化相关的 Timer
    _cancelStreamUpdate();
    _cancelToolProgressUpdate();
    _scrollThrottleTimer?.cancel();

    // 清理空会话：如果当前会话没有任何消息，就删除它
    _cleanupEmptySession();
  }

  /// 删除空的会话（没有用户消息）
  void _cleanupEmptySession() {
    final sessionId = _currentSessionId;
    if (sessionId == null) return;

    // _messages 跟得上 _currentSessionId 时，它就是最新的真相，直接用。
    if (_messagesSessionId == sessionId) {
      if (_messages.any((msg) => msg.isUser)) return;
      unawaited(
        _chatSessionService.deleteEmptySession(sessionId).catchError((e) {
          logDebug('清理空会话失败: $sessionId - $e');
          return false;
        }),
      );
      return;
    }

    // 对不上号：切会话途中，_messages 还是上一个会话的。拿别人的列表去问
    // "这个会话有没有人说过话"，答案是别人的——连着点两下历史就会走到这里。
    // 但也不能就这么放过：那一段要是真空着，跳过清理它就留在历史里了
    // （服务层的清扫要等 5 分钟，而用户翻历史就在这几秒内）。去库里问一次。
    unawaited(_deleteSessionIfEmpty(sessionId));
  }

  /// 去库里确认这个会话确实没有用户消息，然后再删。
  ///
  /// 只在内存状态不可信时走这条路。会话是 [_ensureSessionCreated] 现建的时候
  /// id 和消息一起落地，不会走到这里，所以不存在"首条消息还没写完就被删"。
  ///
  /// 这是「先读、再删」的两段异步操作，中间那段窗口要防两件事，见下面两处 return。
  Future<void> _deleteSessionIfEmpty(String sessionId) async {
    final hasUserMessages = await _chatSessionService.sessionHasUserMessages(
      sessionId,
    );
    // null = 没读出来。读不出来不等于里面是空的——不能凭一次临时的读库失败
    // 删掉用户整段对话。留着，服务层那轮清扫会兜底。
    if (hasUserMessages != false) return;
    // 读库这段时间里用户可能又切回了这个会话并且说了话：那条消息在我们这份
    // 快照之后才落库，删下去就是刚写的第一句话跟着整段一起没。
    // 回到当前会话就不删。
    if (!mounted || _currentSessionId == sessionId) return;
    try {
      await _chatSessionService.deleteEmptySession(sessionId);
    } catch (e) {
      logDebug('清理空会话失败: $sessionId - $e');
    }
  }

  /// 进入 Thoughter 时的一次性正式版分流引导（新用户 4 页 / 旧用户 3 页）。
  Future<void> _showEntryNotices() async {
    if (_settingsService.hasCompletedThoughterOnboarding || !mounted) {
      return;
    }
    AgentMemoryService? memoryService;
    try {
      memoryService = context.read<AgentMemoryService>();
    } catch (_) {
      memoryService = null;
    }
    final audience = await resolveThoughterOnboardingAudience(
      settingsService: _settingsService,
      chatSessionService: _chatSessionService,
      agentMemoryService: memoryService,
    );
    if (!mounted) return;
    await showThoughterOnboardingDialog(context, audience: audience);
  }

  /// 自动发起首轮请求前先等一次性提示关掉。
  ///
  /// 这一轮没人按发送键，用户还没机会表态。抢在提示前跑，用户在提示里点
  /// 「先不要记」就已经晚了——记忆在这一轮已经读写完了。
  Future<void> _sendInitialQuestion(
    String question, {
    ThoughterNoteAction? noteAction,
  }) async {
    await _entryNoticesDone;
    if (!mounted) return;
    await _handleSubmitted(question, noteAction: noteAction);
  }

  Future<void> _initServicesAndLoad() async {
    try {
      _chatSessionService = context.read<ChatSessionService>();
      final agentService = context.read<AgentService>();
      _agentService = agentService;
      _aiService = context.read<AIService>();
      _settingsService = context.read<SettingsService>();
      await _chatSessionService.init(); // 确保数据库已初始化
      if (!mounted) return;
      if (!_agentListenerAttached) {
        agentService.addListener(_onAgentServiceChanged);
        _agentListenerAttached = true;
      }
      if (!_chatSessionListenerAttached) {
        _chatSessionService.addListener(_onChatSessionServiceChanged);
        _chatSessionListenerAttached = true;
      }
      _settingsReady = true;
      if (!_settingsListenerAttached) {
        _settingsService.addListener(_onSettingsServiceChanged);
        _settingsListenerAttached = true;
      }
      // 两条一次性提示串行弹，别叠在一起：实验性说明讲的是「AI 会出错」，
      // 记忆说明讲的是「它会记住你」，同屏出现用户一条都读不进去。
      //
      // 这里不 await：弹窗期间历史会话照常加载，用户关掉就能看到内容。只有
      // 自动发起的首轮请求需要等（见下面的 initialQuestion 分支），否则
      // 「先不要记」在首轮不生效——那一轮已经把记忆读写完了。
      _entryNoticesDone = _showEntryNotices();
      final restoredMode = _restoreModeFromSettings();
      if (restoredMode != _currentMode && mounted) {
        _setState(() {
          _currentMode = restoredMode;
        });
      } else {
        _currentMode = restoredMode;
      }

      // 按 Thoughter 专属任务路由配置初始化：优先使用用户思考等级/开关，其次自动推断
      final agentProvider =
          _settingsService.multiAISettings.resolveProviderForTask(AITask.agent);
      _enableThinking = _resolveProviderThinkingFlag(agentProvider);

      if (widget.session != null) {
        await _loadSession(widget.session!.id);
      } else if (_hasBoundNote &&
          _boundNoteId != null &&
          _entrySource == ThoughterEntrySource.note) {
        // 这里原本还要求 !_isAgentMode，而 ThoughterEntryConfig 现在只允许
        // agent 一种模式，条件恒为假——笔记入口每次都从空白开始。默认接着上次
        // 聊，想重开由标题栏的「新建对话」明确触发。
        final session = await _chatSessionService.getLatestSessionForNote(
          _boundNoteId!,
        );
        if (session != null) {
          await _loadSession(session.id);
        }
        // else: leave _currentSessionId null, session created on first message
      }
      // else: leave _currentSessionId null, session created on first message

      if (!mounted) return;
      if (_messages.isEmpty) {
        _addWelcomeMessage();
      }

      if (widget.initialQuestion?.trim().isNotEmpty == true) {
        unawaited(
          _sendInitialQuestion(
            widget.initialQuestion!.trim(),
            noteAction: widget.initialNoteAction,
          ),
        );
      }

      _onAgentServiceChanged();
    } catch (e, stack) {
      AppLogger.e(
        'Failed to initialize AI Assistant Page services',
        error: e,
        stackTrace: stack,
      );
    }
  }

  ThoughterPageMode _restoreModeFromSettings() {
    final restored = switch (_entrySource) {
      ThoughterEntrySource.explore => _settingsService.exploreAiAssistantMode,
      ThoughterEntrySource.note => _settingsService.noteAiAssistantMode,
    };
    return _entryConfig.resolveRestoredMode(restored);
  }

  bool _resolveProviderThinkingFlag(AIProviderSettings? provider) =>
      resolveThoughterThinkingFlag(provider);

  void _onSettingsServiceChanged() {
    if (!mounted || !_settingsReady || _isDisposed) return;
    final agentProvider =
        _settingsService.multiAISettings.resolveProviderForTask(AITask.agent);
    final nextThinking = _resolveProviderThinkingFlag(agentProvider);
    _setState(() {
      _enableThinking = nextThinking;
    });
  }

  Future<void> _setThinkingEnabled(bool enabled) async {
    _setState(() {
      _enableThinking = enabled;
    });
    if (!_settingsReady) {
      return;
    }

    final multiSettings = _settingsService.multiAISettings;
    final agentProvider = multiSettings.resolveProviderForTask(AITask.agent);
    if (agentProvider == null) {
      return;
    }

    final updatedProviders = multiSettings.providers
        .map(
          (provider) => provider.id == agentProvider.id
              ? applyThoughterThinkingToggle(provider, enabled)
              : provider,
        )
        .toList(growable: false);

    try {
      await _settingsService.saveMultiAISettings(
        multiSettings.copyWith(providers: updatedProviders),
      );
    } catch (e) {
      logDebug('保存 Thinking 开关失败: $e');
    }
  }

  Future<String?> _createNewSession({
    int? expectedGeneration,
    bool allowDetachedForRebuild = false,
  }) async {
    final l10n = AppLocalizations.of(context);
    final session = await _chatSessionService.tryCreateSession(
      sessionType: _sessionTypeForMode(_currentMode),
      noteId: _boundNoteId,
      title: _hasBoundNote ? _getQuotePreview() : l10n.aiChat,
    );
    if (session == null) {
      return null;
    }
    if (!mounted || _isDisposed) {
      unawaited(
        _chatSessionService.deleteEmptySession(session.id).catchError((_) {
          return false;
        }),
      );
      return null;
    }
    if (expectedGeneration != null &&
        expectedGeneration != _sessionLoadGeneration) {
      if (allowDetachedForRebuild) {
        return session.id;
      }
      unawaited(
        _chatSessionService.deleteEmptySession(session.id).catchError((_) {
          return false;
        }),
      );
      return null;
    }
    _currentSessionId = session.id;
    // 会话是给手里这批消息现建的，两者天然对得上。
    _messagesSessionId = session.id;
    return session.id;
  }

  String _sessionTypeForMode(ThoughterPageMode mode) {
    return switch (mode) {
      ThoughterPageMode.chat => 'chat',
      ThoughterPageMode.noteChat => 'note',
      ThoughterPageMode.agent => 'agent',
    };
  }

  void _onChatSessionServiceChanged() {
    if (_isDisposed || !mounted) return;
    final sessionId = _currentSessionId;
    if (sessionId == null || _handlingRemoteSessionCheck) return;
    unawaited(_verifyCurrentSessionStillExists(sessionId));
  }

  Future<void> _verifyCurrentSessionStillExists(String sessionId) async {
    if (_handlingRemoteSessionCheck) return;
    _handlingRemoteSessionCheck = true;
    try {
      final exists = await _chatSessionService.sessionExists(sessionId);
      if (!mounted || _isDisposed || _currentSessionId != sessionId) return;
      // null 表示读库暂不可用，仅在明确确认会话已不存在（false）时处理。
      if (exists != false) return;
      if (_isLoading) {
        // 正在生成回复时当前会话被远端同步删除：立即重建新会话并迁移当前可见历史，
        // 避免打断进行中的生成或让后续回复因外键失效而静默丢失。
        await _rebuildDeletedCurrentSession(
          expectedDeletedSessionId: sessionId,
        );
      } else {
        // 空闲态下当前会话已被远端删除：清空过期引用并回到新对话初始态。
        _currentSessionId = null;
        _messagesSessionId = null;
        await _startNewChat();
      }
    } finally {
      _handlingRemoteSessionCheck = false;
    }
  }

  void _recordReplacedSessionId(
    String oldSessionId,
    String newSessionId, {
    required int maxOriginGeneration,
  }) {
    if (oldSessionId.isEmpty ||
        newSessionId.isEmpty ||
        oldSessionId == newSessionId) {
      return;
    }
    _replacedDeletedSessionIds.remove(oldSessionId);
    _replacedDeletedSessionIds[oldSessionId] = (
      replacementSessionId: newSessionId,
      maxOriginGeneration: maxOriginGeneration,
    );
    while (_replacedDeletedSessionIds.length > 64) {
      _replacedDeletedSessionIds.remove(_replacedDeletedSessionIds.keys.first);
    }
  }

  String _resolveReplacedSessionId(
    String sessionId, {
    required int originGeneration,
  }) {
    var current = sessionId;
    final visited = <String>{};
    while (visited.add(current)) {
      final entry = _replacedDeletedSessionIds[current];
      if (entry == null ||
          entry.replacementSessionId.isEmpty ||
          originGeneration > entry.maxOriginGeneration) {
        break;
      }
      current = entry.replacementSessionId;
    }
    return current;
  }

  Future<String?> _rebuildDeletedCurrentSession({
    String? expectedDeletedSessionId,
    String? excludeMessageId,
  }) {
    final inFlight = _rebuildingDeletedSessionFuture;
    if (inFlight != null) {
      return inFlight;
    }
    final future = _doRebuildDeletedCurrentSession(
      expectedDeletedSessionId: expectedDeletedSessionId,
      excludeMessageId: excludeMessageId,
    );
    _rebuildingDeletedSessionFuture = future;
    return future.whenComplete(() {
      if (identical(_rebuildingDeletedSessionFuture, future)) {
        _rebuildingDeletedSessionFuture = null;
      }
    });
  }

  Future<String?> _doRebuildDeletedCurrentSession({
    String? expectedDeletedSessionId,
    String? excludeMessageId,
  }) async {
    if (!mounted || _isDisposed) return null;
    final startGeneration = _sessionLoadGeneration;
    // 若在等待前序异步检查期间已有另一入口完成了该会话的替换重建，直接复用显式登记的替换会话；
    // 若当前已切到无关会话（_currentSessionId 不等于待重建会话或其替换映射），绝不借用或覆盖当前会话。
    if (expectedDeletedSessionId != null) {
      final mappedReplacement = _resolveReplacedSessionId(
        expectedDeletedSessionId,
        originGeneration: startGeneration,
      );
      if (mappedReplacement != expectedDeletedSessionId) {
        final replacementExists = await _chatSessionService.sessionExists(
          mappedReplacement,
        );
        if (replacementExists == true) {
          return mappedReplacement;
        }
      }
      if (_currentSessionId != expectedDeletedSessionId &&
          _currentSessionId != mappedReplacement) {
        return null;
      }
    }
    if (!mounted || _isDisposed || startGeneration != _sessionLoadGeneration) {
      return null;
    }

    final previousSessionId = expectedDeletedSessionId ?? _currentSessionId;
    final messagesSnapshot = List<app_chat.ChatMessage>.from(_messages);
    final pendingSnapshot = List<app_chat.ChatMessage>.from(
      _pendingPersistMessages,
    );

    String? newSessionId;
    try {
      newSessionId = await _createNewSession(
        expectedGeneration: startGeneration,
        allowDetachedForRebuild:
            previousSessionId != null && messagesSnapshot.any((m) => m.isUser),
      );
    } catch (e) {
      logDebug('重建已删除会话失败: $e');
      newSessionId = null;
    }
    if (newSessionId == null) {
      // 重建失败时保留 _pendingPersistMessages（含等待期间新入队消息）不丢失，
      // 同时清理已确认失效的死会话引用，避免后续继续反复尝试写入已删除会话。
      if (startGeneration == _sessionLoadGeneration &&
          previousSessionId != null &&
          _currentSessionId == previousSessionId) {
        _currentSessionId = null;
        if (_messagesSessionId == previousSessionId) {
          _messagesSessionId = null;
        }
      }
      return null;
    }
    if (!mounted || _isDisposed) {
      unawaited(
        _chatSessionService.deleteEmptySession(newSessionId).catchError((_) {
          return false;
        }),
      );
      return null;
    }
    if (previousSessionId != null && previousSessionId != newSessionId) {
      _recordReplacedSessionId(
        previousSessionId,
        newSessionId,
        maxOriginGeneration: startGeneration,
      );
      if (_pendingAskUserSessionId != null &&
          _resolveReplacedSessionId(
                _pendingAskUserSessionId!,
                originGeneration: _pendingAskUserGeneration ?? startGeneration,
              ) ==
              newSessionId) {
        _pendingAskUserSessionId = newSessionId;
      }
    }
    if (startGeneration == _sessionLoadGeneration &&
        _currentSessionId == newSessionId) {
      // 同代次下 _pendingPersistMessages 仍完整保留 pendingSnapshot 与 await 期间新入队消息，
      // 直接一次性按序冲刷并清空，避免重复写入或丢失。
      await _flushPendingPersistMessages(targetSessionId: newSessionId);
    } else {
      // 离队重建（用户已切到新会话）：仅补写重建前属于旧会话的 pendingSnapshot，不触碰新会话队列。
      for (final pendingMsg in pendingSnapshot) {
        try {
          await _chatSessionService.tryAddMessage(newSessionId, pendingMsg);
        } catch (e) {
          logDebug('补写挂起消息失败: ${pendingMsg.id} - $e');
        }
      }
    }

    // 合并快照与同代次实时列表，顺序沿首次出现顺序，内容优先采用同代次 _messages 中的最新修订
    // （例如在 await _createNewSession 期间用户点击保存提案卡写入了 saved_note_id / applied）。
    final orderedIds = <String>[];
    final seenIds = <String>{};
    final latestById = <String, app_chat.ChatMessage>{};
    for (final msg in messagesSnapshot) {
      if (seenIds.add(msg.id)) {
        orderedIds.add(msg.id);
      }
      latestById[msg.id] = msg;
    }
    if (startGeneration == _sessionLoadGeneration) {
      for (final msg in _messages) {
        if (seenIds.add(msg.id)) {
          orderedIds.add(msg.id);
        }
        latestById[msg.id] = msg;
      }
    }

    String? firstUserContent;
    String? firstUserMsgId;
    for (final msgId in orderedIds) {
      var msg = latestById[msgId]!;
      if (startGeneration == _sessionLoadGeneration) {
        final liveIndex = _messages.indexWhere((m) => m.id == msgId);
        if (liveIndex != -1) {
          msg = _messages[liveIndex];
        }
      }
      if (msg.id == excludeMessageId || msg.isLoading) continue;
      if (msg.role == 'system' && !msg.includedInContext) continue;
      if (firstUserContent == null &&
          msg.isUser &&
          msg.content.trim().isNotEmpty) {
        firstUserContent = msg.content.trim();
        firstUserMsgId = msg.id;
      }
      await _chatSessionService.tryAddMessage(newSessionId, msg);
    }
    if (firstUserContent != null) {
      final rebuiltNoteAction = (firstUserMsgId != null
              ? _messageNoteActions[firstUserMsgId]
              : null) ??
          (firstUserContent == widget.initialQuestion?.trim()
              ? widget.initialNoteAction
              : null);
      _generateAITitle(
        newSessionId,
        firstUserContent,
        noteAction: rebuiltNoteAction,
      );
    }
    return newSessionId;
  }

  /// 延迟创建会话（若既有会话已被远端同步删除则自动单飞重建）。
  Future<void> _ensureSessionCreated({
    String? excludeMessageId,
    int? expectedGeneration,
  }) async {
    final targetGeneration = expectedGeneration ?? _sessionLoadGeneration;
    if (_rebuildingDeletedSessionFuture != null) {
      await _rebuildingDeletedSessionFuture;
    }
    if (!mounted || _isDisposed || targetGeneration != _sessionLoadGeneration) {
      return;
    }
    final currentId = _currentSessionId;
    if (currentId != null) {
      final exists = await _chatSessionService.sessionExists(currentId);
      if (!mounted ||
          _isDisposed ||
          targetGeneration != _sessionLoadGeneration) {
        return;
      }
      if (exists == false) {
        await _rebuildDeletedCurrentSession(
          expectedDeletedSessionId: currentId,
          excludeMessageId: excludeMessageId,
        );
      }
      return;
    }
    final createdId = await _createNewSession(
      expectedGeneration: targetGeneration,
    );
    if (createdId != null &&
        targetGeneration == _sessionLoadGeneration &&
        _currentSessionId == createdId) {
      await _flushPendingPersistMessages(targetSessionId: createdId);
    }
  }

  /// 安全落库单条消息：在入口处绑定发起时的目标会话与会话代次，返回实际写入的会话 ID（未落库返回 null）。
  Future<String?> _persistMessageSafely(
    app_chat.ChatMessage message, {
    String? preferredSessionId,
    int? originGeneration,
    bool surfaceError = false,
  }) async {
    final capturedGeneration = originGeneration ?? _sessionLoadGeneration;
    final initialSessionId = preferredSessionId ??
        (capturedGeneration == _sessionLoadGeneration
            ? _currentSessionId
            : null);

    if (_rebuildingDeletedSessionFuture != null) {
      await _rebuildingDeletedSessionFuture;
    }
    if (!mounted || _isDisposed) {
      return null;
    }

    String? targetSessionId;
    if (initialSessionId != null) {
      targetSessionId = _resolveReplacedSessionId(
        initialSessionId,
        originGeneration: capturedGeneration,
      );
    } else {
      if (capturedGeneration != _sessionLoadGeneration) {
        return null;
      }
      await _ensureSessionCreated(
        excludeMessageId: message.id,
        expectedGeneration: capturedGeneration,
      );
      if (!mounted ||
          _isDisposed ||
          capturedGeneration != _sessionLoadGeneration) {
        return null;
      }
      targetSessionId = _currentSessionId;
    }

    if (targetSessionId == null) {
      if (surfaceError &&
          mounted &&
          !_isDisposed &&
          capturedGeneration == _sessionLoadGeneration) {
        final l10n = AppLocalizations.of(context);
        AppSnackBar.error(context, l10n.saveFailed(l10n.aiChat));
      }
      return null;
    }

    var actualSessionId = targetSessionId;
    var persisted = await _chatSessionService.tryAddMessage(
      actualSessionId,
      message,
    );
    if (!persisted && mounted && !_isDisposed) {
      if (_rebuildingDeletedSessionFuture != null) {
        await _rebuildingDeletedSessionFuture;
      }
      if (!mounted || _isDisposed) {
        return null;
      }
      final mappedId = _resolveReplacedSessionId(
        targetSessionId,
        originGeneration: capturedGeneration,
      );
      if (mappedId != targetSessionId) {
        actualSessionId = mappedId;
        persisted = await _chatSessionService.tryAddMessage(
          actualSessionId,
          message,
        );
      } else if (capturedGeneration == _sessionLoadGeneration &&
          _currentSessionId == targetSessionId) {
        final exists = await _chatSessionService.sessionExists(targetSessionId);
        if (exists == false &&
            mounted &&
            !_isDisposed &&
            capturedGeneration == _sessionLoadGeneration &&
            _currentSessionId == targetSessionId) {
          final rebuiltId = await _rebuildDeletedCurrentSession(
            expectedDeletedSessionId: targetSessionId,
            excludeMessageId: message.id,
          );
          if (rebuiltId != null && rebuiltId != targetSessionId) {
            actualSessionId = rebuiltId;
            persisted = await _chatSessionService.tryAddMessage(
              actualSessionId,
              message,
            );
          }
        }
      }
    }

    if (!persisted &&
        surfaceError &&
        mounted &&
        !_isDisposed &&
        capturedGeneration == _sessionLoadGeneration) {
      final l10n = AppLocalizations.of(context);
      AppSnackBar.error(context, l10n.saveFailed(l10n.aiChat));
    }
    return persisted ? actualSessionId : null;
  }

  /// 将已取消的 `ask_user` 澄清卡元数据持久化到捕获的既有会话。
  ///
  /// 与 [_persistMessageSafely] 不同，此路径不因页面已进入 `dispose` 卸载而放弃写库，
  /// 确保用户退出页面后再次进入对话时，[AgentHistoryBuilder] 能读到显式的已取消标记；
  /// 同时仅原地更新仍存在于库中的消息行，绝不重新插入已被后台同步删除的消息记录。
  Future<void> _persistCancelledAskUserMessage(
    app_chat.ChatMessage message, {
    required String sessionId,
    required int originGeneration,
    required bool allowLiveRebuild,
    Future<String?>? initialPersistFuture,
  }) async {
    try {
      if (initialPersistFuture != null) {
        try {
          await initialPersistFuture;
        } catch (_) {}
      }
      if (_rebuildingDeletedSessionFuture != null) {
        try {
          await _rebuildingDeletedSessionFuture;
        } catch (_) {}
      }
      final targetSessionId = _resolveReplacedSessionId(
        sessionId,
        originGeneration: originGeneration,
      );
      final updatedExisting = await _chatSessionService
          .tryUpdateExistingMessage(targetSessionId, message);
      if (!updatedExisting && allowLiveRebuild && mounted && !_isDisposed) {
        final exists = await _chatSessionService.sessionExists(targetSessionId);
        if (exists == false && mounted && !_isDisposed) {
          await _persistMessageSafely(
            message,
            preferredSessionId: targetSessionId,
            originGeneration: originGeneration,
          );
        }
      }
    } catch (e) {
      logDebug('持久化已取消澄清消息失败: ${message.id} - $e');
    }
  }

  /// 补写会话建立前挂起的消息，保持它们在用户首条消息之前的顺序。
  /// 若部分或全部消息写入失败（返回 `false` 或抛出异常），且仍处于同一会话代次，
  /// 则按原序回填至 `_pendingPersistMessages` 前部，不丢失等待期间新入队的消息。
  Future<void> _flushPendingPersistMessages({String? targetSessionId}) async {
    if (_pendingPersistMessages.isEmpty) return;
    final sessionId = targetSessionId ?? _currentSessionId;
    if (sessionId == null) return;
    final startGeneration = _sessionLoadGeneration;
    final pending = List<app_chat.ChatMessage>.from(_pendingPersistMessages);
    _pendingPersistMessages.clear();
    final failed = <app_chat.ChatMessage>[];
    for (final message in pending) {
      try {
        final persisted = await _chatSessionService.tryAddMessage(
          sessionId,
          message,
        );
        if (!persisted) {
          failed.add(message);
        }
      } catch (e) {
        logDebug('补写挂起消息失败: ${message.id} - $e');
        failed.add(message);
      }
    }
    if (failed.isNotEmpty &&
        !_isDisposed &&
        startGeneration == _sessionLoadGeneration &&
        (_currentSessionId == null || _currentSessionId == sessionId)) {
      final existingIds = _pendingPersistMessages.map((m) => m.id).toSet();
      final toRestore =
          failed.where((m) => existingIds.add(m.id)).toList(growable: false);
      if (toRestore.isNotEmpty) {
        _pendingPersistMessages.insertAll(0, toRestore);
      }
    }
  }

  Future<bool> _sessionHasUserMessages(String sessionId) async {
    try {
      final messages = await _chatSessionService.getMessages(sessionId);
      return messages.any((msg) => msg.isUser);
    } catch (e) {
      logDebug('读取会话消息失败，使用内存状态判断标题生成: $e');
      return _messages.any((msg) => msg.isUser);
    }
  }

  void _generateAITitle(
    String sessionId,
    String firstUserMessage, {
    ThoughterNoteAction? noteAction,
  }) {
    final boundNoteContent = _hasBoundNote ? widget.quote!.content : null;
    _aiService
        .generateSessionTitle(
      firstUserMessage,
      task: AITask.sessionTitle,
      boundNoteSnippet: boundNoteContent,
      preferBoundNoteLanguage: noteAction != null && boundNoteContent != null,
    )
        .then((title) async {
      if (title.isNotEmpty && title != 'Chat') {
        await _chatSessionService.updateSessionTitle(sessionId, title);
      }
    }).catchError((Object e) {
      logDebug('生成会话标题失败: $e');
    });
  }

  Future<void> _loadSession(String sessionId) async {
    _agentService?.requestStop();
    _agentEventSubscription?.cancel();
    _agentEventSubscription = null;
    _agentRequestGeneration++;
    _cancelPendingAskUser();
    _agentService?.setAskUserHandler(null);
    _streamSubscription?.cancel();
    _streamSubscription = null;
    _cancelStreamUpdate();
    _cancelToolProgressUpdate();
    _isLoading = false;
    _agentStatusDismissTimer?.cancel();

    final generation = ++_sessionLoadGeneration;
    try {
      // 从一个还没说过话的会话跳到历史里的另一段：同上，那一段不留。
      // 初始化时 _currentSessionId 还是 null，_cleanupEmptySession 会直接返回。
      if (_currentSessionId != sessionId) {
        _cleanupEmptySession();
        _pendingPersistMessages.clear();
        _messageNoteActions.clear();
      }
      _currentSessionId = sessionId;
      // 读库这段时间里 _messages 还是上一个会话的，先声明"对不上号"，
      // 免得这期间又有人来切会话、拿这份旧列表去删新会话。
      _messagesSessionId = null;
      final exists = await _chatSessionService.sessionExists(sessionId);
      if (!mounted || generation != _sessionLoadGeneration) return;
      if (exists == false) {
        _currentSessionId = null;
        _messagesSessionId = null;
        _setState(() {
          _messages.clear();
        });
        return;
      }
      final messages = await _chatSessionService.getMessages(sessionId);
      // 读的过程中又切走了：这次的结果已经过期，写回去会盖掉新的那次。
      if (!mounted || generation != _sessionLoadGeneration) return;
      _setState(() {
        _messages
          ..clear()
          ..addAll(messages);
      });
      _messagesSessionId = sessionId;
      _scrollToBottom();
    } catch (e, stack) {
      AppLogger.e('Failed to load chat session', error: e, stackTrace: stack);
      // 读库失败时不能就这么走开：id 已经换成新会话，_messages 还停在上一个，
      // _messagesSessionId 停在 null。那之后界面显示的是旧会话的对话，用户
      // 接着说的话却写进新会话——看到的和落库的是两回事。
      //
      // 只有这次加载还是最新一代时才收拾，否则会踩掉后来那次正在进行的加载。
      if (mounted && generation == _sessionLoadGeneration) {
        _setState(() {
          _messages.clear();
        });
        _messagesSessionId = sessionId;
      }
    }
  }

  String _getQuotePreview() {
    if (!_hasBoundNote) return '';
    final content = StringUtils.removeObjectReplacementChar(
      widget.quote!.content,
    );
    return content.length <= 100 ? content : '${content.substring(0, 100)}...';
  }

  void _addWelcomeMessage() {
    if (!mounted) return;
    final l10n = AppLocalizations.of(context);

    // 调用方给了现成的开场白（每日提示、周期洞察）：直接用它开场，
    // 并且连同来源与时间范围一起落库——后续跨模型对话或长对话裁剪后，
    // 模型依然清楚「这段 / 这条」指哪一段洞察及对应的日期区间。
    final opening = widget.openingMessage?.trim();
    if (opening != null && opening.isNotEmpty) {
      final effectiveSource = widget.openingSource ??
          ((widget.insightPeriod != null || widget.insightDate != null)
              ? ThoughterOpeningSource.periodicInsight
              : ThoughterOpeningSource.dailyPrompt);
      final openingMeta = <String, dynamic>{
        'type': 'opening_context',
        'source': effectiveSource.storageValue,
      };
      if (effectiveSource == ThoughterOpeningSource.periodicInsight) {
        openingMeta['period'] = _insightPeriod;
        openingMeta['periodLabel'] = ReportPeriodLabels.label(
          l10n,
          _insightPeriod,
          _insightDate,
        );
        final range = ReportPeriodUtils.dateRange(_insightPeriod, _insightDate);
        if (range != null) {
          openingMeta['rangeStart'] = _formatOpeningIsoDate(range.start);
          openingMeta['rangeEnd'] = _formatOpeningIsoDate(range.end);
        }
      }
      _appendMessage(
        app_chat.ChatMessage(
          id: _uuid.v4(),
          content: opening,
          isUser: false,
          role: 'assistant',
          timestamp: DateTime.now(),
          metaJson: jsonEncode(openingMeta),
        ),
        persist: true,
      );
      return;
    }

    // 绑定笔记模式：显示笔记欢迎信息
    if (_hasBoundNote) {
      final welcomeContent = l10n.aiAssistantWelcome;
      final welcomeMsg = app_chat.ChatMessage(
        id: _uuid.v4(),
        content: welcomeContent,
        isUser: false,
        role: 'system',
        timestamp: DateTime.now(),
        includedInContext: false,
      );
      _appendMessage(welcomeMsg, persist: false);
      return;
    }

    // Explore 模式：如果有显式总结，显示总结；否则直接生成动态洞察（不显示"输入问题"提示）
    if (widget.exploreGuideSummary?.trim().isNotEmpty == true) {
      final summary = _extractExploreInsightSummary(
        widget.exploreGuideSummary!,
        l10n,
      );
      if (summary.isEmpty) {
        return;
      }
      final welcomeContent = l10n.aiAssistantExploreWelcome(summary);
      final welcomeMsg = app_chat.ChatMessage(
        id: _uuid.v4(),
        content: welcomeContent,
        isUser: false,
        role: 'system',
        timestamp: DateTime.now(),
        includedInContext: false,
      );
      _appendMessage(welcomeMsg, persist: false);
    } else if (_entrySource == ThoughterEntrySource.explore &&
        widget.initialQuestion?.trim().isNotEmpty != true) {
      // 无显式总结时，跳过"输入问题"提示，直接生成动态洞察。
      // 但调用方已经替用户问出第一句（「总结本周」这类）时不显示：
      // 这段是 buildLocalReportInsight 现拼的统计文案，既不进模型上下文，
      // 又会抢在用户的问题前面冒出来，等于答非所问。
      _generateAndShowDynamicInsight();
    }
  }

  String _extractExploreInsightSummary(
    String rawSummary,
    AppLocalizations l10n,
  ) {
    final statisticPrefixes = <String>[
      l10n.noteCount,
      l10n.totalWordCount,
      l10n.activeDays,
      l10n.commonPeriod,
      l10n.commonWeather,
      l10n.commonTag,
    ];
    return rawSummary
        .split('\n')
        .map((line) => line.trim())
        .where(
          (line) =>
              line.isNotEmpty &&
              !statisticPrefixes.any(
                (prefix) =>
                    line.startsWith('$prefix:') || line.startsWith('$prefix：'),
              ),
        )
        .join('\n');
  }

  /// Generate and display a dynamic insight based on current data
  /// 复用报告页小灯泡的 buildLocalReportInsight 逻辑
  Future<void> _generateAndShowDynamicInsight() async {
    final databaseService = _tryGetDatabaseService();
    if (databaseService == null) return;

    try {
      // 这条开场洞察打的是哪一段时间的标签，统计口径就得真是那一段。
      //
      // 原来是 getUserQuotes() 不带参数——而它的默认 limit 是 10，所以拿到的
      // 既不是全量也不是本周，是「最近 10 条」，却按这 10 条去算 activeDays /
      // noteCount / totalWords 再标上「本周」。周期由入口决定
      // （[_insightPeriod] / [_insightDate]）。
      //
      // 用 getQuotesForPeriod 而不是带 limit 的 getUserQuotes：它不分页，
      // 且只取周期报告需要的那几列。之前那版写死 limit: 500，注释理由是
      // 「一周不可能有这么多条」——而这条路径现在可以是月、可以是年，
      // 一年上千条很正常，统计会被悄悄削掉一截却仍标着「本年」，正是这个
      // 改动要消灭的那类错位。
      //
      // 后面再按创建时间过滤一次：这个查询为了统计「本期被点心的旧笔记」，
      // 会把 last_modified 落在范围内的旧笔记也带回来，而这里要的是
      // 「这段时间写了什么」。与探索页同一套（见 _filterQuotesByPeriod）。
      final range = ReportPeriodUtils.dateRange(_insightPeriod, _insightDate);
      if (range == null) return;
      final quotes = ReportPeriodUtils.filterByCreatedPeriod(
        await databaseService.getQuotesForPeriod(range.start, range.end),
        selectedPeriod: _insightPeriod,
        selectedDate: _insightDate,
      );
      if (!mounted) return;
      // 这段时间一条都没有，也要有一句开场白。
      //
      // 原来是直接 return——翻开一个空周期，Thoughter 一言不发。空白本身
      // 就是这一刻要说的事，只是不能拿统计模板去凑（那会拼出一句全是「—」
      // 的洞察），所以走的是不吃统计的空周期文案。
      if (quotes.isEmpty) {
        await _showEmptyPeriodOpening(databaseService, range);
        return;
      }

      final noteCount = quotes.length;
      var totalWords = 0;
      final activeDayKeys = <String>{};
      final periodCounts = <String, int>{};
      final weatherCounts = <String, int>{};
      final tagCounts = <String, int>{};
      for (final q in quotes) {
        totalWords += q.content.length;
        activeDayKeys.add(q.date.substring(0, 10));

        final period = q.dayPeriod;
        if (period != null && period.isNotEmpty) {
          periodCounts[period] = (periodCounts[period] ?? 0) + 1;
        }

        final weather = q.weather;
        if (weather != null && weather.isNotEmpty) {
          weatherCounts[weather] = (weatherCounts[weather] ?? 0) + 1;
        }

        for (final tagId in q.tagIds) {
          tagCounts[tagId] = (tagCounts[tagId] ?? 0) + 1;
        }
      }

      final topPeriod = periodCounts.entries.isNotEmpty
          ? periodCounts.entries
              .reduce((a, b) => a.value >= b.value ? a : b)
              .key
          : null;

      final topWeather = weatherCounts.entries.isNotEmpty
          ? weatherCounts.entries
              .reduce((a, b) => a.value >= b.value ? a : b)
              .key
          : null;

      // 最常用标签（解析为名称）
      String? topTag;
      if (tagCounts.isNotEmpty) {
        final topTagId =
            tagCounts.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
        final cat = await databaseService.getTagById(topTagId);
        topTag = cat?.name;
      }

      if (!mounted) return;

      final l10n = AppLocalizations.of(context);
      // 这里传 key，不要先本地化：formatLocalReportInsight 自己按
      // SettingsService.localeCode 选模板语言并翻译时段/天气。抢先用界面
      // l10n 翻一遍，界面语言和语言偏好不一致时标签会和模板语言对不上。
      final insightText = _aiService.buildLocalReportInsight(
        periodLabel: ReportPeriodLabels.label(
          l10n,
          _insightPeriod,
          _insightDate,
        ),
        mostTimePeriod: topPeriod,
        mostWeather: topWeather,
        topTag: topTag,
        activeDays: activeDayKeys.length,
        noteCount: noteCount,
        totalWordCount: totalWords,
      );

      if (insightText.isEmpty) return;

      final insightMsg = app_chat.ChatMessage(
        id: _uuid.v4(),
        content: insightText,
        isUser: false,
        role: 'system',
        timestamp: DateTime.now(),
        includedInContext: false,
      );
      _appendMessage(insightMsg, persist: false);
    } catch (e) {
      AppLogger.d('Failed to generate dynamic insight: $e');
    }
  }

  /// 所选周期一条笔记都没有时的开场白。
  ///
  /// 用本地模板而不是流式调 AI：这是页面刚打开时的一句引子，不是用户点了
  /// 「生成洞察」——为一句话先转两秒圈，比直接说出来更打断人。用户真想要
  /// AI 写的那句，点洞察工作流即可（见 `_runInsightsWorkflow`）。
  Future<void> _showEmptyPeriodOpening(
    DatabaseService databaseService,
    ({DateTime start, DateTime end}) range,
  ) async {
    // "上一次落笔多久前"：只有最近那条确实早于这个周期时才提得上。用户翻到
    // 一个更早的空周期时，最近那条可能在它之后，说"距上次 N 天"就是错的。
    DateTime? lastNoteDate;
    var everWroteAnything = false;
    try {
      final recent = await databaseService.getUserQuotes(limit: 1);
      if (recent.isNotEmpty) {
        everWroteAnything = true;
        lastNoteDate = DateTime.tryParse(recent.first.date);
      }
    } catch (e) {
      AppLogger.d('Failed to look up last note for empty opening: $e');
    }
    if (!mounted) return;

    final daysSinceLastNote = emptyPeriodGapDays(
      lastNoteDate: lastNoteDate,
      range: range,
      period: _insightPeriod,
      date: _insightDate,
    );

    final l10n = AppLocalizations.of(context);
    final text = _aiService.buildLocalEmptyPeriodInsight(
      periodLabel: ReportPeriodLabels.label(l10n, _insightPeriod, _insightDate),
      daysSinceLastNote: daysSinceLastNote,
      everWroteAnything: everWroteAnything,
    );
    if (text.isEmpty) return;

    _appendMessage(
      app_chat.ChatMessage(
        id: _uuid.v4(),
        content: text,
        isUser: false,
        role: 'system',
        timestamp: DateTime.now(),
        includedInContext: false,
      ),
      persist: false,
    );
  }

  Future<void> _startNewChat() async {
    try {
      _agentRequestGeneration++;
      // Cancel any ongoing stream and Agent session before starting new chat
      _cancelPendingAskUser();
      _agentService?.setAskUserHandler(null);
      _agentService?.requestStop();
      _streamSubscription?.cancel();
      _streamSubscription = null;
      _agentEventSubscription?.cancel();
      _agentEventSubscription = null;
      _cancelStreamUpdate();
      _cancelToolProgressUpdate();
      _isLoading = false;
      _agentStatusDismissTimer?.cancel();

      // 走之前先把上一段收拾掉：一直没说过话的会话不该留在历史里。
      _cleanupEmptySession();
      // 上一段挂起的开场白跟着那个会话一起作废，留着会补写进新会话，
      // 变成开头两句一模一样的问候。
      _pendingPersistMessages.clear();
      _messageNoteActions.clear();
      // 有正在读库的历史会话就让它作废，否则它晚一步返回会把刚清空的
      // 对话区又填回去。
      _sessionLoadGeneration++;

      _setState(() {
        _messages.clear();
      });
      // 这里原来直接建会话——于是"点一下新建对话"本身就往历史里写了一条空
      // 记录，用户只是想开个新话题、结果还没开口就已经被记了一笔。
      // 改成跟入口那条路一样留 null，等首条用户消息发出去时由
      // _ensureSessionCreated 顺手建；开场白先挂起，建完按原顺序补写。
      _currentSessionId = null;
      _messagesSessionId = null;
      _addWelcomeMessage();
    } catch (e, stack) {
      AppLogger.e(
        'Failed to start a new chat session',
        error: e,
        stackTrace: stack,
      );
    }
  }

  void _showSessionHistory() {
    _dropInputFocus();
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (ctx) => SessionHistoryPage(
          noteId: _boundNoteId ?? '',
          currentSessionId: _currentSessionId,
          chatSessionService: _chatSessionService,
          onSelect: (id) {
            Navigator.of(ctx).pop();
            _loadSession(id);
          },
          onDelete: (id) async {
            await _chatSessionService.deleteSession(id);
            if (!mounted || !ctx.mounted) return;
            if (id == _currentSessionId) {
              Navigator.of(ctx).pop();
              await _startNewChat();
            }
          },
          onBatchDelete: (ids) async {
            await _chatSessionService.deleteSessions(ids);
            if (!mounted || !ctx.mounted) return;
            if (_currentSessionId != null && ids.contains(_currentSessionId)) {
              Navigator.of(ctx).pop();
              await _startNewChat();
            }
          },
          onNewChat: () {
            Navigator.of(ctx).pop();
            _startNewChat();
          },
        ),
      ),
    );
  }

  String _formatOpeningIsoDate(DateTime date) {
    final year = date.year.toString().padLeft(4, '0');
    final month = date.month.toString().padLeft(2, '0');
    final day = date.day.toString().padLeft(2, '0');
    return '$year-$month-$day';
  }

  DatabaseService? _tryGetDatabaseService() {
    try {
      return context.read<DatabaseService>();
    } on ProviderNotFoundException {
      return null;
    }
  }
}
