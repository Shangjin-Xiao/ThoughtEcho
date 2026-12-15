import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart';
import 'package:sqflite/sqflite.dart';

import '../models/note_tag.dart';
import '../models/quote_model.dart';
import '../utils/app_logger.dart';
import '../utils/sqlite_type_utils.dart';

class DatabaseStartupDiagnostic {
  const DatabaseStartupDiagnostic({
    required this.expectedPathFingerprint,
    required this.actualPathFingerprint,
    required this.pathsMatch,
    required this.fileExists,
    required this.requiredTablesPresent,
    required this.databaseVersion,
    required this.quoteCount,
  });

  final String expectedPathFingerprint;
  final String actualPathFingerprint;
  final bool pathsMatch;
  final bool fileExists;
  final bool requiredTablesPresent;
  final int databaseVersion;
  final int quoteCount;

  bool get isSuspicious => !pathsMatch || !fileExists || !requiredTablesPresent;

  String toSafeLogMessage() {
    return 'expectedFingerprint=$expectedPathFingerprint, '
        'actualFingerprint=$actualPathFingerprint, '
        'pathsMatch=$pathsMatch, fileExists=$fileExists, '
        'requiredTablesPresent=$requiredTablesPresent, '
        'databaseVersion=$databaseVersion, quoteCount=$quoteCount';
  }
}

class DatabaseHealthService {
  static const int _maxOfflineQuoteLength = 100;
  static const String _hiddenTagId = 'system_hidden_tag';
  static const String dailyQuoteTagId = 'default_hitokoto';
  static const Set<String> _requiredMainDatabaseTables = {
    'quotes',
    'categories',
    'quote_tags',
  };

  /// Cache for pragma_table_info results, keyed by table name.
  /// Populated on first access and reused across all startup checks to avoid
  /// N+1 identical `SELECT name FROM pragma_table_info(?)` queries.
  final Map<String, Set<String>> _tableColumnCache = {};

  /// 修复：添加查询性能统计
  final Map<String, int> _queryStats = {}; // 查询次数统计
  final Map<String, int> _queryTotalTime = {}; // 查询总耗时统计
  int _totalQueries = 0;
  int _cacheHits = 0;

  void recordQueryStats(String queryType, int elapsedMs) {
    _totalQueries++;
    _queryStats[queryType] = (_queryStats[queryType] ?? 0) + 1;
    _queryTotalTime[queryType] = (_queryTotalTime[queryType] ?? 0) + elapsedMs;
  }

  void recordCacheHit() {
    _cacheHits++;
  }

  /// 修复：获取查询性能报告
  Map<String, dynamic> getQueryPerformanceReport() {
    final report = <String, dynamic>{
      'totalQueries': _totalQueries,
      'cacheHits': _cacheHits,
      'cacheHitRate': _totalQueries > 0
          ? '${(_cacheHits / _totalQueries * 100).toStringAsFixed(2)}%'
          : '0%',
      'queryTypes': <String, dynamic>{},
    };

    for (final entry in _queryStats.entries) {
      final queryType = entry.key;
      final count = entry.value;
      final totalTime = _queryTotalTime[queryType] ?? 0;
      final avgTime = count > 0 ? (totalTime / count).toStringAsFixed(2) : '0';

      report['queryTypes'][queryType] = {
        'count': count,
        'totalTime': '${totalTime}ms',
        'avgTime': '${avgTime}ms',
      };
    }

    return report;
  }

  @visibleForTesting
  bool isEligibleOfflineQuoteContent(
    String content, {
    required String offlineQuoteSource,
    bool requiresHitokotoTag = false,
  }) {
    if (offlineQuoteSource == 'tagOnly') {
      return requiresHitokotoTag && content.length <= _maxOfflineQuoteLength;
    }

    return content.length <= _maxOfflineQuoteLength && !content.contains('\n');
  }

  /// 安全验证：检查标识符（表名、列名、索引名）是否合法，防止 SQL 注入
  bool _isValidIdentifier(String identifier) {
    final regex = RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$');
    return regex.hasMatch(identifier);
  }

  /// 修复：安全地创建索引，检查列是否存在
  Future<void> createIndexSafely(
    Database db,
    String tableName,
    String columnName,
    String indexName,
  ) async {
    if (!_isValidIdentifier(tableName) ||
        !_isValidIdentifier(columnName) ||
        !_isValidIdentifier(indexName)) {
      logDebug('发现不合法的标识符，跳过索引创建: $tableName, $columnName, $indexName');
      return;
    }
    try {
      // 检查列是否存在
      final columnExists = await checkColumnExists(db, tableName, columnName);
      if (!columnExists) {
        logDebug('列 $columnName 不存在于表 $tableName 中，跳过索引创建');
        return;
      }

      // 创建索引
      await db.execute(
        'CREATE INDEX IF NOT EXISTS $indexName ON $tableName($columnName)',
      );
      logDebug('索引 $indexName 创建成功');
    } catch (e) {
      logDebug('创建索引 $indexName 失败: $e');
    }
  }

  /// 修复：检查列是否存在
  /// 结果按表名缓存，避免在同一次启动中对相同表发出多个相同的
  /// `SELECT name FROM pragma_table_info(?)` 查询（N+1 性能问题）。
  Future<bool> checkColumnExists(
    Database db,
    String tableName,
    String columnName,
  ) async {
    if (!_isValidIdentifier(tableName) || !_isValidIdentifier(columnName)) {
      logDebug('发现不合法的标识符，跳过列检查: $tableName, $columnName');
      return false;
    }
    try {
      // Return cached result if available to avoid repeated pragma queries.
      if (_tableColumnCache.containsKey(tableName)) {
        return _tableColumnCache[tableName]!.contains(columnName);
      }

      // Batch load required main tables to prevent N+1 queries during health checks
      if (_requiredMainDatabaseTables.contains(tableName) &&
          !_tableColumnCache.keys
              .any((t) => _requiredMainDatabaseTables.contains(t))) {
        try {
          final placeholders =
              _requiredMainDatabaseTables.map((_) => '?').join(',');
          final args = _requiredMainDatabaseTables.toList();

          final batchedResult = await db.rawQuery('''
            SELECT m.name as table_name, p.name as column_name
            FROM sqlite_master m, pragma_table_info(m.name) p
            WHERE m.type = 'table' AND m.name IN ($placeholders)
          ''', args);

          // Initialize cache for all main tables to empty sets
          for (final table in _requiredMainDatabaseTables) {
            _tableColumnCache[table] = <String>{};
          }

          // Populate cache with results
          for (final row in batchedResult) {
            final tName = row['table_name'] as String;
            final cName = row['column_name'] as String;
            _tableColumnCache[tName]?.add(cName);
          }

          if (_tableColumnCache.containsKey(tableName)) {
            return _tableColumnCache[tableName]!.contains(columnName);
          }
        } catch (e) {
          logDebug('批量检查列失败，回退到单表查询: $e');
          // 回退路径：继续执行下面的单表查询
        }
      }

      // Use the parameterised pragma_table_info() table-valued function.
      // It requires SQLite 3.16+ (Android 8 / API 26), which is guaranteed
      // because our minSdkVersion is 28 (Android 9, ships with SQLite 3.22+).
      // Using a bound parameter avoids any risk of identifier injection.
      final result = await db.rawQuery(
        'SELECT name FROM pragma_table_info(?)',
        [tableName],
      );

      // Cache the full column set for this table.
      final columns = result.map((row) => row['name'] as String).toSet();
      _tableColumnCache[tableName] = columns;

      return columns.contains(columnName);
    } catch (e) {
      logDebug('检查列 $columnName 是否存在失败: $e');
      return false;
    }
  }

  /// 清除列缓存（在 schema 变更后调用，例如 ALTER TABLE 后）。
  void invalidateTableColumnCache([String? tableName]) {
    if (tableName != null) {
      _tableColumnCache.remove(tableName);
    } else {
      _tableColumnCache.clear();
    }
  }

  int _readCount(Map<String, Object?> row, String key) =>
      safeParseInt(row[key], 0);

  @visibleForTesting
  int readCountForTest(Map<String, Object?> row, String key) =>
      _readCount(row, key);

  Future<({int total, int active, int deleted})> _getQuoteCounts(
    Database db,
  ) async {
    final hasDeletedColumn =
        await checkColumnExists(db, 'quotes', 'is_deleted');
    if (!hasDeletedColumn) {
      final result = await db.rawQuery('SELECT COUNT(*) as total FROM quotes');
      final total = _readCount(result.first, 'total');
      return (total: total, active: total, deleted: 0);
    }

    final result = await db.rawQuery('''
      SELECT
        COUNT(*) as total,
        SUM(CASE WHEN is_deleted = 0 OR is_deleted IS NULL THEN 1 ELSE 0 END) as active,
        SUM(CASE WHEN is_deleted = 1 THEN 1 ELSE 0 END) as deleted
      FROM quotes
    ''');
    return (
      total: _readCount(result.first, 'total'),
      active: _readCount(result.first, 'active'),
      deleted: _readCount(result.first, 'deleted'),
    );
  }

  String _normalizeDatabasePath(String value) {
    final normalized = normalize(absolute(value));
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  String _pathFingerprint(String value) {
    final normalized = _normalizeDatabasePath(value);
    return sha256.convert(utf8.encode(normalized)).toString().substring(0, 12);
  }

  /// 只读检查主数据库身份，不记录完整路径，也不执行修复操作。
  Future<DatabaseStartupDiagnostic> inspectStartupDatabase(
    Database db, {
    required String expectedPath,
  }) async {
    final expectedNormalized = _normalizeDatabasePath(expectedPath);
    final actualNormalized = _normalizeDatabasePath(db.path);
    final tableRows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    );
    final tableNames =
        tableRows.map((row) => row['name']).whereType<String>().toSet();
    final requiredTablesPresent =
        _requiredMainDatabaseTables.every(tableNames.contains);

    var quoteCount = 0;
    if (tableNames.contains('quotes')) {
      final result = await db.rawQuery('SELECT COUNT(*) as count FROM quotes');
      quoteCount = _readCount(result.first, 'count');
    }

    return DatabaseStartupDiagnostic(
      expectedPathFingerprint: _pathFingerprint(expectedNormalized),
      actualPathFingerprint: _pathFingerprint(actualNormalized),
      pathsMatch: expectedNormalized == actualNormalized,
      fileExists: await File(actualNormalized).exists(),
      requiredTablesPresent: requiredTablesPresent,
      databaseVersion: await db.getVersion(),
      quoteCount: quoteCount,
    );
  }

  /// 启动时执行数据库健康检查
  Future<void> performStartupHealthCheck(
    Database db, {
    required String expectedPath,
  }) async {
    if (kIsWeb) {
      logDebug('Web平台跳过数据库健康检查');
      return;
    }

    try {
      logDebug('开始数据库健康检查...');

      final startupDiagnostic = await inspectStartupDatabase(
        db,
        expectedPath: expectedPath,
      );
      if (startupDiagnostic.isSuspicious) {
        logWarning(
          '数据库启动身份检测异常: ${startupDiagnostic.toSafeLogMessage()}',
          source: 'DatabaseHealthCheck',
        );
      } else {
        logInfo(
          '数据库启动身份检测通过: ${startupDiagnostic.toSafeLogMessage()}',
          source: 'DatabaseHealthCheck',
        );
      }

      // 1. 验证外键约束状态
      final foreignKeysResult = await db.rawQuery('PRAGMA foreign_keys');
      final foreignKeysEnabled = foreignKeysResult.isNotEmpty &&
          foreignKeysResult.first['foreign_keys'] == 1;

      // 2. 获取数据库版本
      final dbVersion = await db.getVersion();

      // 3. 获取基本统计
      final quoteCounts = await _getQuoteCounts(db);
      final quoteCount = quoteCounts.total;
      final activeQuoteCount = quoteCounts.active;
      final deletedQuoteCount = quoteCounts.deleted;

      final categoryCountResult = await db.rawQuery(
        'SELECT COUNT(*) as count FROM categories',
      );
      final categoryCount = _readCount(categoryCountResult.first, 'count');

      final tagRelationCountResult = await db.rawQuery(
        'SELECT COUNT(*) as count FROM quote_tags',
      );
      final tagRelationCount =
          _readCount(tagRelationCountResult.first, 'count');

      // 4. 记录健康状态
      logDebug('''
========================================
数据库健康检查报告
========================================
版本: v$dbVersion
外键约束: ${foreignKeysEnabled ? '✅ 已启用' : '⚠️ 未启用'}
笔记数量: $quoteCount (活跃 $activeQuoteCount / 回收站 $deletedQuoteCount)
分类数量: $categoryCount
标签关联: $tagRelationCount
========================================
      ''');

      // 5. 如果发现问题，记录警告
      if (!foreignKeysEnabled) {
        logError('⚠️ 警告：外键约束未启用，可能影响数据完整性', source: 'DatabaseHealthCheck');
      }

      // 6. 仅在可写连接上执行有界统计优化（不阻塞冷启动首屏）
      await runBoundedQueryPlannerOptimize(db);
    } catch (e) {
      logError('数据库健康检查失败: $e', error: e, source: 'DatabaseHealthCheck');
      // 健康检查失败不应阻止应用启动
    }
  }

  static bool _supportsAnalysisLimit(String? version) {
    if (version == null || version.isEmpty) return false;
    final parts = version.trim().split('.');
    if (parts.length < 2) return false;
    final major = int.tryParse(parts[0]);
    final minor = int.tryParse(parts[1]);
    if (major == null || minor == null) return false;
    if (major > 3) return true;
    return major == 3 && minor >= 32;
  }

  /// 在可写连接上执行有界 `PRAGMA analysis_limit = 400; PRAGMA optimize;`，
  /// 严禁在只读后台连接（`isReadOnlyConnection` 或 `PRAGMA query_only == 1`）上执行；
  /// 若当前 SQLite 版本不支持 `PRAGMA analysis_limit`（< 3.32.0），跳过优化以避免无界分析。
  Future<bool> runBoundedQueryPlannerOptimize(
    Database db, {
    bool isReadOnlyConnection = false,
  }) async {
    if (isReadOnlyConnection) {
      return false;
    }
    try {
      final queryOnlyRows = await db.rawQuery('PRAGMA query_only');
      final queryOnlyValue = queryOnlyRows.firstOrNull?.values.firstOrNull;
      if (queryOnlyValue == 1 || queryOnlyValue == true) {
        return false;
      }
      final versionRows = await db.rawQuery('SELECT sqlite_version() AS ver');
      final sqliteVersion =
          versionRows.firstOrNull?.values.firstOrNull?.toString();
      if (!_supportsAnalysisLimit(sqliteVersion)) {
        logDebug('SQLite ($sqliteVersion) 不支持 analysis_limit，跳过查询规划器优化');
        return false;
      }
      try {
        await db.execute('PRAGMA analysis_limit = 400');
        await db.execute('PRAGMA optimize');
      } finally {
        try {
          await db.execute('PRAGMA analysis_limit = 0');
        } catch (_) {}
      }
      logDebug('已完成有界 SQLite 查询规划器统计优化 (analysis_limit=400)');
      return true;
    } catch (e) {
      logDebug('跳过有界查询规划器优化: $e');
      return false;
    }
  }

  /// 修复：标签数据一致性检查
  Future<Map<String, dynamic>> checkTagDataConsistency(Database db) async {
    try {
      final report = <String, dynamic>{
        'orphanedQuoteTags': 0,
        'orphanedCategoryReferences': 0,
        'duplicateTagRelations': 0,
        'issues': <String>[],
      };

      // 1. 检查孤立的quote_tags记录（引用不存在的quote_id）
      final orphanedQuoteTags = await db.rawQuery('''
        SELECT qt.quote_id, qt.tag_id
        FROM quote_tags qt
        LEFT JOIN quotes q ON qt.quote_id = q.id
        WHERE q.id IS NULL
      ''');

      report['orphanedQuoteTags'] = orphanedQuoteTags.length;
      if (orphanedQuoteTags.isNotEmpty) {
        report['issues'].add('发现 ${orphanedQuoteTags.length} 条孤立的标签关联记录');
      }

      // 2. 检查孤立的quote_tags记录（引用不存在的tag_id）
      final orphanedTagRefs = await db.rawQuery('''
        SELECT qt.quote_id, qt.tag_id
        FROM quote_tags qt
        LEFT JOIN categories c ON qt.tag_id = c.id
        WHERE c.id IS NULL
      ''');

      report['orphanedCategoryReferences'] = orphanedTagRefs.length;
      if (orphanedTagRefs.isNotEmpty) {
        report['issues'].add('发现 ${orphanedTagRefs.length} 条引用不存在分类的标签关联');
      }

      // 3. 检查重复的标签关联
      final duplicateRelations = await db.rawQuery('''
        SELECT quote_id, tag_id, COUNT(*) as count
        FROM quote_tags
        GROUP BY quote_id, tag_id
        HAVING COUNT(*) > 1
      ''');

      report['duplicateTagRelations'] = duplicateRelations.length;
      if (duplicateRelations.isNotEmpty) {
        report['issues'].add('发现 ${duplicateRelations.length} 组重复的标签关联');
      }

      // 4. 检查笔记的category_id是否存在对应的分类
      final invalidCategoryRefs = await db.rawQuery('''
        SELECT q.id, q.category_id
        FROM quotes q
        LEFT JOIN categories c ON q.category_id = c.id
        WHERE q.category_id IS NOT NULL AND q.category_id != '' AND c.id IS NULL
      ''');

      if (invalidCategoryRefs.isNotEmpty) {
        report['issues'].add('发现 ${invalidCategoryRefs.length} 条笔记引用了不存在的分类');
      }

      return report;
    } catch (e) {
      logDebug('标签数据一致性检查失败: $e');
      return {
        'error': e.toString(),
        'issues': ['检查过程中发生错误'],
      };
    }
  }

  /// 修复：清理标签数据不一致问题
  Future<bool> cleanupTagDataInconsistencies(Database db) async {
    try {
      int cleanedCount = 0;

      await db.transaction((txn) async {
        // 1. 清理孤立的quote_tags记录（引用不存在的quote_id）
        final orphanedQuoteTagsCount = await txn.rawDelete('''
          DELETE FROM quote_tags
          WHERE quote_id NOT IN (SELECT id FROM quotes)
        ''');
        cleanedCount += orphanedQuoteTagsCount;

        // 2. 清理孤立的quote_tags记录（引用不存在的tag_id）
        final orphanedTagRefsCount = await txn.rawDelete('''
          DELETE FROM quote_tags
          WHERE tag_id NOT IN (SELECT id FROM categories)
        ''');
        cleanedCount += orphanedTagRefsCount;

        // 3. 清理重复的标签关联（保留一条）
        await txn.rawDelete('''
          DELETE FROM quote_tags
          WHERE rowid NOT IN (
            SELECT MIN(rowid)
            FROM quote_tags
            GROUP BY quote_id, tag_id
          )
        ''');

        // 4. 清理笔记中无效的category_id引用
        final invalidCategoryCount = await txn.rawUpdate('''
          UPDATE quotes
          SET category_id = NULL
          WHERE category_id IS NOT NULL
          AND category_id != ''
          AND category_id NOT IN (SELECT id FROM categories)
        ''');
        cleanedCount += invalidCategoryCount;
      });

      logDebug('标签数据清理完成，共处理 $cleanedCount 条记录');

      return true;
    } catch (e) {
      logDebug('标签数据清理失败: $e');
      return false;
    }
  }

  /// 获取适合作为每日一言的本地笔记，始终排除隐藏笔记。
  /// 优先选择带有"每日一言"标签的笔记，然后选择较短的笔记
  Future<Map<String, dynamic>?> getLocalDailyQuote(
    Database db, {
    String offlineQuoteSource = 'tagOnly',
    List<Quote>? memoryStore,
    List<NoteTag>? categoryStore,
  }) async {
    try {
      if (kIsWeb) {
        if (memoryStore == null || categoryStore == null) {
          return null;
        }
        return _getLocalQuoteFromMemory(
          memoryStore,
          categoryStore,
          offlineQuoteSource,
        );
      }

      List<Map<String, dynamic>> results = [];

      // 兼容迁移前/半迁移状态：先检查 is_deleted 列是否存在
      final hasDeletedColumn =
          await checkColumnExists(db, 'quotes', 'is_deleted');
      final deletedFilter = hasDeletedColumn
          ? 'AND (q.is_deleted = 0 OR q.is_deleted IS NULL)'
          : '';
      final hiddenFilter = '''
        AND NOT EXISTS (
          SELECT 1 FROM quote_tags qt_hidden
          WHERE qt_hidden.quote_id = q.id AND qt_hidden.tag_id = ?
        )
      ''';

      if (offlineQuoteSource == 'tagOnly') {
        // 修复：兼容用户自己创建的“每日一言”标签（ID 可能不是 default_hitokoto）
        // 先收集所有名字为“每日一言”或固定 ID 的分类
        final tagIdRows = await db.rawQuery(
          'SELECT id FROM categories WHERE name = ? OR id = ?',
          ['每日一言', dailyQuoteTagId],
        );
        final tagIds = tagIdRows.map((r) => r['id'] as String).toList();
        if (tagIds.isEmpty) {
          // 如果连分类都没有，fallback 到固定 ID（查询自然返回空）
          tagIds.add(dailyQuoteTagId);
        }
        final placeholders = tagIds.map((_) => '?').join(',');
        results = await db.rawQuery(
          '''
          SELECT DISTINCT q.* FROM quotes q
          INNER JOIN quote_tags qt ON q.id = qt.quote_id
          WHERE qt.tag_id IN ($placeholders)
            AND length(q.content) <= ?
            $hiddenFilter
            $deletedFilter
          ORDER BY RANDOM()
          LIMIT 1
        ''',
          [...tagIds, _maxOfflineQuoteLength, _hiddenTagId],
        );
      } else {
        // allNotes 模式：全局随机抽取
        results = await db.rawQuery(
          '''
          SELECT q.* FROM quotes q
          WHERE length(q.content) <= ?
            AND q.content NOT LIKE ?
            $hiddenFilter
            $deletedFilter
          ORDER BY RANDOM()
          LIMIT 1
        ''',
          [_maxOfflineQuoteLength, '%\n%', _hiddenTagId],
        );
      }

      if (results.isNotEmpty) {
        final quote = results.first;
        return {
          'content': quote['content'],
          'source': quote['source_work'] ?? '',
          'author': quote['source_author'] ?? '',
          'type': 'local',
          'local_quote_id': quote['id'],
          'offline_quote_source': offlineQuoteSource,
          'from_who': quote['source_author'] ?? '',
          'from': quote['source_work'] ?? '',
        };
      }

      return null;
    } catch (e) {
      logDebug('获取本地每日一言失败: $e');
      return null;
    }
  }

  /// 按指定笔记 ID 校验并读取当前仍符合每日一言条件（可见、未删除、长度及标签规则）的本地笔记。
  Future<Map<String, dynamic>?> getLocalDailyQuoteById(
    Database db,
    String quoteId, {
    String offlineQuoteSource = 'tagOnly',
  }) async {
    if (quoteId.isEmpty) return null;
    try {
      final hasDeletedColumn =
          await checkColumnExists(db, 'quotes', 'is_deleted');
      final deletedFilter = hasDeletedColumn
          ? 'AND (q.is_deleted = 0 OR q.is_deleted IS NULL)'
          : '';
      const hiddenFilter = '''
        AND NOT EXISTS (
          SELECT 1 FROM quote_tags qt_hidden
          WHERE qt_hidden.quote_id = q.id AND qt_hidden.tag_id = ?
        )
      ''';

      List<Map<String, dynamic>> results;
      if (offlineQuoteSource == 'tagOnly') {
        final tagIdRows = await db.rawQuery(
          'SELECT id FROM categories WHERE name = ? OR id = ?',
          ['每日一言', dailyQuoteTagId],
        );
        final tagIds = tagIdRows.map((r) => r['id'] as String).toList();
        if (tagIds.isEmpty) {
          tagIds.add(dailyQuoteTagId);
        }
        final placeholders = tagIds.map((_) => '?').join(',');
        results = await db.rawQuery(
          '''
          SELECT DISTINCT q.* FROM quotes q
          INNER JOIN quote_tags qt ON q.id = qt.quote_id
          WHERE q.id = ?
            AND qt.tag_id IN ($placeholders)
            AND length(q.content) <= ?
            $hiddenFilter
            $deletedFilter
          LIMIT 1
        ''',
          [quoteId, ...tagIds, _maxOfflineQuoteLength, _hiddenTagId],
        );
      } else {
        results = await db.rawQuery(
          '''
          SELECT q.* FROM quotes q
          WHERE q.id = ?
            AND length(q.content) <= ?
            AND q.content NOT LIKE ?
            $hiddenFilter
            $deletedFilter
          LIMIT 1
        ''',
          [quoteId, _maxOfflineQuoteLength, '%\n%', _hiddenTagId],
        );
      }

      if (results.isEmpty) {
        return null;
      }
      final quote = results.first;
      return {
        'content': quote['content'],
        'source': quote['source_work'] ?? '',
        'author': quote['source_author'] ?? '',
        'type': 'local',
        'local_quote_id': quote['id'],
        'offline_quote_source': offlineQuoteSource,
        'from_who': quote['source_author'] ?? '',
        'from': quote['source_work'] ?? '',
      };
    } catch (e) {
      logDebug('按 ID 校验本地每日一言失败: $e');
      return null;
    }
  }

  /// 手动触发数据库维护（VACUUM + ANALYZE）
  /// 应在存储管理页面由用户主动触发，带进度提示
  /// 返回维护结果和统计信息
  Future<Map<String, dynamic>> performDatabaseMaintenance(
    Database db, {
    Function(String)? onProgress,
  }) async {
    if (kIsWeb) {
      return {'success': true, 'message': 'Web平台无需数据库维护', 'skipped': true};
    }

    final stopwatch = Stopwatch()..start();
    final result = <String, dynamic>{
      'success': false,
      'message': '',
      'duration_ms': 0,
      'db_size_before_mb': 0.0,
      'db_size_after_mb': 0.0,
      'space_saved_mb': 0.0,
    };

    try {
      // 获取数据库文件路径
      final dbPath = await getDatabasesPath();
      final path = join(dbPath, 'thoughtecho.db');
      final dbFile = File(path);

      // 记录维护前的文件大小
      if (await dbFile.exists()) {
        final sizeBefore = await dbFile.length();
        result['db_size_before_mb'] = sizeBefore / (1024 * 1024);
      }

      onProgress?.call('正在更新数据库统计信息...');
      logDebug('开始数据库维护：ANALYZE');

      // 1. 更新统计信息（快速，优先执行）
      await db.execute('ANALYZE');

      onProgress?.call('正在整理数据库碎片...');
      logDebug('开始数据库维护：VACUUM');

      // 2. 清理碎片（可能较慢）
      // VACUUM会自动使用事务保护，中途中断会回滚
      await db.execute('VACUUM');

      onProgress?.call('正在优化索引...');
      logDebug('开始数据库维护：REINDEX');

      // 3. 重建索引
      await db.execute('REINDEX');

      // 4. VACUUM 可能重排无 INTEGER PRIMARY KEY 表的隐式 rowid，
      //    同步重建并优化外部内容 FTS5 虚拟表以确保倒排索引一致性。
      final ftsTables = await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'quotes_fts' LIMIT 1",
      );
      if (ftsTables.isNotEmpty) {
        logDebug('开始数据库维护：重建并优化 quotes_fts 全文索引');
        await db.execute(
          "INSERT INTO quotes_fts(quotes_fts) VALUES('rebuild')",
        );
        await db.execute(
          "INSERT INTO quotes_fts(quotes_fts) VALUES('optimize')",
        );
      }

      // 记录维护后的文件大小
      if (await dbFile.exists()) {
        final sizeAfter = await dbFile.length();
        result['db_size_after_mb'] = sizeAfter / (1024 * 1024);
        result['space_saved_mb'] =
            result['db_size_before_mb'] - result['db_size_after_mb'];
      }

      result['success'] = true;
      result['message'] = '数据库维护完成';
      onProgress?.call('维护完成！');
    } catch (e) {
      result['success'] = false;
      result['error'] = e;
      result['errorCode'] = 'maintenance_failed';
      result['statusCode'] = 'maintenance_failed';
      result['message'] = '维护失败';
      logError('数据库维护失败: $e', error: e, source: 'DatabaseService');
    } finally {
      stopwatch.stop();
      result['duration_ms'] = stopwatch.elapsedMilliseconds;
      logDebug(
        '数据库维护结束，耗时${result['duration_ms']}ms，'
        '释放空间${result['space_saved_mb'].toStringAsFixed(2)}MB，状态: ${result['success']}',
      );
    }

    return result;
  }

  /// 获取数据库健康状态信息
  Future<Map<String, dynamic>> getDatabaseHealthInfo(
    Database db, {
    int webQuoteCount = 0,
    int webCategoryCount = 0,
  }) async {
    if (kIsWeb) {
      return {
        'platform': 'web',
        'db_size_mb': 0.0,
        'quote_count': webQuoteCount,
        'active_quote_count': webQuoteCount,
        'deleted_quote_count': 0,
        'category_count': webCategoryCount,
        'tag_relation_count': 0,
        'foreign_keys_enabled': false,
        'journal_mode': 'memory',
        'cache_hit_rate': _totalQueries > 0 ? _cacheHits / _totalQueries : 0.0,
        'total_queries': _totalQueries,
      };
    }

    try {
      // 获取数据库文件大小
      final dbPath = await getDatabasesPath();
      final path = join(dbPath, 'thoughtecho.db');
      final dbFile = File(path);
      double dbSizeMb = 0.0;

      if (await dbFile.exists()) {
        final size = await dbFile.length();
        dbSizeMb = size / (1024 * 1024);
      }

      // 获取记录数量
      final quoteCounts = await _getQuoteCounts(db);
      final quoteCount = quoteCounts.total;
      final activeQuoteCount = quoteCounts.active;
      final deletedQuoteCount = quoteCounts.deleted;

      final categoryCountResult = await db.rawQuery(
        'SELECT COUNT(*) as count FROM categories',
      );
      final categoryCount = _readCount(categoryCountResult.first, 'count');

      final tagRelationCountResult = await db.rawQuery(
        'SELECT COUNT(*) as count FROM quote_tags',
      );
      final tagRelationCount =
          _readCount(tagRelationCountResult.first, 'count');

      // 检查外键约束状态
      final foreignKeysResult = await db.rawQuery('PRAGMA foreign_keys');
      final foreignKeysEnabled = foreignKeysResult.first['foreign_keys'] == 1;

      // 获取日志模式
      final journalModeResult = await db.rawQuery('PRAGMA journal_mode');
      final journalMode = journalModeResult.first['journal_mode'];

      return {
        'platform': Platform.operatingSystem,
        'db_size_mb': dbSizeMb,
        'quote_count': quoteCount,
        'active_quote_count': activeQuoteCount,
        'deleted_quote_count': deletedQuoteCount,
        'category_count': categoryCount,
        'tag_relation_count': tagRelationCount,
        'foreign_keys_enabled': foreignKeysEnabled,
        'journal_mode': journalMode,
        'cache_hit_rate': _totalQueries > 0 ? _cacheHits / _totalQueries : 0.0,
        'total_queries': _totalQueries,
      };
    } catch (e) {
      logError('获取数据库健康信息失败: $e', error: e, source: 'DatabaseService');
      return {'error': e.toString()};
    }
  }

  /// Web平台从内存中获取本地一言
  Map<String, dynamic>? _getLocalQuoteFromMemory(
    List<Quote> memoryStore,
    List<NoteTag> categoryStore,
    String offlineQuoteSource,
  ) {
    try {
      List<Quote> candidates = [];

      if (offlineQuoteSource == 'tagOnly') {
        // 修复：兼容用户自己创建的“每日一言”标签（ID 可能不是 default_hitokoto）
        final hitokotoTagIds = categoryStore
            .where((c) => c.name == '每日一言' || c.id == dailyQuoteTagId)
            .map((c) => c.id)
            .toSet();
        candidates = memoryStore
            .where(
              (quote) =>
                  isEligibleOfflineQuoteContent(
                    quote.content,
                    offlineQuoteSource: offlineQuoteSource,
                    requiresHitokotoTag:
                        quote.tagIds.any(hitokotoTagIds.contains),
                  ) &&
                  !quote.isDeleted &&
                  !quote.tagIds.contains(_hiddenTagId),
            )
            .toList();
      } else {
        candidates = memoryStore
            .where(
              (quote) =>
                  isEligibleOfflineQuoteContent(
                    quote.content,
                    offlineQuoteSource: offlineQuoteSource,
                  ) &&
                  !quote.isDeleted &&
                  !quote.tagIds.contains(_hiddenTagId),
            )
            .toList();
      }

      if (candidates.isNotEmpty) {
        candidates.shuffle();
        final quote = candidates.first;
        return {
          'content': quote.content,
          'source': quote.sourceWork ?? '',
          'author': quote.sourceAuthor ?? '',
          'type': 'local',
          'local_quote_id': quote.id,
          'from_who': quote.sourceAuthor ?? '',
          'from': quote.sourceWork ?? '',
        };
      }

      return null;
    } catch (e) {
      logDebug('从内存获取本地每日一言失败: $e');
      return null;
    }
  }
}
