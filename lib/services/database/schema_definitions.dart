part of '../database_schema_manager.dart';

/// The authoritative SQL definitions for the current main notes schema.
class DatabaseSchemaDefinitions {
  static const int schemaVersion = 25;

  static const String poiNameColumn = 'poi_name';
  static const String extAttributesColumn = 'ext_attributes';
  static const String sentimentNonEmptyIndexSql =
      'CREATE INDEX IF NOT EXISTS idx_quotes_sentiment_nonempty '
      "ON quotes(sentiment) WHERE sentiment IS NOT NULL AND sentiment != ''";
  static const String trashDeletedAtIndexSql =
      'CREATE INDEX IF NOT EXISTS idx_quotes_trash_deleted_at '
      'ON quotes(deleted_at DESC) WHERE is_deleted = 1';
  static const String quotesDateIdIndexSql =
      'CREATE INDEX IF NOT EXISTS idx_quotes_date_id '
      'ON quotes(date DESC, id DESC)';

  static const Set<String> requiredTables = <String>{
    'quotes',
    'categories',
    'quote_tags',
    'quote_tombstones',
    'media_references',
    'sync_change_log',
  };

  static const Map<String, String> repairableQuoteColumns = <String, String>{
    'source': 'TEXT',
    'source_author': 'TEXT',
    'source_work': 'TEXT',
    'ai_analysis': 'TEXT',
    'sentiment': 'TEXT',
    'keywords': 'TEXT',
    'summary': 'TEXT',
    'category_id': "TEXT DEFAULT ''",
    'color_hex': 'TEXT',
    'location': 'TEXT',
    'latitude': 'REAL',
    'longitude': 'REAL',
    poiNameColumn: 'TEXT',
    'weather': 'TEXT',
    'temperature': 'TEXT',
    'edit_source': 'TEXT',
    'delta_content': 'TEXT',
    'day_period': 'TEXT',
    'last_modified': 'TEXT',
    'favorite_count': 'INTEGER DEFAULT 0',
    'is_deleted': 'INTEGER DEFAULT 0',
    'deleted_at': 'TEXT',
    extAttributesColumn: 'TEXT',
  };

  static final Set<String> requiredQuoteColumns = Set<String>.unmodifiable(
    <String>{'id', 'content', 'date', ...repairableQuoteColumns.keys},
  );

  static const List<String> quoteIndexStatements = <String>[
    'CREATE INDEX IF NOT EXISTS idx_quotes_category_id ON quotes(category_id)',
    'CREATE INDEX IF NOT EXISTS idx_quotes_date ON quotes(date)',
    'CREATE INDEX IF NOT EXISTS idx_quotes_date_category ON quotes(date DESC, category_id)',
    'CREATE INDEX IF NOT EXISTS idx_quotes_category_date ON quotes(category_id, date DESC)',
    'CREATE INDEX IF NOT EXISTS idx_quotes_content_fts ON quotes(content)',
    'CREATE INDEX IF NOT EXISTS idx_quotes_weather ON quotes(weather)',
    'CREATE INDEX IF NOT EXISTS idx_quotes_day_period ON quotes(day_period)',
    'CREATE INDEX IF NOT EXISTS idx_quotes_last_modified ON quotes(last_modified)',
    'CREATE INDEX IF NOT EXISTS idx_quotes_favorite_count ON quotes(favorite_count)',
    trashDeletedAtIndexSql,
    'CREATE INDEX IF NOT EXISTS idx_quotes_deleted_at ON quotes(deleted_at)',
    'CREATE INDEX IF NOT EXISTS idx_quotes_poi_name ON quotes(poi_name)',
    'CREATE INDEX IF NOT EXISTS idx_quotes_coordinates ON quotes(latitude, longitude)',
    sentimentNonEmptyIndexSql,
    quotesDateIdIndexSql,
  ];

  static const List<String> requiredIndexNames = <String>[
    'idx_quotes_category_id',
    'idx_quotes_date',
    'idx_quotes_date_category',
    'idx_quotes_category_date',
    'idx_quotes_content_fts',
    'idx_quotes_weather',
    'idx_quotes_day_period',
    'idx_quotes_last_modified',
    'idx_quotes_favorite_count',
    'idx_quotes_trash_deleted_at',
    'idx_quotes_deleted_at',
    'idx_quotes_poi_name',
    'idx_quotes_coordinates',
    'idx_quotes_sentiment_nonempty',
    'idx_quotes_date_id',
    'idx_categories_last_modified',
    'idx_quote_tags_quote_id',
    'idx_quote_tags_composite',
    'idx_quote_tombstones_deleted_at',
    'idx_media_references_file_path',
    'idx_media_references_quote_id',
  ];

  static const List<String> retiredIndexNames = <String>[
    'idx_quotes_is_deleted',
  ];

  static const List<String> categoryIndexStatements = <String>[
    'CREATE INDEX IF NOT EXISTS idx_categories_last_modified ON categories(last_modified)',
  ];

  static const List<String> quoteTagsIndexStatements = <String>[
    'CREATE INDEX IF NOT EXISTS idx_quote_tags_quote_id ON quote_tags(quote_id)',
    'CREATE INDEX IF NOT EXISTS idx_quote_tags_composite ON quote_tags(tag_id, quote_id)',
  ];

  static const List<String> quoteTombstoneIndexStatements = <String>[
    'CREATE INDEX IF NOT EXISTS idx_quote_tombstones_deleted_at ON quote_tombstones(deleted_at)',
  ];

  static const List<String> mediaReferenceIndexStatements = <String>[
    'CREATE INDEX IF NOT EXISTS idx_media_references_file_path ON media_references(file_path)',
    'CREATE INDEX IF NOT EXISTS idx_media_references_quote_id ON media_references(quote_id)',
  ];

  static const String categoriesTableSql = '''
    CREATE TABLE categories(
      id TEXT PRIMARY KEY,
      name TEXT NOT NULL,
      is_default BOOLEAN DEFAULT 0,
      icon_name TEXT,
      last_modified TEXT
    )
  ''';

  static const String quoteTagsTableSql = '''
    CREATE TABLE IF NOT EXISTS quote_tags(
      quote_id TEXT NOT NULL,
      tag_id TEXT NOT NULL,
      PRIMARY KEY (quote_id, tag_id),
      FOREIGN KEY (quote_id) REFERENCES quotes(id) ON DELETE CASCADE,
      FOREIGN KEY (tag_id) REFERENCES categories(id) ON DELETE CASCADE
    )
  ''';

  static const String quoteTombstonesTableSql = '''
    CREATE TABLE IF NOT EXISTS quote_tombstones(
      quote_id TEXT PRIMARY KEY,
      deleted_at TEXT NOT NULL,
      device_id TEXT
    )
  ''';

  static const String mediaReferencesTableSql = '''
    CREATE TABLE IF NOT EXISTS media_references(
      id TEXT PRIMARY KEY,
      file_path TEXT NOT NULL,
      quote_id TEXT NOT NULL,
      created_at TEXT NOT NULL,
      FOREIGN KEY (quote_id) REFERENCES quotes(id) ON DELETE CASCADE,
      UNIQUE(file_path, quote_id)
    )
  ''';

  static const String syncChangeLogTableSql = '''
    CREATE TABLE IF NOT EXISTS sync_change_log(
      seq INTEGER PRIMARY KEY AUTOINCREMENT,
      entity_type TEXT NOT NULL,
      entity_id TEXT NOT NULL,
      op TEXT NOT NULL,
      changed_at TEXT NOT NULL,
      UNIQUE(entity_type, entity_id)
    )
  ''';

  static const List<String> requiredTriggerNames = <String>[
    'trg_sync_quotes_insert',
    'trg_sync_quotes_update',
    'trg_sync_quotes_delete',
    'trg_sync_categories_insert',
    'trg_sync_categories_update',
    'trg_sync_categories_delete',
    'trg_sync_quote_tags_insert',
    'trg_sync_quote_tags_delete',
    'trg_sync_quote_tombstones_insert',
    'trg_sync_quote_tombstones_update',
  ];

  static const List<String> syncChangeLogTriggerStatements = <String>[
    '''
    CREATE TRIGGER IF NOT EXISTS trg_sync_quotes_insert
    AFTER INSERT ON quotes
    BEGIN
      INSERT OR REPLACE INTO sync_change_log(entity_type, entity_id, op, changed_at)
      VALUES ('quote', NEW.id, 'upsert', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));
    END
    ''',
    '''
    CREATE TRIGGER IF NOT EXISTS trg_sync_quotes_update
    AFTER UPDATE ON quotes
    BEGIN
      INSERT OR REPLACE INTO sync_change_log(entity_type, entity_id, op, changed_at)
      VALUES ('quote', NEW.id, 'upsert', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));
    END
    ''',
    '''
    CREATE TRIGGER IF NOT EXISTS trg_sync_quotes_delete
    AFTER DELETE ON quotes
    BEGIN
      INSERT OR REPLACE INTO sync_change_log(entity_type, entity_id, op, changed_at)
      VALUES ('quote', OLD.id, 'delete', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));
    END
    ''',
    '''
    CREATE TRIGGER IF NOT EXISTS trg_sync_categories_insert
    AFTER INSERT ON categories
    BEGIN
      INSERT OR REPLACE INTO sync_change_log(entity_type, entity_id, op, changed_at)
      VALUES ('category', NEW.id, 'upsert', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));
    END
    ''',
    '''
    CREATE TRIGGER IF NOT EXISTS trg_sync_categories_update
    AFTER UPDATE ON categories
    BEGIN
      INSERT OR REPLACE INTO sync_change_log(entity_type, entity_id, op, changed_at)
      VALUES ('category', NEW.id, 'upsert', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));
    END
    ''',
    '''
    CREATE TRIGGER IF NOT EXISTS trg_sync_categories_delete
    AFTER DELETE ON categories
    BEGIN
      INSERT OR REPLACE INTO sync_change_log(entity_type, entity_id, op, changed_at)
      VALUES ('category', OLD.id, 'delete', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));
    END
    ''',
    '''
    CREATE TRIGGER IF NOT EXISTS trg_sync_quote_tags_insert
    AFTER INSERT ON quote_tags
    BEGIN
      INSERT OR REPLACE INTO sync_change_log(entity_type, entity_id, op, changed_at)
      VALUES ('quote', NEW.quote_id, 'upsert', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));
    END
    ''',
    '''
    CREATE TRIGGER IF NOT EXISTS trg_sync_quote_tags_delete
    AFTER DELETE ON quote_tags
    WHEN NOT EXISTS (
      SELECT 1 FROM sync_change_log
      WHERE entity_type = 'quote' AND entity_id = OLD.quote_id AND op = 'delete'
    )
    BEGIN
      INSERT OR REPLACE INTO sync_change_log(entity_type, entity_id, op, changed_at)
      VALUES ('quote', OLD.quote_id, 'upsert', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));
    END
    ''',
    '''
    CREATE TRIGGER IF NOT EXISTS trg_sync_quote_tombstones_insert
    AFTER INSERT ON quote_tombstones
    BEGIN
      INSERT OR REPLACE INTO sync_change_log(entity_type, entity_id, op, changed_at)
      VALUES ('tombstone', NEW.quote_id, 'upsert', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));
    END
    ''',
    '''
    CREATE TRIGGER IF NOT EXISTS trg_sync_quote_tombstones_update
    AFTER UPDATE ON quote_tombstones
    BEGIN
      INSERT OR REPLACE INTO sync_change_log(entity_type, entity_id, op, changed_at)
      VALUES ('tombstone', NEW.quote_id, 'upsert', strftime('%Y-%m-%dT%H:%M:%fZ', 'now'));
    END
    ''',
  ];

  Future<void> createCurrentSchema(Database database) async {
    await database.execute(categoriesTableSql);
    await database.execute(quotesTableSql('quotes'));
    await ensureCurrentIndexes(database);
    await ensureQuoteTagsTable(database);
    await ensureQuoteTombstonesTable(database);
    await ensureMediaReferencesTable(database);
    await ensureSyncChangeLogTable(database);
  }

  Future<void> ensureCurrentIndexes(DatabaseExecutor executor) async {
    await ensureQuoteIndexes(executor);
    await ensureCategoryIndexes(executor);
  }

  Future<void> dropRetiredIndexes(DatabaseExecutor executor) async {
    for (final indexName in retiredIndexNames) {
      await executor.execute(
        'DROP INDEX IF EXISTS ${_quoteIdentifier(indexName)}',
      );
    }
  }

  Future<void> ensureQuoteIndexes(DatabaseExecutor executor) async {
    await _executeAll(executor, quoteIndexStatements);
  }

  Future<void> ensureCategoryIndexes(DatabaseExecutor executor) async {
    await _executeAll(executor, categoryIndexStatements);
  }

  Future<void> ensureQuoteTagsTable(DatabaseExecutor executor) async {
    await executor.execute(quoteTagsTableSql);
    await _executeAll(executor, quoteTagsIndexStatements);
  }

  Future<void> ensureQuoteTombstonesTable(DatabaseExecutor executor) async {
    await executor.execute(quoteTombstonesTableSql);
    await _executeAll(executor, quoteTombstoneIndexStatements);
  }

  Future<void> ensureMediaReferencesTable(DatabaseExecutor executor) async {
    await executor.execute(mediaReferencesTableSql);
    await _executeAll(executor, mediaReferenceIndexStatements);
  }

  Future<void> ensureSyncChangeLogTable(DatabaseExecutor executor) async {
    await executor.execute(syncChangeLogTableSql);
    await _executeAll(executor, syncChangeLogTriggerStatements);
  }

  Future<void> _executeAll(
    DatabaseExecutor executor,
    Iterable<String> statements,
  ) async {
    for (final statement in statements) {
      await executor.execute(statement);
    }
  }

  String quotesTableSql(String tableName) {
    if (tableName != 'quotes' && tableName != 'quotes_new') {
      throw ArgumentError.value(
        tableName,
        'tableName',
        'Unsupported schema table',
      );
    }

    return '''
      CREATE TABLE $tableName(
        id TEXT PRIMARY KEY,
        content TEXT NOT NULL,
        date TEXT NOT NULL,
        source TEXT,
        source_author TEXT,
        source_work TEXT,
        ai_analysis TEXT,
        sentiment TEXT,
        keywords TEXT,
        summary TEXT,
        category_id TEXT DEFAULT '',
        color_hex TEXT,
        location TEXT,
        latitude REAL,
        longitude REAL,
        poi_name TEXT,
        weather TEXT,
        temperature TEXT,
        edit_source TEXT,
        delta_content TEXT,
        day_period TEXT,
        last_modified TEXT,
        favorite_count INTEGER DEFAULT 0,
        is_deleted INTEGER DEFAULT 0,
        deleted_at TEXT,
        ext_attributes TEXT
      )
    ''';
  }

  Future<Set<String>> tableNames(DatabaseExecutor executor) async {
    final tables = await executor.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    );
    return tables.map((table) => table['name'] as String).toSet();
  }

  Future<Set<String>> columnNames(
    DatabaseExecutor executor,
    String tableName,
  ) async {
    if (tableName != 'quotes' && tableName != 'categories') {
      throw ArgumentError.value(
        tableName,
        'tableName',
        'Unsupported schema table',
      );
    }
    final tableInfo = await executor.rawQuery(
      'SELECT * FROM pragma_table_info(?)',
      [tableName],
    );
    return tableInfo.map((column) => column['name'] as String).toSet();
  }

  /// 判断 `quotes` 表的物理列或导入顶层字段是否处于“空值或默认值”状态。
  ///
  /// 用于启动回填与备份/同步导入时的字段晋升判定，确保 `category_id: ""`、
  /// `favorite_count: 0`、`is_deleted: 0/false` 等默认值不会遮蔽 `ext_attributes`
  /// 中携带的真实值。
  static bool isQuoteColumnEmptyOrDefault(String column, Object? currentValue) {
    if (currentValue == null) return true;
    if (column == 'category_id') {
      return currentValue is String && currentValue.isEmpty;
    }
    if (column == 'favorite_count' || column == 'is_deleted') {
      if (currentValue is bool) return !currentValue;
      if (currentValue is num) return currentValue == 0;
      if (currentValue is String) {
        final normalized = currentValue.trim().toLowerCase();
        return normalized == '0' ||
            (column == 'is_deleted' && normalized == 'false');
      }
      return false;
    }
    return false;
  }

  /// 将从 `ext_attributes` 晋升出的字段值安全收敛为对应 `quotes` 物理列的类型。
  static Object? coercePromotedQuoteColumnValue(
    String column,
    Object? rawValue,
  ) {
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
          if (!rawValue.isFinite) return null;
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
        if (rawValue is num) {
          if (!rawValue.isFinite) return null;
          return rawValue == 0 ? 0 : 1;
        }
        if (rawValue is String) {
          final lower = rawValue.trim().toLowerCase();
          if (lower == '1' || lower == 'true') return 1;
          if (lower == '0' || lower == 'false') return 0;
        }
        return null;
      case 'date':
      case 'last_modified':
      case 'deleted_at':
        if (rawValue is String) {
          final trimmed = rawValue.trim();
          return (trimmed.isNotEmpty && Quote.isValidDate(trimmed))
              ? trimmed
              : null;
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
}
