part of '../thoughter_page.dart';

extension _ThoughterAgent on _ThoughterPageState {
  Future<void> _askAgent(
    String text, {
    ThoughterNoteAction? noteAction,
  }) async {
    final agentService = _agentService;
    if (agentService == null) {
      _finishLoading();
      return;
    }

    final l10n = AppLocalizations.of(context);
    final requestGeneration = ++_agentRequestGeneration;
    final agentSessionGeneration = _sessionLoadGeneration;
    final agentInitialSessionId = _currentSessionId;
    StreamSubscription<AgentEvent>? eventSubscription;

    // 带元数据的消息（工具轨迹、提案卡片）以前被整条排除，导致 agent 完全
    // 不知道自己上一轮查过什么、提过什么——这里改成压缩后纳入上下文。
    var history = AgentHistoryBuilder.build(_messages);

    if (history.isNotEmpty &&
        history.last.isUser &&
        history.last.content == text) {
      history = history.sublist(0, history.length - 1);
    }

    final adoptionNotice = _buildProposalAdoptionNotice();
    if (adoptionNotice != null) {
      history = [...history, adoptionNotice];
    }

    _setState(() {
      _isLoading = true;
    });
    _scrollToBottom();

    String? toolProgressMsgId;
    final toolItems = <ToolProgressItem>[];
    String? streamingMsgId;
    var streamingText = '';
    String? toolThinkingText;
    String? turnModelLabel;
    var toolProgressInProgress = false;
    var reachedMaxRounds = false;

    void ensureToolProgressMessage() {
      if (toolProgressMsgId != null) return;
      toolProgressMsgId = const Uuid().v4();
      toolProgressInProgress = true;
      final initialModelLabel =
          (turnModelLabel ?? agentService.lastUsedModelLabel ?? '').trim();
      if (initialModelLabel.isNotEmpty) {
        turnModelLabel = initialModelLabel;
      }
      final msg = app_chat.ChatMessage(
        id: toolProgressMsgId!,
        role: 'assistant',
        isUser: false,
        content: '',
        timestamp: DateTime.now(),
        // 渲染时 inProgress = isLoading && meta.inProgress，两个标志缺一不可。
        // 漏掉这个的话，面板建出来的头 50ms（第一次节流更新之前）是静止的，
        // 明明已经在思考了却显示成一条已完成的记录。
        isLoading: true,
        metaJson: jsonEncode({
          'type': 'tool_progress',
          'items': [],
          'inProgress': true,
          'thinkingText': toolThinkingText ?? '',
          'modelLabel': turnModelLabel ?? '',
        }),
      );
      _setState(() => _messages.add(msg));
      _scrollToBottom();
    }

    void finalizeNarrationMessage(String messageId, String content) {
      _setState(() {
        final index =
            _messages.indexWhere((message) => message.id == messageId);
        if (index == -1) return;
        final finalized = _messages[index].copyWith(
          content: content,
          isLoading: false,
        );
        _messages[index] = finalized;
        final sessionId = agentInitialSessionId ??
            (agentSessionGeneration == _sessionLoadGeneration
                ? _currentSessionId
                : null);
        if (sessionId != null) {
          unawaited(
            _persistMessageSafely(
              finalized,
              preferredSessionId: sessionId,
              originGeneration: agentSessionGeneration,
            ),
          );
        }
      });
      _scrollToBottom();
    }

    /// 出错时保留已输出内容并标记为失败状态；完全没有内容时才移除空气泡。
    void markStreamingMessageFailed(String messageId, String content) {
      _setState(() {
        final index =
            _messages.indexWhere((message) => message.id == messageId);
        if (index == -1) return;
        final resolvedContent =
            content.isNotEmpty ? content : _messages[index].content;
        if (resolvedContent.trim().isEmpty) {
          _messages.removeAt(index);
          return;
        }
        final failed = _messages[index].copyWith(
          content: resolvedContent,
          isLoading: false,
          state: app_chat.MessageState.error,
        );
        _messages[index] = failed;
        final sessionId = agentInitialSessionId ??
            (agentSessionGeneration == _sessionLoadGeneration
                ? _currentSessionId
                : null);
        if (sessionId != null) {
          unawaited(
            _persistMessageSafely(
              failed,
              preferredSessionId: sessionId,
              originGeneration: agentSessionGeneration,
            ),
          );
        }
      });
    }

    try {
      final previousSubscription = _agentEventSubscription;
      await previousSubscription?.cancel();
      if (!mounted || requestGeneration != _agentRequestGeneration) {
        return;
      }
      eventSubscription = agentService.events.listen((event) {
        if (!mounted || requestGeneration != _agentRequestGeneration) return;
        switch (event) {
          case AgentThinkingEvent():
            streamingText = '';
          case AgentModelSelectedEvent():
            if (event.modelLabel.trim().isNotEmpty) {
              turnModelLabel = event.modelLabel.trim();
            }
            if (toolProgressMsgId != null) {
              _scheduleToolProgressUpdate(
                toolProgressMsgId!,
                toolItems,
                inProgress: toolProgressInProgress,
                thinkingText: toolThinkingText,
                modelLabel: turnModelLabel,
                preferredSessionId: agentInitialSessionId,
                originGeneration: agentSessionGeneration,
              );
            }
          case AgentReasoningDeltaEvent():
            ensureToolProgressMessage();
            toolProgressInProgress = true;
            // 已经调过工具的话，这段思考是"查完之后又想的"，挂到那枚工具下面。
            // 全部并进开头那一坨的话，抽屉里会读成模型动手之前就知道了结果。
            if (toolItems.isEmpty) {
              toolThinkingText = '${toolThinkingText ?? ''}${event.delta}';
            } else {
              final last = toolItems.last;
              toolItems[toolItems.length - 1] = last.copyWith(
                thinkingText: '${last.thinkingText ?? ''}${event.delta}',
              );
            }
            _scheduleToolProgressUpdate(
              toolProgressMsgId!,
              toolItems,
              inProgress: true,
              thinkingText: toolThinkingText,
              modelLabel: turnModelLabel,
              preferredSessionId: agentInitialSessionId,
              originGeneration: agentSessionGeneration,
            );
          case AgentTextDeltaEvent():
            if (toolProgressMsgId != null && toolProgressInProgress) {
              toolProgressInProgress = false;
              _updateToolProgressMessage(
                toolProgressMsgId!,
                toolItems,
                inProgress: false,
                thinkingText: toolThinkingText,
                modelLabel: turnModelLabel,
                preferredSessionId: agentInitialSessionId,
                originGeneration: agentSessionGeneration,
              );
            }
            if (streamingMsgId == null) {
              streamingMsgId = _uuid.v4();
              _setState(() {
                _messages.add(app_chat.ChatMessage(
                  id: streamingMsgId!,
                  role: 'assistant',
                  isUser: false,
                  content: '',
                  timestamp: DateTime.now(),
                  isLoading: true,
                ));
              });
            }
            streamingText += event.delta;
            _scheduleStreamUpdate(
              streamingMsgId!,
              streamingText,
              isLoading: true,
            );

          case AgentToolCallStartEvent():
            if (streamingMsgId != null) {
              _flushStreamUpdate();
              _cancelStreamUpdate();
              final pendingId = streamingMsgId!;
              finalizeNarrationMessage(pendingId, streamingText);
              streamingMsgId = null;
              streamingText = '';
            }
            ensureToolProgressMessage();
            toolProgressInProgress = true;

            final newItem = ToolProgressItem(
              toolCallId: event.toolCallId,
              toolName: _formatToolLabel(
                l10n,
                event.toolName,
                event.arguments,
              ),
              status: ToolProgressStatus.running,
              description: _formatToolArgs(
                l10n,
                event.toolName,
                event.arguments,
              ),
            );
            toolItems.add(newItem);
            _updateToolProgressMessage(
              toolProgressMsgId!,
              toolItems,
              inProgress: true,
              thinkingText: toolThinkingText,
              modelLabel: turnModelLabel,
              preferredSessionId: agentInitialSessionId,
              originGeneration: agentSessionGeneration,
            );

          case AgentToolCallResultEvent():
            final idx = toolItems.indexWhere(
              (i) => i.toolCallId == event.toolCallId,
            );
            if (idx != -1) {
              toolItems[idx] = toolItems[idx].copyWith(
                status: event.isError
                    ? ToolProgressStatus.failed
                    : ToolProgressStatus.completed,
                result: _formatToolResultSummary(
                  l10n,
                  event.toolName,
                  event.result,
                  isError: event.isError,
                ),
              );
              toolProgressInProgress = toolItems.any(
                (item) => item.status == ToolProgressStatus.running,
              );
              _updateToolProgressMessage(
                toolProgressMsgId!,
                toolItems,
                inProgress: toolProgressInProgress,
                thinkingText: toolThinkingText,
                modelLabel: turnModelLabel,
                preferredSessionId: agentInitialSessionId,
                originGeneration: agentSessionGeneration,
              );
            }

          case AgentResponseEvent():
            reachedMaxRounds = event.reachedMaxRounds;
            if ((event.modelLabel ?? '').trim().isNotEmpty) {
              turnModelLabel = event.modelLabel!.trim();
            }
            if (streamingMsgId != null) {
              _flushStreamUpdate();
              _cancelStreamUpdate();
            }
            if (toolProgressMsgId != null) {
              toolProgressInProgress = false;
              _updateToolProgressMessage(
                toolProgressMsgId!,
                toolItems,
                inProgress: false,
                thinkingText: toolThinkingText,
                modelLabel: turnModelLabel,
                preferredSessionId: agentInitialSessionId,
                originGeneration: agentSessionGeneration,
              );
            }

          case AgentErrorEvent():
            if (streamingMsgId != null) {
              // 保留已经流式输出的正文，只在消息上标记错误状态，
              // 避免用户看到内容凭空消失（历史 bug：整段 removeWhere）。
              _flushStreamUpdate();
              _cancelStreamUpdate();
              markStreamingMessageFailed(streamingMsgId!, streamingText);
              streamingMsgId = null;
              streamingText = '';
            }
            if (toolProgressMsgId != null) {
              toolProgressInProgress = false;
              _updateToolProgressMessage(
                toolProgressMsgId!,
                toolItems,
                inProgress: false,
                thinkingText: toolThinkingText,
                modelLabel: turnModelLabel,
                preferredSessionId: agentInitialSessionId,
                originGeneration: agentSessionGeneration,
              );
            }
        }
      });
      _agentEventSubscription = eventSubscription;

      agentService.setAskUserHandler((request) async {
        if (!mounted || requestGeneration != _agentRequestGeneration) {
          return AskUserResponse.cancelled();
        }
        // 新提问顶掉旧提问时，先把旧卡片显式标为已取消并持久化，
        // 避免旧 completer 被直接覆盖后悬置、旧卡片只靠派生状态兜底。
        _cancelPendingAskUser();
        final completer = Completer<AskUserResponse>();
        _pendingAskUserCompleter = completer;

        final msgId = _uuid.v4();
        final capturedAskSessionId = agentInitialSessionId ??
            (agentSessionGeneration == _sessionLoadGeneration
                ? _currentSessionId
                : null);
        _pendingAskUserMessageId = msgId;
        _pendingAskUserSessionId = capturedAskSessionId;
        _pendingAskUserGeneration = agentSessionGeneration;

        final askMsg = app_chat.ChatMessage(
          id: msgId,
          role: 'assistant',
          isUser: false,
          content: request.questions.map((item) => item.question).join('\n'),
          timestamp: DateTime.now(),
          metaJson: jsonEncode({
            'type': 'ask_user',
            'toolCallId': request.toolCallId,
            // 单问题兼容字段：历史卡片与旧测试仍读取顶层 question/options。
            'question': request.question,
            'header': request.header,
            'options': request.options,
            'multiSelect': request.multiSelect,
            'questions': [
              for (final item in request.questions)
                {
                  'question': item.question,
                  'header': item.header,
                  'options': [
                    for (final option in item.options) option.toJson()
                  ],
                  'multiSelect': item.multiSelect,
                  'selectedOptions': <String>[],
                  'customText': null,
                },
            ],
            'isCompleted': false,
            'isCancelled': false,
            'selectedOptions': <String>[],
            'customText': null,
          }),
        );

        _pendingAskUserMessage = askMsg;
        _pendingAskUserInitialPersistFuture = _appendMessage(
          askMsg,
          persist: true,
          preferredSessionId: capturedAskSessionId,
          originGeneration: agentSessionGeneration,
        );
        _scrollToBottom();

        return completer.future;
      });

      final revisionInspection = _hasBoundNote
          ? ProposeNoteEditTool.inspectRevisionForQuote(widget.quote!)
          : null;
      final response = await agentService.runAgent(
        userMessage: text,
        history: history,
        noteContext: _hasBoundNote
            ? AgentNoteContext(
                noteId: _boundNoteId,
                content: widget.quote!.content,
                documentKind: ProposeNoteEditTool.kindForQuote(widget.quote!),
                documentRevision: revisionInspection!.revision,
                documentRevisionUnavailableReason:
                    revisionInspection.unavailableReason,
              )
            : null,
        noteAction: noteAction,
      );
      final resolvedTurnModel =
          (response.modelLabel ?? agentService.lastUsedModelLabel)?.trim();
      if (resolvedTurnModel != null && resolvedTurnModel.isNotEmpty) {
        turnModelLabel = resolvedTurnModel;
      }

      await eventSubscription.cancel();
      if (identical(_agentEventSubscription, eventSubscription)) {
        _agentEventSubscription = null;
      }

      if (!mounted || requestGeneration != _agentRequestGeneration) return;

      final parsed = _parseAgentSmartResult(response, l10n);

      if (parsed.displayText.isNotEmpty) {
        if (streamingMsgId != null) {
          final idx = _messages.indexWhere((m) => m.id == streamingMsgId);
          if (idx != -1) {
            _updateMessage(
              streamingMsgId!,
              parsed.displayText,
              isLoading: false,
              preferredSessionId: agentInitialSessionId,
              originGeneration: agentSessionGeneration,
            );
          } else {
            _appendMessage(
              app_chat.ChatMessage(
                id: _uuid.v4(),
                role: 'assistant',
                isUser: false,
                content: parsed.displayText,
                timestamp: DateTime.now(),
              ),
              persist: true,
              preferredSessionId: agentInitialSessionId,
              originGeneration: agentSessionGeneration,
            );
          }
        } else {
          _appendMessage(
            app_chat.ChatMessage(
              id: _uuid.v4(),
              role: 'assistant',
              isUser: false,
              content: parsed.displayText,
              timestamp: DateTime.now(),
            ),
            persist: true,
            preferredSessionId: agentInitialSessionId,
            originGeneration: agentSessionGeneration,
          );
        }
      } else if (streamingMsgId != null) {
        if (streamingText.trim().isNotEmpty) {
          // 被停止等情况下没有最终文本时，保留已经流式输出的内容
          finalizeNarrationMessage(streamingMsgId!, streamingText);
        } else {
          _setState(() {
            _messages.removeWhere((m) => m.id == streamingMsgId);
          });
        }
      }

      // 达到轮次上限时给用户可见提示，避免结论看起来"莫名其妙地停了"。
      if (reachedMaxRounds || response.reachedMaxRounds) {
        _appendMessage(
          app_chat.ChatMessage(
            id: _uuid.v4(),
            content: l10n.agentReachedMaxRounds,
            isUser: false,
            role: 'system',
            timestamp: DateTime.now(),
            includedInContext: false,
          ),
          persist: false,
        );
      }

      if (parsed.smartResult != null) {
        final artifact = parsed.smartResult!.artifact;

        if (!mounted || requestGeneration != _agentRequestGeneration) {
          return;
        }

        final cardMsg = app_chat.ChatMessage(
          id: _uuid.v4(),
          role: 'assistant',
          isUser: false,
          content: '',
          timestamp: DateTime.now(),
          metaJson: jsonEncode({
            'type': NoteProposalArtifact.typeName,
            if (artifact != null) 'artifact': artifact.toJson(),
          }),
        );
        _setState(() => _messages.add(cardMsg));
        await _persistMessageSafely(
          cardMsg,
          preferredSessionId: agentInitialSessionId ??
              (agentSessionGeneration == _sessionLoadGeneration
                  ? _currentSessionId
                  : null),
          originGeneration: agentSessionGeneration,
          surfaceError: true,
        );
      }

      _scrollToBottom(bypassThrottle: true);
    } catch (e, stack) {
      logError(
        'ThoughterPage Agent request failed',
        error: e is AgentRequestException ? e.failureType : e.runtimeType,
        stackTrace: stack,
      );
      if (!mounted || requestGeneration != _agentRequestGeneration) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(_agentErrorMessage(l10n, e))),
      );
    } finally {
      await eventSubscription?.cancel();
      if (identical(_agentEventSubscription, eventSubscription)) {
        _agentEventSubscription = null;
      }
      if (mounted && requestGeneration == _agentRequestGeneration) {
        agentService.setAskUserHandler(null);
        _cancelPendingAskUser();
        _cancelStreamUpdate();
        _cancelToolProgressUpdate();
        if (toolProgressMsgId != null) {
          toolProgressInProgress = false;
          final fallbackModelLabel =
              (turnModelLabel ?? agentService.lastUsedModelLabel)?.trim();
          if (fallbackModelLabel != null && fallbackModelLabel.isNotEmpty) {
            turnModelLabel = fallbackModelLabel;
          }
          _updateToolProgressMessage(
            toolProgressMsgId!,
            toolItems,
            inProgress: false,
            thinkingText: toolThinkingText,
            modelLabel: turnModelLabel,
            preferredSessionId: agentInitialSessionId,
            originGeneration: agentSessionGeneration,
          );
        }
        _finishLoading();
      }
    }
  }

  String _agentErrorMessage(AppLocalizations l10n, Object error) {
    if (error is! AgentRequestException) {
      return l10n.agentErrorGeneric;
    }

    return switch (error.failureType) {
      AgentFailureType.noProvider => l10n.agentErrorNoProvider,
      AgentFailureType.missingApiKey =>
        l10n.agentErrorMissingApiKey(error.providerName ?? ''),
      AgentFailureType.unsupportedProvider =>
        l10n.agentErrorUnsupportedProvider,
      AgentFailureType.timeout => l10n.agentErrorTimeout,
      AgentFailureType.cancelled => l10n.agentErrorCancelled,
      AgentFailureType.toolExecutionFailed ||
      AgentFailureType.unknown =>
        l10n.agentErrorGeneric,
    };
  }

  void _updateToolProgressMessage(
    String msgId,
    List<ToolProgressItem> items, {
    required bool inProgress,
    String? thinkingText,
    String? modelLabel,
    String? preferredSessionId,
    int? originGeneration,
  }) {
    // 思考增量走的是 50ms 节流，工具开始/结束和「已经开始回答了」走的是直接写。
    // 不作废队列里那条旧的思考快照，它会在直接写之后才落地，把 inProgress 顶回
    // true——现象就是思考早就结束了，转圈却一直转到整段回答生成完。
    _cancelToolProgressUpdate();
    _setState(() {
      final idx = _messages.indexWhere((m) => m.id == msgId);
      if (idx == -1) return;
      final existingModelLabel =
          (_messages[idx].parsedMeta?['modelLabel'] as String?)?.trim() ?? '';
      final resolvedModelLabel =
          (modelLabel != null && modelLabel.trim().isNotEmpty)
              ? modelLabel.trim()
              : existingModelLabel;
      final updatedMsg = _messages[idx].copyWith(
        isLoading: inProgress,
        metaJson: jsonEncode(<String, dynamic>{
          'type': 'tool_progress',
          'items': items
              .map((i) => {
                    'toolCallId': i.toolCallId ?? '',
                    'toolName': i.toolName,
                    'description': i.description ?? '',
                    'status': i.status.name,
                    'result': i.result ?? '',
                    'narrationText': i.narrationText ?? '',
                    'thinkingText': i.thinkingText ?? '',
                  })
              .toList(),
          'inProgress': inProgress,
          'thinkingText': thinkingText ?? '',
          'modelLabel': resolvedModelLabel,
        }),
      );
      _messages[idx] = updatedMsg;

      // 保存到数据库（完成时持久化最终状态）
      final effectiveGeneration = originGeneration ?? _sessionLoadGeneration;
      final sessionId = preferredSessionId ??
          (effectiveGeneration == _sessionLoadGeneration
              ? _currentSessionId
              : null);
      if (!inProgress && sessionId != null) {
        unawaited(
          _persistMessageSafely(
            updatedMsg,
            preferredSessionId: sessionId,
            originGeneration: effectiveGeneration,
          ),
        );
      }
    });
    _scrollToBottom();
  }

  /// 格式化工具参数为简短摘要
  String _formatToolLabel(
    AppLocalizations l10n,
    String toolName,
    Map<String, Object?> args,
  ) {
    final query = _displayQuery(args['query']);
    return switch (toolName) {
      'explore_notes' || 'search_notes' => query.isEmpty
          ? l10n.agentReviewingRecentNotes
          : l10n.agentSearchingNotesForQuery(query),
      'get_tags' => l10n.agentCollectingTags,
      'get_note_detail' => l10n.agentReadingNoteDetail,
      'get_location_weather' => l10n.agentCheckingLocationWeather,
      'propose_note_create' ||
      'propose_new_note' =>
        l10n.agentPreparingNewNoteSuggestion,
      'propose_note_edit' ||
      'propose_edit' ||
      'propose_rich_edit' =>
        l10n.agentPreparingEditSuggestion,
      'remember' => l10n.agentSavingMemory,
      'recall' => query.isEmpty
          ? l10n.agentRecallingMemory
          : l10n.agentRecallingMemoryForQuery(query),
      'web_search' => query.isEmpty
          ? l10n.agentWebSearching
          : l10n.agentSearchingWebForQuery(query),
      'web_fetch' => l10n.agentReadingWebPage,
      'ask_user' => l10n.agentAskingUser,
      _ => l10n.agentToolCall(toolName),
    };
  }

  String _formatToolArgs(
    AppLocalizations l10n,
    String toolName,
    Map<String, Object?> args,
  ) {
    if (toolName == 'ask_user') {
      return args['question']?.toString() ?? '';
    }
    if ((toolName == 'explore_notes' || toolName == 'search_notes') &&
        args.containsKey('query')) {
      return '';
    }
    if (toolName == 'get_tags') {
      return '';
    }
    if (toolName == 'get_note_detail') {
      return '';
    }
    if (toolName == 'get_location_weather') {
      return '';
    }
    if (toolName == 'propose_note_create' || toolName == 'propose_new_note') {
      return args['title']?.toString() ?? '';
    }
    if (toolName == 'propose_note_edit' ||
        toolName == 'propose_edit' ||
        toolName == 'propose_rich_edit') {
      return args['user_instruction']?.toString() ?? '';
    }
    if (toolName == 'remember') {
      return args['content']?.toString() ?? args['directive']?.toString() ?? '';
    }
    if (toolName == 'recall' && args.containsKey('query')) {
      return '';
    }
    if (toolName == 'web_search' && args.containsKey('query')) {
      return '';
    }
    if (toolName == 'web_fetch' && args.containsKey('url')) {
      return args['url'].toString();
    }
    if (args.isEmpty) return '';
    return args.toString();
  }

  String _displayQuery(Object? rawQuery) {
    final query = rawQuery?.toString().trim() ?? '';
    if (query.isEmpty || query.length > 12 || query.contains('\n')) {
      return '';
    }
    return query;
  }

  String _formatToolResultSummary(
    AppLocalizations l10n,
    String toolName,
    String result, {
    required bool isError,
  }) {
    if (isError) {
      return l10n.agentToolStepDidNotFinish;
    }

    final trimmed = result.trim();
    if (trimmed.isEmpty) {
      return l10n.agentToolStepFinished;
    }

    return switch (toolName) {
      'explore_notes' ||
      'search_notes' =>
        _summarizeNoteSearchResult(l10n, trimmed),
      'get_tags' => _summarizeTagResult(l10n, trimmed),
      'get_note_detail' => _summarizeGetNoteDetailResult(l10n, trimmed),
      'get_location_weather' => _summarizeLocationWeatherResult(l10n, trimmed),
      'web_search' => _summarizeWebSearchResult(l10n, trimmed),
      'web_fetch' => _summarizeWebFetchResult(l10n, trimmed),
      'propose_note_create' ||
      'propose_new_note' ||
      'propose_note_edit' ||
      'propose_edit' ||
      'propose_rich_edit' =>
        l10n.agentPreparedSuggestionCard,
      'remember' => _summarizeRememberResult(l10n, trimmed),
      'recall' => _summarizeRecallResult(l10n, trimmed),
      'ask_user' => trimmed,
      _ => l10n.agentToolStepFinished,
    };
  }

  String _summarizeGetNoteDetailResult(AppLocalizations l10n, String result) {
    final payload = _tryParseJsonMap(result);
    if (payload == null) {
      return l10n.agentToolStepFinished;
    }
    var content = payload['content']?.toString() ?? '';
    content = content.replaceAll(RegExp(r'^<note[^>]*>', multiLine: true), '');
    content = content.replaceAll(RegExp(r'</note>$', multiLine: true), '');
    final snippet = content.trim().replaceAll('\n', ' ');
    final cleanSnippet =
        snippet.length > 15 ? '${snippet.substring(0, 15)}...' : snippet;
    return l10n.agentReadNoteDetailSummary(
        cleanSnippet.isNotEmpty ? cleanSnippet : l10n.unknown);
  }

  String _summarizeRememberResult(AppLocalizations l10n, String result) {
    final payload = _tryParseJsonMap(result);
    if (payload != null && payload['action'] == 'delete') {
      return l10n.agentMemoryDeleted;
    }
    return l10n.agentMemorySaved;
  }

  String _summarizeRecallResult(AppLocalizations l10n, String result) {
    final payload = _tryParseJsonMap(result);
    if (payload == null) {
      return l10n.agentToolStepFinished;
    }
    final facts = payload['facts'] as List<dynamic>? ?? const [];
    final profile = payload['profile'] as List<dynamic>? ?? const [];
    if (facts.isNotEmpty) {
      return l10n.agentRecalledFacts(facts.length);
    }
    if (profile.isNotEmpty) {
      return l10n.agentRecalledFacts(profile.length);
    }
    return l10n.agentRecalledNoFacts;
  }

  String _summarizeNoteSearchResult(AppLocalizations l10n, String result) {
    final payload = _tryParseJsonMap(result);
    if (payload == null) {
      return l10n.agentToolStepFinished;
    }

    final notes = payload['notes'] as List<dynamic>? ?? const [];
    final pagination = payload['pagination'] as Map<String, dynamic>?;
    final totalCount = pagination?['total_count'] as int? ?? notes.length;
    final hasMore = pagination?['has_more'] == true;

    if (totalCount <= 0) {
      return l10n.agentFoundNoMatchingNotes;
    }
    if (hasMore) {
      return l10n.agentFoundMatchingNotesWithMore(totalCount);
    }
    return l10n.agentFoundMatchingNotes(totalCount);
  }

  String _summarizeTagResult(AppLocalizations l10n, String result) {
    final payload = _tryParseJsonMap(result);
    if (payload == null) {
      return l10n.agentToolStepFinished;
    }

    final tags = payload['available_tags'] as List<dynamic>? ?? const [];
    final pagination = payload['pagination'] as Map<String, dynamic>?;
    final totalCount = pagination?['total_count'] as int? ?? tags.length;
    return l10n.agentPreparedTagChoices(totalCount);
  }

  String _summarizeLocationWeatherResult(
    AppLocalizations l10n,
    String result,
  ) {
    final payload = _tryParseJsonMap(result);
    if (payload == null) {
      return l10n.agentCheckedLocationWeather;
    }

    final location = payload['location_display']?.toString().trim() ?? '';
    final weather = payload['weather_display']?.toString().trim() ?? '';
    if (location.isEmpty && weather.isEmpty) {
      return l10n.agentCheckedLocationWeather;
    }
    return l10n.agentCheckedLocationWeatherWithDetails(
      location.isEmpty ? l10n.unknown : location,
      weather.isEmpty ? l10n.unknown : weather,
    );
  }

  String _summarizeWebSearchResult(AppLocalizations l10n, String result) {
    final matches = RegExp(r'^\d+\.\s', multiLine: true).allMatches(result);
    if (matches.isEmpty) {
      return l10n.agentToolStepFinished;
    }
    return l10n.agentFoundWebSources(matches.length);
  }

  String _summarizeWebFetchResult(AppLocalizations l10n, String result) {
    return l10n.agentReadWebPageSummary(result.length);
  }

  Map<String, dynamic>? _tryParseJsonMap(String text) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  /// 把「用户已采纳建议」这个状态补进历史。
  ///
  /// 提案卡消息带 metaJson，会被 [_askAgent] 顶部的历史过滤排除掉，而采纳状态
  /// （saved_note_id）恰恰记在那份 metaJson 里——模型因此永远看不到自己的建议
  /// 有没有被接受，会重复提同一条。这里只补一个状态位，不把提案正文塞回历史：
  /// 模型自己那句叙述（「我帮你起草了…」）本来就是普通消息，一直在历史里。
  app_chat.ChatMessage? _buildProposalAdoptionNotice() {
    final savedNoteId = AiSmartResultUtils.latestAdoptedProposalNoteId(
      _messages,
      (message) => message.parsedMeta,
    );
    if (savedNoteId == null) return null;
    return app_chat.ChatMessage(
      id: 'proposal_adoption_notice',
      role: 'assistant',
      isUser: false,
      content: AiSmartResultUtils.proposalAdoptionNotice(savedNoteId),
      timestamp: DateTime.now(),
    );
  }

  /// 把用户各问题的回答写回 meta 的 questions 数组；缺失条目补空答案。
  List<Map<String, Object?>> _encodeAnsweredQuestions(
    Map<String, dynamic> meta,
    List<AskUserAnswer> answers,
  ) {
    final raw = meta['questions'];
    final items = raw is List ? raw : const [];
    return List<Map<String, Object?>>.generate(
      items.length,
      (index) {
        final item = items[index];
        final entry = item is Map
            ? Map<String, Object?>.fromEntries(
                item.entries
                    .map((e) => MapEntry('${e.key}', e.value as Object?)),
              )
            : <String, Object?>{};
        final answer =
            index < answers.length ? answers[index] : const AskUserAnswer();
        entry['selectedOptions'] = answer.selectedOptions;
        entry['customText'] = answer.customText;
        return entry;
      },
      growable: false,
    );
  }

  void _handleAskUserSubmit(
    String messageId,
    Map<String, dynamic> meta, {
    required List<AskUserAnswer> answers,
  }) {
    final isPending = messageId == _pendingAskUserMessageId;
    final firstAnswer = answers.isEmpty ? const AskUserAnswer() : answers.first;
    final updatedMeta = {
      ...meta,
      'isCompleted': true,
      'isCancelled': false,
      'questions': _encodeAnsweredQuestions(meta, answers),
      // 单问题兼容字段：历史摘要与旧卡片读取顶层 selectedOptions/customText。
      'selectedOptions': firstAnswer.selectedOptions,
      'customText': firstAnswer.customText,
    };
    app_chat.ChatMessage? updated;
    final idx = _messages.indexWhere((m) => m.id == messageId);
    if (idx != -1) {
      updated = _messages[idx].copyWith(
        metaJson: jsonEncode(updatedMeta),
      );
      _messages[idx] = updated;
    } else if (isPending && _pendingAskUserMessage != null) {
      updated = _pendingAskUserMessage!.copyWith(
        metaJson: jsonEncode(updatedMeta),
      );
    }
    final effectiveGeneration =
        (isPending ? _pendingAskUserGeneration : null) ??
            _sessionLoadGeneration;
    final effectiveSessionId = (isPending ? _pendingAskUserSessionId : null) ??
        (_messagesSessionId == _currentSessionId ? _currentSessionId : null);
    if (effectiveSessionId != null && updated != null) {
      unawaited(
        _persistMessageSafely(
          updated,
          preferredSessionId: effectiveSessionId,
          originGeneration: effectiveGeneration,
        ),
      );
    }
    if (mounted && !_isDisposed && updated != null) {
      _setState(() {});
    }
    if (isPending &&
        _pendingAskUserCompleter != null &&
        !_pendingAskUserCompleter!.isCompleted) {
      _pendingAskUserCompleter!.complete(
        AskUserResponse(answers: answers),
      );
      _pendingAskUserCompleter = null;
      _pendingAskUserMessageId = null;
      _pendingAskUserSessionId = null;
      _pendingAskUserGeneration = null;
      _pendingAskUserMessage = null;
      _pendingAskUserInitialPersistFuture = null;
    }
  }

  void _handleAskUserCancel(String messageId, Map<String, dynamic> meta) {
    _cancelPendingAskUser(
      targetMessageId: messageId,
      targetSessionId: messageId == _pendingAskUserMessageId
          ? _pendingAskUserSessionId
          : (_messagesSessionId == _currentSessionId
              ? _currentSessionId
              : null),
    );
  }

  /// 解析由成功的 Agent 工具调用生成的建议卡片。
  _AgentSmartResultParseResult _parseAgentSmartResult(
    AgentResponse response,
    AppLocalizations l10n,
  ) {
    final trimmed = response.content.trim();

    final artifacts = response.artifacts.whereType<NoteProposalArtifact>();
    final artifact = artifacts.isEmpty ? null : artifacts.first;
    if (artifact != null) {
      return _AgentSmartResultParseResult(
        displayText: trimmed,
        smartResult: _AgentSmartResultPayload(artifact: artifact),
      );
    }

    if (trimmed.isEmpty) {
      return const _AgentSmartResultParseResult(displayText: '');
    }

    return _AgentSmartResultParseResult(displayText: trimmed);
  }
}

class _AgentSmartResultParseResult {
  const _AgentSmartResultParseResult({
    required this.displayText,
    this.smartResult,
  });

  final String displayText;
  final _AgentSmartResultPayload? smartResult;
}

class _AgentSmartResultPayload {
  const _AgentSmartResultPayload({this.artifact});

  final NoteProposalArtifact? artifact;
}
