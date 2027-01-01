part of '../note_list_view.dart';

/// Multi-select state, batch actions, and floating overlay bars for [NoteListViewState].
extension _NoteListSelectionExtension on NoteListViewState {
  void _handleSelectionModeChanged() {
    widget.onSelectionModeChanged?.call(_selectionController.isSelectionMode);
  }

  void _enterSelectionMode([String? initialQuoteId]) {
    if (_isBatchOperationRunningNotifier.value) return;
    HapticFeedback.selectionClick();
    _searchFocusNode.unfocus();
    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    _selectionController.enter(initialQuoteId);
  }

  void _toggleSelection(String quoteId) {
    if (_isBatchOperationRunningNotifier.value) return;
    HapticFeedback.selectionClick();
    _selectionController.toggle(quoteId);
  }

  void _exitSelectionMode() {
    if (_isBatchOperationRunningNotifier.value) {
      _pendingExitAfterBatch = true;
      return;
    }
    _pendingExitAfterBatch = false;
    _selectionController.exit();
  }

  void _finishBatchOperation() {
    if (!mounted) return;
    _isBatchOperationRunningNotifier.value = false;
    if (_pendingExitAfterBatch) {
      _pendingExitAfterBatch = false;
      _selectionController.exit();
    }
  }

  List<String> _loadedQuoteIds() {
    return _quotes.map((q) => q.id).whereType<String>().toList(growable: false);
  }

  List<Quote> _selectedQuotesInDisplayOrder() {
    final selected = _selectionController.selectedIds;
    if (selected.isEmpty) return const [];
    return _quotes
        .where((q) => q.id != null && selected.contains(q.id))
        .toList(growable: false);
  }

  void _toggleSelectAllLoadedNotes() {
    if (_isBatchOperationRunningNotifier.value) return;
    HapticFeedback.selectionClick();
    _selectionController.toggleSelectAll(_loadedQuoteIds());
  }

  void _selectSameMonthNotes() {
    if (_isBatchOperationRunningNotifier.value) return;
    final l10n = AppLocalizations.of(context);
    if (_selectionController.isEmpty) {
      AppSnackBar.info(context, l10n.pleaseSelectAtLeastOneNote);
      return;
    }

    final selectedMonths = <(int, int)>{};
    for (final quote in _selectedQuotesInDisplayOrder()) {
      final parsed = DateTime.tryParse(quote.date);
      if (parsed != null) {
        selectedMonths.add((parsed.year, parsed.month));
      }
    }
    if (selectedMonths.isEmpty) return;

    HapticFeedback.selectionClick();
    final matchedIds = <String>[];
    for (final quote in _quotes) {
      final id = quote.id;
      if (id == null) continue;
      final parsed = DateTime.tryParse(quote.date);
      if (parsed != null &&
          selectedMonths.contains((parsed.year, parsed.month))) {
        matchedIds.add(id);
      }
    }
    _selectionController.selectIds(matchedIds);
  }

  void _selectSameCategoryNotes() {
    if (_isBatchOperationRunningNotifier.value) return;
    final l10n = AppLocalizations.of(context);
    if (_selectionController.isEmpty) {
      AppSnackBar.info(context, l10n.pleaseSelectAtLeastOneNote);
      return;
    }

    final selectedTags = <String>{};
    for (final quote in _selectedQuotesInDisplayOrder()) {
      selectedTags.addAll(quote.tagIds);
    }
    if (selectedTags.isEmpty) {
      AppSnackBar.info(context, l10n.selectedNotesHaveNoCategories);
      return;
    }

    HapticFeedback.selectionClick();
    final matchedIds = <String>[];
    for (final quote in _quotes) {
      if (quote.id != null && quote.tagIds.any(selectedTags.contains)) {
        matchedIds.add(quote.id!);
      }
    }
    _selectionController.selectIds(matchedIds);
  }

  Future<void> _batchEditTagsForSelectedNotes() async {
    if (_isBatchOperationRunningNotifier.value ||
        _selectionController.isEmpty) {
      return;
    }
    final l10n = AppLocalizations.of(context);
    final selectedIds =
        _selectionController.selectedIds.toList(growable: false);

    final result = await showBatchTagEditSheet(
      context: context,
      tags: _effectiveTags,
      selectedNoteCount: selectedIds.length,
    );
    if (!mounted || result == null || result.isEmpty) return;

    _isBatchOperationRunningNotifier.value = true;
    try {
      final db = _readDatabaseService();
      final updatedCount = await db.batchUpdateQuoteTags(
        quoteIds: selectedIds,
        addTagIds: result.addTagIds,
        removeTagIds: result.removeTagIds,
      );
      if (!mounted) return;
      _selectionController.exit();
      if (updatedCount > 0) {
        AppSnackBar.success(context, l10n.batchTagsUpdated(updatedCount));
      }
    } catch (e, stack) {
      logError('BatchEditTags', error: e, stackTrace: stack);
      if (mounted) {
        AppSnackBar.error(context, l10n.batchOperationFailed(e.toString()));
      }
    } finally {
      _finishBatchOperation();
    }
  }

  Future<void> _batchCopySelectedNotesText() async {
    if (_isBatchOperationRunningNotifier.value ||
        _selectionController.isEmpty) {
      return;
    }
    final l10n = AppLocalizations.of(context);
    final selectedQuotes = _selectedQuotesInDisplayOrder();
    final batchResult =
        QuoteTextExtractor.formatBatchForCopyWithCount(selectedQuotes);
    if (batchResult.text.isEmpty || batchResult.count == 0) {
      AppSnackBar.info(context, l10n.batchCopyNoText);
      return;
    }

    _isBatchOperationRunningNotifier.value = true;
    try {
      ClipboardService? clipboardService;
      try {
        clipboardService = context.read<ClipboardService>();
      } catch (_) {
        clipboardService = null;
      }
      await Clipboard.setData(ClipboardData(text: batchResult.text));
      clipboardService?.recordInternalCopy(batchResult.text);
      if (!mounted) return;
      _selectionController.exit();
      AppSnackBar.success(context, l10n.batchCopiedCount(batchResult.count));
    } catch (e, stack) {
      logError('BatchCopyNotesText', error: e, stackTrace: stack);
      if (mounted) {
        AppSnackBar.error(context, l10n.batchOperationFailed(e.toString()));
      }
    } finally {
      _finishBatchOperation();
    }
  }

  Future<void> _batchDeleteSelectedNotes() async {
    if (_isBatchOperationRunningNotifier.value ||
        _selectionController.isEmpty) {
      return;
    }
    final l10n = AppLocalizations.of(context);
    final selectedIds =
        _selectionController.selectedIds.toList(growable: false);
    final db = _readDatabaseService();

    _isBatchOperationRunningNotifier.value = true;
    try {
      final deletedIds = await db.batchSoftDeleteQuotes(selectedIds);
      if (!mounted) return;
      _selectionController.exit();
      if (deletedIds.isEmpty) return;

      AppSnackBar.info(
        context,
        l10n.batchMovedToTrash(deletedIds.length),
        action: SnackBarAction(
          label: l10n.undoDelete,
          onPressed: () {
            unawaited(_undoBatchDelete(db, deletedIds));
          },
        ),
      );
    } catch (e, stack) {
      logError('BatchDeleteNotes', error: e, stackTrace: stack);
      if (mounted) {
        AppSnackBar.error(context, l10n.deleteFailedSimple);
      }
    } finally {
      _finishBatchOperation();
    }
  }

  Future<void> _undoBatchDelete(
    DatabaseService db,
    List<String> deletedIds,
  ) async {
    try {
      final restoredCount = await db.batchRestoreQuotes(deletedIds);
      if (!mounted || restoredCount <= 0) return;
      final l10n = AppLocalizations.of(context);
      AppSnackBar.success(context, l10n.batchRestoredCount(restoredCount));
    } catch (e, stack) {
      logError('UndoBatchDeleteNotes', error: e, stackTrace: stack);
      if (mounted) {
        AppSnackBar.error(context, AppLocalizations.of(context).restoreFailed);
      }
    }
  }

  Future<void> _exportSingleNoteToPdf(Quote quote) => _exportQuotesToPdf(
        [quote],
        fileName: 'thoughtecho_note.pdf',
      );

  Future<void> _exportSelectedNotesToPdf() {
    if (_selectionController.isEmpty) {
      return Future.value();
    }
    return _exportQuotesToPdf(
      _selectedQuotesInDisplayOrder(),
      fileName: 'thoughtecho_notes_batch.pdf',
      exitSelectionOnSuccess: true,
      isBatch: true,
    );
  }

  Future<void> _exportQuotesToPdf(
    List<Quote> quotes, {
    required String fileName,
    bool exitSelectionOnSuccess = false,
    bool isBatch = false,
  }) async {
    if (_isBatchOperationRunningNotifier.value || quotes.isEmpty) {
      return;
    }
    AptabaseHelper.trackEvent('feature_used', {'action': 'export_pdf'});
    final l10n = AppLocalizations.of(context);
    _isBatchOperationRunningNotifier.value = true;
    var dialogShown = false;
    try {
      _showLoadingDialog(l10n.generatingPdf);
      dialogShown = true;
      // 让导出的 PDF 跟着当前风格的阅读字体走：手工风格下屏幕是宋体，
      // 导出的文档也该是宋体。族名从排版令牌取，widget 里不做风格判断。
      final fontSet = await PdfFontService.loadFontSet(
        readingFontFamily: AppTypographyTokens.of(context).readingFontFamily,
      );
      if (!mounted) return;
      final pdfBytes = await PdfExportService.exportNotesToPdf(
        quotes,
        fontSet,
        context,
      );
      if (!mounted) return;
      if (dialogShown) {
        Navigator.pop(context);
        dialogShown = false;
      }

      if (exitSelectionOnSuccess) {
        _selectionController.exit();
      }

      if (fontSet.isFallback) {
        AppSnackBar.info(context, l10n.pdfFontFallbackWarning);
      }

      showDialog<void>(
        context: context,
        builder: (context) => PdfPreviewDialog(
          pdfBytes: pdfBytes,
          fileName: fileName,
        ),
      );
    } catch (e, stack) {
      logError(
        isBatch ? 'ExportSelectedNotesToPdf' : 'ExportSingleNoteToPdf',
        error: e,
        stackTrace: stack,
      );
      if (mounted && dialogShown) {
        Navigator.pop(context);
      }
      if (mounted) {
        AppSnackBar.error(
          context,
          isBatch
              ? l10n.batchPdfExportFailed(e.toString())
              : l10n.pdfExportFailed(e.toString()),
        );
      }
    } finally {
      _finishBatchOperation();
    }
  }

  Widget _buildSelectionTopOverlay({
    required BuildContext context,
    required double topPadding,
    required double horizontalPadding,
    required double maxWidth,
  }) {
    final l10n = AppLocalizations.of(context);
    return ListenableBuilder(
      listenable: _selectionController,
      builder: (context, _) {
        final isSelectionMode = _selectionController.isSelectionMode;
        final loadedIds = _loadedQuoteIds();
        final isAllLoaded = _selectionController.isAllLoadedSelected(loadedIds);
        final hasSelection = _selectionController.isNotEmpty;

        return Positioned(
          top: topPadding + 8.0,
          left: 0,
          right: 0,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 240),
            reverseDuration: const Duration(milliseconds: 180),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            transitionBuilder: (child, animation) => FadeTransition(
              opacity: animation,
              child: SlideTransition(
                position: Tween<Offset>(
                  begin: const Offset(0, -0.25),
                  end: Offset.zero,
                ).animate(animation),
                child: child,
              ),
            ),
            child: isSelectionMode
                ? Center(
                    key: const ValueKey('note_selection_top_overlay'),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxWidth),
                      child: Padding(
                        padding:
                            EdgeInsets.symmetric(horizontal: horizontalPadding),
                        child: NoteSelectionTopBar(
                          selectedCount: _selectionController.selectedCount,
                          isAllLoadedSelected: isAllLoaded,
                          canSelectAll: loadedIds.isNotEmpty,
                          onCancel: _exitSelectionMode,
                          onToggleSelectAll: _toggleSelectAllLoadedNotes,
                          quickChips: [
                            NoteSelectionQuickChip(
                              key: const ValueKey('note_selection_same_month'),
                              icon: Icons.calendar_month_outlined,
                              label: l10n.selectSameMonth,
                              onPressed:
                                  hasSelection ? _selectSameMonthNotes : null,
                            ),
                            NoteSelectionQuickChip(
                              key: const ValueKey('note_selection_same_tag'),
                              icon: Icons.label_outline,
                              label: l10n.selectSameCategory,
                              onPressed: hasSelection
                                  ? _selectSameCategoryNotes
                                  : null,
                            ),
                          ],
                        ),
                      ),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        );
      },
    );
  }

  Widget _buildSelectionBottomOverlay({
    required BuildContext context,
    required double horizontalPadding,
    required double maxWidth,
  }) {
    final l10n = AppLocalizations.of(context);

    return ListenableBuilder(
      listenable: Listenable.merge([
        _selectionController,
        _isBatchOperationRunningNotifier,
      ]),
      builder: (context, _) {
        final isSelectionMode = _selectionController.isSelectionMode;
        final hasSelection = _selectionController.isNotEmpty;
        final isBusy = _isBatchOperationRunningNotifier.value;

        return Positioned(
          // 底部导航栏已消费安全区时这里为 0；全面屏手势条外露时自动让位。
          bottom: MediaQuery.paddingOf(context).bottom + 16.0,
          left: 0,
          right: 0,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 240),
            reverseDuration: const Duration(milliseconds: 180),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            transitionBuilder: (child, animation) => FadeTransition(
              opacity: animation,
              child: SlideTransition(
                position: Tween<Offset>(
                  begin: const Offset(0, 0.35),
                  end: Offset.zero,
                ).animate(animation),
                child: ScaleTransition(
                  scale: Tween<double>(begin: 0.96, end: 1).animate(animation),
                  child: child,
                ),
              ),
            ),
            child: isSelectionMode
                ? Builder(
                    key: const ValueKey('note_selection_bottom_overlay'),
                    builder: (overlayContext) {
                      // 仅在多选模式激活时局部订阅 exportFormat，避免普通列表态无谓依赖 SettingsService
                      final isPdfExportEnabled =
                          overlayContext.select<SettingsService, bool>(
                        (s) => s.exportFormat == 'pdf',
                      );
                      final actions = <NoteSelectionActionItem>[
                        NoteSelectionActionItem(
                          key: const ValueKey('note_batch_action_tags'),
                          icon: Icons.label_outline,
                          label: l10n.batchActionTags,
                          onPressed: hasSelection
                              ? _batchEditTagsForSelectedNotes
                              : null,
                        ),
                        NoteSelectionActionItem(
                          key: const ValueKey('note_batch_action_copy'),
                          icon: Icons.copy_outlined,
                          label: l10n.batchActionCopy,
                          onPressed:
                              hasSelection ? _batchCopySelectedNotesText : null,
                        ),
                        if (isPdfExportEnabled)
                          NoteSelectionActionItem(
                            key: const ValueKey('note_batch_action_pdf'),
                            icon: Icons.picture_as_pdf_outlined,
                            label: l10n.batchActionExportPdf,
                            isPrimary: true,
                            onPressed:
                                hasSelection ? _exportSelectedNotesToPdf : null,
                          ),
                        NoteSelectionActionItem(
                          key: const ValueKey('note_batch_action_delete'),
                          icon: Icons.delete_outline,
                          label: l10n.batchActionDelete,
                          isDestructive: true,
                          onPressed:
                              hasSelection ? _batchDeleteSelectedNotes : null,
                        ),
                      ];

                      return Center(
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: maxWidth),
                          child: Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: horizontalPadding,
                            ),
                            child: NoteSelectionBottomBar(
                              actions: actions,
                              isBusy: isBusy,
                            ),
                          ),
                        ),
                      );
                    },
                  )
                : const SizedBox.shrink(),
          ),
        );
      },
    );
  }
}
