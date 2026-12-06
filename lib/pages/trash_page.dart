import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../controllers/note_selection_controller.dart';
import '../gen_l10n/app_localizations.dart';
import '../models/note_tag.dart'; // Added
import '../models/quote_model.dart';
import '../services/database_service.dart';
import '../services/settings_service.dart';
import '../theme/theme_style.dart';
import '../utils/app_logger.dart';
import '../utils/aptabase_helper.dart';
import '../utils/time_utils.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/selection/note_selection_overlay_bar.dart';
import '../widgets/trash_quote_card.dart';

class TrashPage extends StatefulWidget {
  const TrashPage({super.key});

  @override
  State<TrashPage> createState() => _TrashPageState();
}

class _TrashPageState extends State<TrashPage> {
  static const int _pageSize = 50;

  bool _isLoading = true;
  bool _isLoadingMore = false;
  bool _hasMore = true;
  bool _loadError = false;
  String? _lastLoadErrorMessage;
  bool _isRunningAction = false;
  int _loadRequestToken = 0;
  int _trashTotalCount = 0;
  List<Quote> _trashQuotes = const [];
  Map<String, NoteTag> _tagMap = const {}; // Added
  StreamSubscription<List<NoteTag>>? _categoriesSubscription;
  final ScrollController _scrollController = ScrollController();
  final NoteSelectionController _selectionController =
      NoteSelectionController();

  int get _displayTrashCount =>
      _trashTotalCount > 0 ? _trashTotalCount : _trashQuotes.length;

  @override
  void initState() {
    super.initState();
    AptabaseHelper.trackPageView('trash');
    _scrollController.addListener(_handleScroll);
    _categoriesSubscription =
        context.read<DatabaseService>().watchTags().listen(
      (tags) {
        if (!mounted) {
          return;
        }
        setState(() {
          _tagMap = {for (var tag in tags) tag.id: tag};
        });
      },
    );
    _loadTrashQuotes();
  }

  @override
  void dispose() {
    _categoriesSubscription?.cancel();
    _scrollController.dispose();
    _selectionController.dispose();
    super.dispose();
  }

  void _handleScroll() {
    if (!_scrollController.hasClients ||
        _isLoading ||
        _isLoadingMore ||
        !_hasMore) {
      return;
    }
    final position = _scrollController.position;
    if (position.pixels >= position.maxScrollExtent - 200) {
      _loadMoreTrashQuotes();
    }
  }

  Future<void> _loadTrashQuotes({bool reset = true}) async {
    final db = context.read<DatabaseService>();
    final requestToken = ++_loadRequestToken;
    if (reset) {
      setState(() {
        _isLoading = true;
        _hasMore = true;
        _loadError = false;
        _lastLoadErrorMessage = null;
      });
    } else {
      setState(() {
        _isLoadingMore = true;
      });
    }

    try {
      final quotesFuture = db.getDeletedQuotes(
        offset: reset ? 0 : _trashQuotes.length,
        limit: _pageSize,
      );
      final countFuture = reset ? db.getDeletedQuotesCount() : null;
      final quotes = await quotesFuture;
      final totalCount =
          countFuture == null ? _trashTotalCount : await countFuture;
      if (!mounted || requestToken != _loadRequestToken) {
        return;
      }
      setState(() {
        _trashQuotes = reset ? quotes : [..._trashQuotes, ...quotes];
        _trashTotalCount = totalCount;
        _hasMore = quotes.length == _pageSize;
        _loadError = false;
        _lastLoadErrorMessage = null;
      });
      if (_selectionController.isSelectionMode) {
        final validIds =
            _trashQuotes.map((q) => q.id).whereType<String>().toSet();
        _selectionController.pruneNotIn(validIds, exitIfEmpty: true);
      }
    } catch (e, stackTrace) {
      logError(
        '加载回收站失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'TrashPage',
      );
      if (!mounted || requestToken != _loadRequestToken) {
        return;
      }
      setState(() {
        if (reset) {
          _loadError = true;
        }
        _lastLoadErrorMessage = e.toString();
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content:
              Text(AppLocalizations.of(context).refreshFailed(e.toString())),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } finally {
      if (mounted && requestToken == _loadRequestToken) {
        setState(() {
          _isLoading = false;
          _isLoadingMore = false;
        });
      }
    }
  }

  Future<void> _loadMoreTrashQuotes() async {
    if (_isLoading || _isLoadingMore || !_hasMore) {
      return;
    }
    await _loadTrashQuotes(reset: false);
  }

  bool _removeQuoteFromTrash(String id) {
    final remainingQuotes =
        _trashQuotes.where((quote) => quote.id != id).toList();
    final remainingTotal =
        _trashTotalCount > 0 ? _trashTotalCount - 1 : remainingQuotes.length;

    _trashQuotes = remainingQuotes;
    _trashTotalCount = remainingTotal;
    if (_trashQuotes.length >= _trashTotalCount) {
      _hasMore = false;
    }
    return _trashQuotes.isEmpty && _trashTotalCount > 0;
  }

  bool _removeQuotesFromTrash(Set<String> ids, {required int affectedCount}) {
    final remainingQuotes = _trashQuotes
        .where((quote) => quote.id == null || !ids.contains(quote.id))
        .toList();
    final decrement = affectedCount > 0 ? affectedCount : ids.length;
    final remainingTotal = _trashTotalCount > 0
        ? (_trashTotalCount - decrement).clamp(0, _trashTotalCount)
        : remainingQuotes.length;

    _trashQuotes = remainingQuotes;
    _trashTotalCount = remainingTotal;
    if (_trashQuotes.length >= _trashTotalCount) {
      _hasMore = false;
    }
    return _trashQuotes.isEmpty && _trashTotalCount > 0;
  }

  Future<void> _loadNextPageIfVisibleListWasDrained(bool shouldLoad) async {
    if (!shouldLoad || _isLoadingMore || _isLoading) {
      return;
    }
    await _loadTrashQuotes(reset: false);
  }

  List<String> _loadedTrashIds() {
    return _trashQuotes
        .map((q) => q.id)
        .whereType<String>()
        .toList(growable: false);
  }

  void _enterSelectionMode([String? initialId]) {
    if (_isRunningAction || _isLoading || _trashQuotes.isEmpty) return;
    HapticFeedback.selectionClick();
    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    _selectionController.enter(initialId);
  }

  void _toggleSelection(String id) {
    if (_isRunningAction) return;
    HapticFeedback.selectionClick();
    _selectionController.toggle(id);
  }

  void _exitSelectionMode() {
    if (_isRunningAction) return;
    _selectionController.exit();
  }

  void _toggleSelectAllLoaded() {
    if (_isRunningAction) return;
    HapticFeedback.selectionClick();
    _selectionController.toggleSelectAll(_loadedTrashIds());
  }

  Future<void> _reconcileTrashAfterBatch(
    List<String> selectedIds, {
    required int affectedCount,
  }) async {
    if (affectedCount == selectedIds.length) {
      late final bool shouldLoadNextPage;
      setState(() {
        shouldLoadNextPage = _removeQuotesFromTrash(
          selectedIds.toSet(),
          affectedCount: affectedCount,
        );
      });
      await _loadNextPageIfVisibleListWasDrained(shouldLoadNextPage);
      return;
    }
    // 部分或全部条目已通过其他途径恢复/清除，或因墓碑被跳过，重新加载以保证列表精确一致
    await _loadTrashQuotes(reset: true);
  }

  Future<void> _batchRestoreSelected() async {
    if (_isRunningAction ||
        _isLoadingMore ||
        _isLoading ||
        _selectionController.isEmpty) {
      return;
    }
    final l10n = AppLocalizations.of(context);
    final selectedIds =
        _selectionController.selectedIds.toList(growable: false);

    setState(() {
      _isRunningAction = true;
    });
    try {
      final restoredCount =
          await context.read<DatabaseService>().batchRestoreQuotes(selectedIds);
      if (!mounted) return;
      _selectionController.exit();
      await _reconcileTrashAfterBatch(
        selectedIds,
        affectedCount: restoredCount,
      );
      if (!mounted) return;
      if (restoredCount > 0) {
        AppSnackBar.success(context, l10n.batchRestoredCount(restoredCount));
      } else {
        AppSnackBar.info(context, l10n.batchRestoredCount(0));
      }
    } catch (e, stackTrace) {
      logError(
        '批量恢复回收站笔记失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'TrashPage',
      );
      if (!mounted) return;
      AppSnackBar.error(context, l10n.restoreFailed);
    } finally {
      if (mounted) {
        setState(() {
          _isRunningAction = false;
        });
      }
    }
  }

  Future<void> _batchPermanentlyDeleteSelected() async {
    if (_isRunningAction ||
        _isLoadingMore ||
        _isLoading ||
        _selectionController.isEmpty) {
      return;
    }
    final l10n = AppLocalizations.of(context);
    final colorScheme = Theme.of(context).colorScheme;
    final selectedIds =
        _selectionController.selectedIds.toList(growable: false);
    final count = selectedIds.length;

    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(l10n.batchPermanentlyDeleteTitle(count)),
          content: Text(l10n.batchPermanentlyDeleteConfirmation(count)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(l10n.cancel),
            ),
            TextButton(
              key: const ValueKey('trash_batch_delete_confirm_button'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              style: TextButton.styleFrom(foregroundColor: colorScheme.error),
              child: Text(l10n.permanentlyDelete),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;

      setState(() {
        _isRunningAction = true;
      });
      final deletedCount = await context
          .read<DatabaseService>()
          .batchPermanentlyDeleteQuotes(selectedIds);
      if (!mounted) return;
      _selectionController.exit();
      await _reconcileTrashAfterBatch(
        selectedIds,
        affectedCount: deletedCount,
      );
      if (!mounted) return;
      if (deletedCount > 0) {
        AppSnackBar.success(
          context,
          l10n.batchPermanentlyDeletedCount(deletedCount),
        );
      } else {
        AppSnackBar.info(context, l10n.batchPermanentlyDeletedCount(0));
      }
    } catch (e, stackTrace) {
      logError(
        '批量永久删除回收站笔记失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'TrashPage',
      );
      if (!mounted) return;
      AppSnackBar.error(context, l10n.deleteFailedSimple);
    } finally {
      if (mounted) {
        setState(() {
          _isRunningAction = false;
        });
      }
    }
  }

  String _deletedAtText(BuildContext context, Quote quote) {
    final l10n = AppLocalizations.of(context);
    final deletedAt = quote.deletedAt;
    if (deletedAt == null) {
      return l10n.deletedAt('-');
    }
    final date = DateTime.tryParse(deletedAt);
    if (date == null) {
      return l10n.deletedAt('-');
    }
    // Use relative date format for better readability (e.g., "Today 14:30" vs "2025-06-21 14:30")
    return l10n.deletedAt(
        TimeUtils.formatRelativeDateTimeLocalized(context, date.toLocal()));
  }

  String _remainingDaysText(
    BuildContext context,
    Quote quote,
    int retentionDays,
  ) {
    final l10n = AppLocalizations.of(context);
    final deletedAt = quote.deletedAt;
    if (deletedAt == null) {
      return l10n.trashRemainingDays(retentionDays);
    }
    final deletedTime = DateTime.tryParse(deletedAt)?.toUtc();
    if (deletedTime == null) {
      return l10n.trashRemainingDays(retentionDays);
    }
    final elapsed = DateTime.now().toUtc().difference(deletedTime).inDays;
    final left = (retentionDays - elapsed).clamp(0, retentionDays);
    return l10n.trashRemainingDays(left);
  }

  Future<void> _showTrashRetentionSelector() async {
    final l10n = AppLocalizations.of(context);
    final settingsService = context.read<SettingsService>();
    final current = settingsService.trashRetentionDays;
    final theme = Theme.of(context);
    try {
      final selected = await showModalBottomSheet<int>(
        context: context,
        backgroundColor: theme.colorScheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(AppShapeTokens.of(context).dialogRadius),
          ),
        ),
        builder: (context) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 16.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 24, vertical: 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          l10n.trashRetentionPeriod,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 20),
                        tooltip: MaterialLocalizations.of(context)
                            .closeButtonTooltip,
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                  leading: const Icon(Icons.history_toggle_off_rounded),
                  title: Text(l10n.trashRetentionOption7Days),
                  trailing: current == 7
                      ? Icon(Icons.check_circle_rounded,
                          color: theme.colorScheme.primary)
                      : null,
                  onTap: () => Navigator.of(context).pop(7),
                ),
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                  leading: const Icon(Icons.history_toggle_off_rounded),
                  title: Text(l10n.trashRetentionOption30Days),
                  trailing: current == 30
                      ? Icon(Icons.check_circle_rounded,
                          color: theme.colorScheme.primary)
                      : null,
                  onTap: () => Navigator.of(context).pop(30),
                ),
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                  leading: const Icon(Icons.history_toggle_off_rounded),
                  title: Text(l10n.trashRetentionOption90Days),
                  trailing: current == 90
                      ? Icon(Icons.check_circle_rounded,
                          color: theme.colorScheme.primary)
                      : null,
                  onTap: () => Navigator.of(context).pop(90),
                ),
              ],
            ),
          ),
        ),
      );
      if (selected == null || selected == current) {
        return;
      }
      await settingsService.setTrashRetentionDays(selected);
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.success),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (e, stackTrace) {
      logError(
        '设置回收站保留期失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'TrashPage',
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.error),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  Future<void> _restoreQuote(String id) async {
    if (_isRunningAction || _isLoadingMore || _isLoading) {
      return;
    }
    setState(() {
      _isRunningAction = true;
    });
    try {
      await context.read<DatabaseService>().restoreQuote(id);
      if (!mounted) {
        return;
      }
      late final bool shouldLoadNextPage;
      setState(() {
        shouldLoadNextPage = _removeQuoteFromTrash(id);
      });
      await _loadNextPageIfVisibleListWasDrained(shouldLoadNextPage);
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).noteRestored),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (e, stackTrace) {
      logError(
        '恢复回收站笔记失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'TrashPage',
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).restoreFailed),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isRunningAction = false;
        });
      }
    }
  }

  Future<void> _permanentlyDelete(String id) async {
    if (_isRunningAction || _isLoadingMore || _isLoading) {
      return;
    }
    final l10n = AppLocalizations.of(context);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l10n.permanentlyDelete),
          content: Text(l10n.permanentlyDeleteConfirmation),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(l10n.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(l10n.permanentlyDelete),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) {
        return;
      }

      setState(() {
        _isRunningAction = true;
      });
      await context.read<DatabaseService>().permanentlyDeleteQuote(id);
      if (!mounted) {
        return;
      }
      late final bool shouldLoadNextPage;
      setState(() {
        shouldLoadNextPage = _removeQuoteFromTrash(id);
      });
      await _loadNextPageIfVisibleListWasDrained(shouldLoadNextPage);
    } catch (e, stackTrace) {
      logError(
        '永久删除回收站笔记失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'TrashPage',
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.deleteFailed(e.toString())),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isRunningAction = false;
        });
      }
    }
  }

  Future<void> _emptyTrash() async {
    if (_isRunningAction ||
        _isLoadingMore ||
        _isLoading ||
        _displayTrashCount == 0) {
      return;
    }
    final l10n = AppLocalizations.of(context);
    try {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(l10n.emptyTrash),
          content: Text(l10n.emptyTrashConfirmation),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(l10n.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(l10n.emptyTrash),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) {
        return;
      }

      setState(() {
        _isRunningAction = true;
      });
      await context.read<DatabaseService>().emptyTrash();
      if (!mounted) {
        return;
      }
      setState(() {
        _trashQuotes = const [];
        _trashTotalCount = 0;
        _hasMore = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.trashEmptied),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (e, stackTrace) {
      logError(
        '清空回收站失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'TrashPage',
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.deleteFailed(e.toString())),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isRunningAction = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final retentionDays = context.watch<SettingsService>().trashRetentionDays;
    final hasTrash = _displayTrashCount > 0;
    final bottomPadding = MediaQuery.paddingOf(context).bottom;

    return ValueListenableBuilder<bool>(
      valueListenable: _selectionController.isSelectionModeListenable,
      builder: (context, isSelectionMode, _) {
        return PopScope(
          canPop: !isSelectionMode,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && isSelectionMode) {
              _exitSelectionMode();
            }
          },
          child: Scaffold(
            appBar: _buildAppBar(
              context: context,
              l10n: l10n,
              hasTrash: hasTrash,
              isSelectionMode: isSelectionMode,
            ),
            body: _isLoading
                ? const Center(child: CircularProgressIndicator())
                : _loadError
                    ? _buildErrorState(l10n)
                    : !hasTrash
                        ? _buildEmptyState(l10n, colorScheme, theme)
                        : Stack(
                            children: [
                              RefreshIndicator(
                                onRefresh: () => _loadTrashQuotes(reset: true),
                                child: ListView.builder(
                                  controller: _scrollController,
                                  physics:
                                      const AlwaysScrollableScrollPhysics(),
                                  padding: EdgeInsets.only(
                                    bottom: isSelectionMode
                                        ? bottomPadding + 116
                                        : 32,
                                  ),
                                  // +1 for the info banner at the top
                                  itemCount: _trashQuotes.length +
                                      1 +
                                      (_isLoadingMore ? 1 : 0),
                                  itemBuilder: (context, index) {
                                    if (index == 0) {
                                      return _buildInfoBanner(
                                        l10n,
                                        theme,
                                        colorScheme,
                                      );
                                    }
                                    final itemIndex = index - 1;
                                    if (itemIndex >= _trashQuotes.length) {
                                      return const Padding(
                                        padding:
                                            EdgeInsets.symmetric(vertical: 16),
                                        child: Center(
                                          child: CircularProgressIndicator(),
                                        ),
                                      );
                                    }
                                    final quote = _trashQuotes[itemIndex];
                                    final id = quote.id;
                                    return ListenableBuilder(
                                      listenable: _selectionController,
                                      builder: (context, _) {
                                        final selectionActive =
                                            _selectionController
                                                .isSelectionMode;
                                        final isSelected = selectionActive &&
                                            id != null &&
                                            _selectionController.isSelected(id);
                                        return TrashQuoteCard(
                                          quote: quote,
                                          deletedAtText:
                                              _deletedAtText(context, quote),
                                          remainingDaysText: _remainingDaysText(
                                            context,
                                            quote,
                                            retentionDays,
                                          ),
                                          actionsEnabled: !_isRunningAction &&
                                              !_isLoadingMore &&
                                              !_isLoading,
                                          selectionMode: selectionActive,
                                          isSelected: isSelected,
                                          onLongPress: id == null
                                              ? null
                                              : () => _enterSelectionMode(id),
                                          onToggleSelection: id == null
                                              ? null
                                              : () => _toggleSelection(id),
                                          onActionSelected: id == null
                                              ? null
                                              : (action) {
                                                  if (action ==
                                                      TrashQuoteCardAction
                                                          .restore) {
                                                    _restoreQuote(id);
                                                  } else {
                                                    _permanentlyDelete(id);
                                                  }
                                                },
                                          tagMap: _tagMap,
                                        );
                                      },
                                    );
                                  },
                                ),
                              ),
                              _buildTrashSelectionBottomBar(
                                context: context,
                                l10n: l10n,
                                bottomPadding: bottomPadding,
                              ),
                            ],
                          ),
          ),
        );
      },
    );
  }

  PreferredSizeWidget _buildAppBar({
    required BuildContext context,
    required AppLocalizations l10n,
    required bool hasTrash,
    required bool isSelectionMode,
  }) {
    if (!isSelectionMode) {
      return AppBar(
        title: Text(
          hasTrash ? l10n.trashCount(_displayTrashCount) : l10n.trash,
        ),
        actions: [
          if (hasTrash)
            IconButton(
              key: const ValueKey('trash_select_mode_button'),
              icon: const Icon(Icons.checklist_rounded),
              onPressed: (_isLoadingMore || _isLoading || _isRunningAction)
                  ? null
                  : () => _enterSelectionMode(),
              tooltip: l10n.multiSelectMenu,
            ),
          IconButton(
            icon: const Icon(Icons.settings_outlined),
            onPressed: _showTrashRetentionSelector,
            tooltip: l10n.trashRetentionPeriod,
          ),
          if (hasTrash)
            TextButton(
              onPressed: (_isLoadingMore || _isLoading || _isRunningAction)
                  ? null
                  : _emptyTrash,
              child: Text(l10n.emptyTrash),
            ),
        ],
      );
    }

    return PreferredSize(
      preferredSize: const Size.fromHeight(kToolbarHeight),
      child: ListenableBuilder(
        listenable: _selectionController,
        builder: (context, _) {
          final loadedIds = _loadedTrashIds();
          final isAllLoaded =
              _selectionController.isAllLoadedSelected(loadedIds);
          final selectedCount = _selectionController.selectedCount;
          final theme = Theme.of(context);
          final colorScheme = theme.colorScheme;
          return AppBar(
            // 选择态换一层更深的容器色，和底部浮岛同一色阶，一眼可辨「正在批量操作」。
            backgroundColor: colorScheme.surfaceContainerHigh,
            surfaceTintColor: Colors.transparent,
            leading: IconButton(
              key: const ValueKey('trash_selection_cancel_button'),
              icon: const Icon(Icons.close),
              tooltip: l10n.cancel,
              onPressed: _isRunningAction ? null : _exitSelectionMode,
            ),
            title: AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              layoutBuilder: (currentChild, previousChildren) => Stack(
                alignment: AlignmentDirectional.centerStart,
                children: [
                  ...previousChildren,
                  if (currentChild != null) currentChild,
                ],
              ),
              transitionBuilder: (child, animation) => FadeTransition(
                opacity: animation,
                child: SlideTransition(
                  position: Tween<Offset>(
                    begin: const Offset(0, 0.3),
                    end: Offset.zero,
                  ).animate(animation),
                  child: child,
                ),
              ),
              child: KeyedSubtree(
                key: ValueKey<int>(selectedCount),
                child: Text(
                  l10n.selectionModeCount(selectedCount),
                  key: const ValueKey('trash_selection_count_text'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: selectedCount > 0
                        ? colorScheme.onSurface
                        : colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
            actions: [
              TextButton(
                key: const ValueKey('trash_selection_toggle_all_button'),
                onPressed: (_isRunningAction || loadedIds.isEmpty)
                    ? null
                    : _toggleSelectAllLoaded,
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 180),
                  child: Text(
                    isAllLoaded ? l10n.deselectAllLoaded : l10n.selectAllLoaded,
                    key: ValueKey<bool>(isAllLoaded),
                  ),
                ),
              ),
              const SizedBox(width: 4),
            ],
          );
        },
      ),
    );
  }

  Widget _buildTrashSelectionBottomBar({
    required BuildContext context,
    required AppLocalizations l10n,
    required double bottomPadding,
  }) {
    return ListenableBuilder(
      listenable: _selectionController,
      builder: (context, _) {
        final isSelectionMode = _selectionController.isSelectionMode;
        final hasSelection = _selectionController.isNotEmpty;
        final isBusy = _isRunningAction || _isLoadingMore || _isLoading;

        final actions = <NoteSelectionActionItem>[
          NoteSelectionActionItem(
            key: const ValueKey('trash_batch_action_restore'),
            icon: Icons.restore_outlined,
            label: l10n.batchActionRestore,
            isPrimary: true,
            onPressed: hasSelection ? _batchRestoreSelected : null,
          ),
          NoteSelectionActionItem(
            key: const ValueKey('trash_batch_action_delete'),
            icon: Icons.delete_forever_outlined,
            label: l10n.batchActionPermanentlyDelete,
            isDestructive: true,
            onPressed: hasSelection ? _batchPermanentlyDeleteSelected : null,
          ),
        ];

        return Positioned(
          bottom: bottomPadding + 16.0,
          left: 12,
          right: 12,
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
                ? Center(
                    key: const ValueKey('trash_selection_bottom_overlay_frame'),
                    // 宽屏 / 桌面端收成居中浮岛，和笔记主页的批量栏同宽同形。
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 480),
                      child: NoteSelectionBottomBar(
                        key: const ValueKey('trash_selection_bottom_overlay'),
                        actions: actions,
                        isBusy: isBusy,
                      ),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        );
      },
    );
  }

  Widget _buildInfoBanner(
      AppLocalizations l10n, ThemeData theme, ColorScheme colorScheme) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(32, 12, 32, 20),
      child: Text(
        l10n.trashRetentionHint,
        textAlign: TextAlign.center,
        style: theme.textTheme.bodySmall?.copyWith(
          color: colorScheme.onSurfaceVariant,
          height: 1.5,
        ),
      ),
    );
  }

  Widget _buildEmptyState(
      AppLocalizations l10n, ColorScheme colorScheme, ThemeData theme) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 48),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.delete_outline_rounded,
              size: 72,
              color: colorScheme.surfaceContainerHighest,
            ),
            const SizedBox(height: 24),
            Text(
              l10n.trashEmpty,
              style: theme.textTheme.titleMedium
                  ?.copyWith(color: colorScheme.onSurface),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 12),
            Text(
              l10n.trashEmptyHint,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
                height: 1.5,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorState(AppLocalizations l10n) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, size: 48),
            const SizedBox(height: 16),
            Text(
              l10n.refreshFailed(_lastLoadErrorMessage ?? '-'),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: () => _loadTrashQuotes(reset: true),
              child: Text(l10n.retry),
            ),
          ],
        ),
      ),
    );
  }
}
