import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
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
  const TrashPage({
    super.key,
    this.onCardBuiltForTest,
    this.onListViewBuiltForTest,
    this.onDateFormatEvaluatedForTest,
    this.nowProviderForTest,
  });

  @visibleForTesting
  final ValueChanged<String?>? onCardBuiltForTest;

  @visibleForTesting
  final VoidCallback? onListViewBuiltForTest;

  @visibleForTesting
  final ValueChanged<String?>? onDateFormatEvaluatedForTest;

  @visibleForTesting
  final DateTime Function()? nowProviderForTest;

  @override
  State<TrashPage> createState() => _TrashPageState();
}

class _TrashQuoteEntry {
  const _TrashQuoteEntry({
    required this.quote,
    required this.deletedAtUtc,
    required this.deletedAtLocal,
  });

  factory _TrashQuoteEntry.fromQuote(Quote quote) {
    final rawDeletedAt = quote.deletedAt;
    final parsed =
        rawDeletedAt == null ? null : DateTime.tryParse(rawDeletedAt);
    return _TrashQuoteEntry(
      quote: quote,
      deletedAtUtc: parsed?.toUtc(),
      deletedAtLocal: parsed?.toLocal(),
    );
  }

  final Quote quote;
  final DateTime? deletedAtUtc;
  final DateTime? deletedAtLocal;
}

class _TrashFormattedMeta {
  const _TrashFormattedMeta({
    required this.deletedAtText,
    required this.remainingDaysText,
  });

  final String deletedAtText;
  final String remainingDaysText;
}

class _TrashPageState extends State<TrashPage> with WidgetsBindingObserver {
  static const int _pageSize = 50;

  bool _isLoading = true;
  bool _isLoadingMore = false;
  bool _hasMore = true;
  bool _loadError = false;
  String? _lastLoadErrorMessage;
  bool _isRunningAction = false;
  int _loadRequestToken = 0;
  int _trashTotalCount = 0;
  List<_TrashQuoteEntry> _trashEntries = const [];
  final Map<_TrashQuoteEntry, _TrashFormattedMeta> _formattedMetaCache =
      Map<_TrashQuoteEntry, _TrashFormattedMeta>.identity();
  int? _cachedRetentionDays;
  String? _cachedLocaleName;
  int? _cachedMinuteBucket;
  int? _cachedLocalDayKey;
  DateTime? _cachedNowLocal;
  DateTime? _cachedNowUtc;
  DateFormat? _cachedWeekdayTimeFormat;
  bool _dayRolloverRefreshScheduled = false;
  Map<String, NoteTag> _tagMap = const {}; // Added
  StreamSubscription<List<NoteTag>>? _categoriesSubscription;
  final ScrollController _scrollController = ScrollController();
  final NoteSelectionController _selectionController =
      NoteSelectionController();

  int get _displayTrashCount =>
      _trashTotalCount > 0 ? _trashTotalCount : _trashEntries.length;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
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
    WidgetsBinding.instance.removeObserver(this);
    _categoriesSubscription?.cancel();
    _scrollController.dispose();
    _selectionController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !mounted) {
      return;
    }
    if (_cachedMinuteBucket == null && _cachedLocalDayKey == null) {
      return;
    }
    final nowLocal = _nowLocal();
    final minuteBucket = _minuteBucket(nowLocal);
    final localDayKey = _localDayKey(nowLocal);
    if (_cachedMinuteBucket == minuteBucket &&
        _cachedLocalDayKey == localDayKey) {
      return;
    }
    if (_trashEntries.isEmpty) {
      _refreshTimeSnapshot(nowLocal);
      return;
    }
    setState(() {
      _refreshTimeSnapshot(nowLocal);
    });
  }

  void _handleScroll() {
    _refreshIfLocalDayChanged();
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
        offset: reset ? 0 : _trashEntries.length,
        limit: _pageSize,
      );
      final countFuture = reset ? db.getDeletedQuotesCount() : null;
      final quotes = await quotesFuture;
      final totalCount =
          countFuture == null ? _trashTotalCount : await countFuture;
      if (!mounted || requestToken != _loadRequestToken) {
        return;
      }
      final parsedEntries =
          quotes.map(_TrashQuoteEntry.fromQuote).toList(growable: false);
      setState(() {
        if (reset) {
          _trashEntries = parsedEntries;
          _formattedMetaCache.clear();
          _cachedMinuteBucket = null;
          _cachedLocalDayKey = null;
        } else {
          _trashEntries = [..._trashEntries, ...parsedEntries];
        }
        _trashTotalCount = totalCount;
        _hasMore = quotes.length == _pageSize;
        _loadError = false;
        _lastLoadErrorMessage = null;
      });
      if (_selectionController.isSelectionMode) {
        final validIds = _trashEntries
            .map((e) => e.quote.id)
            .whereType<String>()
            .where((id) => id.isNotEmpty)
            .toSet();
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
    final remainingEntries = <_TrashQuoteEntry>[];
    for (final entry in _trashEntries) {
      if (entry.quote.id == id) {
        _formattedMetaCache.remove(entry);
      } else {
        remainingEntries.add(entry);
      }
    }
    final remainingTotal =
        _trashTotalCount > 0 ? _trashTotalCount - 1 : remainingEntries.length;

    _trashEntries = remainingEntries;
    _trashTotalCount = remainingTotal;
    if (_trashEntries.length >= _trashTotalCount) {
      _hasMore = false;
    }
    return _trashEntries.isEmpty && _trashTotalCount > 0;
  }

  bool _removeQuotesFromTrash(Set<String> ids, {required int affectedCount}) {
    final remainingEntries = <_TrashQuoteEntry>[];
    for (final entry in _trashEntries) {
      final entryId = entry.quote.id;
      if (entryId != null && ids.contains(entryId)) {
        _formattedMetaCache.remove(entry);
      } else {
        remainingEntries.add(entry);
      }
    }
    final decrement = affectedCount > 0 ? affectedCount : ids.length;
    final remainingTotal = _trashTotalCount > 0
        ? (_trashTotalCount - decrement).clamp(0, _trashTotalCount)
        : remainingEntries.length;

    _trashEntries = remainingEntries;
    _trashTotalCount = remainingTotal;
    if (_trashEntries.length >= _trashTotalCount) {
      _hasMore = false;
    }
    return _trashEntries.isEmpty && _trashTotalCount > 0;
  }

  Future<void> _loadNextPageIfVisibleListWasDrained(bool shouldLoad) async {
    if (!shouldLoad || _isLoadingMore || _isLoading) {
      return;
    }
    await _loadTrashQuotes(reset: false);
  }

  List<String> _loadedTrashIds() {
    return _trashEntries
        .map((e) => e.quote.id)
        .whereType<String>()
        .where((id) => id.isNotEmpty)
        .toList(growable: false);
  }

  void _enterSelectionMode([String? initialId]) {
    if (_isRunningAction || _isLoading || _trashEntries.isEmpty) return;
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

  void _handleCardAction(String id, TrashQuoteCardAction action) {
    if (action == TrashQuoteCardAction.restore) {
      _restoreQuote(id);
    } else {
      _permanentlyDelete(id);
    }
  }

  DateTime _nowLocal() => widget.nowProviderForTest?.call() ?? DateTime.now();

  int _minuteBucket(DateTime localTime) =>
      localTime.millisecondsSinceEpoch ~/ Duration.millisecondsPerMinute;

  int _localDayKey(DateTime localTime) =>
      localTime.year * 10000 + localTime.month * 100 + localTime.day;

  void _refreshTimeSnapshot(DateTime nowLocal) {
    _formattedMetaCache.clear();
    _cachedMinuteBucket = _minuteBucket(nowLocal);
    _cachedLocalDayKey = _localDayKey(nowLocal);
    _cachedNowLocal = nowLocal;
    _cachedNowUtc = nowLocal.toUtc();
  }

  void _refreshIfLocalDayChanged() {
    if (!mounted || _cachedLocalDayKey == null || _trashEntries.isEmpty) {
      return;
    }
    final nowLocal = _nowLocal();
    if (_localDayKey(nowLocal) == _cachedLocalDayKey) {
      return;
    }
    setState(() {
      _refreshTimeSnapshot(nowLocal);
    });
  }

  void _scheduleDayRolloverRefresh() {
    if (_dayRolloverRefreshScheduled) {
      return;
    }
    _dayRolloverRefreshScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _dayRolloverRefreshScheduled = false;
      if (!mounted) {
        return;
      }
      setState(() {});
    });
  }

  void _ensureFormatCacheValid({
    required int retentionDays,
    required String localeName,
  }) {
    final nowLocal = _nowLocal();
    final minuteBucket = _minuteBucket(nowLocal);
    final localDayKey = _localDayKey(nowLocal);
    final localeChanged = _cachedLocaleName != localeName;
    final cacheInvalid = localeChanged ||
        _cachedRetentionDays != retentionDays ||
        _cachedMinuteBucket != minuteBucket ||
        _cachedLocalDayKey != localDayKey;

    if (cacheInvalid) {
      if (localeChanged) {
        _cachedWeekdayTimeFormat = null;
      }
      _cachedRetentionDays = retentionDays;
      _cachedLocaleName = localeName;
      _refreshTimeSnapshot(nowLocal);
    }
  }

  _TrashFormattedMeta _getFormattedMeta(
    _TrashQuoteEntry entry, {
    required AppLocalizations l10n,
    required String localeName,
    required int retentionDays,
  }) {
    final currentLocal = _nowLocal();
    final currentDayKey = _localDayKey(currentLocal);
    if (_cachedLocalDayKey != null && _cachedLocalDayKey != currentDayKey) {
      _refreshTimeSnapshot(currentLocal);
      _scheduleDayRolloverRefresh();
    }

    final cached = _formattedMetaCache[entry];
    if (cached != null) {
      return cached;
    }

    widget.onDateFormatEvaluatedForTest?.call(entry.quote.id);

    final nowLocal = _cachedNowLocal ?? currentLocal;
    final nowUtc = _cachedNowUtc ?? nowLocal.toUtc();

    final String deletedAtText;
    final deletedLocal = entry.deletedAtLocal;
    if (deletedLocal == null) {
      deletedAtText = l10n.deletedAt('-');
    } else {
      final today = DateTime(nowLocal.year, nowLocal.month, nowLocal.day);
      final yesterday = today.subtract(const Duration(days: 1));
      final weekAgo = nowLocal.subtract(const Duration(days: 7));
      final dateOnly = DateTime(
        deletedLocal.year,
        deletedLocal.month,
        deletedLocal.day,
      );
      final weekdayFormat = (dateOnly != today &&
              dateOnly != yesterday &&
              deletedLocal.isAfter(weekAgo))
          ? (_cachedWeekdayTimeFormat ??= DateFormat('EEE HH:mm', localeName))
          : null;
      deletedAtText = l10n.deletedAt(
        TimeUtils.formatRelativeDateTimeWithL10n(
          l10n,
          deletedLocal,
          localeName: localeName,
          now: nowLocal,
          weekdayTimeFormat: weekdayFormat,
        ),
      );
    }

    final String remainingDaysText;
    final deletedUtc = entry.deletedAtUtc;
    if (deletedUtc == null) {
      remainingDaysText = l10n.trashRemainingDays(retentionDays);
    } else {
      final elapsed = nowUtc.difference(deletedUtc).inDays;
      final left = (retentionDays - elapsed).clamp(0, retentionDays);
      remainingDaysText = l10n.trashRemainingDays(left);
    }

    final meta = _TrashFormattedMeta(
      deletedAtText: deletedAtText,
      remainingDaysText: remainingDaysText,
    );
    _formattedMetaCache[entry] = meta;
    return meta;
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
        _trashEntries = const [];
        _formattedMetaCache.clear();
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
    final retentionDays = context.select<SettingsService, int>(
      (settings) => settings.trashRetentionDays,
    );
    final localeName = Localizations.localeOf(context).toString();
    final hasTrash = _displayTrashCount > 0;
    final bottomPadding = MediaQuery.paddingOf(context).bottom;

    _ensureFormatCacheValid(
      retentionDays: retentionDays,
      localeName: localeName,
    );

    final Widget bodyChild;
    if (_isLoading) {
      bodyChild = const Center(child: CircularProgressIndicator());
    } else if (_loadError) {
      bodyChild = _buildErrorState(l10n);
    } else if (!hasTrash) {
      bodyChild = _buildEmptyState(l10n, colorScheme, theme);
    } else {
      widget.onListViewBuiltForTest?.call();
      bodyChild = Stack(
        children: [
          RefreshIndicator(
            onRefresh: () => _loadTrashQuotes(reset: true),
            child: ListView.builder(
              controller: _scrollController,
              physics: const AlwaysScrollableScrollPhysics(),
              padding: EdgeInsets.zero,
              // +1 for the info banner at the top, +1 for the trailing bottom spacer
              itemCount:
                  _trashEntries.length + 1 + (_isLoadingMore ? 1 : 0) + 1,
              itemBuilder: (context, index) {
                if (index == 0) {
                  return _buildInfoBanner(
                    l10n,
                    theme,
                    colorScheme,
                  );
                }
                final itemIndex = index - 1;
                if (itemIndex < _trashEntries.length) {
                  final entry = _trashEntries[itemIndex];
                  final formatted = _getFormattedMeta(
                    entry,
                    l10n: l10n,
                    localeName: localeName,
                    retentionDays: retentionDays,
                  );
                  return _TrashRowSelectionScope(
                    quote: entry.quote,
                    deletedAtText: formatted.deletedAtText,
                    remainingDaysText: formatted.remainingDaysText,
                    actionsEnabled:
                        !_isRunningAction && !_isLoadingMore && !_isLoading,
                    tagMap: _tagMap,
                    controller: _selectionController,
                    onEnterSelectionMode: _enterSelectionMode,
                    onToggleSelection: _toggleSelection,
                    onActionSelected: _handleCardAction,
                    onCardBuiltForTest: widget.onCardBuiltForTest,
                  );
                }
                if (_isLoadingMore && itemIndex == _trashEntries.length) {
                  return const Padding(
                    padding: EdgeInsets.symmetric(vertical: 16),
                    child: Center(
                      child: CircularProgressIndicator(),
                    ),
                  );
                }
                return ValueListenableBuilder<bool>(
                  valueListenable:
                      _selectionController.isSelectionModeListenable,
                  builder: (context, isSelectionMode, _) {
                    return SizedBox(
                      key: const ValueKey('trash_list_bottom_spacer'),
                      height: isSelectionMode ? bottomPadding + 116 : 32,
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
      );
    }

    return ValueListenableBuilder<bool>(
      valueListenable: _selectionController.isSelectionModeListenable,
      child: bodyChild,
      builder: (context, isSelectionMode, child) {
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
            body: child,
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

/// 回收站行级局部多选状态监听作用域：仅在「多选模式开关」或「本行选中态」实际翻转时
/// 重建本行 [TrashQuoteCard]，并缓存行级回调以消除局部重建时的闭包分配。
class _TrashRowSelectionScope extends StatefulWidget {
  const _TrashRowSelectionScope({
    required this.quote,
    required this.deletedAtText,
    required this.remainingDaysText,
    required this.actionsEnabled,
    required this.tagMap,
    required this.controller,
    required this.onEnterSelectionMode,
    required this.onToggleSelection,
    required this.onActionSelected,
    this.onCardBuiltForTest,
  });

  final Quote quote;
  final String deletedAtText;
  final String remainingDaysText;
  final bool actionsEnabled;
  final Map<String, NoteTag> tagMap;
  final NoteSelectionController controller;
  final void Function(String id) onEnterSelectionMode;
  final void Function(String id) onToggleSelection;
  final void Function(String id, TrashQuoteCardAction action) onActionSelected;
  final ValueChanged<String?>? onCardBuiltForTest;

  @override
  State<_TrashRowSelectionScope> createState() =>
      _TrashRowSelectionScopeState();
}

class _TrashRowSelectionScopeState extends State<_TrashRowSelectionScope> {
  late bool _selectionMode;
  late bool _isSelected;

  late final VoidCallback _onLongPress = _handleLongPress;
  late final VoidCallback _onToggleSelection = _handleToggleSelection;
  late final ValueChanged<TrashQuoteCardAction> _onActionSelected =
      _handleActionSelected;

  @override
  void initState() {
    super.initState();
    _syncCurrentState();
    _attachListeners();
  }

  @override
  void didUpdateWidget(covariant _TrashRowSelectionScope oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller) ||
        oldWidget.quote.id != widget.quote.id) {
      _detachListeners(oldWidget.controller, oldWidget.quote.id);
      _syncCurrentState();
      _attachListeners();
    }
  }

  void _syncCurrentState() {
    final id = widget.quote.id;
    _selectionMode = widget.controller.isSelectionMode;
    _isSelected = _selectionMode &&
        id != null &&
        id.isNotEmpty &&
        widget.controller.isSelected(id);
  }

  void _attachListeners() {
    widget.controller.isSelectionModeListenable
        .addListener(_handleSelectionChanged);
    final id = widget.quote.id;
    if (id != null && id.isNotEmpty) {
      widget.controller.addItemSelectionListener(id, _handleSelectionChanged);
    }
  }

  void _detachListeners(NoteSelectionController controller, String? quoteId) {
    controller.isSelectionModeListenable
        .removeListener(_handleSelectionChanged);
    if (quoteId != null && quoteId.isNotEmpty) {
      controller.removeItemSelectionListener(quoteId, _handleSelectionChanged);
    }
  }

  void _handleSelectionChanged() {
    if (!mounted) return;
    final id = widget.quote.id;
    final nextMode = widget.controller.isSelectionMode;
    final nextSelected = nextMode &&
        id != null &&
        id.isNotEmpty &&
        widget.controller.isSelected(id);
    if (nextMode == _selectionMode && nextSelected == _isSelected) {
      return;
    }
    setState(() {
      _selectionMode = nextMode;
      _isSelected = nextSelected;
    });
  }

  void _handleLongPress() {
    final id = widget.quote.id;
    if (id == null || id.isEmpty) return;
    widget.onEnterSelectionMode(id);
  }

  void _handleToggleSelection() {
    final id = widget.quote.id;
    if (id == null || id.isEmpty) return;
    widget.onToggleSelection(id);
  }

  void _handleActionSelected(TrashQuoteCardAction action) {
    final id = widget.quote.id;
    if (id == null || id.isEmpty) return;
    widget.onActionSelected(id, action);
  }

  @override
  void dispose() {
    _detachListeners(widget.controller, widget.quote.id);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    widget.onCardBuiltForTest?.call(widget.quote.id);
    final id = widget.quote.id;
    final hasValidId = id != null && id.isNotEmpty;
    return TrashQuoteCard(
      quote: widget.quote,
      deletedAtText: widget.deletedAtText,
      remainingDaysText: widget.remainingDaysText,
      actionsEnabled: widget.actionsEnabled,
      selectionMode: _selectionMode,
      isSelected: _isSelected,
      onLongPress: hasValidId ? _onLongPress : null,
      onToggleSelection: hasValidId ? _onToggleSelection : null,
      onActionSelected: hasValidId ? _onActionSelected : null,
      tagMap: widget.tagMap,
    );
  }
}
