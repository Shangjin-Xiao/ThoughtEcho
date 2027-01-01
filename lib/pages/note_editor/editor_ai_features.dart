part of '../note_full_editor_page.dart';

/// AI assistant features — all actions navigate to Thoughter (ThoughterPage)
/// with a natural-language prompt. The editor is replaced in the navigation
/// stack so that after the agent session the user returns to the note list.
extension _NoteEditorAIFeatures on _NoteFullEditorPageState {
  void _showAIOptions(BuildContext context) {
    AiOptionsMenu.show(
      context: context,
      showAskNote: true,
      onAnalyzeSource: _analyzeSource,
      onPolishText: _polishText,
      onContinueText: _continueText,
      onAnalyzeContent: _analyzeContent,
      onAskNote: _askNoteQuestion,
    );
  }

  // 分析来源 → 跳转 Thoughter
  Future<void> _analyzeSource() async {
    final l10n = AppLocalizations.of(context);
    await _openAiAssistant(
      l10n.aiPromptSourceAnalysis,
      noteAction: ThoughterNoteAction.sourceAnalysis,
    );
  }

  // 润色文本 → 跳转 Thoughter
  Future<void> _polishText() async {
    final l10n = AppLocalizations.of(context);
    await _openAiAssistant(
      l10n.aiPromptPolish,
      noteAction: ThoughterNoteAction.polish,
    );
  }

  // 续写文本 → 跳转 Thoughter
  Future<void> _continueText() async {
    final l10n = AppLocalizations.of(context);
    await _openAiAssistant(
      l10n.aiPromptContinue,
      noteAction: ThoughterNoteAction.continueWriting,
    );
  }

  // 深度分析 → 跳转 Thoughter
  Future<void> _analyzeContent() async {
    final l10n = AppLocalizations.of(context);
    await _openAiAssistant(
      l10n.aiPromptDeepAnalysis,
      noteAction: ThoughterNoteAction.deepAnalysis,
    );
  }

  // 问笔记功能 → 跳转 Thoughter（无初始提示）
  Future<void> _askNoteQuestion() async {
    await _openAiAssistant(null);
  }

  /// 统一入口：保存未提交更改后跳转 Thoughter，并关闭编辑器。
  Future<void> _openAiAssistant(
    String? initialQuestion, {
    ThoughterNoteAction? noteAction,
  }) async {
    if (_mediaState.isSaving) return;
    if (widget.initialQuote?.id != null) {
      final hydrated = await _awaitFullQuoteHydration();
      if (!mounted) return;
      if (!hydrated) {
        final l10n = AppLocalizations.of(context);
        AppSnackBar.warning(context, l10n.loadingDataPleaseWait);
        return;
      }
    }

    final plainText = StringUtils.removeObjectReplacementChar(
      _editorState.controller.document.toPlainText(),
    ).trim();
    if (plainText.isEmpty) {
      if (mounted) {
        final l10n = AppLocalizations.of(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.pleaseInputContent),
            duration: AppConstants.snackBarDurationError,
          ),
        );
      }
      return;
    }

    // 如果有未保存的更改，提示用户先保存
    if (_hasUnsavedChanges()) {
      final l10n = AppLocalizations.of(context);
      final shouldSave = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: Text(l10n.saveRequired),
          content: Text(l10n.saveBeforeAiAssistant),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text(l10n.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(l10n.saveAndContinue),
            ),
          ],
        ),
      );
      if (shouldSave != true) return;
      final saveSucceeded = await _saveContent(popOnSuccess: false);
      if (!saveSucceeded || !mounted) return;
    }

    // 基于已持久化的完整笔记（保留 editSource、deltaContent 等全部文档字段）构建上下文，
    // 确保 ThoughterPage 计算的富文本文档类型及基线版本号与数据库记录一致。
    final baseQuote = _editorState.fullInitialQuote ?? widget.initialQuote;
    final authorText = _metadataState.authorController.text.trim();
    final workText = _metadataState.workController.text.trim();
    final tempQuote = baseQuote != null
        ? baseQuote.copyWith(
            content:
                baseQuote.content.isNotEmpty ? baseQuote.content : plainText,
            sourceAuthor: authorText.isNotEmpty ? authorText : null,
            sourceWork: workText.isNotEmpty ? workText : null,
          )
        : Quote(
            content: plainText,
            date: DateTime.now().toIso8601String(),
            sourceAuthor: authorText.isNotEmpty ? authorText : null,
            sourceWork: workText.isNotEmpty ? workText : null,
          );

    // 用 pushReplacement 替换编辑器，进入 Agent 后编辑器关闭
    if (!mounted) return;
    await Navigator.of(context).pushReplacement(
      MaterialPageRoute(
        builder: (context) => ThoughterPage(
          entrySource: ThoughterEntrySource.note,
          quote: tempQuote,
          initialQuestion: initialQuestion,
          initialNoteAction: noteAction,
        ),
      ),
      result: _mediaState.didSaveSuccessfully ? true : null,
    );
  }
}
