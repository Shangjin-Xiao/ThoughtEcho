part of '../database_schema_manager.dart';

/// Quotes an SQLite identifier (table/column name) for use in DDL/DML.
///
/// SQLite identifiers cannot be bound as query parameters, so the name is
/// validated against a strict identifier whitelist and then double-quoted.
/// The whitelist excludes quotes and whitespace entirely, which both blocks
/// injection and protects reserved words (e.g. `date`, `order`).
String _quoteIdentifier(String identifier) {
  if (!RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$').hasMatch(identifier)) {
    throw StateError('不安全的列名: $identifier');
  }
  return '"$identifier"';
}

class _VerifiedSchemaCatalogState {
  const _VerifiedSchemaCatalogState({
    required this.validated,
    required this.hasLegacyTagIdsColumn,
  });

  final bool validated;
  final bool hasLegacyTagIdsColumn;
}

final Expando<_VerifiedSchemaCatalogState> _verifiedSchemaCatalogExpando =
    Expando<_VerifiedSchemaCatalogState>('verifiedSchemaCatalog');

/// Validates the full current schema after creation, upgrade and repair.
class SchemaValidationAdapter {
  SchemaValidationAdapter(this._definitions);

  final DatabaseSchemaDefinitions _definitions;

  Future<void> validate(Database database) => _validate(database);

  Future<void> validateTransaction(Transaction transaction) =>
      _validate(transaction);

  Future<void> _validate(DatabaseExecutor executor) async {
    final tables = await _definitions.tableNames(executor);
    final missingTables =
        DatabaseSchemaDefinitions.requiredTables.difference(tables);
    if (missingTables.isNotEmpty) {
      throw StateError('数据库结构不完整，缺少表: $missingTables');
    }

    final quoteColumns = await _definitions.columnNames(executor, 'quotes');
    final missingColumns =
        DatabaseSchemaDefinitions.requiredQuoteColumns.difference(quoteColumns);
    if (missingColumns.isNotEmpty) {
      throw StateError('quotes 表缺少必要列: $missingColumns');
    }

    final indexes = await executor.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'index'",
    );
    final indexNames = indexes.map((index) => index['name'] as String).toSet();
    final missingIndexes = DatabaseSchemaDefinitions.requiredIndexNames
        .toSet()
        .difference(indexNames);
    if (missingIndexes.isNotEmpty) {
      throw StateError('数据库结构不完整，缺少索引: $missingIndexes');
    }

    logDebug('数据库schema验证通过');
  }
}

/// Repairs interrupted historical upgrades before startup data backfills run.
class SchemaRepairAdapter {
  SchemaRepairAdapter(this._definitions, this._validation);

  final DatabaseSchemaDefinitions _definitions;
  final SchemaValidationAdapter _validation;

  Future<void> repair(Database database) async {
    try {
      final cleanState = await _inspectCleanCatalogFastPath(database);
      if (cleanState != null) {
        _verifiedSchemaCatalogExpando[database] = cleanState;
        logDebug('数据库schema只读快速校验通过');
        return;
      }

      var hasLegacyTagIds = false;
      await database.transaction((transaction) async {
        hasLegacyTagIds = await _ensureCurrentStructureInternal(transaction);
        await _validation.validateTransaction(transaction);
      });
      _verifiedSchemaCatalogExpando[database] = _VerifiedSchemaCatalogState(
        validated: true,
        hasLegacyTagIdsColumn: hasLegacyTagIds,
      );
    } catch (error, stackTrace) {
      _verifiedSchemaCatalogExpando[database] = null;
      logError(
        '检查或修复数据库结构失败: $error',
        error: error,
        stackTrace: stackTrace,
        source: 'DatabaseStructureRepair',
      );
      rethrow;
    }
  }

  Future<_VerifiedSchemaCatalogState?> _inspectCleanCatalogFastPath(
    Database database,
  ) async {
    final masterRows = await database.rawQuery(
      "SELECT type, name FROM sqlite_master WHERE type IN ('table', 'index')",
    );
    final tables = <String>{};
    final indexes = <String>{};
    for (final row in masterRows) {
      final type = row['type'] as String?;
      final name = row['name'] as String?;
      if (name == null) continue;
      if (type == 'table') {
        tables.add(name);
      } else if (type == 'index') {
        indexes.add(name);
      }
    }

    if (!DatabaseSchemaDefinitions.requiredTables.every(tables.contains)) {
      return null;
    }
    if (!DatabaseSchemaDefinitions.requiredIndexNames.every(indexes.contains)) {
      return null;
    }

    final columnRows = await database.rawQuery('''
      SELECT m.name AS table_name, p.name AS column_name
      FROM sqlite_master m, pragma_table_info(m.name) p
      WHERE m.type = 'table' AND m.name IN ('quotes', 'categories')
    ''');
    final quoteColumns = <String>{};
    final categoryColumns = <String>{};
    for (final row in columnRows) {
      final tableName = row['table_name'] as String?;
      final columnName = row['column_name'] as String?;
      if (columnName == null) continue;
      if (tableName == 'quotes') {
        quoteColumns.add(columnName);
      } else if (tableName == 'categories') {
        categoryColumns.add(columnName);
      }
    }

    if (!DatabaseSchemaDefinitions.requiredQuoteColumns
        .every(quoteColumns.contains)) {
      return null;
    }
    if (!categoryColumns.contains('icon_name') ||
        !categoryColumns.contains('last_modified')) {
      return null;
    }

    return _VerifiedSchemaCatalogState(
      validated: true,
      hasLegacyTagIdsColumn: quoteColumns.contains('tag_ids'),
    );
  }

  /// Brings any database that already holds the base tables up to the full
  /// current structure.
  ///
  /// Every statement is either guarded by an existence check or uses
  /// `IF NOT EXISTS`, so this is idempotent and safe to run both from startup
  /// repair and at the tail of an upgrade. Version adapters only cover the
  /// steps between two versions; a legacy database whose recorded version is
  /// newer than its actual structure (an interrupted upgrade, a database
  /// created by an older build, a restored backup) is only healed here.
  Future<void> ensureCurrentStructure(DatabaseExecutor executor) async {
    await _ensureCurrentStructureInternal(executor);
  }

  Future<bool> _ensureCurrentStructureInternal(
    DatabaseExecutor executor,
  ) async {
    final tables = await _definitions.tableNames(executor);
    final missingBaseTables =
        <String>{'quotes', 'categories'}.difference(tables);
    if (missingBaseTables.isNotEmpty) {
      throw StateError('无法修复缺少基础表的数据库: $missingBaseTables');
    }

    final quoteColumns = await _definitions.columnNames(executor, 'quotes');
    final addedQuoteColumns = <String>[];
    for (final entry
        in DatabaseSchemaDefinitions.repairableQuoteColumns.entries) {
      if (!quoteColumns.contains(entry.key)) {
        final colName = entry.key;
        final colDef = entry.value;
        // colDef 不是标识符且不可参数化，用白名单校验后拼入 DDL
        if (!RegExp(r"^[a-zA-Z0-9_ ]+(?:DEFAULT (?:'[a-zA-Z0-9_]*'|[0-9]+))?$")
            .hasMatch(colDef)) {
          throw StateError('不安全的列定义: $colDef');
        }
        final safeColName = _quoteIdentifier(colName);
        final query = 'ALTER TABLE quotes ADD COLUMN $safeColName $colDef';
        await executor.execute(query);
        addedQuoteColumns.add(colName);
        logDebug('数据库结构补齐 quotes.$colName');
      }
    }

    if (addedQuoteColumns.isNotEmpty) {
      await _backfillPromotedExtAttributesInExecutor(
        executor,
        _definitions,
      );
    }

    final categoryColumns =
        await _definitions.columnNames(executor, 'categories');
    if (!categoryColumns.contains('icon_name')) {
      await executor
          .execute('ALTER TABLE categories ADD COLUMN icon_name TEXT');
    }
    if (!categoryColumns.contains('last_modified')) {
      await executor.execute(
        'ALTER TABLE categories ADD COLUMN last_modified TEXT',
      );
    }

    await _definitions.ensureCurrentIndexes(executor);
    await _definitions.ensureQuoteTagsTable(executor);
    await _definitions.ensureQuoteTombstonesTable(executor);
    await _definitions.ensureMediaReferencesTable(executor);
    return quoteColumns.contains('tag_ids');
  }
}

/// Performs post-schema data backfills. Failures remain visible to startup so a
/// partially migrated database is never treated as ready.
class SchemaDataBackfillAdapter {
  SchemaDataBackfillAdapter(
    this._definitions,
    this._validation,
    this._legacyTags,
  );

  final DatabaseSchemaDefinitions _definitions;
  final SchemaValidationAdapter _validation;
  final SchemaLegacyTagAdapter _legacyTags;

  Future<void> run(Database? database) async {
    if (kIsWeb) {
      return;
    }
    if (database == null) {
      throw StateError('数据库未初始化，无法执行数据迁移');
    }

    try {
      final cachedCatalog = _verifiedSchemaCatalogExpando[database];
      if (cachedCatalog == null || !cachedCatalog.validated) {
        await _validation.validate(database);
      }
      // 遗留列清理必须排在所有会建快照列的迁移**之前**：它靠重建 quotes 表来去掉
      // tag_ids，而重建用的是写死的列清单（见 _removeTagIdsColumn），里面没有任何
      // *_backup 列。排在后面的话，前脚存下的原值后脚就被整张表抹掉——三个
      // migrate/repair 的后悔药会同时失效。
      if (cachedCatalog == null || cachedCatalog.hasLegacyTagIdsColumn) {
        await cleanupLegacyTagIdsColumn(database);
        _verifiedSchemaCatalogExpando[database] = null;
      }
      await backfillPromotedExtAttributes(database);
      await _checkAndMigrateWeatherData(database);
      await _checkAndMigrateDayPeriodData(database);
      await patchQuotesDayPeriod(database);
      await repairOutOfDomainSentiment(database);
      logDebug('所有数据迁移完成');
    } catch (error, stackTrace) {
      logError(
        '数据迁移失败: $error',
        error: error,
        stackTrace: stackTrace,
        source: 'DatabaseDataBackfill',
      );
      rethrow;
    }
  }

  Future<void> _checkAndMigrateWeatherData(Database database) async {
    final legacyLabels =
        WeatherService.legacyWeatherKeyToLabel.values.toList(growable: false);
    if (legacyLabels.isEmpty) {
      return;
    }
    final placeholders = List.filled(legacyLabels.length, '?').join(', ');
    final weatherCheck = await database.query(
      'quotes',
      columns: const <String>['weather'],
      where: 'weather IN ($placeholders)',
      whereArgs: legacyLabels,
      limit: 1,
    );
    if (weatherCheck.isEmpty) {
      return;
    }

    logDebug('检测到未迁移的weather数据，开始迁移...');
    await migrateWeatherToKey(database);
  }

  Future<void> _checkAndMigrateDayPeriodData(Database database) async {
    final legacyLabels =
        TimeUtils.dayPeriodKeyToLabel.values.toList(growable: false);
    if (legacyLabels.isEmpty) {
      return;
    }
    final placeholders = List.filled(legacyLabels.length, '?').join(', ');
    final dayPeriodCheck = await database.query(
      'quotes',
      columns: const <String>['day_period'],
      where: 'day_period IN ($placeholders)',
      whereArgs: legacyLabels,
      limit: 1,
    );
    if (dayPeriodCheck.isEmpty) {
      return;
    }

    logDebug('检测到未迁移的day_period数据，开始迁移...');
    await migrateDayPeriodToKey(database);
  }

  Future<void> patchQuotesDayPeriod(Database? database) async {
    if (database == null) {
      throw StateError('数据库未初始化，无法执行 day_period 字段补全');
    }

    try {
      final needsPatch = await database.rawQuery('''
        SELECT 1 FROM quotes
        WHERE (day_period IS NULL OR day_period = '')
          AND date IS NOT NULL
          AND date != ''
        LIMIT 1
      ''');
      if (needsPatch.isEmpty) {
        logDebug('没有需要补全 day_period 字段的记录');
        return;
      }

      final count = await database.rawUpdate('''
        UPDATE quotes
        SET day_period = CASE
          WHEN CAST(strftime('%H', date) AS INTEGER) >= 5 AND CAST(strftime('%H', date) AS INTEGER) < 8 THEN 'dawn'
          WHEN CAST(strftime('%H', date) AS INTEGER) >= 8 AND CAST(strftime('%H', date) AS INTEGER) < 12 THEN 'morning'
          WHEN CAST(strftime('%H', date) AS INTEGER) >= 12 AND CAST(strftime('%H', date) AS INTEGER) < 17 THEN 'afternoon'
          WHEN CAST(strftime('%H', date) AS INTEGER) >= 17 AND CAST(strftime('%H', date) AS INTEGER) < 20 THEN 'dusk'
          WHEN CAST(strftime('%H', date) AS INTEGER) >= 20 AND CAST(strftime('%H', date) AS INTEGER) < 23 THEN 'evening'
          ELSE 'midnight'
        END
        WHERE (day_period IS NULL OR day_period = '')
          AND date IS NOT NULL
          AND date != ''
          AND strftime('%H', date) IS NOT NULL
      ''');
      logDebug(
        count > 0
            ? '已批量补全 $count 条记录的 day_period 字段'
            : '没有需要补全 day_period 字段的记录',
      );
    } catch (error, stackTrace) {
      logError(
        '补全 day_period 字段失败: $error',
        error: error,
        stackTrace: stackTrace,
        source: 'DatabaseDataBackfill',
      );
      rethrow;
    }
  }

  /// 把 `sentiment` 列里应用词汇表之外的值修回来：认得的收成 key，认不出来的置空。
  ///
  /// 导入侧现在会在入库前收敛这些值，但**已经写进库的行只能靠这一次修复**——删导入
  /// 代码不会让它们变回可编辑。中招的笔记表现为「打开正常、一保存就报错」：
  /// [Quote.fromJson] 不查 `sentiment`，[Quote.validationError] 查。
  ///
  /// 干净的库（应用自身从不写这个字段，所以绝大多数库里它整列都是 NULL）在第一条
  /// 查询就返回，不产生任何写入。
  Future<void> repairOutOfDomainSentiment(Database? database) async {
    if (kIsWeb) {
      return;
    }
    if (database == null) {
      throw StateError('数据库未初始化，无法执行 sentiment 字段修复');
    }

    try {
      final rows = await database.rawQuery(
        "SELECT DISTINCT sentiment FROM quotes "
        "WHERE sentiment IS NOT NULL AND sentiment != ''",
      );
      if (rows.isEmpty) {
        return;
      }

      final replacements = <String, String?>{};
      for (final row in rows) {
        final raw = row['sentiment']?.toString();
        if (raw == null || raw.isEmpty) continue;
        final normalized = Quote.normalizeSentiment(raw);
        if (normalized != raw) {
          replacements[raw] = normalized;
        }
      }
      if (replacements.isEmpty) {
        return;
      }

      var repairedCount = 0;
      await database.transaction((transaction) async {
        // 先把整列快照下来再改。这是不可逆写入：越界值置空之后，光把代码回滚
        // 是找不回原值的。weather / day_period 那两个同类迁移都是这么做的，
        // 快照列同在备份白名单里，跟着备份和同步一起走。
        await _ensureBackupColumn(
          transaction,
          columnName: 'sentiment_backup',
          sourceColumn: 'sentiment',
        );

        final batch = transaction.batch();
        for (final entry in replacements.entries) {
          // 原值和新值必须写在**同一条** UPDATE 里。_ensureBackupColumn 只在建列
          // 那一次整列快照，列已存在就直接返回——只靠它的话，第二次导入带进来的
          // 越界值就没有任何地方留底了。
          batch.rawUpdate(
            'UPDATE quotes '
            'SET sentiment_backup = sentiment, sentiment = ? '
            'WHERE sentiment = ?',
            [entry.value, entry.key],
          );
        }
        final results = await batch.commit();
        for (final result in results) {
          repairedCount += (result as int?) ?? 0;
        }
      });

      logWarning(
        'sentiment 字段修复完成：$repairedCount 条笔记的越界值已处理 '
        '(${_logSample(replacements.keys)})，这些值不是本应用产生的；'
        '原值已快照到 sentiment_backup 列',
        source: 'DatabaseDataBackfill',
      );
    } catch (error, stackTrace) {
      logError(
        '修复 sentiment 字段失败: $error',
        error: error,
        stackTrace: stackTrace,
        source: 'DatabaseDataBackfill',
      );
      rethrow;
    }
  }

  /// 把外来值裁成能安全进日志的样本：限条数、限长度、去掉控制字符。
  ///
  /// 这些值来自导入文件，长度和内容都不受本应用控制。原样 join 进日志既可能刷屏，
  /// 也可能把换行/控制字符混进日志行里。完整原值在 `sentiment_backup` 列里，
  /// 日志只需要够认出「大概是什么东西」。
  static String _logSample(Iterable<String> values) {
    const maxSamples = 5;
    const maxValueLength = 32;
    final samples = values.take(maxSamples).map((value) {
      final cleaned = value.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ').trim();
      return cleaned.length > maxValueLength
          ? '${cleaned.substring(0, maxValueLength)}…'
          : cleaned;
    }).join(', ');
    final omitted = values.length - maxSamples;
    return omitted > 0 ? '$samples …另有 $omitted 种' : samples;
  }

  Future<void> migrateDayPeriodToKey(Database? database) async {
    if (database == null) {
      throw StateError('数据库未初始化，无法执行 dayPeriod 字段迁移');
    }

    try {
      await database.transaction((transaction) async {
        await _ensureBackupColumn(
          transaction,
          columnName: 'day_period_backup',
          sourceColumn: 'day_period',
        );

        final labelToKey = TimeUtils.dayPeriodKeyToLabel.map(
          (key, label) => MapEntry(label, key),
        );
        var migratedCount = 0;
        final batch = transaction.batch();
        for (final entry in labelToKey.entries) {
          // 原值和新值写在**同一条** UPDATE 里。_ensureBackupColumn 只在建列那一次
          // 整列快照，列已存在就早退——而这个迁移是可重复触发的
          // （_checkAndMigrateDayPeriodData 每次启动重查，之后再有标签形态的值经
          // 同步/导入进来就会重跑），只靠它的话那一轮的原值就没有留底了。
          batch.rawUpdate(
            'UPDATE quotes '
            'SET day_period_backup = day_period, day_period = ? '
            'WHERE day_period = ?',
            [entry.value, entry.key],
          );
        }
        final results = await batch.commit();
        for (final result in results) {
          migratedCount += (result as int?) ?? 0;
        }
        if (migratedCount == 0) {
          logDebug('没有需要迁移 dayPeriod 字段的记录');
          return;
        }

        final verifyCount = await transaction.rawQuery(
          'SELECT COUNT(*) as count FROM quotes WHERE day_period IS NOT NULL',
        );
        final totalAfter =
            (verifyCount.firstOrNull?['count'] as num?)?.toInt() ?? 0;
        if (totalAfter < migratedCount) {
          throw StateError('dayPeriod字段迁移验证失败');
        }
        logDebug('dayPeriod字段迁移完成：转换 $migratedCount 条');
      });
    } catch (error, stackTrace) {
      logError(
        '迁移 dayPeriod 字段失败: $error',
        error: error,
        stackTrace: stackTrace,
        source: 'DatabaseDataBackfill',
      );
      rethrow;
    }
  }

  Future<void> migrateWeatherToKey(
    Database? database, {
    List<Quote> memoryStore = const <Quote>[],
  }) async {
    if (kIsWeb) {
      var migratedCount = 0;
      for (var index = 0; index < memoryStore.length; index++) {
        final quote = memoryStore[index];
        if (quote.weather != null &&
            WeatherService.legacyWeatherKeyToLabel.values
                .contains(quote.weather)) {
          final key = WeatherService.legacyWeatherKeyToLabel.entries
              .firstWhere((entry) => entry.value == quote.weather)
              .key;
          memoryStore[index] = quote.copyWith(weather: key);
          migratedCount++;
        }
      }
      logDebug('Web平台已完成 $migratedCount 条记录的 weather 字段 key 迁移');
      return;
    }
    if (database == null) {
      throw StateError('数据库未初始化，无法执行 weather 字段迁移');
    }

    try {
      await database.transaction((transaction) async {
        await _ensureBackupColumn(
          transaction,
          columnName: 'weather_backup',
          sourceColumn: 'weather',
        );

        var migratedCount = 0;
        final batch = transaction.batch();
        for (final entry in WeatherService.legacyWeatherKeyToLabel.entries) {
          // 同 migrateDayPeriodToKey：可重复触发，原值必须在自己这条 UPDATE 里留底。
          batch.rawUpdate(
            'UPDATE quotes '
            'SET weather_backup = weather, weather = ? '
            'WHERE weather = ?',
            [entry.key, entry.value],
          );
        }
        final results = await batch.commit();
        for (final result in results) {
          migratedCount += (result as int?) ?? 0;
        }
        if (migratedCount == 0) {
          logDebug('没有需要迁移 weather 字段的记录');
          return;
        }

        final verifyCount = await transaction.rawQuery(
          'SELECT COUNT(*) as count FROM quotes WHERE weather IS NOT NULL',
        );
        final totalAfter =
            (verifyCount.firstOrNull?['count'] as num?)?.toInt() ?? 0;
        if (totalAfter < migratedCount) {
          throw StateError('weather字段迁移验证失败');
        }
        logDebug('weather字段迁移完成：转换 $migratedCount 条');
      });
    } catch (error, stackTrace) {
      logError(
        '迁移 weather 字段失败: $error',
        error: error,
        stackTrace: stackTrace,
        source: 'DatabaseDataBackfill',
      );
      rethrow;
    }
  }

  Future<void> cleanupLegacyTagIdsColumn(Database database) async {
    await _legacyTags.cleanup(database);
  }

  /// 检测 `ext_attributes` 中已晋升为正式物理列的同名字段，将其无缝回填到对应正式列，
  /// 并从 `ext_attributes` 清理已晋升的键以避免重复冗余。
  ///
  /// 稳态库（无非空 `ext_attributes` 行）或只读连接（`PRAGMA query_only = ON`）下
  /// 严禁触发任何写入操作。
  Future<int> backfillPromotedExtAttributes(Database? database) async {
    if (database == null) {
      throw StateError('数据库未初始化，无法执行 ext_attributes 字段回填');
    }

    try {
      final columns = await _definitions.columnNames(database, 'quotes');
      if (!columns.contains(DatabaseSchemaDefinitions.extAttributesColumn)) {
        return 0;
      }

      final hasExtRows = await database.rawQuery(
        'SELECT 1 FROM quotes '
        "WHERE ${DatabaseSchemaDefinitions.extAttributesColumn} IS NOT NULL "
        "AND ${DatabaseSchemaDefinitions.extAttributesColumn} != '' "
        'LIMIT 1',
      );
      if (hasExtRows.isEmpty) {
        return 0;
      }

      final queryOnlyRows = await database.rawQuery('PRAGMA query_only');
      final isQueryOnly = queryOnlyRows.isNotEmpty &&
          (queryOnlyRows.first.values.first == 1 ||
              queryOnlyRows.first.values.first == true);
      if (isQueryOnly) {
        logDebug('只读连接跳过 ext_attributes 字段回填');
        return 0;
      }

      var updatedRows = 0;
      await database.transaction((transaction) async {
        updatedRows =
            await backfillPromotedExtAttributesInExecutor(transaction);
      });
      return updatedRows;
    } catch (error, stackTrace) {
      logError(
        '回填 ext_attributes 字段失败: $error',
        error: error,
        stackTrace: stackTrace,
        source: 'DatabaseDataBackfill',
      );
      rethrow;
    }
  }

  /// 在已有事务或执行器内执行 `ext_attributes` 晋升字段回填。
  Future<int> backfillPromotedExtAttributesInExecutor(
    DatabaseExecutor executor,
  ) =>
      _backfillPromotedExtAttributesInExecutor(executor, _definitions);

  Future<void> _ensureBackupColumn(
    Transaction transaction, {
    required String columnName,
    required String sourceColumn,
  }) async {
    final columns = await _definitions.columnNames(transaction, 'quotes');
    if (columns.contains(columnName)) {
      return;
    }
    final safeColumnName = _quoteIdentifier(columnName);
    final safeSourceColumn = _quoteIdentifier(sourceColumn);

    final queryAlter = 'ALTER TABLE quotes ADD COLUMN $safeColumnName TEXT';
    await transaction.execute(queryAlter);

    final queryUpdate = 'UPDATE quotes SET $safeColumnName = $safeSourceColumn '
        'WHERE $safeSourceColumn IS NOT NULL';
    await transaction.execute(queryUpdate);
  }
}

/// Safely transfers the retired comma-separated tag column to quote_tags.
class SchemaLegacyTagAdapter {
  SchemaLegacyTagAdapter(this._definitions);

  final DatabaseSchemaDefinitions _definitions;

  Future<void> upgrade(Transaction transaction) async {
    await _definitions.ensureQuoteTagsTable(transaction);
    await _migrateTagData(transaction);
    await _removeTagIdsColumn(transaction);
  }

  Future<void> cleanup(Database database) async {
    final columns = await _definitions.columnNames(database, 'quotes');
    if (!columns.contains('tag_ids')) {
      return;
    }
    try {
      await database.transaction(upgrade);
      logDebug('遗留tag_ids列清理完成');
    } catch (error, stackTrace) {
      logError(
        '清理遗留tag_ids列失败: $error',
        error: error,
        stackTrace: stackTrace,
        source: 'DatabaseLegacyTagMigration',
      );
      rethrow;
    }
  }

  Future<void> _migrateTagData(Transaction transaction) async {
    final columns = await _definitions.columnNames(transaction, 'quotes');
    if (!columns.contains('tag_ids')) {
      return;
    }

    final quotesWithTags = await transaction.query(
      'quotes',
      columns: const <String>['id', 'tag_ids'],
      where: "tag_ids IS NOT NULL AND tag_ids != ''",
    );
    if (quotesWithTags.isEmpty) {
      return;
    }

    final categories =
        await transaction.query('categories', columns: const <String>['id']);
    final categoryIds =
        categories.map((category) => category['id'] as String).toSet();

    final tagRelations = <MapEntry<String, String>>[];
    for (final quote in quotesWithTags) {
      final quoteId = quote['id'] as String;
      final tagIds = (quote['tag_ids'] as String)
          .split(',')
          .map((id) => id.trim())
          .where((id) => id.isNotEmpty && categoryIds.contains(id));
      for (final tagId in tagIds) {
        tagRelations.add(MapEntry(quoteId, tagId));
      }
    }

    if (tagRelations.isEmpty) {
      return;
    }

    final batch = transaction.batch();
    if (tagRelations.length == 1) {
      batch.insert(
        'quote_tags',
        <String, Object?>{
          'quote_id': tagRelations.first.key,
          'tag_id': tagRelations.first.value,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    } else {
      const chunkSize = 400;
      for (var i = 0; i < tagRelations.length; i += chunkSize) {
        final end = (i + chunkSize < tagRelations.length)
            ? i + chunkSize
            : tagRelations.length;
        final chunk = tagRelations.sublist(i, end);
        final valuePlaceholders =
            List.filled(chunk.length, '(?, ?)').join(', ');
        final args = <Object?>[];
        for (final rel in chunk) {
          args.addAll([rel.key, rel.value]);
        }
        batch.rawInsert(
          'INSERT OR IGNORE INTO quote_tags (quote_id, tag_id) VALUES $valuePlaceholders',
          args,
        );
      }
    }
    await batch.commit(noResult: true);
  }

  Future<void> _removeTagIdsColumn(Transaction transaction) async {
    final columns = await _definitions.columnNames(transaction, 'quotes');
    if (!columns.contains('tag_ids')) {
      return;
    }

    await transaction.execute(_definitions.quotesTableSql('quotes_new'));
    String selectExpression(String column, String fallback) =>
        columns.contains(column) ? column : fallback;

    await transaction.execute('''
      INSERT INTO quotes_new (
        id, content, date, source, source_author, source_work, ai_analysis,
        sentiment, keywords, summary, category_id, color_hex, location,
        latitude, longitude, poi_name, weather, temperature, edit_source,
        delta_content, day_period, last_modified, favorite_count, is_deleted,
        deleted_at, ext_attributes
      )
      SELECT
        ${selectExpression('id', "''")},
        ${selectExpression('content', "''")},
        ${selectExpression('date', "''")},
        ${selectExpression('source', 'NULL')},
        ${selectExpression('source_author', 'NULL')},
        ${selectExpression('source_work', 'NULL')},
        ${selectExpression('ai_analysis', 'NULL')},
        ${selectExpression('sentiment', 'NULL')},
        ${selectExpression('keywords', 'NULL')},
        ${selectExpression('summary', 'NULL')},
        ${selectExpression('category_id', "''")},
        ${selectExpression('color_hex', 'NULL')},
        ${selectExpression('location', 'NULL')},
        ${selectExpression('latitude', 'NULL')},
        ${selectExpression('longitude', 'NULL')},
        ${selectExpression(DatabaseSchemaDefinitions.poiNameColumn, 'NULL')},
        ${selectExpression('weather', 'NULL')},
        ${selectExpression('temperature', 'NULL')},
        ${selectExpression('edit_source', 'NULL')},
        ${selectExpression('delta_content', 'NULL')},
        ${selectExpression('day_period', 'NULL')},
        ${selectExpression('last_modified', 'NULL')},
        COALESCE(${selectExpression('favorite_count', '0')}, 0),
        COALESCE(${selectExpression('is_deleted', '0')}, 0),
        ${selectExpression('deleted_at', 'NULL')},
        ${selectExpression(DatabaseSchemaDefinitions.extAttributesColumn, 'NULL')}
      FROM quotes
    ''');
    await transaction.execute('DROP TABLE quotes');
    await transaction.execute('ALTER TABLE quotes_new RENAME TO quotes');
    await _definitions.ensureQuoteIndexes(transaction);
  }
}

/// 扫描 `quotes.ext_attributes` 中已晋升为正式物理列的同名字段，将其回填到对应正式列，
/// 并从 `ext_attributes` 中清理已晋升的键以避免重复冗余。
Future<int> _backfillPromotedExtAttributesInExecutor(
  DatabaseExecutor executor,
  DatabaseSchemaDefinitions definitions,
) async {
  final columns = await definitions.columnNames(executor, 'quotes');
  if (!columns.contains(DatabaseSchemaDefinitions.extAttributesColumn)) {
    return 0;
  }

  final promotableColumns =
      DatabaseSchemaDefinitions.repairableQuoteColumns.keys
          .where(
            (col) =>
                col != DatabaseSchemaDefinitions.extAttributesColumn &&
                columns.contains(col),
          )
          .toSet();
  if (promotableColumns.isEmpty) {
    return 0;
  }

  final rows = await executor.rawQuery(
    'SELECT * FROM quotes '
    "WHERE ${DatabaseSchemaDefinitions.extAttributesColumn} IS NOT NULL "
    "AND ${DatabaseSchemaDefinitions.extAttributesColumn} != ''",
  );
  if (rows.isEmpty) {
    return 0;
  }

  final batch = executor.batch();
  var updatedRowCount = 0;

  for (final row in rows) {
    final quoteId = row['id'];
    if (quoteId is! String || quoteId.isEmpty) continue;

    final rawExt = row[DatabaseSchemaDefinitions.extAttributesColumn];
    if (rawExt is! String || rawExt.trim().isEmpty) continue;

    Map<String, dynamic> decodedExt;
    try {
      final decoded = jsonDecode(rawExt);
      if (decoded is! Map) continue;
      decodedExt = decoded.map((k, v) => MapEntry(k.toString(), v));
    } catch (_) {
      continue;
    }

    final promotedKeys = <String>[];
    final updates = <String, Object?>{};

    for (final entry in decodedExt.entries) {
      final key = entry.key;
      if (!promotableColumns.contains(key)) continue;

      promotedKeys.add(key);
      if (_isPhysicalColumnEmptyOrDefault(key, row[key])) {
        final coerced = _coercePromotedColumnValue(key, entry.value);
        if (coerced != null) {
          updates[key] = coerced;
        }
      }
    }

    if (promotedKeys.isEmpty) continue;

    for (final key in promotedKeys) {
      decodedExt.remove(key);
    }
    updates[DatabaseSchemaDefinitions.extAttributesColumn] =
        Quote.encodeExtAttributesColumn(decodedExt);

    batch.update(
      'quotes',
      updates,
      where: 'id = ?',
      whereArgs: <Object?>[quoteId],
    );
    updatedRowCount++;
  }

  if (updatedRowCount > 0) {
    await batch.commit(noResult: true);
    logDebug('已从 ext_attributes 回填并清理 $updatedRowCount 条笔记的晋升字段');
  }
  return updatedRowCount;
}

bool _isPhysicalColumnEmptyOrDefault(String column, Object? currentValue) {
  if (currentValue == null) return true;
  if (column == 'category_id') {
    return currentValue is String && currentValue.isEmpty;
  }
  if (column == 'favorite_count' || column == 'is_deleted') {
    return currentValue == 0 || currentValue == '0';
  }
  return false;
}

Object? _coercePromotedColumnValue(String column, Object? rawValue) {
  if (rawValue == null) return null;
  switch (column) {
    case 'latitude':
    case 'longitude':
      if (rawValue is num) {
        final d = rawValue.toDouble();
        return d.isFinite ? d : null;
      }
      if (rawValue is String) {
        final d = double.tryParse(rawValue.trim());
        return (d != null && d.isFinite) ? d : null;
      }
      return null;
    case 'favorite_count':
      if (rawValue is num) {
        final count = rawValue.toInt();
        return count >= 0 ? count : 0;
      }
      if (rawValue is String) {
        final count = int.tryParse(rawValue.trim());
        return (count != null && count >= 0) ? count : null;
      }
      return null;
    case 'is_deleted':
      if (rawValue is bool) return rawValue ? 1 : 0;
      if (rawValue is num) return rawValue.toInt() == 0 ? 0 : 1;
      if (rawValue is String) {
        final lower = rawValue.trim().toLowerCase();
        if (lower == '1' || lower == 'true') return 1;
        if (lower == '0' || lower == 'false') return 0;
      }
      return null;
    case 'keywords':
      if (rawValue is String) return rawValue;
      if (rawValue is List) {
        final joined = rawValue
            .map((e) => e.toString().trim())
            .where((e) => e.isNotEmpty)
            .join(',');
        return joined.isEmpty ? null : joined;
      }
      return null;
    case 'sentiment':
      return Quote.normalizeSentiment(rawValue);
    case 'color_hex':
      if (rawValue is String && Quote.isValidColorHex(rawValue.trim())) {
        return rawValue.trim();
      }
      return null;
    default:
      if (rawValue is String) return rawValue;
      if (rawValue is num || rawValue is bool) return rawValue.toString();
      return null;
  }
}
