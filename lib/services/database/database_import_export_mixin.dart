part of '../database_service.dart';

/// Mixin providing import/export operations for DatabaseService.
mixin _DatabaseImportExportMixin on _DatabaseServiceBase {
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
  /// 返回 [MergeReport] 包含合并统计信息
  @override
  Future<MergeReport> importDataWithLWWMerge(
    Map<String, dynamic> data, {
    String? sourceDevice,
  }) async {
    final report = await _backupService.importDataWithLWWMerge(
      database,
      data,
      sourceDevice: sourceDevice,
    );
    if (!report.hasErrors && report.hasAnyNoteDomainChanges) {
      await _triggerIncrementalPostMergeMigrations(report);
    }
    await updateTagsStreamForParts();
    clearAllCacheForParts();
    refreshQuotesStreamForParts();
    notifyListeners();
    return report;
  }

  /// 仅对当轮 LWW 合并实际变更的笔记子集执行媒体路径重定基与差量媒体引用同步。
  Future<void> _triggerIncrementalPostMergeMigrations(
    MergeReport report,
  ) async {
    logDebug(
      '开始执行差量合并后置维护: changed=${report.changedQuoteIds.length}, '
      'deleted=${report.deletedQuoteIds.length}',
      source: 'DatabaseService',
    );
    try {
      if (report.insertedCategories > 0 || report.updatedCategories > 0) {
        await initDefaultHitokotoTags();
        await getOrCreateHiddenTag();
      }

      if (report.changedQuoteIds.isNotEmpty) {
        await MediaPathRepairService.repairQuotesByIds(
          database: database,
          quoteIds: report.changedQuoteIds,
        );

        final changedIds = report.changedQuoteIds.toList(growable: false);
        final changedQuotes = <Quote>[];
        final legacyWeatherLabels =
            WeatherService.legacyWeatherKeyToLabel.values.toSet();
        final legacyDayPeriodLabels =
            TimeUtils.dayPeriodKeyToLabel.values.toSet();
        var needsDayPeriodPatch = false;
        var needsWeatherMigration = false;
        var needsDayPeriodMigration = false;
        var needsSentimentRepair = false;
        const int chunkSize = 400;
        for (var i = 0; i < changedIds.length; i += chunkSize) {
          final end = (i + chunkSize < changedIds.length)
              ? i + chunkSize
              : changedIds.length;
          final chunk = changedIds.sublist(i, end);
          final placeholders = List.filled(chunk.length, '?').join(',');
          final rows = await database.query(
            'quotes',
            columns: const <String>[
              'id',
              'content',
              'date',
              'delta_content',
              'day_period',
              'weather',
              'sentiment',
            ],
            where: 'id IN ($placeholders)',
            whereArgs: chunk,
          );
          for (final row in rows) {
            final dateStr = (row['date'] as String?) ?? '';
            final dayPeriod = row['day_period'] as String?;
            final weather = row['weather'] as String?;
            final sentiment = row['sentiment'] as String?;
            if (!needsDayPeriodPatch &&
                dateStr.isNotEmpty &&
                (dayPeriod == null || dayPeriod.isEmpty)) {
              needsDayPeriodPatch = true;
            }
            if (!needsWeatherMigration &&
                weather != null &&
                legacyWeatherLabels.contains(weather)) {
              needsWeatherMigration = true;
            }
            if (!needsDayPeriodMigration &&
                dayPeriod != null &&
                legacyDayPeriodLabels.contains(dayPeriod)) {
              needsDayPeriodMigration = true;
            }
            if (!needsSentimentRepair &&
                sentiment != null &&
                sentiment.isNotEmpty &&
                Quote.normalizeSentiment(sentiment) != sentiment) {
              needsSentimentRepair = true;
            }
            changedQuotes.add(
              Quote(
                id: row['id'] as String?,
                content: (row['content'] as String?) ?? '',
                date: dateStr,
                deltaContent: row['delta_content'] as String?,
              ),
            );
          }
        }
        if (needsDayPeriodPatch) {
          await patchQuotesDayPeriod();
        }
        if (needsWeatherMigration) {
          await migrateWeatherToKey();
        }
        if (needsDayPeriodMigration) {
          await migrateDayPeriodToKey();
        }
        if (needsSentimentRepair) {
          await repairOutOfDomainSentiment();
        }
        if (changedQuotes.isNotEmpty) {
          await MediaReferenceService.syncQuoteMediaReferencesBatch(
            changedQuotes,
          );
        }
      }

      if (report.deletedQuoteIds.isNotEmpty) {
        final deletedIds = report.deletedQuoteIds.toList(growable: false);
        const int chunkSize = 400;
        for (var i = 0; i < deletedIds.length; i += chunkSize) {
          final end = (i + chunkSize < deletedIds.length)
              ? i + chunkSize
              : deletedIds.length;
          final chunk = deletedIds.sublist(i, end);
          final placeholders = List.filled(chunk.length, '?').join(',');
          await database.delete(
            'media_references',
            where: 'quote_id IN ($placeholders)',
            whereArgs: chunk,
          );
        }
      }

      await _healthService.runBoundedQueryPlannerOptimize(
        database,
        isReadOnlyConnection: _isReadOnlyConnection,
      );
      logDebug('差量合并后置维护完成', source: 'DatabaseService');
    } catch (e, stackTrace) {
      logError(
        '差量合并后置维护失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'DatabaseService',
      );
    }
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
      await MediaPathRepairService.repairAllQuotes(database: database);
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
