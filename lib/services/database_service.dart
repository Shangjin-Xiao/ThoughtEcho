import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:shared_preferences/shared_preferences.dart';
// 仅在 Windows 平台下使用 sqflite_common_ffi，其它平台直接使用 sqflite 默认实现
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';

import '../models/note_tag.dart';
import '../models/quote_map_point.dart';
import '../models/quote_model.dart';
import '../models/app_settings.dart';

import 'package:uuid/uuid.dart';

import '../utils/app_logger.dart';
import '../utils/aptabase_helper.dart';
import '../utils/database_platform_init.dart';
import '../utils/expiring_cache.dart';
import '../utils/lww_utils.dart';
import '../utils/sentry_database_tracing.dart';
import '../utils/sqlite_type_utils.dart';
import 'large_file_manager.dart';
import 'media_path_repair_service.dart';
import 'media_reference_service.dart';
import 'app_preferences_service.dart';
import 'unified_log_service.dart';
import 'location_service.dart';
import '../models/import_cleanup_stats.dart';
import '../models/merge_report.dart';
import 'database_schema_manager.dart';
import 'database_backup_service.dart';
import 'database_health_service.dart';
import 'data_directory_service.dart';
import '../utils/note_list_load_more_profile.dart';

part 'database/database_cache_mixin.dart';
part 'database/quote_row_parser.dart';
part 'database/database_query_mixin.dart';
part 'database/database_query_helpers_mixin.dart';
part 'database/database_quote_crud_mixin.dart';
part 'database/database_favorite_mixin.dart';
part 'database/database_tag_mixin.dart';
part 'database/database_tag_init_mixin.dart';
part 'database/database_hidden_tag_mixin.dart';
part 'database/database_trash_mixin.dart';
part 'database/database_pagination_mixin.dart';
part 'database/database_import_export_mixin.dart';
part 'database/database_migration_mixin.dart';

enum QuoteUpdateResult { updated, skippedDeleted, notFound }

class _InFlightQuoteQuery {
  _InFlightQuoteQuery({
    required this.signature,
    this.isPaginationFlight = false,
  });

  final String signature;
  final bool isPaginationFlight;
  final Completer<List<Quote>> completer = Completer<List<Quote>>();
  final List<bool Function()> _waiterCancelChecks = <bool Function()>[];

  void addWaiter(bool Function()? isCancelled) {
    _waiterCancelChecks.add(isCancelled ?? () => false);
  }

  bool get areAllWaitersCancelled =>
      _waiterCancelChecks.isNotEmpty &&
      _waiterCancelChecks.every((check) => check());
}

class _PaginationQueryZoneContext {
  const _PaginationQueryZoneContext({
    required this.isCancelled,
    this.enforceForegroundLifecycle = true,
  });

  final bool Function() isCancelled;
  final bool enforceForegroundLifecycle;
}

class _QueryCancelledException implements Exception {
  const _QueryCancelledException(this.reason);

  final String reason;

  @override
  String toString() => 'QueryCancelledException($reason)';
}

class _PaginationCoordinatorState {
  final Map<String, _InFlightQuoteQuery> inFlightQuoteQueries =
      <String, _InFlightQuoteQuery>{};
  int dataMutationEpoch = 0;
  StreamController<List<Quote>>? deliveredQuotesController;
  List<Quote> lastDeliveredQuotes = const <Quote>[];
  bool lastDeliveredHasMore = true;
  bool isRefillInProgress = false;
  List<Quote> refillBaselineQuotes = const <Quote>[];
  bool refillBaselineHasMore = true;
  StreamController<List<Quote>>? deferredRefreshController;
  AppLifecycleState? Function()? debugLifecycleStateProvider;
  void Function(String stage)? debugQueryStageObserver;

  bool get hasActivePaginationFlight => inFlightQuoteQueries.values.any(
        (flight) =>
            flight.isPaginationFlight &&
            !flight.completer.isCompleted &&
            !flight.areAllWaitersCancelled,
      );

  bool hasDeliveredForController(StreamController<List<Quote>>? controller) =>
      controller != null &&
      !controller.isClosed &&
      identical(deliveredQuotesController, controller);

  void beginRefill({required List<Quote> quotes, required bool hasMore}) {
    if (!isRefillInProgress) {
      isRefillInProgress = true;
      refillBaselineQuotes = List<Quote>.unmodifiable(quotes);
      refillBaselineHasMore = hasMore;
    }
  }

  void endRefill() {
    isRefillInProgress = false;
    refillBaselineQuotes = const <Quote>[];
    refillBaselineHasMore = true;
  }

  void markDelivered(
    StreamController<List<Quote>>? controller, {
    required List<Quote> quotes,
    required bool hasMore,
    bool clearDeferredRefresh = false,
  }) {
    if (controller != null && !controller.isClosed) {
      deliveredQuotesController = controller;
      lastDeliveredQuotes = List<Quote>.unmodifiable(quotes);
      lastDeliveredHasMore = hasMore;
    }
    if (clearDeferredRefresh) {
      endRefill();
      if (identical(deferredRefreshController, controller)) {
        deferredRefreshController = null;
      }
    }
  }

  void markDeferredRefresh(StreamController<List<Quote>>? controller) {
    if (controller != null && !controller.isClosed) {
      deferredRefreshController = controller;
    }
  }

  bool consumeDeferredRefresh(StreamController<List<Quote>>? controller) {
    if (controller != null &&
        !controller.isClosed &&
        identical(deferredRefreshController, controller)) {
      deferredRefreshController = null;
      return true;
    }
    deferredRefreshController = null;
    return false;
  }

  void resetForNewWatchController() {
    deliveredQuotesController = null;
    lastDeliveredQuotes = const <Quote>[];
    lastDeliveredHasMore = true;
    endRefill();
    deferredRefreshController = null;
  }

  void reset() {
    inFlightQuoteQueries.clear();
    deliveredQuotesController = null;
    lastDeliveredQuotes = const <Quote>[];
    lastDeliveredHasMore = true;
    endRefill();
    deferredRefreshController = null;
    dataMutationEpoch++;
  }
}

final Expando<_PaginationCoordinatorState> _paginationCoordinatorExpando =
    Expando<_PaginationCoordinatorState>('paginationCoordinator');

const Object _paginationThrowingQueryZoneKey = Object();

abstract class _DatabaseServiceBase extends ChangeNotifier {
  _DatabaseServiceBase._internal() {
    _paginationCoordinatorExpando[this] = _PaginationCoordinatorState();
  }

  @visibleForTesting
  _DatabaseServiceBase.forTesting() {
    _paginationCoordinatorExpando[this] = _PaginationCoordinatorState();
  }

  final DatabaseSchemaManager _schemaLifecycle = DatabaseSchemaManager();
  final DatabaseBackupService _backupService = DatabaseBackupService();
  final DatabaseHealthService _healthService = DatabaseHealthService();
  VoidCallback? onLocalDataChanged;
  static const String defaultTagIdHitokoto = 'default_hitokoto';
  static const String defaultTagIdAnime = 'default_anime';
  static const String defaultTagIdComic = 'default_comic';
  static const String defaultTagIdGame = 'default_game';
  static const String defaultTagIdNovel = 'default_novel';
  static const String defaultTagIdOriginal = 'default_original';
  static const String defaultTagIdInternet = 'default_internet';
  static const String defaultTagIdOther = 'default_other';
  static const String defaultTagIdMovie = 'default_movie';
  static const String defaultTagIdPoem = 'default_poem';
  static const String defaultTagIdMusic = 'default_music';
  static const String defaultTagIdPhilosophy = 'default_philosophy';
  static const String defaultTagIdJoke = 'default_joke';
  static const String hiddenTagId = 'system_hidden_tag';
  static const String hiddenTagIconName = '🔒';

  /// 所有内置系统标签的固定 ID。
  /// 系统标签不可被用户删除；任何按固定 ID 重建标签的路径（默认标签初始化、
  /// 一言标签补建、导入后修复）都必须据此把 is_default 写回 1，
  /// 否则“清空并导入”后重建出来的同名标签会退化成普通标签。
  static const Set<String> systemTagIds = {
    defaultTagIdHitokoto,
    defaultTagIdAnime,
    defaultTagIdComic,
    defaultTagIdGame,
    defaultTagIdNovel,
    defaultTagIdOriginal,
    defaultTagIdInternet,
    defaultTagIdOther,
    defaultTagIdMovie,
    defaultTagIdPoem,
    defaultTagIdMusic,
    defaultTagIdPhilosophy,
    // 抖机灵不预建（见 _getDefaultHitokotoTags）：只在保存对应一言时按固定 ID
    // 建出，但建出后仍是系统标签——本地化也按系统标签处理它
    defaultTagIdJoke,
    hiddenTagId,
  };

  Future<void> addQuote(Quote quote);
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false});
  Future<List<Quote>> getAllQuotes({
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  });
  Future<List<Quote>> getQuotesForPeriod(
    DateTime start,
    DateTime end, {
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  });
  Future<void> deleteQuote(String id);

  /// 批量软删除多条活跃笔记到回收站，返回实际被移入回收站的笔记 ID 列表。
  Future<List<String>> batchSoftDeleteQuotes(List<String> ids);

  /// 批量增量添加或移除多条活跃笔记的标签（绝不覆盖原有其他标签，也不修改正文/媒体）。
  /// 返回实际更新的活跃笔记数量。
  Future<int> batchUpdateQuoteTags({
    required List<String> quoteIds,
    List<String> addTagIds = const [],
    List<String> removeTagIds = const [],
  });
  Future<List<Quote>> searchQuotesByContent(
    String query, {
    bool includeDeleted = false,
    List<String>? columns,
    int? limit,
    int? offset,
  });
  Future<List<String>> searchQuoteIdsByContent(
    String query, {
    bool includeDeleted = false,
    int? limit,
    int? offset,
  });
  Future<QuoteUpdateResult> updateQuote(Quote quote);

  /// 批量更新近期离线笔记的位置字段（仅 location 列）。
  /// 只影响最近 [hours] 小时内、位置标记为 pending/failed 且已有坐标的笔记。
  /// 返回实际更新的行数。
  Future<int> batchUpdatePendingLocations({
    required String resolvedAddress,
    int hours = 24,
  });

  Future<List<Quote>> getUserQuotes({
    List<String>? tagIds,
    String? categoryId,
    int offset = 0,
    int limit = 20,
    String orderBy = 'date DESC',
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
    bool includeExtAttributes = false,
  });
  Future<List<Quote>> getQuotesForSmartPush({
    int limit = 200,
    String orderBy = 'q.date DESC',
    bool includeDeleted = false,
  });

  /// 批量查询多条笔记关联的标签 ID 映射（避免循环内逐条查询）。
  Future<Map<String, List<String>>> getTagIdsByQuoteIds(
    Iterable<String> quoteIds,
  );

  /// 地图回忆页要用的坐标点，只取 marker 需要的四列，支持视口 Bounding Box 过滤和分页。
  Future<List<QuoteMapPoint>> getQuotesWithCoordinates({
    double? minLatitude,
    double? maxLatitude,
    double? minLongitude,
    double? maxLongitude,
    int? limit,
    int? offset,
  });
  Future<int> getQuotesCount({
    List<String>? tagIds,
    String? categoryId,
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  });

  /// 获取回收站中的已删除笔记列表，支持分页
  Future<List<Quote>> getDeletedQuotes({
    int offset = 0,
    int limit = 20,
    String orderBy = 'deleted_at DESC',
  });

  /// 获取回收站中已删除笔记的总数
  Future<int> getDeletedQuotesCount();

  /// 获取指定分类下未删除笔记的总数（用于同步冲突笔记计数等场景）
  Future<int> getNotesCountByCategory(String categoryId);

  /// 获取当前未删除笔记的最大有效修改时间（UTC ISO-8601）与未删除笔记总数，
  /// 供 Dreaming 记录归纳依据及同步收敛判定“看全了”使用。
  Future<({String? watermark, int noteCount})> getActiveNotesBasis();

  /// 统计有效修改时间（`last_modified` 非空优先，否则回退 `date`）不晚于 [watermark]
  /// 的未删除笔记总数。
  Future<int> countActiveNotesUpToWatermark(String watermark);

  /// 批量统计多个水位时间点各自对应的未删除笔记总数（单次扫描 `quotes` 表，避免循环查询）。
  Future<Map<String, int>> countActiveNotesUpToWatermarks(
    Iterable<String> watermarks,
  );

  /// 获取墓碑记录用于备份同步（永久删除的笔记 ID 列表）
  Future<List<Map<String, dynamic>>> getTombstonesForBackup();

  /// 从回收站恢复指定笔记
  Future<void> restoreQuote(String id);

  /// 批量从回收站恢复多条笔记，返回实际恢复的条数。
  Future<int> batchRestoreQuotes(List<String> ids);

  /// 永久删除指定笔记（不可恢复）
  Future<void> permanentlyDeleteQuote(String id);

  /// 批量永久删除回收站中的多条笔记（不可恢复），返回实际永久删除的条数。
  Future<int> batchPermanentlyDeleteQuotes(List<String> ids);

  /// 清空回收站（永久删除所有已删除笔记）
  Future<void> emptyTrash();

  /// 自动清理超过保留期限的已删除笔记，返回清理数量
  Future<int> autoCleanupExpiredTrash({required int retentionDays});

  Future<void> incrementFavoriteCount(String quoteId);
  Future<void> syncExternalFavoriteCount(String quoteId, int newCount);
  Future<void> resetFavoriteCount(String quoteId);
  Future<List<Quote>> getMostFavoritedQuotesThisWeek({int limit = 5});

  Future<List<Map<String, dynamic>>> getAllTagMaps();
  Future<List<NoteTag>> getTags();
  Future<void> addTag(String name, {String? iconName});
  Future<void> addTagWithId(String id, String name, {String? iconName});
  Stream<List<NoteTag>> watchTags();
  Future<void> deleteTag(String id);
  Future<void> updateTag(String id, String name, {String? iconName});
  Future<NoteTag?> getTagById(String id);
  Future<Map<String, NoteTag>> getTagsByIds(Iterable<String> ids);

  Future<void> initDefaultHitokotoTags();
  Future<NoteTag?> getOrCreateHiddenTag();
  bool isHiddenTag(String tagId);
  Future<void> removeHiddenTag();
  Future<bool> isQuoteHidden(String quoteId);
  Future<List<String>> getHiddenQuoteIds();
  Future<Set<String>> getVisibleQuoteIds(Iterable<String> ids);

  void refreshQuotes();
  Stream<List<Quote>> watchQuotes({
    List<String>? tagIds,
    String? categoryId,
    int limit = 20,
    String orderBy = 'date DESC',
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool includeDeleted = false,
  });

  /// 取下一页笔记并追加到当前列表。
  ///
  /// [refillCount] 覆盖本次查询的条数（仅受单次分块上限约束），供刷新回填按
  /// 「刷新前已加载多少」一次取回，避免列表在用户滚动途中变短。不传则按页大小取。
  ///
  /// [suppressNotify] 抑制本次的列表流推送，供分块回填在全部到位后再统一推送
  /// ——中途推出去的短列表会把滚动位置夹紧。抑制期间调用方必须自行负责最终推送。
  Future<void> loadMoreQuotes({
    List<String>? tagIds,
    String? categoryId,
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool? includeDeleted,
    int? refillCount,
    bool suppressNotify = false,
  });

  Future<ImportCleanupStats> importDataFromMap(
    Map<String, dynamic> data, {
    bool clearExisting = true,
  });
  Future<ImportCleanupStats> importData(
    String filePath, {
    bool clearExisting = true,
  });
  Future<bool> checkCanExport();
  Future<bool> validateBackupFile(String filePath);
  Future<MergeReport> importDataWithLWWMerge(
    Map<String, dynamic> data, {
    String? sourceDevice,
  });

  Future<void> patchQuotesDayPeriod();
  Future<void> migrateDayPeriodToKey();
  Future<void> migrateWeatherToKey();
  Future<void> repairOutOfDomainSentiment();
  Future<Map<String, dynamic>> checkTagDataConsistency();
  Future<bool> cleanupTagDataInconsistencies();
  Future<List<int>> getHourDistributionForSmartPush();
  Map<String, dynamic> getQueryPerformanceReport();
  Future<Map<String, dynamic>?> getLocalDailyQuote({String offlineQuoteSource});
  Future<Map<String, dynamic>?> getLocalDailyQuoteById(
    String quoteId, {
    String offlineQuoteSource,
  });
  Future<Map<String, dynamic>> performDatabaseMaintenance({
    Function(String)? onProgress,
  });
  Future<Map<String, dynamic>> getDatabaseHealthInfo();

  /// 修复：验证排序参数，防止 SQL 注入
  @visibleForTesting
  String sanitizeOrderBy(String orderBy, {String prefix = ''}) {
    final defaultOrder = prefix.isNotEmpty ? '$prefix.date DESC' : 'date DESC';
    if (orderBy.isEmpty) return defaultOrder;

    // 允许的排序字段
    const allowedColumns = [
      'id',
      'date',
      'favorite_count',
      'content',
      'category_id',
      'weather',
      'day_period',
      'last_modified',
      'color_hex',
      'deleted_at',
    ];

    final validTerms = <String>[];
    final terms = orderBy.split(',');

    for (var term in terms) {
      term = term.trim();
      if (term.isEmpty) continue;

      // 清除前缀（如 q. 或 qt.）
      String cleanTerm = term;
      if (cleanTerm.startsWith('q.')) {
        cleanTerm = cleanTerm.substring(2);
      } else if (cleanTerm.startsWith('qt.')) {
        cleanTerm = cleanTerm.substring(3);
      }

      final parts = cleanTerm.split(RegExp(r'\s+'));
      if (parts.isEmpty) continue;

      final column = parts[0].toLowerCase();

      // 验证列名
      if (!allowedColumns.contains(column)) {
        logDebug('发现不合法的排序字段: $column, 跳过该字段');
        continue;
      }

      // 验证排序方向
      String direction = 'DESC';
      if (parts.length > 1) {
        final dir = parts[1].toUpperCase();
        if (dir == 'ASC' || dir == 'DESC') {
          direction = dir;
        }
      } else if (term.toUpperCase().contains('ASC')) {
        direction = 'ASC';
      }

      final colWithPrefix = prefix.isNotEmpty ? '$prefix.$column' : column;
      validTerms.add('$colWithPrefix $direction');
    }

    if (validTerms.isEmpty) {
      return defaultOrder;
    }

    return validTerms.join(', ');
  }

  Future<void> _checkAndFixDatabaseStructure();
  Future<void> _ensureStartupSystemTagsAndPublishStream();
  void _scheduleCacheCleanup();
  void _clearAllCache();
  void _safeNotifyQuotesStream();
  void _refreshQuotesStream();
  Future<void> _updateTagsStream();

  /// 应用搜索查询条件
  void _applySearchQuery(
    String? searchQuery,
    List<String> conditions,
    List<dynamic> args,
  ) {
    if (searchQuery != null && searchQuery.isNotEmpty) {
      conditions.add(
        '(q.content LIKE ? OR (q.source LIKE ? OR q.source_author LIKE ? OR q.source_work LIKE ?))',
      );
      final searchParam = '%$searchQuery%';
      args.addAll([searchParam, searchParam, searchParam, searchParam]);
    }
  }

  static void setTestDatabase(Database testDb) {
    _database = testDb;
  }

  @visibleForTesting
  static void clearTestDatabase() {
    _database = null;
  }

  static Future<void> closeDatabase({bool forMigration = false}) async {
    final service = DatabaseService();
    // 1. 标记销毁，防止新的操作启动
    service._isDisposed = true;

    // 2. 等待初始化完成（如果正在初始化的话）
    if (service._isInitializing && service._initCompleter != null) {
      try {
        await service._initCompleter!.future;
      } catch (e, stack) {
        logError('关闭数据库时等待初始化失败', error: e, stackTrace: stack);
      }
    }

    // 3. 等待所有活跃的锁/操作执行完毕
    if (service._databaseLock.isNotEmpty) {
      final futures =
          service._databaseLock.values.map((c) => c.future).toList();
      try {
        await Future.wait(futures).timeout(const Duration(seconds: 5));
      } catch (e, stack) {
        logError('关闭数据库时等待操作锁超时/失败', error: e, stackTrace: stack);
        rethrow;
      }
    }

    // 4. 关闭数据库
    final db = _database;
    _database = null;
    if (db != null && db.isOpen) {
      try {
        await db.execute('PRAGMA wal_checkpoint(FULL);');
      } catch (e, stack) {
        logError('关闭数据库时执行 WAL checkpoint 失败', error: e, stackTrace: stack);
        rethrow;
      }
      try {
        await db.close();
      } catch (e, stack) {
        logError('关闭数据库连接失败', error: e, stackTrace: stack);
        rethrow;
      }
    }

    // 5. 如果不是为了迁移，则重置销毁和初始化状态，以便后续可能重新初始化
    if (!forMigration) {
      service.reinitialize();
    }
  }

  static Database? _database;
  StreamController<List<NoteTag>> _tagsController =
      StreamController<List<NoteTag>>.broadcast();
  final _uuid = const Uuid();
  // 内存存储，用于 Web 平台或调试存储，与原有业务流程保持一致
  final List<Quote> _memoryStore = [];
  // 内存存储分类数据
  final List<NoteTag> _tagStore = [];

  // 标记是否已经dispose，避免重复操作
  bool _isDisposed = false;

  // 提供访问_watchHasMore状态的getter
  bool get hasMoreQuotes => _watchHasMore;

  // 新增：流式分页加载笔记
  StreamController<List<Quote>>? _quotesController;
  List<String>? _watchTagIds;
  String? _watchCategoryId;
  String _watchOrderBy = 'date DESC';
  int _watchLimit = 20;
  int _watchOffset = 0;
  bool _watchHasMore = true;
  String? _watchSearchQuery;

  /// 刷新回填的目标条数。刷新会先清空 `_currentQuotes`，若此时又来一次刷新，
  /// 按当时的列表长度（0）算目标就会退化成只取一页，正是要修的列表塌陷。
  /// 记住在途目标，让后来的刷新沿用它。
  int _pendingRefillTarget = 0;

  /// 查询缓存，统一管理过期清理逻辑。
  final ExpiringCache<String, List<Quote>> _filterCache = ExpiringCache(
    expiration: const Duration(minutes: 5),
  );

  // 优化：查询结果缓存
  final ExpiringCache<String, int> _countCache = ExpiringCache(
    expiration: const Duration(minutes: 5),
  );

  /// 修复：添加查询性能统计

  // 优化：缓存清理定时器，避免每次查询都清理
  Timer? _cacheCleanupTimer;
  DateTime _lastCacheCleanup = DateTime.now();
  // 添加存储天气筛选条件的变量
  List<String>? _watchSelectedWeathers;

  // 添加存储时间段筛选条件的变量
  List<String>? _watchSelectedDayPeriods;
  bool _watchIncludeDeleted = false;

  // 添加初始化状态标志
  bool _isInitialized = false;
  bool get isInitialized => _isInitialized;
  bool _isReadOnlyConnection = false;

  // 添加并发访问控制
  Completer<void>? _initCompleter;
  bool _isInitializing = false;
  final _databaseLock = <String, Completer<void>>{};

  // 添加存储加载状态的变量
  bool _isLoading = false;

  // 当前分页流加载代次。筛选条件或写操作刷新时递增，用于丢弃旧异步查询结果。
  int _quotesLoadGeneration = 0;

  // 当前标签流刷新代次。每次发起刷新或生命周期结束时递增，用于丢弃晚归的旧快照。
  int _tagsStreamGeneration = 0;

  // 最近一次成功发布的标签流代次；用于仅丢弃早于已发布结果的旧快照，
  // 避免较新刷新失败时把尚有效的较早结果一并丢弃。
  int _tagsStreamPublishedGeneration = 0;

  // 添加存储当前加载的笔记列表的变量
  List<Quote> _currentQuotes = [];

  // 性能优化：增量维护的 ID Set，避免每次去重时遍历
  final Set<String> _currentQuoteIds = {};

  Timer? _startupBackgroundMaintenanceTimer;
  static const Duration _startupBackgroundMaintenanceDelay = Duration(
    seconds: 12,
  );

  _PaginationCoordinatorState get _coordinatorState =>
      _paginationCoordinatorExpando[this] ??= _PaginationCoordinatorState();

  bool _isAppLifecycleActive() {
    final overrideState = _coordinatorState.debugLifecycleStateProvider?.call();
    final state = overrideState ?? SchedulerBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  void _bumpDataMutationEpoch() {
    _coordinatorState.dataMutationEpoch++;
  }

  @protected
  void clearAllCacheForParts() => _clearAllCache();

  @protected
  void refreshQuotesStreamForParts() {
    _bumpDataMutationEpoch();
    _refreshQuotesStream();
  }

  @protected
  void scheduleCacheCleanupForParts() => _scheduleCacheCleanup();

  @protected
  Future<void> updateTagsStreamForParts() => _updateTagsStream();

  @protected
  void safeNotifyQuotesStreamForParts() => _safeNotifyQuotesStream();

  Database get database {
    if (_database == null || !_database!.isOpen) {
      throw Exception('数据库未初始化或已关闭');
    }
    return _database!;
  }

  /// 修复：安全的数据库访问方法，增加并发控制
  Future<Database> get safeDatabase async {
    // 修复：检查服务是否已销毁
    if (_isDisposed) {
      throw StateError('DatabaseService 已被销毁，无法访问数据库');
    }

    // Web平台使用内存存储，不需要数据库对象
    if (kIsWeb) {
      // 确保已初始化
      if (!_isInitialized) {
        await init();
      }
      // Web平台没有真实数据库，抛出一个标记异常或返回mock
      throw UnsupportedError('Web平台使用内存存储，不支持数据库访问');
    }

    // 修复：如果数据库已经打开，直接返回，避免在 init() 内部调用时死锁
    // 这允许 init() 内部的方法（如 _updateTagsStream）正常工作
    if (_database != null && _database!.isOpen) {
      return _database!;
    }

    // 如果正在初始化，等待初始化完成
    // 注意：只有在数据库尚未打开时才等待，避免死锁
    if (_isInitializing && _initCompleter != null) {
      await _initCompleter!.future;
    }

    // 再次检查数据库状态（可能在等待期间已初始化完成）
    if (_database != null && _database!.isOpen) {
      return _database!;
    }

    // 如果数据库未初始化或已关闭，重新初始化
    logDebug('数据库需要重新初始化');
    await init();

    if (_database == null || !_database!.isOpen) {
      throw Exception('数据库初始化失败');
    }

    return _database!;
  }

  /// 供后台任务（如 WebDAV 同步）获取"已完成初始化"的数据库句柄。
  ///
  /// - 初始化进行中时等待其完成，并向上抛出初始化失败；不会在 schema 修复与
  ///   迁移完成前就返回刚打开的句柄。
  /// - 服务处于已销毁状态（例如 `closeDatabase(forMigration: true)` 正在迁移
  ///   数据目录）时直接拒绝，绝不调用 `reinitialize()` 重新打开旧路径数据库，
  ///   以免迁移期间的写入丢失。
  Future<Database> ensureReadyDatabase() async {
    if (_isDisposed) {
      throw StateError('DatabaseService 已关闭（可能正在迁移数据目录），暂不可访问数据库');
    }

    if (!_isInitialized) {
      // 此时未销毁，init() 不会触发 reinitialize()；初始化进行中会等待并
      // 传播失败，未开始时按正常流程初始化。
      await init();
    }

    // 等待期间可能已开始迁移关闭数据库，再次确认。
    if (_isDisposed) {
      throw StateError('DatabaseService 已关闭（可能正在迁移数据目录），暂不可访问数据库');
    }

    return safeDatabase;
  }

  static const Duration _defaultLockTimeout = Duration(seconds: 30);

  @visibleForTesting
  Duration? debugLockTimeout;

  /// 带锁和超时的数据库操作执行器，防止死锁
  Future<T> _executeWithLock<T>(
    String operationId,
    Future<T> Function() action,
  ) async {
    if (_isReadOnlyConnection) {
      throw StateError('后台只读数据库连接不允许执行写操作: $operationId');
    }

    final timeout = debugLockTimeout ?? _defaultLockTimeout;

    Never throwLockWaitTimeout() {
      final error = TimeoutException(
        '等待数据库操作锁超时: $operationId',
        timeout,
      );
      logError('数据库操作等待锁超时: $operationId', error: error);
      throw error;
    }

    // 等待已有锁释放，使用循环处理多个等待者竞争的情况；
    // 总等待时长受 timeout 约束，避免前序已超时但底层未结束的操作将同 ID 重试无限阻塞在锁外。
    final lockWaitStopwatch = Stopwatch()..start();
    for (;;) {
      final existing = _databaseLock[operationId];
      if (existing == null) break;
      final remaining = timeout - lockWaitStopwatch.elapsed;
      if (remaining <= Duration.zero) {
        throwLockWaitTimeout();
      }
      try {
        await existing.future.timeout(remaining);
      } on TimeoutException {
        throwLockWaitTimeout();
      } catch (_) {
        // 前一个操作的失败不影响当前操作获取锁
      }
      // 重新检查：其他等待者可能已抢先获取锁
    }

    // Safe: break→assign is synchronous (no await), so Dart's event loop
    // cannot interleave another coroutine between the check and the set.
    final completer = Completer<void>();
    _databaseLock[operationId] = completer;

    // 锁必须等 action 真正结束才能释放：Future.timeout 并不会取消底层操作，
    // 若超时即释放锁，下一个同 operationId 的操作会与仍在执行的旧操作并发写库。
    final actionFuture = Future<T>.sync(action);
    unawaited(
      actionFuture.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
        if (!completer.isCompleted) completer.complete();
        if (identical(_databaseLock[operationId], completer)) {
          _databaseLock.remove(operationId);
        }
      }),
    );

    try {
      final result = await actionFuture.timeout(
        timeout,
        onTimeout: () {
          throw TimeoutException(
            '数据库操作超时: $operationId',
            timeout,
          );
        },
      );
      return result;
    } catch (e) {
      logError('数据库操作失败: $operationId', error: e);
      rethrow;
    }
  }

  /// 修复：初始化数据库，增加并发控制
  Future<void> init() async {
    // 单例在测试/恢复场景可能会被 dispose；此时允许通过 init 触发重新初始化。
    if (_isDisposed) {
      logDebug('DatabaseService 已被销毁，重新初始化单例状态');
      reinitialize();
    }

    // 修复：添加严格的重复初始化检查
    if (_isInitialized) {
      logDebug('数据库已初始化，跳过重复初始化');
      return;
    }

    // 防止并发初始化
    if (_isInitializing && _initCompleter != null) {
      await _initCompleter!.future;
      return;
    }

    _isInitializing = true;
    _initCompleter = Completer<void>();

    if (kIsWeb) {
      _isInitialized = true;
      _isInitializing = false;
      if (_initCompleter != null && !_initCompleter!.isCompleted) {
        _initCompleter!.complete();
      }
      _initCompleter = null;
      logInfo('Web平台使用内存模式，DatabaseService 初始化完成', source: 'DatabaseService');
      _bumpDataMutationEpoch();
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!_isDisposed) notifyListeners();
      });
      _scheduleTrashAutoCleanup();
      return;
    }

    // 修复：更严格的数据库初始化检查
    if (_database != null && _database!.isOpen) {
      logDebug('数据库已存在且打开，跳过重复初始化');
      _isInitialized = true;
      _isInitializing = false;
      if (_initCompleter != null && !_initCompleter!.isCompleted) {
        _initCompleter!.complete();
      }
      _initCompleter = null;
      return;
    }

    logDebug('初始化数据库...');
    try {
      // 修复：确保平台初始化在数据库操作之前完成
      if (!kIsWeb) {
        DatabasePlatformInit.initialize();
        logDebug('数据库平台初始化完成');
      }

      // FFI初始化已在main.dart中统一处理，这里不再重复初始化
      // 获取数据库存储路径，由 main.dart 已设置好路径
      final dbPath = await getDatabasesPath();
      final oldPath = join(dbPath, 'mind_trace.db');
      final path = join(dbPath, 'thoughtecho.db');

      // 自动迁移旧数据库文件
      final oldFile = File(oldPath);
      final newFile = File(path);
      if (!await newFile.exists() && await oldFile.exists()) {
        try {
          await oldFile.copy(path); // 用copy更安全，保留原文件
          logDebug('已自动迁移旧数据库文件到新文件名');
        } catch (e) {
          logDebug('自动迁移旧数据库文件失败: $e');
        }
      }

      // 数据库初始化核心逻辑
      _database = await _initDatabase(path);
      _isReadOnlyConnection = false;

      // 检查并修复数据库结构
      await _checkAndFixDatabaseStructure();

      // 优化：在初始化阶段执行所有数据迁移，避免运行时重复检查
      await _performAllDataMigrations();

      // 优化：单次读取核验默认一言标签与隐藏标签并发布标签流（标签初始化失败保持非致命）
      try {
        await _ensureStartupSystemTagsAndPublishStream();
        logDebug('默认分类与隐藏标签初始化检查完成');
      } catch (e, stackTrace) {
        logError(
          '启动期系统标签初始化失败',
          error: e,
          stackTrace: stackTrace,
          source: 'DatabaseService',
        );
      }

      // 修复：确保笔记流控制器在预加载前被正确初始化
      if (_quotesController == null || _quotesController!.isClosed) {
        _quotesController = StreamController<List<Quote>>.broadcast();
        logDebug('笔记流控制器已初始化');
      }

      // 修复：先设置初始化完成状态，再预加载数据，避免循环依赖
      _isInitialized = true; // 数据库初始化完成
      _isInitializing = false;
      if (_initCompleter != null && !_initCompleter!.isCompleted) {
        _initCompleter!.complete();
      }
      _initCompleter = null;

      // 修复：恢复简化的预加载逻辑，确保首次加载能正常工作
      logDebug('数据库初始化完成，准备预加载数据...');

      // 重置流相关状态
      _watchOffset = 0;
      _filterCache.clear();
      _watchHasMore = true;

      _scheduleStartupBackgroundMaintenance();

      // 延迟通知监听者，让UI知道数据库已准备好（同步推进数据纪元，避免下游监听误判为无变更）
      _bumpDataMutationEpoch();
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!_isDisposed) notifyListeners();
      });
    } catch (e, stackTrace) {
      AppLogger.e(
        '数据库初始化失败',
        error: e,
        stackTrace: stackTrace,
        source: 'DatabaseService',
      );
      await _clearFailedInitializationConnection();
      _isInitializing = false;
      if (_initCompleter != null && !_initCompleter!.isCompleted) {
        _initCompleter!.completeError(e);
      }
      _initCompleter = null; // 修复：确保在错误时也清理 completer

      // 尝试基本的恢复措施
      try {
        await _attemptDatabaseRecovery();
      } catch (recoveryError) {
        logDebug('数据库恢复也失败: $recoveryError');
      }

      rethrow;
    }
  }

  /// Prevents a failed startup from being mistaken for a usable connection.
  Future<void> _clearFailedInitializationConnection() async {
    final database = _database;
    _database = null;
    _isInitialized = false;
    _isReadOnlyConnection = false;

    if (database == null || !database.isOpen) {
      return;
    }

    try {
      await database.close();
    } catch (error, stackTrace) {
      AppLogger.e(
        '数据库初始化失败后关闭连接失败',
        error: error,
        stackTrace: stackTrace,
        source: 'DatabaseService',
      );
    }
  }

  /// 后台推送专用初始化。
  ///
  /// 只打开主数据库的只读连接，不执行 schema 修复、数据迁移、默认分类初始化
  /// 等可能写库的启动逻辑，避免后台 isolate 与前台保存/迁移争用写锁。
  Future<void> initForBackgroundReadOnly() async {
    if (_isDisposed) {
      logDebug('DatabaseService 已被销毁，重新初始化单例状态');
      reinitialize();
    }

    if (_isInitialized) {
      logDebug('后台只读数据库已初始化，跳过重复初始化');
      return;
    }

    if (_isInitializing && _initCompleter != null) {
      await _initCompleter!.future;
      return;
    }

    _isInitializing = true;
    _initCompleter = Completer<void>();

    if (kIsWeb) {
      _isInitialized = true;
      _isReadOnlyConnection = true;
      _isInitializing = false;
      _initCompleter!.complete();
      _initCompleter = null;
      return;
    }

    try {
      DatabasePlatformInit.initialize();

      final dbPath = await getDatabasesPath();
      final path = join(dbPath, 'thoughtecho.db');

      _database = await _initBackgroundReadOnlyDatabase(path);
      _isReadOnlyConnection = true;
      _isInitialized = true;
      _isInitializing = false;
      if (_initCompleter != null && !_initCompleter!.isCompleted) {
        _initCompleter!.complete();
      }
      _initCompleter = null;

      logInfo('后台推送只读数据库初始化完成', source: 'DatabaseService');
    } catch (e, stackTrace) {
      _isInitializing = false;
      if (_initCompleter != null && !_initCompleter!.isCompleted) {
        _initCompleter!.completeError(e);
      }
      _initCompleter = null;
      AppLogger.e(
        '后台推送只读数据库初始化失败',
        error: e,
        stackTrace: stackTrace,
        source: 'DatabaseService',
      );
      rethrow;
    }
  }

  // 抽取数据库初始化逻辑到单独方法，便于复用
  Future<Database> _initDatabase(String path) async {
    final database = await openDatabase(
      path,
      version: DatabaseSchemaManager.schemaVersion,
      onCreate: (db, version) async {
        await _schemaLifecycle.createTables(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        await _schemaLifecycle.upgradeDatabase(db, oldVersion, newVersion);
      },
      onOpen: (db) async {
        // 每次打开数据库时单次配置并校验外键与 WAL 等 PRAGMA 参数
        await _configureDatabasePragmas(db);
      },
    );
    return SentryDatabaseTracing.wrapMainDatabase(database);
  }

  Future<Database> _initBackgroundReadOnlyDatabase(String path) async {
    final database = await openDatabase(
      path,
      readOnly: true,
      singleInstance: false,
      onOpen: (db) async {
        await db.rawQuery('PRAGMA foreign_keys = ON');
        await db.rawQuery('PRAGMA busy_timeout = 5000');
        await db.rawQuery('PRAGMA query_only = ON');
      },
    );
    return SentryDatabaseTracing.wrapMainDatabase(database);
  }

  /// 配置数据库安全和性能PRAGMA参数
  /// [inTransaction] 是否在事务内执行（onCreate/onUpgrade为true，onOpen为false）
  Future<void> _configureDatabasePragmas(
    Database db, {
    bool inTransaction = false,
  }) async {
    await _schemaLifecycle.configureDatabasePragmas(
      db,
      inTransaction: inTransaction,
    );
  }

  /// 修复：创建升级备份

  /// 修复：创建升级备份

  // 新增初始化新数据库方法，用于在迁移失败时创建新的数据库
  Future<void> initializeNewDatabase() async {
    if (_isInitialized) return;

    try {
      // FFI初始化已在main.dart中统一处理，这里不再重复初始化
      final dbPath = await getDatabasesPath();
      final path = join(dbPath, 'thoughtecho.db');

      // 如果文件已存在但可能损坏，先备份再删除
      final file = File(path);
      if (await file.exists()) {
        try {
          final backupPath = join(
            dbPath,
            'thoughtecho_backup_${DateTime.now().millisecondsSinceEpoch}.db',
          );
          await file.copy(backupPath);
          logDebug('已将可能损坏的数据库备份到 $backupPath');
          await file.delete();
          logDebug('已删除可能损坏的数据库文件');
        } catch (e) {
          logDebug('备份或删除损坏数据库失败: $e');
        }
      }

      // 初始化新数据库
      _database = await _initDatabase(path);

      // 创建默认分类
      await initDefaultHitokotoTags();

      _isInitialized = true;

      // 修复：延迟通知，避免在build期间调用setState
      _bumpDataMutationEpoch();
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!_isDisposed) notifyListeners();
      });
      logDebug('成功初始化新数据库');
    } catch (e, stackTrace) {
      AppLogger.e(
        '初始化新数据库失败',
        error: e,
        stackTrace: stackTrace,
        source: 'DatabaseService',
      );
      rethrow;
    }
  }

  /// 启动时执行数据库健康检查
  Future<void> _performStartupHealthCheck() async {
    try {
      await _healthService.performStartupHealthCheck(
        await safeDatabase,
        expectedPath: await _getExpectedMainDatabasePath(),
      );
    } catch (e, stackTrace) {
      logError(
        '数据库启动健康检查调度失败',
        error: e,
        stackTrace: stackTrace,
        source: 'DatabaseHealthCheck',
      );
    }
  }

  void _scheduleStartupBackgroundMaintenance() {
    _startupBackgroundMaintenanceTimer?.cancel();
    _startupBackgroundMaintenanceTimer = Timer(
      _startupBackgroundMaintenanceDelay,
      () {
        if (_isDisposed) {
          return;
        }

        // These diagnostics and cleanup tasks are not required before the
        // first visible note page. Keep them off the cold-start database queue
        // so notification navigation can load and position notes first.
        unawaited(_performStartupHealthCheck());
        _scheduleTrashAutoCleanup();
      },
    );
  }

  Future<String> _getExpectedMainDatabasePath() async {
    final basePath = Platform.isWindows
        ? await DataDirectoryService.getCurrentDataDirectory()
        : (await getApplicationDocumentsDirectory()).path;
    return join(basePath, 'databases', 'thoughtecho.db');
  }

  /// 优化：在初始化阶段执行所有数据迁移
  /// 兼容性保证：所有迁移都是向后兼容的，不会破坏现有数据
  Future<void> _performAllDataMigrations() async {
    await _schemaLifecycle.performAllDataMigrations(database);
    // 文档目录变化（iOS 重装或从系统备份恢复会更换容器 UUID）会让笔记里记录的
    // 媒体绝对路径整体失效，必须在首屏读取笔记之前重定基。
    await MediaPathRepairService.repairIfBaseDirChanged(database: database);
  }

  /// 外部调用的统一刷新入口（同步/恢复后使用）
  void refreshAllData() {
    _bumpDataMutationEpoch();
    _clearAllCache();
    notifyListeners();
    _refreshQuotesStream();
    if (!_isDisposed &&
        !_tagsController.isClosed &&
        _database != null &&
        _database!.isOpen) {
      unawaited(_updateTagsStream());
    }
  }

  /// 优化：添加dispose方法，确保资源正确释放
  /// 注意：这是新增方法，现有代码调用时需要确保在适当时机调用dispose()
  @override
  // ignore: must_call_super
  void dispose() {
    if (_isDisposed) return;

    _isDisposed = true;
    _quotesLoadGeneration++;
    _tagsStreamGeneration++;
    _tagsStreamPublishedGeneration = _tagsStreamGeneration;
    _coordinatorState.reset();

    // 关闭所有StreamController
    if (!_tagsController.isClosed) {
      _tagsController.close();
    }

    if (_quotesController != null && !_quotesController!.isClosed) {
      _quotesController!.close();
      _quotesController = null;
    }

    // 取消定时器
    _cacheCleanupTimer?.cancel();
    _cacheCleanupTimer = null;
    _startupBackgroundMaintenanceTimer?.cancel();
    _startupBackgroundMaintenanceTimer = null;

    // 清理缓存
    _filterCache.clear();
    _countCache.clear();

    // 清理内存存储
    _memoryStore.clear();
    _tagStore.clear();

    logDebug('DatabaseService资源已释放');

    // 注意：单例模式下不调用 super.dispose()，因为 ChangeNotifier 需要保持可用
    // ignore: must_call_super
    // super.dispose();
  }

  /// 重新初始化单例状态（用于紧急恢复场景）。
  ///
  /// 在 `dispose()` 后调用此方法可以重置单例状态，使其可以重新初始化。
  /// 注意：若内部 `StreamController` 在 `dispose()` 后已被关闭并在此重建，
  /// 先前通过 `watchTags()` / `watchQuotes()` 订阅旧流的监听者不会收到新流事件，
  /// 调用方须重建页面或重新订阅。
  void reinitialize() {
    _isDisposed = false;
    _quotesLoadGeneration++;
    _tagsStreamGeneration++;
    _tagsStreamPublishedGeneration = _tagsStreamGeneration;
    _isInitialized = false;
    _isInitializing = false;
    _isReadOnlyConnection = false;
    _initCompleter = null;
    // 仅清理已完成条目，保留仍在执行的底层操作锁，防止同 operationId 并发进入。
    _databaseLock.removeWhere((_, completer) => completer.isCompleted);

    // 重新创建已关闭的 StreamController（dispose 后需要可恢复）。
    if (_tagsController.isClosed) {
      _tagsController = StreamController<List<NoteTag>>.broadcast();
    }
    if (_quotesController == null || _quotesController!.isClosed) {
      _quotesController = StreamController<List<Quote>>.broadcast();
    }

    // 清理缓存，避免跨生命周期残留
    _cacheCleanupTimer?.cancel();
    _cacheCleanupTimer = null;
    _startupBackgroundMaintenanceTimer?.cancel();
    _startupBackgroundMaintenanceTimer = null;
    _clearAllCache();
    _coordinatorState.reset();
    _watchOffset = 0;
    _watchHasMore = true;
    _watchIncludeDeleted = false;
    _isLoading = false;

    logDebug('DatabaseService 单例状态已重置');
  }

  /// 尝试数据库恢复
  Future<void> _attemptDatabaseRecovery() async {
    try {
      logDebug('尝试数据库恢复...');

      // 确保StreamController被正确初始化
      if (_quotesController == null || _quotesController!.isClosed) {
        _quotesController = StreamController<List<Quote>>.broadcast();
      }

      // 重置状态
      _watchOffset = 0;
      _watchHasMore = true;
      _watchIncludeDeleted = false;
      _isLoading = false;

      // 清理缓存
      _clearAllCache();

      logDebug('数据库恢复措施已执行');
    } catch (e, stackTrace) {
      AppLogger.e(
        '数据库恢复失败',
        error: e,
        stackTrace: stackTrace,
        source: 'DatabaseService',
      );
      rethrow;
    }
  }

  void _scheduleTrashAutoCleanup() {
    Future<void>.microtask(() async {
      if (_isDisposed) {
        return;
      }
      try {
        final retentionDays = await _resolveTrashRetentionDays();
        if (retentionDays == null) {
          logWarning('读取回收站保留期失败，跳过启动自动清理', source: 'DatabaseService');
          return;
        }
        final cleanedCount = await autoCleanupExpiredTrash(
          retentionDays: retentionDays,
        );
        if (cleanedCount > 0) {
          logInfo(
            '回收站自动清理完成: 删除 $cleanedCount 条过期笔记 (保留 $retentionDays 天)',
            source: 'DatabaseService',
          );
        }
      } catch (e, stackTrace) {
        logError(
          '回收站自动清理失败: $e',
          error: e,
          stackTrace: stackTrace,
          source: 'DatabaseService',
        );
        await _runBestEffortCleanupFailureHealthCheck();
      }
    });
  }

  Future<int?> _resolveTrashRetentionDays() async {
    try {
      final prefs = AppPreferencesService();
      await prefs.init();
      final appSettingsJson = prefs.getString('app_settings');
      if (appSettingsJson == null || appSettingsJson.isEmpty) {
        return 30;
      }

      final map = json.decode(appSettingsJson) as Map<String, dynamic>;
      return AppSettings.fromJson(map).trashRetentionDays;
    } catch (e, stackTrace) {
      logError(
        '读取回收站保留期失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'DatabaseService',
      );
      return null;
    }
  }

  Future<void> _runBestEffortCleanupFailureHealthCheck() async {
    try {
      await _performStartupHealthCheck();
    } catch (e, stackTrace) {
      logError(
        '自动清理失败后的健康检查执行失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'DatabaseService',
      );
    }
  }

  void notifyLocalDataChangedForParts() {
    onLocalDataChanged?.call();
  }
}

class DatabaseService extends _DatabaseServiceBase
    with
        _DatabaseCacheMixin,
        _DatabaseQueryHelpersMixin,
        _DatabaseQueryMixin,
        _DatabaseQuoteCrudMixin,
        _DatabaseFavoriteMixin,
        _DatabaseTagMixin,
        _DatabaseTagInitMixin,
        _DatabaseHiddenTagMixin,
        _DatabaseTrashMixin,
        _DatabasePaginationMixin,
        _DatabaseImportExportMixin,
        _DatabaseMigrationMixin {
  static final DatabaseService _instance = DatabaseService._internal();
  factory DatabaseService() => _instance;

  /// 仅供后台静默通知快捷操作（独立 Isolate）使用：
  /// 以独立连接（`singleInstance: false`）原子递增指定笔记的 `favorite_count`。
  ///
  /// - 不会干扰或关闭主 Isolate 的数据库连接；
  /// - 复用数据库 WAL 模式与 5 秒 `busy_timeout`，保证并发写入安全；
  /// - 若数据库文件不存在、笔记不存在或已软删除，静默返回 `null`。
  static Future<int?> incrementFavoriteCountInBackground(
    String quoteId, {
    Database? databaseOverride,
  }) async {
    if (quoteId.isEmpty) return null;

    Database? db = databaseOverride;
    final bool ownsConnection = databaseOverride == null;

    try {
      if (ownsConnection) {
        DatabasePlatformInit.initialize();
        final dbPath = await getDatabasesPath();
        final path = join(dbPath, 'thoughtecho.db');
        if (!await databaseExists(path)) {
          logWarning(
            '后台珍藏跳过: 数据库文件不存在 ($path)',
            source: 'IncrementFavoriteBackground',
          );
          return null;
        }
        final schemaManager = DatabaseSchemaManager();
        db = await openDatabase(
          path,
          version: DatabaseSchemaManager.schemaVersion,
          singleInstance: false,
          onCreate: (database, version) async {
            await schemaManager.createTables(database);
          },
          onUpgrade: (database, oldVersion, newVersion) async {
            await schemaManager.upgradeDatabase(
              database,
              oldVersion,
              newVersion,
            );
          },
          onOpen: (database) async {
            await database.rawQuery('PRAGMA foreign_keys = ON');
            await database.rawQuery('PRAGMA busy_timeout = 5000');
          },
        );
      }

      if (db == null) return null;

      return await db.transaction<int?>((txn) async {
        final existing = await txn.query(
          'quotes',
          columns: ['id', 'is_deleted'],
          where: 'id = ?',
          whereArgs: [quoteId],
          limit: 1,
        );
        if (existing.isEmpty) {
          logWarning(
            '后台珍藏跳过: 笔记不存在 quoteId=$quoteId',
            source: 'IncrementFavoriteBackground',
          );
          return null;
        }

        final isDeletedValue = existing.first['is_deleted'];
        final isDeleted =
            (isDeletedValue is num && isDeletedValue.toInt() == 1) ||
                (isDeletedValue is bool && isDeletedValue);
        if (isDeleted) {
          logWarning(
            '后台珍藏跳过: 笔记已删除 quoteId=$quoteId',
            source: 'IncrementFavoriteBackground',
          );
          return null;
        }

        final updated = await txn.rawUpdate(
          'UPDATE quotes SET favorite_count = COALESCE(favorite_count, 0) + 1, last_modified = ? WHERE id = ?',
          [DateTime.now().toUtc().toIso8601String(), quoteId],
        );
        if (updated == 0) {
          return null;
        }

        final result = await txn.rawQuery(
          'SELECT favorite_count FROM quotes WHERE id = ? LIMIT 1',
          [quoteId],
        );
        final rawCount = result.firstOrNull?['favorite_count'];
        final int newCount;
        if (rawCount is int) {
          newCount = rawCount;
        } else if (rawCount is num) {
          newCount = rawCount.toInt();
        } else {
          newCount = int.tryParse(rawCount?.toString() ?? '') ?? 1;
        }
        logInfo(
          '后台珍藏落库成功: quoteId=$quoteId, 新值=$newCount',
          source: 'IncrementFavoriteBackground',
        );
        return newCount;
      });
    } finally {
      if (ownsConnection && db != null && db.isOpen) {
        await db.close();
      }
    }
  }

  /// 依赖反转：UI 层（QuoteContent 等）在应用启动时注册缓存失效回调。
  /// 数据层不得 import widgets —— 这里只暴露钩子，未注册时为 no-op。
  static void Function(String quoteId)? onQuoteCacheInvalidate;
  static void Function(Set<String> quoteIds)? onQuoteCachesInvalidate;

  static const String defaultTagIdHitokoto = 'default_hitokoto';
  static const String defaultTagIdAnime = 'default_anime';
  static const String defaultTagIdComic = 'default_comic';
  static const String defaultTagIdGame = 'default_game';
  static const String defaultTagIdNovel = 'default_novel';
  static const String defaultTagIdOriginal = 'default_original';
  static const String defaultTagIdInternet = 'default_internet';
  static const String defaultTagIdOther = 'default_other';
  static const String defaultTagIdMovie = 'default_movie';
  static const String defaultTagIdPoem = 'default_poem';
  static const String defaultTagIdMusic = 'default_music';
  static const String defaultTagIdPhilosophy = 'default_philosophy';
  static const String defaultTagIdJoke = 'default_joke';
  static const String hiddenTagId = 'system_hidden_tag';
  static const String hiddenTagIconName = '🔒';

  /// 所有内置系统标签的固定 ID。
  /// 系统标签不可被用户删除；任何按固定 ID 重建标签的路径（默认标签初始化、
  /// 一言标签补建、导入后修复）都必须据此把 is_default 写回 1，
  /// 否则“清空并导入”后重建出来的同名标签会退化成普通标签。
  static const Set<String> systemTagIds = {
    defaultTagIdHitokoto,
    defaultTagIdAnime,
    defaultTagIdComic,
    defaultTagIdGame,
    defaultTagIdNovel,
    defaultTagIdOriginal,
    defaultTagIdInternet,
    defaultTagIdOther,
    defaultTagIdMovie,
    defaultTagIdPoem,
    defaultTagIdMusic,
    defaultTagIdPhilosophy,
    // 抖机灵不预建（见 _getDefaultHitokotoTags）：只在保存对应一言时按固定 ID
    // 建出，但建出后仍是系统标签——本地化也按系统标签处理它
    defaultTagIdJoke,
    hiddenTagId,
  };

  static const int databaseVersion = DatabaseSchemaManager.schemaVersion;

  static Database? get rawDatabaseInstance => _DatabaseServiceBase._database;

  static void setTestDatabase(Database testDb) {
    _DatabaseServiceBase.setTestDatabase(testDb);
  }

  static void clearTestDatabase() {
    _DatabaseServiceBase.clearTestDatabase();
  }

  @visibleForTesting
  Future<void> ensureStartupSystemTagsAndPublishStreamForTesting() =>
      _ensureStartupSystemTagsAndPublishStream();

  @visibleForTesting
  Future<T> executeWithLockForTesting<T>(
    String operationId,
    Future<T> Function() action,
  ) =>
      _executeWithLock(operationId, action);

  static Future<void> closeDatabase({bool forMigration = false}) async {
    await _DatabaseServiceBase.closeDatabase(forMigration: forMigration);
  }

  /// 返回当前平台下数据库查询的单次最优超时预算。
  static Duration optimalQueryTimeout() {
    if (kIsWeb) {
      return const Duration(seconds: 8);
    } else if (Platform.isAndroid) {
      return const Duration(seconds: 10);
    } else if (Platform.isIOS) {
      return const Duration(seconds: 6);
    } else {
      return const Duration(seconds: 8);
    }
  }

  /// 读取真实 DatabaseService 实例的数据写入纪元；对测试中的 `implements DatabaseService`
  /// 替身返回 null，使调用方在无纪元替身下保守视每次通知为数据变更。
  static int? tryGetDataMutationEpoch(DatabaseService service) {
    return _paginationCoordinatorExpando[service]?.dataMutationEpoch;
  }

  /// 判断指定数据库服务实例是否仍有在途的分页/列表查询。
  /// 仅统计 UI 分页通道的活跃查询，不混入备份导出或媒体引用扫描等后台非分页读取。
  /// 使用 Expando 读取协调器状态，对测试中的 `implements DatabaseService` 替身安全返回 false。
  static bool isPaginationQueryInFlight(DatabaseService service) {
    final coordinator = _paginationCoordinatorExpando[service];
    if (coordinator == null) {
      return false;
    }
    return service._isLoading || coordinator.hasActivePaginationFlight;
  }

  /// 消费挂起于当前活跃监听流上的后台延迟刷新标记。
  /// 若恢复前筛选条件已切换（控制器已更替或关闭），旧标记会自动失效并返回 false。
  static bool consumeDeferredPaginationRefresh(DatabaseService service) {
    final coordinator = _paginationCoordinatorExpando[service];
    if (coordinator == null) {
      return false;
    }
    return coordinator.consumeDeferredRefresh(service._quotesController);
  }

  @visibleForTesting
  static void setDebugLifecycleStateProvider(
    DatabaseService service,
    AppLifecycleState? Function()? provider,
  ) {
    (_paginationCoordinatorExpando[service] ??= _PaginationCoordinatorState())
        .debugLifecycleStateProvider = provider;
  }

  @visibleForTesting
  static void setDebugQueryStageObserver(
    DatabaseService service,
    void Function(String stage)? observer,
  ) {
    (_paginationCoordinatorExpando[service] ??= _PaginationCoordinatorState())
        .debugQueryStageObserver = observer;
  }

  DatabaseService._internal() : super._internal();

  @visibleForTesting
  DatabaseService.forTesting() : super.forTesting();
}
