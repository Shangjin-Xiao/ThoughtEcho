part of '../database_service.dart';

/// Mixin providing quote CRUD operations for DatabaseService.
///
/// TODO: 接入 tostore 向量索引 —— 在 addQuote / updateQuote / deleteQuote
/// 中同步维护 `note_embeddings` 向量表，供本地语义搜索使用。
mixin _DatabaseQuoteCrudMixin on _DatabaseServiceBase {
  void _trackSaveNoteEvent(Quote quote) {
    AptabaseHelper.trackEvent('feature_used', {
      'action': 'save_note',
      'has_tags': quote.hasTags,
      'has_weather': quote.hasWeather,
      'has_location': quote.hasLocation,
      'has_source': quote.hasAttribution,
    });
  }

  /// 修复：添加一条引用（笔记），增加数据验证和并发控制
  @override
  Future<void> addQuote(Quote quote) async {
    // 修复：添加数据验证
    final validationError = quote.validationError;
    if (validationError != null) {
      throw ArgumentError('笔记数据无效：$validationError');
    }

    if (kIsWeb) {
      _memoryStore.add(quote);
      _bumpDataMutationEpoch();
      notifyListeners();
      notifyLocalDataChangedForParts();
      _trackSaveNoteEvent(quote);
      return;
    }

    return _executeWithLock('addQuote_${quote.id ?? 'new'}', () async {
      final db = await safeDatabase;
      final newQuoteId = quote.id ?? _uuid.v4();
      final quoteWithId =
          quote.id == null ? quote.copyWith(id: newQuoteId) : quote;

      await db.transaction((txn) async {
        final quoteMap = quoteWithId.toDatabaseMap();
        quoteMap['id'] = newQuoteId;

        // 自动设置 last_modified 时间戳
        final now = DateTime.now().toUtc().toIso8601String();
        if (quoteMap['last_modified'] == null ||
            quoteMap['last_modified'].toString().isEmpty) {
          quoteMap['last_modified'] = now;
        } else {
          // 调用方可能传入本地时区裸时间戳；LWW 比较要求统一 UTC 格式
          quoteMap['last_modified'] = LWWUtils.normalizeTimestamp(
            quoteMap['last_modified'].toString(),
          );
        }

        // 自动补全 day_period 字段
        if (quoteMap['date'] != null) {
          final dt = DateTime.tryParse(quoteMap['date']);
          if (dt != null) {
            final hour = dt.hour;
            String dayPeriodKey;
            if (hour >= 5 && hour < 8) {
              dayPeriodKey = 'dawn';
            } else if (hour >= 8 && hour < 12) {
              dayPeriodKey = 'morning';
            } else if (hour >= 12 && hour < 17) {
              dayPeriodKey = 'afternoon';
            } else if (hour >= 17 && hour < 20) {
              dayPeriodKey = 'dusk';
            } else if (hour >= 20 && hour < 23) {
              dayPeriodKey = 'evening';
            } else {
              dayPeriodKey = 'midnight';
            }
            quoteMap['day_period'] = dayPeriodKey;
          }
        }

        // 使用原地 UPDATE + INSERT 而非 ConflictAlgorithm.replace，避免 SQLite 隐式
        // REPLACE 跳过 AFTER DELETE 触发器导致 quotes_fts 遗留旧 rowid 词条。
        final updated = await txn.update(
          'quotes',
          quoteMap,
          where: 'id = ?',
          whereArgs: [newQuoteId],
        );
        if (updated == 0) {
          await txn.insert('quotes', quoteMap);
        }

        // 修复：插入标签关联，避免事务嵌套
        if (quote.tagIds.isNotEmpty) {
          // ⚡ Bolt: 使用 batch 优化批量插入标签，解决 N+1 性能问题
          final batch = txn.batch();
          for (final tagId in quote.tagIds) {
            batch.insert(
                'quote_tags',
                {
                  'quote_id': newQuoteId,
                  'tag_id': tagId,
                },
                conflictAlgorithm: ConflictAlgorithm.ignore);
          }
          await batch.commit(noResult: true);
        }
      });

      logDebug('笔记已成功保存到数据库，ID: ${quoteWithId.id}');

      // 同步媒体文件引用
      await MediaReferenceService.syncQuoteMediaReferences(quoteWithId);

      // 优化：数据变更后清空缓存
      clearAllCacheForParts();

      // 修复：避免直接操作_currentQuotes，使用刷新机制确保数据一致性
      refreshQuotesStreamForParts();
      notifyListeners(); // 通知其他监听者（如Homepage的FAB）
      notifyLocalDataChangedForParts();
      _trackSaveNoteEvent(quoteWithId);
    });
  }

  /// 根据ID获取单个笔记的完整信息
  @override
  Future<Quote?> getQuoteById(String id, {bool includeDeleted = false}) async {
    if (kIsWeb) {
      try {
        return _memoryStore.firstWhere(
          (q) => q.id == id && (includeDeleted || !q.isDeleted),
        );
      } catch (e) {
        return null;
      }
    }

    try {
      final db = await safeDatabase;

      // ⚡ Bolt: 使用标量子查询优化标签聚合查询，解决因 LEFT JOIN + GROUP BY 导致的性能问题
      final List<Map<String, dynamic>> maps = await db.rawQuery(
        '''
        SELECT q.*
        FROM quotes q
        WHERE q.id = ?
          ${includeDeleted ? '' : 'AND (q.is_deleted = 0 OR q.is_deleted IS NULL)'}
      ''',
        [id],
      );

      if (maps.isEmpty) {
        return null;
      }

      final tagMaps = await db.rawQuery(
        'SELECT tag_id FROM quote_tags WHERE quote_id = ?',
        [id],
      );
      final tags = tagMaps.map((t) => t['tag_id']).whereType<String>().toList();

      final mutableMap = Map<String, dynamic>.from(maps.first);
      mutableMap['tag_ids'] = tags.join(',');

      return _tryParseQuoteRow(mutableMap);
    } catch (e, stackTrace) {
      logError(
        '获取指定ID笔记失败',
        error: e.runtimeType,
        stackTrace: stackTrace,
        source: 'DatabaseQuoteCrudMixin',
      );
      return null;
    }
  }

  /// 获取所有笔记
  @override
  Future<List<Quote>> getAllQuotes({
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  }) async {
    if (kIsWeb) {
      var result = List<Quote>.from(_memoryStore);
      if (!includeDeleted) {
        result = result.where((q) => !q.isDeleted).toList();
      }
      if (excludeHiddenNotes) {
        result = result
            .where((q) => !q.tagIds.contains(_DatabaseServiceBase.hiddenTagId))
            .toList();
      }
      return result;
    }

    try {
      final db = await safeDatabase;

      final conditions = <String>[];
      final args = <Object?>[];

      if (excludeHiddenNotes) {
        conditions.add('''
          NOT EXISTS (
            SELECT 1 FROM quote_tags qt_hidden
            WHERE qt_hidden.quote_id = q.id
            AND qt_hidden.tag_id = ?
          )
        ''');
        args.add(_DatabaseServiceBase.hiddenTagId);
      }

      if (!includeDeleted) {
        conditions.add('(q.is_deleted = 0 OR q.is_deleted IS NULL)');
      }

      final whereClause =
          conditions.isNotEmpty ? 'WHERE ${conditions.join(' AND ')}' : '';

      // ⚡ Bolt: 使用标量子查询优化获取笔记及其关联的标签
      final String query = '''
        SELECT q.*
        FROM quotes q
        $whereClause
      ''';

      final List<Map<String, dynamic>> maps = await db.rawQuery(
        query,
        args.whereType<Object>().toList(),
      );

      if (maps.isEmpty) return [];

      final tagsByQuoteId = <String, List<String>>{};

      final quoteIds = maps.map((m) => m['id']).whereType<String>().toList();
      // ⚡ Bolt: 使用 batch 批量执行查询，减少数据库往返和 N+1 开销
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
          // 关联表的值同样不能硬转：一个坏值抛出来会连累整批查询，而逐行兜底
          // （_parseQuoteRows）根本还没轮到运行。
          if (item is! Map) continue;
          final quoteId = item['quote_id'];
          final tagId = item['tag_id'];
          if (quoteId is! String || tagId is! String) continue;
          tagsByQuoteId.putIfAbsent(quoteId, () => []).add(tagId);
        }
      }

      return _parseQuoteRows(maps, tagsByQuoteId: tagsByQuoteId);
    } catch (e, stackTrace) {
      logError(
        '获取所有笔记失败',
        error: e.runtimeType,
        stackTrace: stackTrace,
        source: 'DatabaseQuoteCrudMixin',
      );
      return [];
    }
  }

  @override
  Future<List<Quote>> getQuotesForPeriod(
    DateTime start,
    DateTime end, {
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  }) async {
    if (kIsWeb) {
      var result = List<Quote>.from(_memoryStore);
      if (!includeDeleted) {
        result = result.where((q) => !q.isDeleted).toList();
      }
      if (excludeHiddenNotes) {
        result = result
            .where((q) => !q.tagIds.contains(_DatabaseServiceBase.hiddenTagId))
            .toList();
      }
      // 在 Dart 层过滤日期
      final startIso = start.toIso8601String();
      final endIso = end.add(const Duration(days: 1)).toIso8601String();
      result = result.where((q) {
        final inCreatedRange =
            q.date.compareTo(startIso) >= 0 && q.date.compareTo(endIso) < 0;
        final activityDate = q.lastModified ?? q.date;
        final inFavoriteActivityRange = q.favoriteCount > 0 &&
            activityDate.compareTo(startIso) >= 0 &&
            activityDate.compareTo(endIso) < 0;
        return inCreatedRange || inFavoriteActivityRange;
      }).toList();
      return result;
    }

    try {
      final db = await safeDatabase;

      final conditions = <String>[];
      final args = <Object?>[];

      if (excludeHiddenNotes) {
        conditions.add('''
          NOT EXISTS (
            SELECT 1 FROM quote_tags qt_hidden
            WHERE qt_hidden.quote_id = q.id
            AND qt_hidden.tag_id = ?
          )
        ''');
        args.add(_DatabaseServiceBase.hiddenTagId);
      }

      if (!includeDeleted) {
        conditions.add('(q.is_deleted = 0 OR q.is_deleted IS NULL)');
      }

      // 添加日期范围查询
      final startIso = start.toIso8601String();
      final endIso = end.add(const Duration(days: 1)).toIso8601String();
      conditions.add('''
        (
          (q.date >= ? AND q.date < ?)
          OR (q.favorite_count > 0 AND q.last_modified >= ? AND q.last_modified < ?)
        )
      ''');
      args.add(startIso);
      args.add(endIso);
      args.add(startIso);
      args.add(endIso);

      final whereClause =
          conditions.isNotEmpty ? 'WHERE ${conditions.join(' AND ')}' : '';

      // 仅返回周期报告所需字段
      final String query = '''
        SELECT
          q.id, q.content, q.date, q.category_id, q.weather,
          q.day_period, q.location, q.poi_name, q.favorite_count, q.last_modified, q.is_deleted
        FROM quotes q
        $whereClause
      ''';

      final List<Map<String, dynamic>> maps = await db.rawQuery(
        query,
        args.whereType<Object>().toList(),
      );

      if (maps.isEmpty) return [];

      final tagsByQuoteId = <String, List<String>>{};

      final quoteIds = maps.map((m) => m['id']).whereType<String>().toList();
      // 使用 batch 批量执行查询
      final batch = db.batch();

      for (int i = 0; i < quoteIds.length; i += 900) {
        final endIdx = (i + 900 < quoteIds.length) ? i + 900 : quoteIds.length;
        final batchIds = quoteIds.sublist(i, endIdx);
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
          // 关联表的值同样不能硬转：一个坏值抛出来会连累整批查询，而逐行兜底
          // （_parseQuoteRows）根本还没轮到运行。
          if (item is! Map) continue;
          final quoteId = item['quote_id'];
          final tagId = item['tag_id'];
          if (quoteId is! String || tagId is! String) continue;
          tagsByQuoteId.putIfAbsent(quoteId, () => []).add(tagId);
        }
      }

      return _parseQuoteRows(maps, tagsByQuoteId: tagsByQuoteId);
    } catch (e, stackTrace) {
      logError(
        '获取周期内笔记失败',
        error: e,
        stackTrace: stackTrace,
        source: 'DatabaseQuoteCrudMixin',
      );
      rethrow;
    }
  }

  /// 批量更新近期离线笔记的位置字段（仅 location 列）。
  ///
  /// 使用精准的 SQL UPDATE ... WHERE 替代全表扫描 + 逐条 updateQuote 的旧路径。
  /// 只影响：
  ///   - 最近 [hours] 小时内创建的笔记
  ///   - location 为 pending/failed 标记（含旧版中文标记）
  ///   - latitude / longitude 不为 NULL
  ///   - 未被删除
  @override
  Future<int> batchUpdatePendingLocations({
    required String resolvedAddress,
    int hours = 24,
  }) async {
    if (kIsWeb) {
      // Web 端内存模式：走内存过滤
      final cutoff = DateTime.now().subtract(Duration(hours: hours));
      int count = 0;
      for (int i = 0; i < _memoryStore.length; i++) {
        final q = _memoryStore[i];
        final qDate = DateTime.tryParse(q.date);
        if (qDate == null || qDate.isBefore(cutoff)) continue;
        if (q.isDeleted) continue;
        if (q.latitude == null || q.longitude == null) continue;
        if (LocationService.isNonDisplayMarker(q.location)) {
          _memoryStore[i] = q.copyWith(location: resolvedAddress);
          count++;
        }
      }
      if (count > 0) {
        _bumpDataMutationEpoch();
        notifyListeners();
        notifyLocalDataChangedForParts();
      }
      return count;
    }

    return _executeWithLock('batchUpdatePendingLocations', () async {
      try {
        final db = await safeDatabase;
        final cutoff =
            DateTime.now().subtract(Duration(hours: hours)).toIso8601String();
        final now = DateTime.now().toUtc().toIso8601String();

        // 所有 pending/failed 标记值（新旧两套）
        const pendingMarkers = [
          LocationService.kAddressPending, // '__address_pending__'
          LocationService.kAddressFailed, // '__address_failed__'
          '位置待解析', // 旧版中文标记
          '地址解析失败', // 旧版中文标记
          '', // 空字符串
        ];

        final placeholders = List.filled(pendingMarkers.length, '?').join(', ');

        final updatedRows = await db.rawUpdate(
          '''
          UPDATE quotes
          SET location = ?, last_modified = ?
          WHERE date >= ?
            AND (is_deleted = 0 OR is_deleted IS NULL)
            AND latitude IS NOT NULL
            AND longitude IS NOT NULL
            AND (location IN ($placeholders) OR location IS NULL)
          ''',
          [resolvedAddress, now, cutoff, ...pendingMarkers],
        );

        if (updatedRows > 0) {
          // 刷新内存缓存
          clearAllCacheForParts();
          refreshQuotesStreamForParts();
          notifyListeners();
          notifyLocalDataChangedForParts();
        }

        return updatedRows;
      } catch (e, stack) {
        UnifiedLogService.instance.error(
          '批量更新离线笔记位置失败',
          error: e,
          stackTrace: stack,
        );
        rethrow;
      }
    });
  }

  /// 修复：删除指定的笔记，增加数据验证和错误处理
  @override
  Future<void> deleteQuote(String id) async {
    // 修复：添加参数验证
    if (id.isEmpty) {
      throw ArgumentError('笔记ID不能为空');
    }

    if (kIsWeb) {
      final index = _memoryStore.indexWhere((quote) => quote.id == id);
      if (index != -1 && !_memoryStore[index].isDeleted) {
        final now = DateTime.now().toUtc().toIso8601String();
        _memoryStore[index] = _memoryStore[index].copyWith(
          isDeleted: true,
          deletedAt: now,
          lastModified: now,
        );
      }
      clearAllCacheForParts();
      DatabaseService.onQuoteCacheInvalidate?.call(id);
      refreshQuotesStreamForParts();
      notifyListeners();
      notifyLocalDataChangedForParts();
      AptabaseHelper.trackEvent('feature_used', {'action': 'delete_note'});
      return;
    }

    return _executeWithLock('deleteQuote_$id', () async {
      try {
        final db = await safeDatabase;

        final now = DateTime.now().toUtc().toIso8601String();
        final updatedCount = await db.rawUpdate(
          'UPDATE quotes SET is_deleted = 1, deleted_at = ?, last_modified = ? '
          'WHERE id = ? AND (is_deleted = 0 OR is_deleted IS NULL)',
          [now, now, id],
        );

        if (updatedCount == 0) {
          logDebug('要删除的笔记不存在或已在回收站: $id');
          return;
        }

        // 清理缓存
        clearAllCacheForParts();

        // 修复问题1：清理富文本控制器缓存
        DatabaseService.onQuoteCacheInvalidate?.call(id);

        refreshQuotesStreamForParts();
        notifyListeners();
        notifyLocalDataChangedForParts();
        AptabaseHelper.trackEvent('feature_used', {'action': 'delete_note'});

        logDebug('笔记已移入回收站，ID: $id');
      } catch (e, stack) {
        UnifiedLogService.instance.error(
          '删除笔记时出错',
          error: e,
          stackTrace: stack,
        );
        rethrow;
      }
    });
  }

  static const int _batchSqlChunkSize = 900;
  static const int _batchDualInChunkSize = 400;

  List<List<String>> _chunkStringIds(List<String> ids, int chunkSize) {
    final chunks = <List<String>>[];
    for (var i = 0; i < ids.length; i += chunkSize) {
      final end = (i + chunkSize > ids.length) ? ids.length : i + chunkSize;
      chunks.add(ids.sublist(i, end));
    }
    return chunks;
  }

  @override
  Future<List<String>> batchSoftDeleteQuotes(List<String> ids) async {
    final uniqueIds = ids.where((id) => id.isNotEmpty).toSet().toList();
    if (uniqueIds.isEmpty) {
      return const [];
    }

    return _executeWithLock('batchSoftDeleteQuotes', () async {
      try {
        final db = await safeDatabase;
        final now = DateTime.now().toUtc().toIso8601String();
        final deletedIds = <String>[];

        await db.transaction((txn) async {
          for (final idBatch in _chunkStringIds(
            uniqueIds,
            _batchSqlChunkSize,
          )) {
            final placeholders = List.filled(idBatch.length, '?').join(',');
            final rows = await txn.query(
              'quotes',
              columns: ['id'],
              where:
                  '(is_deleted = 0 OR is_deleted IS NULL) AND id IN ($placeholders)',
              whereArgs: idBatch,
            );
            for (final row in rows) {
              final id = row['id'];
              if (id is String && id.isNotEmpty) {
                deletedIds.add(id);
              }
            }
          }

          if (deletedIds.isEmpty) {
            return;
          }

          final writeBatch = txn.batch();
          for (final idBatch in _chunkStringIds(
            deletedIds,
            _batchSqlChunkSize,
          )) {
            final placeholders = List.filled(idBatch.length, '?').join(',');
            writeBatch.rawUpdate(
              'UPDATE quotes SET is_deleted = 1, deleted_at = ?, last_modified = ? '
              'WHERE id IN ($placeholders) AND (is_deleted = 0 OR is_deleted IS NULL)',
              [now, now, ...idBatch],
            );
          }
          await writeBatch.commit(noResult: true);
        });

        if (deletedIds.isEmpty) {
          return const [];
        }

        clearAllCacheForParts();
        DatabaseService.onQuoteCachesInvalidate?.call(deletedIds.toSet());
        refreshQuotesStreamForParts();
        notifyListeners();
        notifyLocalDataChangedForParts();
        AptabaseHelper.trackEvent('feature_used', {
          'action': 'batch_delete_notes',
          'count': deletedIds.length,
        });
        logDebug('已批量移入回收站 ${deletedIds.length} 条笔记');
        return List<String>.unmodifiable(deletedIds);
      } catch (e, stack) {
        UnifiedLogService.instance.error(
          '批量删除笔记时出错',
          error: e,
          stackTrace: stack,
        );
        rethrow;
      }
    });
  }

  @override
  Future<int> batchUpdateQuoteTags({
    required List<String> quoteIds,
    List<String> addTagIds = const [],
    List<String> removeTagIds = const [],
  }) async {
    final uniqueQuoteIds =
        quoteIds.where((id) => id.isNotEmpty).toSet().toList();
    final uniqueAddSet = addTagIds.where((id) => id.isNotEmpty).toSet();
    final uniqueRemoveIds = removeTagIds
        .where((id) => id.isNotEmpty && !uniqueAddSet.contains(id))
        .toSet()
        .toList();
    final uniqueAddIds = uniqueAddSet.toList();

    if (uniqueQuoteIds.isEmpty ||
        (uniqueAddIds.isEmpty && uniqueRemoveIds.isEmpty)) {
      return 0;
    }

    return _executeWithLock('batchUpdateQuoteTags', () async {
      try {
        final db = await safeDatabase;
        final now = DateTime.now().toUtc().toIso8601String();
        final activeQuoteIds = <String>[];
        final mutatedQuoteIds = <String>{};

        await db.transaction((txn) async {
          for (final idBatch in _chunkStringIds(
            uniqueQuoteIds,
            _batchSqlChunkSize,
          )) {
            final placeholders = List.filled(idBatch.length, '?').join(',');
            final rows = await txn.query(
              'quotes',
              columns: ['id'],
              where:
                  '(is_deleted = 0 OR is_deleted IS NULL) AND id IN ($placeholders)',
              whereArgs: idBatch,
            );
            for (final row in rows) {
              final id = row['id'];
              if (id is String && id.isNotEmpty) {
                activeQuoteIds.add(id);
              }
            }
          }

          if (activeQuoteIds.isEmpty) {
            return;
          }

          final validAddTagIds = <String>[];
          if (uniqueAddIds.isNotEmpty) {
            for (final tagBatch in _chunkStringIds(
              uniqueAddIds,
              _batchSqlChunkSize,
            )) {
              final placeholders = List.filled(tagBatch.length, '?').join(',');
              final rows = await txn.query(
                'categories',
                columns: ['id'],
                where: 'id IN ($placeholders)',
                whereArgs: tagBatch,
              );
              for (final row in rows) {
                final tagId = row['id'];
                if (tagId is String && tagId.isNotEmpty) {
                  validAddTagIds.add(tagId);
                }
              }
            }
          }

          if (validAddTagIds.isEmpty && uniqueRemoveIds.isEmpty) {
            return;
          }

          // 查询目标笔记在涉及标签上的现有映射，仅对实际发生变化的笔记写库并更新时间戳
          final targetTagIds = <String>{
            ...validAddTagIds,
            ...uniqueRemoveIds,
          }.toList(growable: false);
          final existingTagsByQuote = <String, Set<String>>{};
          for (final quoteBatch in _chunkStringIds(
            activeQuoteIds,
            _batchDualInChunkSize,
          )) {
            final qPlaceholders = List.filled(
              quoteBatch.length,
              '?',
            ).join(',');
            for (final tagBatch in _chunkStringIds(
              targetTagIds,
              _batchDualInChunkSize,
            )) {
              final tPlaceholders = List.filled(
                tagBatch.length,
                '?',
              ).join(',');
              final existingRows = await txn.query(
                'quote_tags',
                columns: ['quote_id', 'tag_id'],
                where:
                    'quote_id IN ($qPlaceholders) AND tag_id IN ($tPlaceholders)',
                whereArgs: [...quoteBatch, ...tagBatch],
              );
              for (final row in existingRows) {
                final qid = row['quote_id'];
                final tid = row['tag_id'];
                if (qid is String && tid is String) {
                  (existingTagsByQuote[qid] ??= <String>{}).add(tid);
                }
              }
            }
          }

          final quoteIdsWithRemovals = <String>[];
          if (uniqueRemoveIds.isNotEmpty) {
            for (final quoteId in activeQuoteIds) {
              final existing = existingTagsByQuote[quoteId];
              if (existing != null && uniqueRemoveIds.any(existing.contains)) {
                quoteIdsWithRemovals.add(quoteId);
                mutatedQuoteIds.add(quoteId);
              }
            }
          }

          final pairsToInsert = <(String, String)>[];
          if (validAddTagIds.isNotEmpty) {
            for (final quoteId in activeQuoteIds) {
              final existing = existingTagsByQuote[quoteId];
              for (final tagId in validAddTagIds) {
                if (existing == null || !existing.contains(tagId)) {
                  pairsToInsert.add((quoteId, tagId));
                  mutatedQuoteIds.add(quoteId);
                }
              }
            }
          }

          if (mutatedQuoteIds.isEmpty) {
            return;
          }

          final writeBatch = txn.batch();

          if (quoteIdsWithRemovals.isNotEmpty) {
            for (final quoteBatch in _chunkStringIds(
              quoteIdsWithRemovals,
              _batchDualInChunkSize,
            )) {
              final qPlaceholders = List.filled(
                quoteBatch.length,
                '?',
              ).join(',');
              for (final tagBatch in _chunkStringIds(
                uniqueRemoveIds,
                _batchDualInChunkSize,
              )) {
                final tPlaceholders = List.filled(
                  tagBatch.length,
                  '?',
                ).join(',');
                writeBatch.delete(
                  'quote_tags',
                  where:
                      'quote_id IN ($qPlaceholders) AND tag_id IN ($tPlaceholders)',
                  whereArgs: [...quoteBatch, ...tagBatch],
                );
              }
            }
          }

          // 使用分片多行 INSERT，避免 Q×T 单行语句膨胀（每批 400 对 = 800 个绑定参数 < 999）
          for (var i = 0;
              i < pairsToInsert.length;
              i += _batchDualInChunkSize) {
            final end = (i + _batchDualInChunkSize > pairsToInsert.length)
                ? pairsToInsert.length
                : i + _batchDualInChunkSize;
            final pairBatch = pairsToInsert.sublist(i, end);
            final valuesPlaceholders =
                List.filled(pairBatch.length, '(?, ?)').join(',');
            final args = <Object?>[
              for (final (qid, tid) in pairBatch) ...[qid, tid],
            ];
            writeBatch.rawInsert(
              'INSERT OR IGNORE INTO quote_tags (quote_id, tag_id) VALUES $valuesPlaceholders',
              args,
            );
          }

          final mutatedList = mutatedQuoteIds.toList(growable: false);
          for (final quoteBatch in _chunkStringIds(
            mutatedList,
            _batchSqlChunkSize,
          )) {
            final placeholders = List.filled(quoteBatch.length, '?').join(',');
            writeBatch.rawUpdate(
              'UPDATE quotes SET last_modified = ? WHERE id IN ($placeholders)',
              [now, ...quoteBatch],
            );
          }

          await writeBatch.commit(noResult: true);
        });

        if (mutatedQuoteIds.isEmpty) {
          return 0;
        }

        clearAllCacheForParts();
        DatabaseService.onQuoteCachesInvalidate?.call(mutatedQuoteIds);
        refreshQuotesStreamForParts();
        notifyListeners();
        notifyLocalDataChangedForParts();
        AptabaseHelper.trackEvent('feature_used', {
          'action': 'batch_update_tags',
          'count': mutatedQuoteIds.length,
        });
        logDebug('已批量更新 ${mutatedQuoteIds.length} 条笔记的标签');
        return mutatedQuoteIds.length;
      } catch (e, stack) {
        UnifiedLogService.instance.error(
          '批量更新笔记标签时出错',
          error: e,
          stackTrace: stack,
        );
        rethrow;
      }
    });
  }

  /// 根据内容搜索笔记（支持可选列投影与 limit/offset 分页控制）。
  ///
  /// 默认查询所有列 (`columns: null`) 以防止部分对象写回风险。
  /// **警告（Partial-Object Mutation Hazard）**：
  /// 如果显式传入 [columns] 投影且排除了某些字段（例如 `ai_analysis` 或 `summary`），
  /// 修改返回的 [Quote] 并通过 [updateQuote] 保存时，未包含的字段将被 `null` 覆盖。
  ///
  /// 传入的 [columns] 会根据 [DatabaseSchemaDefinitions.requiredQuoteColumns] 进行白名单过滤。
  /// 查询固定使用 `date DESC, id DESC` 进行稳定排序。
  @override
  Future<List<Quote>> searchQuotesByContent(
    String query, {
    bool includeDeleted = false,
    List<String>? columns,
    int? limit,
    int? offset,
  }) async {
    List<String>? queryColumns;
    if (columns != null) {
      final sanitized = columns
          .where(DatabaseSchemaDefinitions.requiredQuoteColumns.contains)
          .toSet();
      if (sanitized.isNotEmpty) {
        sanitized.addAll(['id', 'content', 'date']);
        queryColumns = sanitized.toList();
      } else {
        queryColumns = ['id', 'content', 'date'];
      }
    }

    if (kIsWeb) {
      var result = _memoryStore
          .where(
            (q) =>
                (q.content.contains(query)) ||
                (q.deltaContent != null && q.deltaContent!.contains(query)),
          )
          .toList();
      if (!includeDeleted) {
        result = result.where((q) => !q.isDeleted).toList();
      }
      result.sort((a, b) {
        final dateCmp = b.date.compareTo(a.date);
        if (dateCmp != 0) return dateCmp;
        return (b.id ?? '').compareTo(a.id ?? '');
      });
      if (offset != null && offset > 0) {
        if (offset >= result.length) {
          result = [];
        } else {
          result = result.sublist(offset);
        }
      }
      if (limit != null) {
        if (limit <= 0) {
          result = [];
        } else if (limit < result.length) {
          result = result.sublist(0, limit);
        }
      }
      if (queryColumns != null) {
        final colSet = queryColumns.toSet();
        result = result.map((q) {
          final map = q.toJson();
          map.removeWhere((key, _) => !colSet.contains(key));
          return _tryParseQuoteRow(map) ?? q;
        }).toList();
      }
      return result;
    }

    final db = await safeDatabase;
    final conditions = <String>[];
    final whereArgs = <Object?>[];
    final ftsMatch =
        Fts5SearchQuery.buildMatchExpression(query, column: 'content');
    if (ftsMatch != null &&
        await Fts5SearchQuery.hasFtsTable(
          db,
          DatabaseSchemaDefinitions.quotesFtsTableName,
        )) {
      conditions.add(
        'rowid IN (SELECT rowid FROM ${DatabaseSchemaDefinitions.quotesFtsTableName} '
        'WHERE ${DatabaseSchemaDefinitions.quotesFtsTableName} MATCH ?)',
      );
      whereArgs.add(ftsMatch);
    }
    // delta_content 是 Quill Delta JSON，content 已是提取的纯文本，搜索 delta_content 是冗余且慢
    conditions.add('content LIKE ?');
    whereArgs.add('%$query%');
    if (!includeDeleted) {
      conditions.add('(is_deleted = 0 OR is_deleted IS NULL)');
    }
    final List<Map<String, dynamic>> results = await db.query(
      'quotes',
      columns: queryColumns,
      where: conditions.join(' AND '),
      whereArgs: whereArgs,
      orderBy: 'date DESC, id DESC',
      limit: limit,
      offset: offset,
    );

    return _parseQuoteRows(results);
  }

  /// 根据内容仅检索笔记 ID 列表（用于媒体引用校验等轻量级场景）
  @override
  Future<List<String>> searchQuoteIdsByContent(
    String query, {
    bool includeDeleted = false,
    int? limit,
    int? offset,
  }) async {
    if (kIsWeb) {
      final quotes = await searchQuotesByContent(
        query,
        includeDeleted: includeDeleted,
        limit: limit,
        offset: offset,
      );
      return quotes
          .map((q) => q.id)
          .whereType<String>()
          .where((id) => id.isNotEmpty)
          .toList();
    }

    final db = await safeDatabase;
    final conditions = <String>[];
    final whereArgs = <Object?>[];
    final ftsMatch =
        Fts5SearchQuery.buildMatchExpression(query, column: 'content');
    if (ftsMatch != null &&
        await Fts5SearchQuery.hasFtsTable(
          db,
          DatabaseSchemaDefinitions.quotesFtsTableName,
        )) {
      conditions.add(
        'rowid IN (SELECT rowid FROM ${DatabaseSchemaDefinitions.quotesFtsTableName} '
        'WHERE ${DatabaseSchemaDefinitions.quotesFtsTableName} MATCH ?)',
      );
      whereArgs.add(ftsMatch);
    }
    conditions.add('content LIKE ?');
    whereArgs.add('%$query%');
    if (!includeDeleted) {
      conditions.add('(is_deleted = 0 OR is_deleted IS NULL)');
    }
    final List<Map<String, dynamic>> results = await db.query(
      'quotes',
      columns: ['id'],
      where: conditions.join(' AND '),
      whereArgs: whereArgs,
      orderBy: 'date DESC, id DESC',
      limit: limit,
      offset: offset,
    );

    return results
        .map((row) => row['id']?.toString())
        .whereType<String>()
        .where((id) => id.isNotEmpty)
        .toList();
  }

  /// 修复：更新笔记内容，增加数据验证和并发控制
  @override
  Future<QuoteUpdateResult> updateQuote(Quote quote) async {
    // 修复：添加数据验证
    if (quote.id == null || quote.id!.isEmpty) {
      throw ArgumentError('更新笔记时ID不能为空');
    }

    final validationError = quote.validationError;
    if (validationError != null) {
      throw ArgumentError('笔记数据无效：$validationError');
    }

    if (kIsWeb) {
      final index = _memoryStore.indexWhere((q) => q.id == quote.id);
      if (index == -1) {
        return QuoteUpdateResult.notFound;
      }
      if (_memoryStore[index].isDeleted) {
        logWarning('忽略对已删除笔记的更新请求: ${quote.id}', source: 'DatabaseService');
        return QuoteUpdateResult.skippedDeleted;
      }
      _memoryStore[index] = quote;

      // 修复：Web平台也需要清除缓存并刷新流
      DatabaseService.onQuoteCacheInvalidate?.call(quote.id!);
      clearAllCacheForParts();
      refreshQuotesStreamForParts();

      notifyListeners();
      notifyLocalDataChangedForParts();
      _trackSaveNoteEvent(quote);
      return QuoteUpdateResult.updated;
    }

    return _executeWithLock('updateQuote_${quote.id}', () async {
      try {
        final db = await safeDatabase;
        var updateResult = QuoteUpdateResult.updated;

        // 在更新前记录旧的媒体引用，用于更新后判断是否需要清理文件
        final List<String> oldReferencedFiles =
            await MediaReferenceService.getReferencedFiles(quote.id!);
        await db.transaction((txn) async {
          final quoteMap = quote.toDatabaseMap();

          // 更新时总是刷新 last_modified 时间戳
          final now = DateTime.now().toUtc().toIso8601String();
          quoteMap['last_modified'] = now;

          // 自动补全 day_period 字段
          if (quoteMap['date'] != null) {
            final dt = DateTime.tryParse(quoteMap['date']);
            if (dt != null) {
              final hour = dt.hour;
              String dayPeriodKey;
              if (hour >= 5 && hour < 8) {
                dayPeriodKey = 'dawn';
              } else if (hour >= 8 && hour < 12) {
                dayPeriodKey = 'morning';
              } else if (hour >= 12 && hour < 17) {
                dayPeriodKey = 'afternoon';
              } else if (hour >= 17 && hour < 20) {
                dayPeriodKey = 'dusk';
              } else if (hour >= 20 && hour < 23) {
                dayPeriodKey = 'evening';
              } else {
                dayPeriodKey = 'midnight';
              }
              quoteMap['day_period'] = dayPeriodKey;
            }
          }

          // 1. 更新笔记本身
          final updatedRows = await txn.update(
            'quotes',
            quoteMap,
            where: 'id = ? AND (is_deleted = 0 OR is_deleted IS NULL)',
            whereArgs: [quote.id],
          );
          if (updatedRows == 0) {
            final existingRows = await txn.query(
              'quotes',
              columns: ['id', 'is_deleted'],
              where: 'id = ?',
              whereArgs: [quote.id],
              limit: 1,
            );
            if (existingRows.isEmpty) {
              updateResult = QuoteUpdateResult.notFound;
              return;
            }
            final rawDeletedValue = existingRows.first['is_deleted'];
            final isDeleted = rawDeletedValue == true ||
                rawDeletedValue == 1 ||
                rawDeletedValue == '1';
            if (isDeleted) {
              logWarning(
                '忽略对已删除笔记的更新请求: ${quote.id}',
                source: 'DatabaseService',
              );
              updateResult = QuoteUpdateResult.skippedDeleted;
              return;
            }
            throw StateError('笔记状态异常，无法更新');
          }

          // 2. 删除旧的标签关联
          await txn.delete(
            'quote_tags',
            where: 'quote_id = ?',
            whereArgs: [quote.id],
          );

          /// 修复：插入新的标签关联，避免事务嵌套
          if (quote.tagIds.isNotEmpty) {
            // ⚡ Bolt: 使用 batch 优化批量插入标签，解决 N+1 性能问题
            final batch = txn.batch();
            for (final tagId in quote.tagIds) {
              batch.insert(
                  'quote_tags',
                  {
                    'quote_id': quote.id!,
                    'tag_id': tagId,
                  },
                  conflictAlgorithm: ConflictAlgorithm.ignore);
            }
            await batch.commit(noResult: true);
          }

          // 3. 同步媒体引用，确保与内容更新保持原子性
          await MediaReferenceService.syncQuoteMediaReferencesWithTransaction(
            txn,
            quote,
          );
        });

        if (updateResult != QuoteUpdateResult.updated) {
          return updateResult;
        }
        _bumpDataMutationEpoch();

        logDebug('笔记已成功更新，ID: ${quote.id}');

        // 使用轻量级检查机制清理因内容变更而不再被引用的媒体文件
        // ⚡ Bolt: Fetch appPath once to avoid N+1 platform channel calls in the loop below
        final appDir = await getApplicationDocumentsDirectory();
        final appPath = normalize(appDir.path);

        if (oldReferencedFiles.isNotEmpty) {
          final absolutePaths = oldReferencedFiles.map((storedPath) {
            if (storedPath.startsWith('/') || storedPath.contains(':')) {
              return storedPath;
            }
            return join(appPath, storedPath);
          }).toList(growable: false);

          final deletedCount =
              await MediaReferenceService.quickCheckAndDeleteOrphans(
            absolutePaths,
            cachedAppPath: appPath,
          );
          if (deletedCount > 0) {
            logDebug('已批量清理 $deletedCount 个无引用媒体文件');
          }
        }

        // 更新内存中的笔记列表
        final index = _currentQuotes.indexWhere((q) => q.id == quote.id);
        if (index != -1) {
          _currentQuotes[index] = quote;
        }

        // 修复问题1：更新笔记后清理旧缓存，确保显示最新内容
        DatabaseService.onQuoteCacheInvalidate?.call(quote.id!);

        if (_quotesController != null && !_quotesController!.isClosed) {
          _quotesController!.add(List.from(_currentQuotes));
        }
        notifyListeners(); // 通知其他监听者
        _trackSaveNoteEvent(quote);
        return QuoteUpdateResult.updated;
      } catch (e, stack) {
        UnifiedLogService.instance.error(
          '更新笔记时出错',
          error: e,
          stackTrace: stack,
        );
        rethrow; // 重新抛出异常，让调用者处理
      }
    });
  }
}
