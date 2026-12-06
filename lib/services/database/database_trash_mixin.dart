part of '../database_service.dart';

/// Mixin providing recycle-bin operations for DatabaseService.
mixin _DatabaseTrashMixin on _DatabaseServiceBase {
  static const int _sqliteInClauseBatchSize = 900;
  // Web平台墓碑记录（内存缓存 + SharedPreferences持久化）
  static Map<String, String>? _webTombstones;
  static const String _webTombstonesKey = 'web_quote_tombstones';

  /// 初始化Web平台墓碑记录
  Future<void> _initWebTombstones() async {
    if (_webTombstones != null) return;
    if (!kIsWeb) return;

    try {
      final prefs = await SharedPreferences.getInstance();
      final json = prefs.getString(_webTombstonesKey);
      if (json != null && json.isNotEmpty) {
        final decoded = jsonDecode(json);
        final normalized = <String, String>{};
        var needResave = false;
        final fallbackDeletedAt = DateTime.now().toUtc().toIso8601String();

        if (decoded is List) {
          for (final item in decoded) {
            if (item is String) {
              if (item.isNotEmpty) {
                normalized[item] = fallbackDeletedAt;
                needResave = true;
              }
              continue;
            }
            if (item is Map) {
              final quoteId = item['quote_id']?.toString();
              if (quoteId == null || quoteId.isEmpty) {
                continue;
              }
              final rawDeletedAt = item['deleted_at']?.toString();
              final parsedDeletedAt = rawDeletedAt == null
                  ? null
                  : DateTime.tryParse(rawDeletedAt)?.toUtc().toIso8601String();
              normalized[quoteId] = parsedDeletedAt ?? fallbackDeletedAt;
              if (parsedDeletedAt == null) {
                needResave = true;
              }
            }
          }
        } else {
          needResave = true;
        }

        _webTombstones = normalized;
        if (needResave && normalized.isNotEmpty) {
          await _saveWebTombstones();
        }
      } else {
        _webTombstones = <String, String>{};
      }
    } catch (e, stack) {
      UnifiedLogService.instance.error(
        '初始化Web墓碑记录失败',
        error: e,
        stackTrace: stack,
      );
      _webTombstones = <String, String>{};
    }
  }

  /// 保存Web平台墓碑记录到SharedPreferences
  Future<void> _saveWebTombstones() async {
    if (!kIsWeb || _webTombstones == null) return;

    try {
      final prefs = await SharedPreferences.getInstance();
      final json = jsonEncode(
        _webTombstones!.entries
            .map((entry) => {'quote_id': entry.key, 'deleted_at': entry.value})
            .toList(),
      );
      await prefs.setString(_webTombstonesKey, json);
    } catch (e, stack) {
      UnifiedLogService.instance.error(
        '保存Web墓碑记录失败',
        error: e,
        stackTrace: stack,
      );
    }
  }

  @override
  Future<List<Quote>> getDeletedQuotes({
    int offset = 0,
    int limit = 20,
    String orderBy = 'deleted_at DESC',
  }) async {
    if (kIsWeb) {
      final items = _memoryStore
          .where((quote) => quote.isDeleted)
          .toList(growable: false);
      items.sort((a, b) {
        final aDeleted = DateTime.tryParse(a.deletedAt ?? '') ?? DateTime(0);
        final bDeleted = DateTime.tryParse(b.deletedAt ?? '') ?? DateTime(0);
        return bDeleted.compareTo(aDeleted);
      });
      final start = offset.clamp(0, items.length);
      final end = (offset + limit).clamp(0, items.length);
      return items.sublist(start, end);
    }

    final db = await safeDatabase;
    final sanitizedOrderBy = sanitizeOrderBy(orderBy, prefix: 'q');
    final maps = await db.query(
      'quotes q',
      where: 'q.is_deleted = 1',
      orderBy: sanitizedOrderBy,
      limit: limit,
      offset: offset,
    );

    if (maps.isEmpty) return [];

    final quoteIds = maps.map((m) => m['id']).whereType<String>().toList();

    final tagsByQuoteId = <String, List<String>>{};

    // ⚡ Bolt: 使用 batch 批量执行查询，减少数据库往返和 N+1 开销
    final batch = db.batch();

    for (int i = 0; i < quoteIds.length; i += 900) {
      final end = (i + 900 < quoteIds.length) ? i + 900 : quoteIds.length;
      final batchIds = quoteIds.sublist(i, end);
      // 占位符只包含字面量 '?'，实际值始终经 whereArgs 参数绑定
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
  }

  @override
  Future<int> getDeletedQuotesCount() async {
    if (kIsWeb) {
      return _memoryStore.where((quote) => quote.isDeleted).length;
    }

    final db = await safeDatabase;
    final result = await db.rawQuery(
      'SELECT COUNT(*) as count FROM quotes WHERE is_deleted = 1',
    );
    return _safeParseInt(result.firstOrNull?['count']);
  }

  @override
  Future<List<Map<String, dynamic>>> getTombstonesForBackup() async {
    if (kIsWeb) {
      await _initWebTombstones();
      return _webTombstones!.entries
          .map(
            (entry) => {
              'quote_id': entry.key,
              'deleted_at': entry.value,
              'device_id': null,
            },
          )
          .toList();
    }
    final db = await safeDatabase;
    return db.query('quote_tombstones');
  }

  @override
  Future<void> restoreQuote(String id) async {
    if (id.isEmpty) {
      throw ArgumentError('笔记ID不能为空');
    }

    if (kIsWeb) {
      await _initWebTombstones();

      // 修复：检查Web墓碑记录
      if (_webTombstones!.containsKey(id)) {
        throw StateError('笔记已被永久删除，无法恢复');
      }

      final index = _memoryStore.indexWhere((quote) => quote.id == id);
      if (index == -1 || !_memoryStore[index].isDeleted) {
        return;
      }
      final now = DateTime.now().toUtc().toIso8601String();
      _memoryStore[index] = _memoryStore[index].copyWith(
        isDeleted: false,
        deletedAt: null,
        lastModified: now,
      );
      clearAllCacheForParts();
      refreshQuotesStreamForParts();
      notifyListeners();
      notifyLocalDataChangedForParts();
      AptabaseHelper.trackEvent('feature_used', {'action': 'restore_note'});
      return;
    }

    await _executeWithLock('restoreQuote_$id', () async {
      final db = await safeDatabase;

      // 修复：检查笔记是否已被永久删除（tombstone存在）
      final tombstone = await db.query(
        'quote_tombstones',
        where: 'quote_id = ?',
        whereArgs: [id],
      );
      if (tombstone.isNotEmpty) {
        throw StateError('笔记已被永久删除，无法恢复');
      }

      final now = DateTime.now().toUtc().toIso8601String();
      final updatedRows = await db.rawUpdate(
        'UPDATE quotes '
        'SET is_deleted = 0, deleted_at = NULL, last_modified = ? '
        'WHERE id = ? AND is_deleted = 1',
        [now, id],
      );

      // 修复：如果没有行被更新，说明笔记不在回收站或已被删除
      if (updatedRows == 0) {
        // 再次检查tombstone（可能在检查和更新之间被删除）
        final tombstone2 = await db.query(
          'quote_tombstones',
          where: 'quote_id = ?',
          whereArgs: [id],
        );
        if (tombstone2.isNotEmpty) {
          throw StateError('笔记已被永久删除，无法恢复');
        }
        logDebug('恢复笔记失败：笔记 $id 不在回收站或不存在');
        return;
      }

      clearAllCacheForParts();
      refreshQuotesStreamForParts();
      notifyListeners();
      notifyLocalDataChangedForParts();
      AptabaseHelper.trackEvent('feature_used', {'action': 'restore_note'});
    });
  }

  /// 批量恢复回收站中的笔记（跳过已写入墓碑或未删除的条目）。
  ///
  /// 仅面向 SQLite 支持平台（Android / iOS / Windows / macOS / Linux）；
  /// Web 平台不受支持，不新增 Web 分支实现。
  @override
  Future<int> batchRestoreQuotes(List<String> ids) async {
    final uniqueIds = ids.where((id) => id.isNotEmpty).toSet().toList();
    if (uniqueIds.isEmpty) {
      return 0;
    }

    return _executeWithLock('batchRestoreQuotes', () async {
      final db = await safeDatabase;
      final now = DateTime.now().toUtc().toIso8601String();
      var restoredCount = 0;

      await db.transaction((txn) async {
        final tombstonedIds = <String>{};
        for (final idBatch in _chunkIds(uniqueIds)) {
          final placeholders = List.filled(idBatch.length, '?').join(',');
          final rows = await txn.query(
            'quote_tombstones',
            columns: ['quote_id'],
            where: 'quote_id IN ($placeholders)',
            whereArgs: idBatch,
          );
          for (final row in rows) {
            final qid = row['quote_id'];
            if (qid is String && qid.isNotEmpty) {
              tombstonedIds.add(qid);
            }
          }
        }

        final restorableIds = uniqueIds
            .where((id) => !tombstonedIds.contains(id))
            .toList(growable: false);
        if (restorableIds.isEmpty) {
          return;
        }

        for (final idBatch in _chunkIds(restorableIds)) {
          final placeholders = List.filled(idBatch.length, '?').join(',');
          final updated = await txn.rawUpdate(
            'UPDATE quotes '
            'SET is_deleted = 0, deleted_at = NULL, last_modified = ? '
            'WHERE is_deleted = 1 AND id IN ($placeholders)',
            [now, ...idBatch],
          );
          restoredCount += updated;
        }
      });

      if (restoredCount == 0) {
        return 0;
      }

      clearAllCacheForParts();
      refreshQuotesStreamForParts();
      notifyListeners();
      notifyLocalDataChangedForParts();
      AptabaseHelper.trackEvent('feature_used', {
        'action': 'batch_restore_notes',
        'count': restoredCount,
      });
      return restoredCount;
    });
  }

  @override
  Future<void> permanentlyDeleteQuote(String id) async {
    if (id.isEmpty) {
      throw ArgumentError('笔记ID不能为空');
    }
    await _hardDeleteQuotes([id]);
    AptabaseHelper.trackEvent('feature_used', {'action': 'delete_note'});
  }

  @override
  Future<int> batchPermanentlyDeleteQuotes(List<String> ids) async {
    final uniqueIds = ids.where((id) => id.isNotEmpty).toSet().toList();
    if (uniqueIds.isEmpty) {
      return 0;
    }
    final deletedCount = await _hardDeleteQuotes(uniqueIds);
    if (deletedCount > 0) {
      AptabaseHelper.trackEvent('feature_used', {
        'action': 'batch_permanently_delete_notes',
        'count': deletedCount,
      });
    }
    return deletedCount;
  }

  @override
  Future<void> emptyTrash() async {
    if (kIsWeb) {
      final deletedIds = _memoryStore
          .where((quote) => quote.isDeleted && quote.id != null)
          .map((quote) => quote.id!)
          .toList(growable: false);
      if (deletedIds.isEmpty) {
        return;
      }
      await _hardDeleteQuotes(deletedIds);
      AptabaseHelper.trackEvent('feature_used', {'action': 'empty_trash'});
      return;
    }

    final db = await safeDatabase;
    final rows = await db.rawQuery(
      'SELECT id FROM quotes WHERE is_deleted = 1',
    );
    if (rows.isEmpty) {
      return;
    }
    final ids = rows
        .map((row) => row['id'])
        .whereType<String>()
        .toList(growable: false);
    if (ids.isEmpty) {
      return;
    }
    await _hardDeleteQuotes(ids);
    AptabaseHelper.trackEvent('feature_used', {'action': 'empty_trash'});
  }

  @override
  Future<int> autoCleanupExpiredTrash({required int retentionDays}) async {
    if (!AppSettings.allowedTrashRetentionDays.contains(retentionDays)) {
      throw ArgumentError('无效的回收站保留天数: $retentionDays');
    }

    if (kIsWeb) {
      final now = DateTime.now().toUtc();
      final expiredIds = _memoryStore
          .where((quote) {
            if (!quote.isDeleted ||
                quote.id == null ||
                quote.deletedAt == null) {
              return false;
            }
            final deletedAt = DateTime.tryParse(quote.deletedAt!);
            if (deletedAt == null) {
              return false;
            }
            return now.difference(deletedAt.toUtc()).inDays >= retentionDays;
          })
          .map((quote) => quote.id!)
          .toList(growable: false);
      if (expiredIds.isEmpty) {
        return 0;
      }
      await _hardDeleteQuotes(expiredIds);
      return expiredIds.length;
    }

    final db = await safeDatabase;
    final rows = await db.rawQuery(
      "SELECT id FROM quotes "
      "WHERE is_deleted = 1 "
      "AND deleted_at IS NOT NULL "
      "AND julianday(deleted_at) <= julianday('now', '-' || ? || ' days')",
      [retentionDays],
    );

    if (rows.isEmpty) {
      return 0;
    }

    final ids = rows
        .map((row) => row['id'])
        .whereType<String>()
        .toList(growable: false);
    if (ids.isEmpty) {
      return 0;
    }

    await _hardDeleteQuotes(ids);
    return ids.length;
  }

  Future<int> _hardDeleteQuotes(List<String> ids) async {
    if (ids.isEmpty) {
      return 0;
    }

    final uniqueIds = ids.toSet().where((id) => id.isNotEmpty).toList();
    if (uniqueIds.isEmpty) {
      return 0;
    }

    if (kIsWeb) {
      await _initWebTombstones();
      final targetDeletedIds = _memoryStore
          .where(
            (quote) =>
                quote.id != null &&
                uniqueIds.contains(quote.id) &&
                quote.isDeleted,
          )
          .map((quote) => quote.id!)
          .toSet()
          .toList(growable: false);
      if (targetDeletedIds.isEmpty) {
        return 0;
      }

      // 修复：添加Web墓碑记录
      final deletedAt = DateTime.now().toUtc().toIso8601String();
      for (final id in targetDeletedIds) {
        _webTombstones!.putIfAbsent(id, () => deletedAt);
      }

      // 修复：先从内存中移除，避免与 restoreQuote 的竞态条件
      _memoryStore.removeWhere(
        (quote) => targetDeletedIds.contains(quote.id) && quote.isDeleted,
      );

      // 然后持久化墓碑
      await _saveWebTombstones();

      DatabaseService.onQuoteCachesInvalidate?.call(targetDeletedIds.toSet());
      clearAllCacheForParts();
      refreshQuotesStreamForParts();
      notifyListeners();
      notifyLocalDataChangedForParts();
      return targetDeletedIds.length;
    }

    return _executeWithLock('hardDeleteQuotes', () async {
      final db = await safeDatabase;
      final now = DateTime.now().toUtc().toIso8601String();
      final mediaCandidates = <String>{};
      var deletedIdsInTxn = <String>[];

      await db.transaction((txn) async {
        // ⚡ Bolt: 使用 batch 批量查询 quotes 记录，减少 N+1 数据库往返
        final quotesBatch = txn.batch();
        for (final idBatch in _chunkIds(uniqueIds)) {
          final placeholders = List.filled(idBatch.length, '?').join(',');
          quotesBatch.query(
            'quotes',
            columns: ['id', 'delta_content', 'content', 'date'],
            where: 'is_deleted = 1 AND id IN ($placeholders)',
            whereArgs: idBatch,
          );
        }

        final quotesBatchResults = await quotesBatch.commit();
        final fullRows = <Map<String, dynamic>>[];
        for (final res in quotesBatchResults) {
          if (res is List) {
            for (final row in res) {
              if (row is Map<String, dynamic>) {
                fullRows.add(row);
              } else if (row is Map) {
                fullRows.add(Map<String, dynamic>.from(row));
              }
            }
          }
        }

        if (fullRows.isEmpty) {
          return;
        }

        deletedIdsInTxn = fullRows
            .map((row) => row['id'])
            .whereType<String>()
            .toList(growable: false);

        if (deletedIdsInTxn.isEmpty) {
          return;
        }

        // 提取已删除笔记中的媒体路径
        final extractFutures = fullRows.map((row) async {
          try {
            final quote = Quote.fromJson(row);
            return await MediaReferenceService.extractMediaPathsFromQuote(
              quote,
            );
          } catch (e, stack) {
            UnifiedLogService.instance.error(
              '提取已删除笔记媒体路径失败',
              error: e,
              stackTrace: stack,
            );
            return <String>[];
          }
        });
        final extractedResults = await Future.wait(extractFutures);
        for (final extracted in extractedResults) {
          mediaCandidates.addAll(extracted);
        }

        // ⚡ Bolt: 使用 batch 批量查询 media_references，减少 N+1 数据库往返
        final refBatch = txn.batch();
        for (final batchDeletedIds in _chunkIds(deletedIdsInTxn)) {
          final actualPlaceholders = List.filled(
            batchDeletedIds.length,
            '?',
          ).join(',');
          refBatch.query(
            'media_references',
            columns: ['file_path'],
            where: 'quote_id IN ($actualPlaceholders)',
            whereArgs: batchDeletedIds,
          );
        }

        final refBatchResults = await refBatch.commit();
        for (final res in refBatchResults) {
          if (res is List) {
            for (final refRow in res) {
              if (refRow is Map) {
                final fp = refRow['file_path']?.toString();
                if (fp != null && fp.isNotEmpty) {
                  mediaCandidates.add(fp);
                }
              }
            }
          }
        }

        // ⚡ Bolt: 使用 batch 批量插入 tombstone 并删除 quotes 记录
        final writeBatch = txn.batch();
        for (final id in deletedIdsInTxn) {
          writeBatch.insert(
              'quote_tombstones',
              {
                'quote_id': id,
                'deleted_at': now,
                'device_id': null,
              },
              conflictAlgorithm: ConflictAlgorithm.replace);
        }

        for (final batchDeletedIds in _chunkIds(deletedIdsInTxn)) {
          final actualPlaceholders = List.filled(
            batchDeletedIds.length,
            '?',
          ).join(',');
          writeBatch.delete(
            'quotes',
            where: 'is_deleted = 1 AND id IN ($actualPlaceholders)',
            whereArgs: batchDeletedIds,
          );
        }

        await writeBatch.commit(noResult: true);
      });

      if (deletedIdsInTxn.isEmpty) {
        return 0;
      }

      DatabaseService.onQuoteCachesInvalidate?.call(deletedIdsInTxn.toSet());

      // Cleanup resolves relative paths and verifies application media ownership.
      final appDir = await getApplicationDocumentsDirectory();
      final appPath = normalize(appDir.path);

      try {
        await MediaReferenceService.quickCheckAndDeleteOrphans(
          mediaCandidates,
          cachedAppPath: appPath,
        );
      } catch (e, stack) {
        UnifiedLogService.instance.error(
          '批量清理未关联媒体文件失败',
          error: e,
          stackTrace: stack,
        );
      }

      clearAllCacheForParts();
      refreshQuotesStreamForParts();
      notifyListeners();
      notifyLocalDataChangedForParts();
      return deletedIdsInTxn.length;
    });
  }

  List<List<String>> _chunkIds(List<String> ids) {
    final batches = <List<String>>[];
    for (var i = 0; i < ids.length; i += _sqliteInClauseBatchSize) {
      final end = (i + _sqliteInClauseBatchSize > ids.length)
          ? ids.length
          : i + _sqliteInClauseBatchSize;
      batches.add(ids.sublist(i, end));
    }
    return batches;
  }
}
