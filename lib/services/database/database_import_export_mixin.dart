part of '../database_service.dart';

/// Mixin providing import/export operations for DatabaseService.
mixin _DatabaseImportExportMixin on _DatabaseServiceBase {
  static const String _pendingMediaRepairQuoteIdsKey =
      'pending_media_path_repair_quote_ids';

  Set<String> _loadPendingMediaRepairQuoteIds() {
    try {
      final raw = AppPreferencesService().getString(
        _pendingMediaRepairQuoteIdsKey,
      );
      if (raw == null || raw.isEmpty) return <String>{};
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType<String>()
            .map((id) => id.trim())
            .where((id) => id.isNotEmpty)
            .toSet();
      }
    } catch (_) {
      // 忽略损坏的持久化待重试列表，按空集合继续
    }
    return <String>{};
  }

  Future<void> _savePendingMediaRepairQuoteIds(Set<String> ids) async {
    try {
      final prefs = AppPreferencesService();
      if (ids.isEmpty) {
        await prefs.remove(_pendingMediaRepairQuoteIdsKey);
      } else {
        final bounded = ids.length > 2000
            ? ids.skip(ids.length - 2000).toList(growable: false)
            : ids.toList(growable: false);
        await prefs.setString(
            _pendingMediaRepairQuoteIdsKey, jsonEncode(bounded));
      }
    } catch (_) {
      // 持久化失败不影响主库状态，下次仍可通过上层错误重试
    }
  }

  /// 从Map对象导入数据
  @override
  Future<ImportCleanupStats> importDataFromMap(
    Map<String, dynamic> data, {
    bool clearExisting = true,
  }) async {
    final stats = await _backupService.importDataFromMap(
      database,
      data,
      clearExisting: clearExisting,
    );
    await _triggerPostRestoreMigrations();
    await updateTagsStreamForParts();
    clearAllCacheForParts();
    refreshQuotesStreamForParts();
    onLocalDataChanged?.call();
    notifyListeners();
    return stats;
  }

  /// 从 JSON 文件导入数据
  ///
  /// [filePath] - 导入文件的路径
  /// [clearExisting] - 是否清空现有数据，默认为 true
  @override
  Future<ImportCleanupStats> importData(
    String filePath, {
    bool clearExisting = true,
  }) async {
    try {
      final file = File(filePath);
      if (!await file.exists()) {
        throw Exception('备份文件不存在: $filePath');
      }
      // 使用流式JSON解析避免大文件OOM
      final data = await LargeFileManager.decodeJsonFromFileStreaming(file);

      // 调用新的核心导入逻辑
      return await importDataFromMap(data, clearExisting: clearExisting);
    } catch (e) {
      logDebug('数据导入失败: $e');
      rethrow;
    }
  }

  /// 检查是否可以导出数据（检测数据库是否可访问）
  @override
  Future<bool> checkCanExport() async {
    return _backupService.checkCanExport(_DatabaseServiceBase._database);
  }

  /// 验证备份文件是否有效
  @override
  Future<bool> validateBackupFile(String filePath) async {
    return _backupService.validateBackupFile(filePath);
  }

  /// LWW (Last-Write-Wins) 合并导入数据
  ///
  /// 使用时间戳比较来决定是否覆盖本地数据
  /// [data] - 远程数据Map
  /// [sourceDevice] - 源设备标识符（可选）
  /// [notifyLocalChange] - 是否触发本地数据变更回调（仅 WebDAV 自身合并时传 false，
  ///   本地合并、备份恢复与 LocalSend 导入保持 true 以标记同步脏位）
  /// 返回 [MergeReport] 包含合并统计信息
  @override
  Future<MergeReport> importDataWithLWWMerge(
    Map<String, dynamic> data, {
    String? sourceDevice,
    bool notifyLocalChange = true,
  }) async {
    var report = await _backupService.importDataWithLWWMerge(
      database,
      data,
      sourceDevice: sourceDevice,
    );
    final hasCategoryChanges =
        report.insertedCategories > 0 || report.updatedCategories > 0;
    final hasQuoteChanges = report.hasQuoteChanges;
    final pendingRepairIds = _loadPendingMediaRepairQuoteIds();
    if (!report.hasErrors &&
        (hasQuoteChanges ||
            hasCategoryChanges ||
            pendingRepairIds.isNotEmpty)) {
      final postMergeErrors = await _triggerIncrementalPostMergeMigrations(
        report,
        hasCategoryChanges: hasCategoryChanges,
        pendingRepairIds: pendingRepairIds,
      );
      if (postMergeErrors.isNotEmpty) {
        report = report.copyWith(
          errors: <String>[...report.errors, ...postMergeErrors],
        );
      }
    }
    if (hasQuoteChanges || hasCategoryChanges) {
      await updateTagsStreamForParts();
      clearAllCacheForParts();
      refreshQuotesStreamForParts();
      if (notifyLocalChange) {
        onLocalDataChanged?.call();
      }
      notifyListeners();
    }
    return report;
  }

  /// LWW 合并后的差量后置修补：仅对实际新增/更新的笔记子集（以及上次未修复成功的待重试 ID）
  /// 执行媒体路径重定基与 `syncQuoteMediaReferencesBatch`，避免全表扫描与主 Isolate 全表重建 `media_references`。
  ///
  /// 返回未能完成的修补错误列表；调用方会将其向上传播，避免在媒体修补失败时推进干净同步基线。
  Future<List<String>> _triggerIncrementalPostMergeMigrations(
    MergeReport report, {
    required bool hasCategoryChanges,
    Set<String> pendingRepairIds = const <String>{},
  }) async {
    logDebug(
      '开始执行 LWW 合并后增量修补任务 (upserted=${report.upsertedQuoteIds.length}, '
      'deleted=${report.deletedQuoteIds.length}, pendingRetry=${pendingRepairIds.length}, '
      'categoriesChanged=$hasCategoryChanges)...',
      source: 'DatabaseService',
    );
    final postMergeErrors = <String>[];
    try {
      if (hasCategoryChanges) {
        await initDefaultHitokotoTags();
        await getOrCreateHiddenTag();
      }

      final effectiveUpsertedIds = <String>{
        ...pendingRepairIds,
        ...report.upsertedQuoteIds,
      }.difference(report.deletedQuoteIds).toList(growable: false);
      if (effectiveUpsertedIds.isNotEmpty) {
        // 1. 仅对实际变更笔记子集及历史失败重试集重定基媒体绝对路径（并同步修复涉及媒体的引用）
        final repairReport = await MediaPathRepairService.repairQuotesByIds(
          effectiveUpsertedIds,
          database: database,
        );
        final nextPendingIds = <String>{
          ...repairReport.failedQuoteIds,
        };
        if (repairReport.hasErrors && nextPendingIds.isEmpty) {
          // 防御性兜底：若报告有错误但未归因到具体 ID，保留整批待重试
          nextPendingIds.addAll(effectiveUpsertedIds);
        }
        await _savePendingMediaRepairQuoteIds(nextPendingIds);
        if (repairReport.hasErrors) {
          postMergeErrors.addAll(repairReport.errors);
        }

        // 2. 仅加载变更子集，批量刷新 media_references（含删除旧引用与写入新引用），
        //    同时按需补全缺失的 day_period 并触发旧中文 weather/day_period 键迁移
        final changedQuotes = <Quote>[];
        final idsNeedingDayPeriodPatch = <String>[];
        var needsLegacyWeatherMigration = false;
        var needsLegacyDayPeriodMigration = false;
        final legacyWeatherLabels =
            WeatherService.legacyWeatherKeyToLabel.values.toSet();
        final legacyDayPeriodLabels =
            TimeUtils.dayPeriodKeyToLabel.values.toSet();
        const chunkSize = 400;
        for (var i = 0; i < effectiveUpsertedIds.length; i += chunkSize) {
          final end = (i + chunkSize < effectiveUpsertedIds.length)
              ? i + chunkSize
              : effectiveUpsertedIds.length;
          final idChunk = effectiveUpsertedIds.sublist(i, end);
          final placeholders = List.filled(idChunk.length, '?').join(',');
          final rows = await database.rawQuery(
            'SELECT id, content, date, delta_content, day_period, weather '
            'FROM quotes WHERE id IN ($placeholders)',
            idChunk,
          );
          for (final row in rows) {
            final id = row['id'] as String?;
            if (id == null || id.isEmpty) continue;
            final date = (row['date'] as String?) ?? '';
            final dayPeriod = row['day_period'] as String?;
            final weather = row['weather'] as String?;
            if ((dayPeriod == null || dayPeriod.isEmpty) && date.isNotEmpty) {
              idsNeedingDayPeriodPatch.add(id);
            } else if (dayPeriod != null &&
                legacyDayPeriodLabels.contains(dayPeriod)) {
              needsLegacyDayPeriodMigration = true;
            }
            if (weather != null && legacyWeatherLabels.contains(weather)) {
              needsLegacyWeatherMigration = true;
            }
            changedQuotes.add(
              Quote(
                id: id,
                content: (row['content'] as String?) ?? '',
                date: date,
                deltaContent: row['delta_content'] as String?,
              ),
            );
          }
        }

        if (idsNeedingDayPeriodPatch.isNotEmpty) {
          for (var i = 0; i < idsNeedingDayPeriodPatch.length; i += chunkSize) {
            final end = (i + chunkSize < idsNeedingDayPeriodPatch.length)
                ? i + chunkSize
                : idsNeedingDayPeriodPatch.length;
            final idChunk = idsNeedingDayPeriodPatch.sublist(i, end);
            final placeholders = List.filled(idChunk.length, '?').join(',');
            await database.rawUpdate(
              '''
              UPDATE quotes
              SET day_period = CASE
                WHEN CAST(strftime('%H', date) AS INTEGER) >= 5 AND CAST(strftime('%H', date) AS INTEGER) < 8 THEN 'dawn'
                WHEN CAST(strftime('%H', date) AS INTEGER) >= 8 AND CAST(strftime('%H', date) AS INTEGER) < 12 THEN 'morning'
                WHEN CAST(strftime('%H', date) AS INTEGER) >= 12 AND CAST(strftime('%H', date) AS INTEGER) < 17 THEN 'afternoon'
                WHEN CAST(strftime('%H', date) AS INTEGER) >= 17 AND CAST(strftime('%H', date) AS INTEGER) < 20 THEN 'dusk'
                WHEN CAST(strftime('%H', date) AS INTEGER) >= 20 AND CAST(strftime('%H', date) AS INTEGER) < 23 THEN 'evening'
                ELSE 'midnight'
              END
              WHERE id IN ($placeholders)
                AND (day_period IS NULL OR day_period = '')
                AND date IS NOT NULL
                AND date != ''
                AND strftime('%H', date) IS NOT NULL
              ''',
              idChunk,
            );
          }
        }
        if (needsLegacyWeatherMigration) {
          await migrateWeatherToKey();
        }
        if (needsLegacyDayPeriodMigration) {
          await migrateDayPeriodToKey();
        }

        if (changedQuotes.isNotEmpty) {
          await MediaReferenceService.syncQuoteMediaReferencesBatch(
            changedQuotes,
          );
        }
      } else if (pendingRepairIds.isNotEmpty) {
        // 历史待重试 ID 均已被墓碑删除时清理持久化队列
        await _savePendingMediaRepairQuoteIds(const <String>{});
      }

      logDebug('LWW 合并后增量修补完成', source: 'DatabaseService');
    } catch (e, stackTrace) {
      postMergeErrors.add('LWW 合并后增量修补失败: $e');
      logError(
        'LWW 合并后增量修补失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'DatabaseService',
      );
    }
    return postMergeErrors;
  }

  /// 统一触发恢复/合并后的数据迁移与修补任务
  Future<void> _triggerPostRestoreMigrations() async {
    logDebug('开始触发恢复/合并后数据迁移与修补任务...', source: 'DatabaseService');
    try {
      // "清空并导入"会删掉全部 categories：备份若不含系统标签（例如从别处
      // 生成的演示数据），系统标签就此消失，之后按固定 ID 重建的标签也不再是
      // 系统标签。这里先把内置标签补回来，并修复被降级的系统标签属性。
      await initDefaultHitokotoTags();
      // 隐藏标签同样是系统标签，且不在默认一言标签列表里，需要单独补建
      await getOrCreateHiddenTag();
      // 必须先把合并进来的媒体绝对路径重定基到本机，再重建引用：
      // 引用表按修复前的外来路径建立的话，WebDAV 会认为云端附件无人引用而不下载。
      // 放在最前面是因为它自带兜底、不会抛出，不该被后面的迁移失败带走。
      final fullRepairReport =
          await MediaPathRepairService.repairAllQuotes(database: database);
      if (!fullRepairReport.hasErrors) {
        await _savePendingMediaRepairQuoteIds(const <String>{});
      }
      await patchQuotesDayPeriod();
      await migrateWeatherToKey();
      await migrateDayPeriodToKey();
      // 导入侧已在入库前收敛值域，这一步兜住两种情况：旧版本导入遗留的越界值，
      // 以及绕过导入直接落库的路径（例如老备份恢复出来的库文件）。
      await repairOutOfDomainSentiment();
      await MediaReferenceService.migrateExistingQuotes();
      await _healthService.runBoundedQueryPlannerOptimize(
        database,
        isReadOnlyConnection: _isReadOnlyConnection,
      );
      logDebug('恢复/合并后数据迁移触发完成', source: 'DatabaseService');
    } catch (e, stackTrace) {
      logError(
        '恢复/合并后数据迁移触发失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'DatabaseService',
      );
    }
  }

  /// 开启 SQLite 单一读取事务以获得一致性快照，防止导出/打包时脏读或数据不一致
  Future<T> runWithSnapshotTransaction<T>(
    Future<T> Function(Transaction txn) action,
  ) async {
    return await database.transaction((txn) async {
      return await action(txn);
    });
  }
}
