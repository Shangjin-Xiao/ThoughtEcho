part of '../database_service.dart';

/// 供需要区分「记录不存在/已隐藏」与「数据库读取失败」的调用方使用的严格查询扩展。
///
/// 通过扩展而非修改 `_DatabaseServiceBase` 抽象契约，避免破坏现有测试 mock/fake。
extension DatabaseQuoteLookupStrict on DatabaseService {
  /// 读取单个笔记正文及隐藏状态；遇到数据库或解析异常时直接抛出而非返回 `null`。
  Future<({Quote? quote, bool isHidden})> getQuoteVisibilityAndDataStrict(
    String id, {
    bool includeDeleted = false,
  }) async {
    if (!_isInitialized) {
      if (_isInitializing && _initCompleter != null) {
        await _initCompleter!.future;
      } else {
        await init();
      }
    }

    final db = await safeDatabase;
    final hiddenRows = await db.query(
      'quote_tags',
      where: 'quote_id = ? AND tag_id = ?',
      whereArgs: [id, _DatabaseServiceBase.hiddenTagId],
      limit: 1,
    );
    if (hiddenRows.isNotEmpty) {
      return (quote: null, isHidden: true);
    }

    final maps = await db.rawQuery(
      '''
      SELECT q.*
      FROM quotes q
      WHERE q.id = ?
        ${includeDeleted ? '' : 'AND (q.is_deleted = 0 OR q.is_deleted IS NULL)'}
    ''',
      [id],
    );
    if (maps.isEmpty) {
      return (quote: null, isHidden: false);
    }

    final tagMaps = await db.rawQuery(
      'SELECT tag_id FROM quote_tags WHERE quote_id = ?',
      [id],
    );
    final tags = tagMaps.map((t) => t['tag_id']).whereType<String>().toList();
    final quote = _tryParseQuoteRow(
      maps.first,
      tagsByQuoteId: <String, List<String>>{id: tags},
    );
    return (quote: quote, isHidden: false);
  }
}

/// Mixin providing query helper operations for DatabaseService.
mixin _DatabaseQueryHelpersMixin on _DatabaseServiceBase {
  /// 检查并修复数据库结构，确保所有必要的列都存在
  /// 修复：检查并修复数据库结构，包括字段和索引
  @override
  Future<void> _checkAndFixDatabaseStructure() async {
    await _schemaLifecycle.checkAndFixDatabaseStructure(database);
  }

  @override
  Future<Map<String, List<String>>> getTagIdsByQuoteIds(
    Iterable<String> quoteIds,
  ) async {
    final ids = quoteIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (ids.isEmpty) return const <String, List<String>>{};

    try {
      if (!_isInitialized) {
        if (_isInitializing && _initCompleter != null) {
          await _initCompleter!.future;
        } else {
          await init();
        }
      }

      final db = await safeDatabase;
      final result = <String, List<String>>{};
      const chunkSize = 500;
      for (var i = 0; i < ids.length; i += chunkSize) {
        final end = (i + chunkSize < ids.length) ? i + chunkSize : ids.length;
        final chunk = ids.sublist(i, end);
        final placeholders = List.filled(chunk.length, '?').join(',');
        final rows = await db.query(
          'quote_tags',
          columns: const ['quote_id', 'tag_id'],
          where: 'quote_id IN ($placeholders)',
          whereArgs: chunk,
        );
        for (final row in rows) {
          final qid = row['quote_id'] as String?;
          final tid = row['tag_id'] as String?;
          if (qid != null && tid != null && tid.isNotEmpty) {
            result.putIfAbsent(qid, () => <String>[]).add(tid);
          }
        }
      }
      return result;
    } catch (e, stack) {
      logError(
        'getTagIdsByQuoteIds 失败: ${e.runtimeType}',
        error: e,
        stackTrace: stack,
        source: 'DatabaseService',
      );
      return const <String, List<String>>{};
    }
  }

  /// 智能推送专用轻量查询
  @override
  Future<List<Quote>> getQuotesForSmartPush({
    int limit = 200,
    String orderBy = 'q.date DESC',
    bool includeDeleted = false,
  }) async {
    try {
      if (!_isInitialized) {
        if (_isInitializing && _initCompleter != null) {
          await _initCompleter!.future;
        } else {
          await init();
        }
      }

      if (kIsWeb) {
        // Web 平台降级：使用内存存储
        var filtered = includeDeleted
            ? List<Quote>.from(_memoryStore)
            : _memoryStore.where((q) => !q.isDeleted).toList();
        filtered.sort((a, b) {
          final dateA = DateTime.tryParse(a.date) ?? DateTime.now();
          final dateB = DateTime.tryParse(b.date) ?? DateTime.now();
          return dateB.compareTo(dateA);
        });
        return filtered.take(limit).toList();
      }

      final db = await safeDatabase;

      final conditions = <String>[];
      final args = <Object?>[];

      // 排除隐藏笔记
      conditions.add('''
        NOT EXISTS (
          SELECT 1 FROM quote_tags qt_hidden
          WHERE qt_hidden.quote_id = q.id
          AND qt_hidden.tag_id = ?
        )
      ''');
      args.add(_DatabaseServiceBase.hiddenTagId);

      if (!includeDeleted) {
        conditions.add('(q.is_deleted = 0 OR q.is_deleted IS NULL)');
      }

      // 只取必要列，不取 delta_content/ai_analysis/summary/keywords
      final sanitizedOrderBy = sanitizeOrderBy(orderBy, prefix: 'q');

      final maps = await db.query(
        'quotes q',
        columns: [
          'q.id',
          'q.content',
          'q.date',
          'q.source',
          'q.source_author',
          'q.source_work',
          'q.category_id',
          'q.color_hex',
          'q.location',
          'q.poi_name',
          'q.latitude',
          'q.longitude',
          'q.weather',
          'q.temperature',
          'q.edit_source',
          'q.day_period',
          'q.last_modified',
          'q.favorite_count',
          'q.is_deleted',
          'q.deleted_at',
        ],
        where: conditions.isNotEmpty ? conditions.join(' AND ') : null,
        whereArgs: args.whereType<Object>().toList(),
        orderBy: sanitizedOrderBy,
        limit: limit,
      );

      if (maps.isEmpty) return [];

      final tagsByQuoteId = <String, List<String>>{};
      final quoteIds = maps.map((m) => m['id']).whereType<String>().toList();
      if (quoteIds.isNotEmpty) {
        final batch = db.batch();
        for (int i = 0; i < quoteIds.length; i += 900) {
          final end = (i + 900 < quoteIds.length) ? i + 900 : quoteIds.length;
          final batchIds = quoteIds.sublist(i, end);
          final placeholders = List.filled(batchIds.length, '?').join(',');
          batch.query(
            'quote_tags',
            columns: ['quote_id', 'tag_id'],
            where: 'quote_id IN ($placeholders)',
            whereArgs: batchIds,
          );
        }
        final allTagMaps = await batch.commit();
        for (final result in allTagMaps) {
          if (result is! List) continue;
          for (final item in result) {
            if (item is! Map) continue;
            final quoteId = item['quote_id'];
            final tagId = item['tag_id'];
            if (quoteId is! String || tagId is! String) continue;
            tagsByQuoteId.putIfAbsent(quoteId, () => []).add(tagId);
          }
        }
      }

      return _parseQuoteRows(maps, tagsByQuoteId: tagsByQuoteId);
    } catch (e) {
      logError(
        'getQuotesForSmartPush 失败: $e',
        error: e,
        source: 'DatabaseService',
      );
      return [];
    }
  }

  /// 地图回忆页的坐标点。
  ///
  /// 地图不分页——它一次要摆下用户的全部足迹，缩小时靠聚合而不是靠少查。
  /// 所以这里只取 marker 用得上的四列，不走 [Quote]：`delta_content` 一列就
  /// 可能有几十 KB，上千条笔记全读进来足以让页面卡住。点开某个 marker 时再
  /// 用 [getQuoteById] 取那一条的完整内容。
  ///
  /// 失败时**抛出**而不是返回空列表：调用方靠「空」判断「这个人还没记过带
  /// 位置的笔记」并给出引导文案，把查询失败也压成空，用户看到的就是一张
  /// 加载成功的空地图，数据库故障被藏了起来。地图页有自己的错误态。
  /// Web 上没有这张表，异常会照样冒出去——那正是「本平台不支持」的实情。
  @override
  Future<List<QuoteMapPoint>> getQuotesWithCoordinates({
    double? minLatitude,
    double? maxLatitude,
    double? minLongitude,
    double? maxLongitude,
    int? limit,
    int? offset,
  }) async {
    try {
      if (!_isInitialized) {
        if (_isInitializing && _initCompleter != null) {
          await _initCompleter!.future;
        } else {
          await init();
        }
      }

      final db = await safeDatabase;

      final minLat = minLatitude ?? -90.0;
      final maxLat = maxLatitude ?? 90.0;
      final minLon = minLongitude ?? -180.0;
      final maxLon = maxLongitude ?? 180.0;

      final bool crossesAntimeridian = minLon > maxLon;
      final String lonClause = crossesAntimeridian
          ? '(q.longitude >= ? OR q.longitude <= ?)'
          : 'q.longitude >= ? AND q.longitude <= ?';

      final String whereClause = '''
        q.latitude IS NOT NULL
        AND q.longitude IS NOT NULL
        AND q.latitude >= ? AND q.latitude <= ?
        AND $lonClause
        AND (q.is_deleted = 0 OR q.is_deleted IS NULL)
        AND NOT EXISTS (
          SELECT 1 FROM quote_tags qt_hidden
          WHERE qt_hidden.quote_id = q.id
          AND qt_hidden.tag_id = ?
        )
      ''';

      final List<Object> whereArgs = [
        minLat,
        maxLat,
        minLon,
        maxLon,
        _DatabaseServiceBase.hiddenTagId,
      ];

      final maps = await db.query(
        'quotes q',
        columns: ['q.id', 'q.date', 'q.latitude', 'q.longitude'],
        where: whereClause,
        whereArgs: whereArgs,
        orderBy: 'q.date DESC',
        limit: limit,
        offset: offset,
      );

      if (maps.isEmpty) return const [];

      if (maps.length > 50) {
        return await compute(_parseAndFilterQuoteMapPointsInIsolate, maps);
      } else {
        return _parseAndFilterQuoteMapPointsInIsolate(maps);
      }
    } catch (e, stack) {
      logError(
        'getQuotesWithCoordinates 失败: $e',
        error: e,
        stackTrace: stack,
        source: 'DatabaseService',
      );
      rethrow;
    }
  }

  /// 获取笔记总数，用于分页
  /// [excludeHiddenNotes] 是否排除隐藏笔记，默认为 true
  @override
  Future<int> getQuotesCount({
    List<String>? tagIds,
    String? categoryId,
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool excludeHiddenNotes = true,
    String? dateStart,
    String? dateEnd,
    bool includeDeleted = false,
  }) async {
    // 判断是否正在查询隐藏标签
    final isQueryingHiddenTag =
        tagIds != null && tagIds.contains(_DatabaseServiceBase.hiddenTagId);
    // 如果正在查询隐藏标签，则不排除隐藏笔记
    final shouldExcludeHidden = excludeHiddenNotes && !isQueryingHiddenTag;

    if (kIsWeb) {
      // 优化：Web平台直接在内存中应用筛选逻辑计算数量，避免加载大量数据
      var filtered = List<Quote>.from(_memoryStore);

      // 排除隐藏笔记
      if (shouldExcludeHidden) {
        filtered = filtered
            .where((q) => !q.tagIds.contains(_DatabaseServiceBase.hiddenTagId))
            .toList();
      }

      if (!includeDeleted) {
        filtered = filtered.where((q) => !q.isDeleted).toList();
      }

      if (tagIds != null && tagIds.isNotEmpty) {
        final tagIdSet = tagIds.toSet();
        filtered = filtered
            .where((q) => q.tagIds.any((tag) => tagIdSet.contains(tag)))
            .toList();
      }

      if (categoryId != null && categoryId.isNotEmpty) {
        filtered = filtered.where((q) => q.categoryId == categoryId).toList();
      }

      if (searchQuery != null && searchQuery.isNotEmpty) {
        final query = searchQuery.toLowerCase();
        filtered = filtered
            .where(
              (q) =>
                  q.content.toLowerCase().contains(query) ||
                  (q.source?.toLowerCase().contains(query) ?? false) ||
                  (q.sourceAuthor?.toLowerCase().contains(query) ?? false) ||
                  (q.sourceWork?.toLowerCase().contains(query) ?? false),
            )
            .toList();
      }

      if (selectedWeathers != null && selectedWeathers.isNotEmpty) {
        filtered = filtered
            .where(
              (q) => q.weather != null && selectedWeathers.contains(q.weather),
            )
            .toList();
      }

      if (selectedDayPeriods != null && selectedDayPeriods.isNotEmpty) {
        filtered = filtered
            .where(
              (q) =>
                  q.dayPeriod != null &&
                  selectedDayPeriods.contains(q.dayPeriod),
            )
            .toList();
      }

      // 日期筛选
      if (dateStart != null && dateStart.isNotEmpty) {
        final startVal = DateTime.tryParse(dateStart);
        if (startVal != null) {
          filtered = filtered.where((q) {
            final qDate = DateTime.tryParse(q.date);
            return qDate != null &&
                (qDate.isAfter(startVal) || qDate.isAtSameMomentAs(startVal));
          }).toList();
        }
      }
      if (dateEnd != null && dateEnd.isNotEmpty) {
        final endVal = DateTime.tryParse(dateEnd);
        if (endVal != null) {
          final nextDay = endVal.add(const Duration(days: 1));
          filtered = filtered.where((q) {
            final qDate = DateTime.tryParse(q.date);
            return qDate != null && qDate.isBefore(nextDay);
          }).toList();
        }
      }

      return filtered.length;
    }
    try {
      final db = await safeDatabase;
      List<String> conditions = [];
      List<dynamic> args = [];

      // 排除隐藏笔记（通过 NOT EXISTS 子查询排除带有隐藏标签的笔记）
      if (shouldExcludeHidden) {
        conditions.add('''
          NOT EXISTS (
            SELECT 1 FROM quote_tags ht 
            WHERE ht.quote_id = q.id AND ht.tag_id = ?
          )
        ''');
        args.add(_DatabaseServiceBase.hiddenTagId);
      }

      if (!includeDeleted) {
        conditions.add('(q.is_deleted = 0 OR q.is_deleted IS NULL)');
      }

      // 分类筛选
      if (categoryId != null && categoryId.isNotEmpty) {
        conditions.add('q.category_id = ?');
        args.add(categoryId);
      }

      // 搜索查询
      _applySearchQuery(searchQuery, conditions, args);

      // 日期范围筛选
      if (dateStart != null && dateStart.isNotEmpty) {
        conditions.add('q.date >= ?');
        args.add(dateStart);
      }
      if (dateEnd != null && dateEnd.isNotEmpty) {
        final endVal = DateTime.tryParse(dateEnd);
        if (endVal != null) {
          final nextDay = endVal.add(const Duration(days: 1));
          final nextDayStr =
              "${nextDay.year.toString().padLeft(4, '0')}-${nextDay.month.toString().padLeft(2, '0')}-${nextDay.day.toString().padLeft(2, '0')}";
          conditions.add('q.date < ?');
          args.add(nextDayStr);
        }
      }

      // 天气筛选
      if (selectedWeathers != null && selectedWeathers.isNotEmpty) {
        final weatherPlaceholders = selectedWeathers.map((_) => '?').join(',');
        conditions.add('q.weather IN ($weatherPlaceholders)');
        args.addAll(selectedWeathers);
      }

      // 时间段筛选
      if (selectedDayPeriods != null && selectedDayPeriods.isNotEmpty) {
        final dayPeriodPlaceholders =
            selectedDayPeriods.map((_) => '?').join(',');
        conditions.add('q.day_period IN ($dayPeriodPlaceholders)');
        args.addAll(selectedDayPeriods);
      }

      List<dynamic> finalArgs = List.from(args);
      String tableAndJoins = 'quotes q';

      if (tagIds != null && tagIds.isNotEmpty) {
        // ⚡ Bolt: 使用多个 INNER JOIN 替代 GROUP BY + HAVING，避免全表聚合的性能瓶颈
        for (int i = 0; i < tagIds.length; i++) {
          final alias = 'qt$i';
          tableAndJoins +=
              ' INNER JOIN quote_tags $alias ON q.id = $alias.quote_id AND $alias.tag_id = ?';
        }

        finalArgs.insertAll(0, tagIds);
      }

      logDebug('执行计数查询\n表: $tableAndJoins\n参数: [REDACTED]');
      final result = await db.query(
        tableAndJoins,
        columns: [
          (tagIds != null && tagIds.isNotEmpty)
              ? 'COUNT(DISTINCT q.id) as count'
              : 'COUNT(*) as count',
        ],
        where: conditions.isNotEmpty ? conditions.join(' AND ') : null,
        whereArgs: finalArgs,
      );

      return Sqflite.firstIntValue(result) ?? 0;
    } catch (e) {
      logDebug('获取笔记总数错误: $e');
      return 0;
    }
  }
}

/// 在后台 Isolate 中将 SQL 结果行转为 QuoteMapPoint 并校验坐标范围
List<QuoteMapPoint> _parseAndFilterQuoteMapPointsInIsolate(
  List<Map<String, Object?>> maps,
) {
  final points = <QuoteMapPoint>[];
  for (final map in maps) {
    final latitude = (map['latitude'] as num?)?.toDouble();
    final longitude = (map['longitude'] as num?)?.toDouble();
    final id = map['id']?.toString();
    if (latitude == null || longitude == null || id == null) continue;
    if (latitude < -90.0 ||
        latitude > 90.0 ||
        longitude < -180.0 ||
        longitude > 180.0) {
      continue;
    }

    points.add(
      QuoteMapPoint(
        id: id,
        date: map['date']?.toString() ?? '',
        latitude: latitude,
        longitude: longitude,
      ),
    );
  }
  return points;
}
