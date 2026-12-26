part of '../note_full_editor_page.dart';

/// Draft management, save logic, and state helper methods.
extension _NoteEditorSaveAndDraft on _NoteFullEditorPageState {
  void _initializeAsPlainText([String? text]) {
    try {
      if (mounted) {
        final contentText = text ??
            ((widget.initialQuote != null &&
                    widget.initialQuote!.content.isNotEmpty)
                ? widget.initialQuote!.content
                : widget.initialContent);
        final doc = quill.Document();
        if (contentText.isNotEmpty) {
          doc.insert(0, contentText);
        }
        final selection = _clampSelection(
          _editorState.controller.selection,
          doc.length,
        );
        final loadedDelta = doc.toDelta();
        final finalDoc = appendWindowInput(
          loadedDoc: doc,
          baselineWindowDelta: _editorState.baselineWindowDelta,
          currentWindowDelta: _editorState.controller.document.toDelta(),
        );
        _updateState(() {
          _editorState.replaceController(
            quill.QuillController(
              document: finalDoc,
              selection: selection,
            ),
            savedDocumentDelta: loadedDelta,
            markCleanIfUnchanged: true,
          );
        });
      }
    } catch (e) {
      // 如果即使初始化纯文本也失败，使用空文档
      logDebug('初始化编辑器为纯文本失败: $e');
      _initializeEmptyDocument();
    }
  }

  void _initializeEmptyDocument() {
    try {
      if (mounted) {
        final doc = quill.Document();
        if (widget.initialContent.isNotEmpty) {
          try {
            doc.insert(0, widget.initialContent);
          } catch (insertError) {
            logDebug('插入内容失败: $insertError');
            try {
              final errorMessage = AppLocalizations.of(
                context,
              ).documentLoadFailed;
              doc.insert(0, errorMessage);
            } catch (_) {
              // 完全失败，保持空文档
            }
          }
        }
        final selection = _clampSelection(
          _editorState.controller.selection,
          doc.length,
        );
        final loadedDelta = doc.toDelta();
        final finalDoc = appendWindowInput(
          loadedDoc: doc,
          baselineWindowDelta: _editorState.baselineWindowDelta,
          currentWindowDelta: _editorState.controller.document.toDelta(),
        );
        _updateState(() {
          _editorState.replaceController(
            quill.QuillController(
              document: finalDoc,
              selection: selection,
            ),
            savedDocumentDelta: loadedDelta,
            markCleanIfUnchanged: true,
          );
        });
      }
    } catch (e) {
      logDebug('初始化空文档也失败: $e');
      // 这种情况下，保持现有控制器状态
    }
  }

  void _attachDraftListener() {
    _editorState.setDraftChangeListener(_onDraftChanged);
  }

  void _onDraftChanged() {
    if (!mounted || _editorState.isDisposed || !_editorState.draftLoaded) {
      return;
    }

    final hasUnsavedChanges = _hasUnsavedChanges();
    if (!hasUnsavedChanges) {
      if (!_editorState.hasPersistedDraft &&
          !_editorState.hasActiveDraftSaves) {
        _editorState.cancelPendingDraftTimer();
        return;
      }
      // 存在已持久化草稿或在途草稿保存且内容已回退至干净基线：防抖到期后清理陈旧草稿
      _editorState.scheduleDraftSave(
        const Duration(seconds: 2),
        _saveDraft,
      );
      return;
    }

    final metadataSnapshot = _metadataState.captureSnapshot();
    if (!_editorState.hasActiveDraftSaves &&
        _editorState.matchesPersistedDraftFingerprint(
          metadataSnapshot: metadataSnapshot,
        )) {
      _editorState.cancelPendingDraftTimer();
      return;
    }

    _editorState.scheduleDraftSave(
      const Duration(seconds: 2),
      _saveDraft,
    );
  }

  bool _isDraftSaveValid(int snapshotGen) {
    if (!mounted) return false;
    if (_editorState.isDisposed) return false;
    if (!_editorState.draftLoaded) return false;
    if (_editorState.sessionGeneration != snapshotGen) return false;
    return true;
  }

  Future<void> _saveDraft() async {
    final snapshotGen = _editorState.sessionGeneration;
    if (!_isDraftSaveValid(snapshotGen)) return;

    final key = _editorState.draftStorageKey;
    if (key.isEmpty) return;

    final hasUnsavedChanges = _hasUnsavedChanges();
    if (!hasUnsavedChanges) {
      _editorState.beginDraftSaveSequence();
      if (_editorState.hasActiveDraftSaves) {
        await _editorState.waitForActiveDraftSaves();
      }
      if (!_isDraftSaveValid(snapshotGen)) return;
      if (!_hasUnsavedChanges() && _editorState.hasPersistedDraft) {
        await _deleteDraftKey(key);
      }
      return;
    }

    final metadataSnapshot = _metadataState.captureSnapshot();
    if (!_editorState.hasActiveDraftSaves &&
        _editorState.matchesPersistedDraftFingerprint(
          draftStorageKey: key,
          metadataSnapshot: metadataSnapshot,
        )) {
      return;
    }

    final docSnapshot = _editorState.captureDocumentSnapshot();
    final plainText = docSnapshot.plainText;

    // 只有用户实际编写了正文内容才保存草稿
    // 自动添加的天气、位置、标签等不应该触发草稿保存
    if (plainText.isEmpty) {
      _editorState.beginDraftSaveSequence();
      // 如果正文为空，仅在存在已持久化草稿或在途保存时等待并执行删除
      if (_editorState.hasActiveDraftSaves) {
        await _editorState.waitForActiveDraftSaves();
      }
      if (!_isDraftSaveValid(snapshotGen)) return;
      if (_editorState.controller.document.toPlainText().trim().isEmpty &&
          _editorState.hasPersistedDraft) {
        await _deleteDraftKey(key);
      }
      return;
    }

    final saveSequence = _editorState.beginDraftSaveSequence();
    bool isCurrentSave() =>
        _isDraftSaveValid(snapshotGen) &&
        _editorState.isDraftSaveCurrent(
          saveSequence: saveSequence,
          documentVersion: docSnapshot.version,
          draftStorageKey: key,
          expectedSessionGeneration: snapshotGen,
        );

    final completer = Completer<void>();
    _editorState.registerInFlightDraftSave(completer.future);

    try {
      if (!isCurrentSave()) return;

      final baseQuote = _editorState.fullInitialQuote ?? widget.initialQuote;
      final hasMetadataChanges = _metadataState.hasChangesForSnapshot(
        metadataSnapshot,
        isExistingNote: baseQuote != null,
      );

      // 复用同一份文档快照的纯文本结果完成用户内容判定，避免重复全文提取
      final hasUserContent = _hasActualUserContent(
        plainText,
        hasMetadataChanges: hasMetadataChanges,
      );

      final deltaJson = await _getDocumentContentSafely(docSnapshot);
      final serializeHook = NoteFullEditorPage.debugOnDraftSerializeHook;
      if (serializeHook != null) {
        await serializeHook();
      }

      if (!isCurrentSave()) return;

      // 异步序列化期间用户已撤销回干净基线或清空正文：中止写盘并按需清理旧草稿
      final docChangedDuringSerialize =
          _editorState.documentVersion != docSnapshot.version;
      if (!_hasUnsavedChanges() ||
          (docChangedDuringSerialize &&
              _editorState.controller.document.toPlainText().trim().isEmpty)) {
        if (_editorState.hasPersistedDraft) {
          await _deleteDraftKey(key);
        }
        if (!_hasUnsavedChanges() && !_editorState.hasPersistedDraft) {
          _editorState.cancelPendingDraftTimer();
        }
        return;
      }

      final payload = {
        'deltaContent': deltaJson,
        'plainText': plainText,
        ...metadataSnapshot.toDraftMetadataFields(),
        'date': baseQuote?.date,
        'timestamp': DateTime.now().toIso8601String(),
        'hasUserContent': hasUserContent,
      };

      if (!isCurrentSave()) return;

      // 使用 DraftService 保存草稿；在写盘锁内再次校验版本与序号单调性，防止陈旧快照覆写新版本
      final wroteDraft = await DraftService().saveDraft(
        key,
        payload,
        shouldAbortWrite: () => !isCurrentSave(),
      );
      if (!wroteDraft || !isCurrentSave()) return;

      _editorState.markDraftPersisted(
        draftStorageKey: key,
        documentVersion: docSnapshot.version,
        metadataSnapshot: metadataSnapshot,
        expectedSessionGeneration: snapshotGen,
        expectedSaveSequence: saveSequence,
      );

      // 若写盘期间用户已撤销回干净基线或清空正文，立即清理刚落盘的陈旧草稿，避免已撤销草稿复活
      final docChangedDuringSave =
          _editorState.documentVersion != docSnapshot.version;
      if (isCurrentSave() &&
          (!_hasUnsavedChanges() ||
              (docChangedDuringSave &&
                  _editorState.controller.document
                      .toPlainText()
                      .trim()
                      .isEmpty))) {
        await _deleteDraftKey(key);
        if (!_hasUnsavedChanges() && !_editorState.hasPersistedDraft) {
          _editorState.cancelPendingDraftTimer();
        }
      }
    } catch (e) {
      logDebug('保存草稿失败: $e');
    } finally {
      if (!completer.isCompleted) {
        completer.complete();
      }
      _editorState.unregisterInFlightDraftSave(completer.future);
    }
  }

  void _resetSaveUiAfterFailure() {
    if (!mounted) return;

    _mediaState.resetSaveAfterFailure();
  }

  /// 检查是否有用户实际输入的内容（非自动填充的内容）
  bool _hasActualUserContent(
    String currentPlainText, {
    bool hasMetadataChanges = false,
  }) {
    if (currentPlainText.isNotEmpty &&
        (currentPlainText != _editorState.initialPlainText.trim() ||
            _editorState.isDirty ||
            hasMetadataChanges)) {
      return true;
    }

    // 如果是恢复的草稿，视为有用户内容
    if (_editorState.restoredFromDraft) {
      return true;
    }

    return false;
  }

  Future<void> _clearDraft() async {
    final key = _editorState.draftStorageKey;
    if (key.isEmpty) return;

    final hadActiveSaves = _editorState.hasActiveDraftSaves;
    _editorState.cancelDraftSave();
    await _editorState.waitForActiveDraftSaves();
    if (!hadActiveSaves && !_editorState.hasPersistedDraft) {
      return;
    }
    await _deleteDraftKey(key);
  }

  Future<void> _deleteDraftKey([String? key]) async {
    final k = key ?? _editorState.draftStorageKey;
    if (k.isEmpty) return;
    try {
      await DraftService().deleteDraft(k);
      if (_editorState.draftStorageKey == k) {
        _editorState.markDraftCleared();
      }
    } catch (e) {
      logDebug('清理草稿失败: $e');
    }
  }

  IconData _getWeatherIcon(String weatherKey) {
    return WeatherService.getWeatherIconDataByKey(weatherKey);
  }

  bool _hasUnsavedChanges() {
    // 如果是从草稿恢复的且尚未保存，则视为有未保存更改
    if (_editorState.restoredFromDraft) {
      return true;
    }

    // 如果是来自每日一言且内容未修改，不提示未保存（双击每日一言快速进入，不需要提示）
    if (widget.isFromDailyQuote && !_editorState.isDirty) {
      return false;
    }

    // 检查主要正文/样式变更 (O(1) 原地脏标记判断，无需序列化 Delta JSON 或纯文本)
    if (_editorState.isDirty) {
      return true;
    }

    final baseQuote = _editorState.fullInitialQuote ?? widget.initialQuote;
    if (_metadataState.hasChanges(
      isExistingNote: baseQuote != null,
    )) {
      return true;
    }

    return false;
  }

  Future<bool> _saveContent({bool popOnSuccess = true}) async {
    // Set the guard before the first await so every save entry point, including
    // the app-bar action, is protected from rapid repeated taps.
    if (_mediaState.isSaving) return false;

    _editorState.cancelDraftSave();
    _editorState.draftLoaded = false;

    final db = Provider.of<DatabaseService>(context, listen: false);

    final l10n = AppLocalizations.of(context);
    bool saveSucceeded = false;
    logDebug('开始保存笔记内容...');
    if (mounted) {
      _mediaState.beginSave(status: l10n.preparingProcess);
    }

    if (widget.initialQuote?.id != null) {
      final hydrated = await _awaitFullQuoteHydration();
      if (!mounted) {
        _resetSaveUiAfterFailure();
        return false;
      }
      if (!hydrated) {
        logDebug('完整笔记数据尚未就绪，中止保存以防覆盖数据库已有字段');
        AppSnackBar.warning(context, l10n.loadingDataPleaseWait);
        _editorState.draftLoaded = true;
        _resetSaveUiAfterFailure();
        _onDraftChanged();
        return false;
      }
    }

    try {
      await pauseAllMediaPlayers();
    } catch (e) {
      debugPrint('[NoteFullEditorPage] pauseAllMediaPlayers failed: $e');
    }

    // 处理临时媒体文件，带进度
    // 为了在保存失败时回滚，记录本次从临时目录移动到永久目录的文件
    final List<String> movedToPermanentForThisSave = [];
    try {
      await _processTemporaryMediaFiles(
        onProgress: (p, status) {
          if (mounted) {
            _mediaState.updateSaveProgress(p, status: status);
          }
        },
        onFileMoved: (permanentPath) {
          // 仅记录位于应用永久媒体目录下的路径
          if (permanentPath.isNotEmpty) {
            movedToPermanentForThisSave.add(permanentPath);
          }
        },
      );
    } catch (e) {
      if (mounted) {
        final l10n = AppLocalizations.of(context);
        AppSnackBar.warning(context, l10n.mediaProcessFailed(e.toString()));
      }
    }

    // 获取纯文本内容与提交时的原子快照
    late final NoteEditorDocumentSnapshot submittedDocSnapshot;
    String plainTextContent = '';
    String deltaJson = '';
    final baseQuote = _editorState.fullInitialQuote ?? widget.initialQuote;

    if (_editorState.richTextLoadFailed && baseQuote?.deltaContent != null) {
      logDebug('富文本未能无损加载，阻止保存覆盖原始deltaContent');
      await _rollbackMovedPermanentMediaFiles(movedToPermanentForThisSave);
      if (mounted) {
        AppSnackBar.error(context, l10n.richTextSaveUnavailable);
      }
      _editorState.draftLoaded = true;
      _resetSaveUiAfterFailure();
      return false;
    }

    try {
      submittedDocSnapshot = _editorState.captureDocumentSnapshot();
      plainTextContent = submittedDocSnapshot.plainText;
      logDebug('获取到纯文本内容: ${plainTextContent.length} 字符');

      // 使用内存安全的方法获取富文本内容
      deltaJson = await _getDocumentContentSafely(submittedDocSnapshot);

      logDebug('富文本JSON长度: ${deltaJson.length}');
      logDebug(
        '富文本JSON内容示例: ${deltaJson.substring(0, min(100, deltaJson.length))}...',
      );
    } on DeltaContentSerializationException catch (e) {
      logDebug('获取文档内容失败: $e');
      await _rollbackMovedPermanentMediaFiles(movedToPermanentForThisSave);
      if (mounted) {
        AppSnackBar.error(context, l10n.richTextSaveUnavailable);
      }
      _editorState.draftLoaded = true;
      _resetSaveUiAfterFailure();
      return false;
    } catch (e) {
      logDebug('获取文档内容失败: $e');
      await _rollbackMovedPermanentMediaFiles(movedToPermanentForThisSave);
      if (mounted) {
        AppSnackBar.warning(context, l10n.documentLoadFailed);
      }
      _editorState.draftLoaded = true;
      _resetSaveUiAfterFailure();
      return false;
    }

    final submittedImportedMedia = _mediaState.sessionImportedMedia.toSet();
    final submittedMetadataSnapshot = _metadataState.captureSnapshotToken();
    final now = DateTime.now().toIso8601String();

    // 获取当前时间段
    final String currentDayPeriodKey =
        TimeUtils.getCurrentDayPeriodKey(); // 使用 Key

    // 构建笔记对象
    // 优先使用 _editorState.fullInitialQuote 中的数据，以保留未加载的字段（如aiAnalysis等）
    final draftNewNoteId = widget.draftNewNoteId;
    final effectiveDraftNewNoteId =
        (draftNewNoteId != null && draftNewNoteId.isNotEmpty)
            ? draftNewNoteId
            : null;
    final quote = Quote(
      id: baseQuote?.id ?? effectiveDraftNewNoteId ?? const Uuid().v4(),
      content: plainTextContent,
      date: baseQuote?.date ?? now,
      aiAnalysis: _metadataState.currentAiAnalysis ?? baseQuote?.aiAnalysis,
      source: _formatSource(_metadataState.authorController.text,
          _metadataState.workController.text),
      sourceAuthor: _metadataState.authorController.text,
      sourceWork: _metadataState.workController.text,
      tagIds: _metadataState.selectedTagIds,
      sentiment: baseQuote?.sentiment,
      keywords: baseQuote?.keywords,
      summary: baseQuote?.summary,
      categoryId: baseQuote?.categoryId,
      colorHex: _metadataState.selectedColorHex,
      location: _metadataState.showLocation
          ? (_metadataState.location ??
              (_metadataState.latitude != null
                  ? LocationService.kAddressPending
                  : null))
          : null,
      poiName: _metadataState.showLocation ? _metadataState.poiName : null,
      latitude: _metadataState.showLocation ? _metadataState.latitude : null,
      longitude: _metadataState.showLocation ? _metadataState.longitude : null,
      weather: _metadataState.showWeather ? _metadataState.weather : null,
      temperature:
          _metadataState.showWeather ? _metadataState.temperature : null,
      deltaContent: deltaJson,
      editSource: 'fullscreen',
      dayPeriod: baseQuote?.dayPeriod ?? currentDayPeriodKey, // 保存 Key
      // last_modified 参与 LWW 同步比较，必须为 UTC，与数据库层格式一致
      lastModified: DateTime.now().toUtc().toIso8601String(),
      favoriteCount: baseQuote?.favoriteCount ?? 0, // 保留喜爱计数
      extAttributes: baseQuote?.extAttributes,
    );

    try {
      logDebug('保存笔记: ID=${quote.id}, 是否为更新模式=${baseQuote?.id != null}');
      logDebug(
        '笔记内容长度: ${quote.content.length}, 富文本长度: ${quote.deltaContent?.length ?? 0}',
      );

      if (mounted) {
        _mediaState.updateSaveProgress(
          _mediaState.saveProgress < 0.9 ? 0.9 : _mediaState.saveProgress,
          status: l10n.writingDatabase,
        );
      }

      if (baseQuote?.id != null) {
        // 只有当baseQuote存在且有ID时，才更新现有笔记
        logDebug('更新现有笔记，ID: ${quote.id}');
        final updateResult = await db.updateQuote(quote);
        if (updateResult != QuoteUpdateResult.updated) {
          await _rollbackMovedPermanentMediaFiles(movedToPermanentForThisSave);
          _editorState.draftLoaded = true;
          if (mounted) {
            AppSnackBar.warning(
              context,
              _updateFailureMessage(l10n, updateResult),
            );
          }
          return false;
        }
        _editorState.setFullInitialQuote(quote);
        _editorState.cancelDraftSave();
        await _clearDraft();
        _mediaState.markSavedSuccessfully(submittedImportedMedia);
        _editorState.markNotePersisted(
          submittedDocSnapshot,
          savedNoteId: quote.id,
        );
        _metadataState.commitSnapshotToken(submittedMetadataSnapshot);
        if (!popOnSuccess && mounted && !_editorState.isDisposed) {
          _editorState.draftLoaded = true;
          if (_hasUnsavedChanges()) {
            _onDraftChanged();
          }
        }
        saveSucceeded = true;
        widget.onSaved?.call(quote);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(AppLocalizations.of(context).noteSaved),
              duration: AppConstants.snackBarDurationImportant,
            ),
          );
          if (popOnSuccess) {
            Navigator.of(context).pop(true);
          }
        }
      } else {
        logDebug('添加新笔记');
        await db.addQuote(quote);
        _editorState.setFullInitialQuote(quote);
        _editorState.cancelDraftSave();
        await _clearDraft();
        _mediaState.markSavedSuccessfully(submittedImportedMedia);
        _editorState.markNotePersisted(
          submittedDocSnapshot,
          savedNoteId: quote.id,
        );
        _metadataState.commitSnapshotToken(submittedMetadataSnapshot);
        if (!popOnSuccess && mounted && !_editorState.isDisposed) {
          _editorState.draftLoaded = true;
          if (_hasUnsavedChanges()) {
            _onDraftChanged();
          }
        }
        saveSucceeded = true;
        widget.onSaved?.call(quote);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(AppLocalizations.of(context).noteSaved),
              duration: AppConstants.snackBarDurationImportant,
            ),
          );
          if (popOnSuccess) {
            Navigator.of(context).pop(true);
          }
        }
      }
    } catch (e) {
      await _rollbackMovedPermanentMediaFiles(movedToPermanentForThisSave);
      _editorState.draftLoaded = true;
      if (mounted) {
        final l10n = AppLocalizations.of(context);
        AppSnackBar.error(context, l10n.saveFailed(e.toString()));
      }
    } finally {
      _mediaState.endPersistence();
      if (mounted) {
        if (saveSucceeded) {
          _mediaState.updateSaveProgress(1.0, status: l10n.saveComplete);
          Future.delayed(const Duration(milliseconds: 320), () {
            if (mounted) {
              _mediaState.isSaving = false;
            }
          });
        } else {
          _mediaState.resetSaveAfterFailure();
        }
      }
    }
    return saveSucceeded;
  }

  String _updateFailureMessage(
    AppLocalizations l10n,
    QuoteUpdateResult result,
  ) {
    switch (result) {
      case QuoteUpdateResult.notFound:
        return l10n.noteNotFound;
      case QuoteUpdateResult.skippedDeleted:
        return l10n.noteUpdateSkippedDeleted;
      case QuoteUpdateResult.updated:
        return l10n.noteUpdated;
    }
  }

  Future<void> _rollbackMovedPermanentMediaFiles(
    List<String> movedPaths,
  ) async {
    if (movedPaths.isEmpty) {
      return;
    }
    try {
      await Future.wait(
        movedPaths.map((p) async {
          try {
            final deleted = await MediaFileService.deleteMediaFile(p);
            if (deleted) {
              logDebug('因保存失败，回滚删除永久媒体文件: $p');
            }
          } catch (itemErr) {
            logError(
              '单个媒体文件回滚删除失败: $p',
              error: itemErr,
              source: 'NoteFullEditorPage',
            );
          }
        }),
      );
    } catch (rollbackErr) {
      logError(
        '保存失败后的媒体回滚删除出错',
        error: rollbackErr,
        source: 'NoteFullEditorPage',
      );
    }
  }

  String _formatSource(String author, String work) {
    if (author.isEmpty && work.isEmpty) {
      return '';
    }

    String result = '';
    if (author.isNotEmpty) {
      result += '——$author';
    }

    if (work.isNotEmpty) {
      if (result.isNotEmpty) {
        result += ' ';
      } else {
        result += '——';
      }
      result += '《$work》';
    }

    return result;
  }

  Widget _tagAvatarSmall(String? iconName) {
    if (IconUtils.isEmoji(iconName)) {
      return Text(
        IconUtils.getDisplayIcon(iconName),
        style: const TextStyle(fontSize: 16),
      );
    }
    return Icon(IconUtils.getIconData(iconName), size: 16);
  }

  Widget _buildTagIcon(NoteTag tag) {
    return _tagAvatarSmall(tag.iconName);
  }
}
