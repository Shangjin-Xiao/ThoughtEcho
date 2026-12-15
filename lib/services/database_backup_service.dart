import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../models/import_cleanup_stats.dart';
import '../models/merge_report.dart';
import '../models/quote_model.dart';
import '../utils/app_logger.dart';
import '../utils/lww_utils.dart';
import '../utils/quill_delta_builder.dart';
import '../utils/string_utils.dart';
import 'database_schema_manager.dart';
import 'media_reference_service.dart';
import 'large_file_manager.dart';

class DatabaseBackupService {
  final Uuid _uuid;

  DatabaseBackupService({Uuid? uuid}) : _uuid = uuid ?? const Uuid();

  Map<String, dynamic>? _asMap(dynamic item) {
    if (item is Map<String, dynamic>) {
      return Map<String, dynamic>.from(item);
    }
    if (item is Map) {
      return item.map((k, v) => MapEntry(k.toString(), v));
    }
    return null;
  }

  /// 从Map对象导入数据，返回本次入库前被清洗/跳过的统计。
  Future<ImportCleanupStats> importDataFromMap(
    Database db,
    Map<String, dynamic> data, {
    bool clearExisting = true,
  }) async {
    try {
      final actualData = (data.containsKey('notes') && data['notes'] is Map)
          ? Map<String, dynamic>.from(data['notes'] as Map)
          : data;

      // 兼容解析 schema_version 元数据标记（旧版无此字段的备份默认向后兼容）
      _logRemoteSchemaVersionIfNewer(data);

      // 验证数据格式
      if (!actualData.containsKey('categories') ||
          !actualData.containsKey('quotes')) {
        throw Exception('备份数据格式无效，缺少 "categories" 或 "quotes" 键');
      }

      // 计数在事务外声明：入库前清洗了什么要能报给调用方，最终由还原页展示。
      //
      // 只累计**数量** + 固定长度的日志预览。一份上万条的坏备份如果每条都留一个
      // 字符串，光是这些详情就能顶出一片内存，最后还要 join 成一个巨大的日志行。
      var sanitizedFieldCount = 0;
      var skippedEmptyQuoteCount = 0;
      final sanitizedPreview = <String>[];
      final skippedPreview = <String>[];

      // 开始事务
      await db.transaction((txn) async {
        if (clearExisting) {
          logDebug('清空现有数据并导入新数据');
          await txn.delete('quote_tags'); // 先删除关联表
          await txn.delete('quote_tombstones');
          await txn.delete('categories');
          await txn.delete('quotes');
        }

        // 恢复分类数据（优化：使用batch批量插入）
        final categories = actualData['categories'] as List;
        final categoryBatch = txn.batch();
        final processedCategories = <Map<String, dynamic>>[];

        for (final c in categories) {
          final categoryData = _asMap(c);
          if (categoryData == null) continue;

          // 修复：处理旧版分类数据字段名兼容性
          final categoryFieldMappings = {
            'isDefault': 'is_default',
            'iconName': 'icon_name',
            'icon': 'icon_name',
          };

          for (final mapping in categoryFieldMappings.entries) {
            if (categoryData.containsKey(mapping.key)) {
              categoryData[mapping.value] = categoryData[mapping.key];
              categoryData.remove(mapping.key);
            }
          }

          // 确保必要字段存在
          categoryData['id'] ??= _uuid.v4();
          categoryData['name'] ??= '未命名分类';
          categoryData['is_default'] ??= 0;

          // 白名单过滤：去除本地 schema 不认识的字段，防止恶意备份字段影响 SQL 结构
          final filteredCategoryData = _filterKnownCategoryColumns(
            categoryData,
          );

          // 添加到batch
          processedCategories.add(filteredCategoryData);
          categoryBatch.insert(
            'categories',
            filteredCategoryData,
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }

        // 批量提交分类（性能提升5-10倍）
        try {
          await categoryBatch.commit(noResult: true);
          logDebug('批量插入${categories.length}个分类成功');
        } catch (e) {
          logError('批量插入分类失败，降级为逐条插入: $e', error: e, source: 'BackupRestore');
          final fallbackBatch = txn.batch();
          for (final filteredCategoryData in processedCategories) {
            fallbackBatch.insert(
              'categories',
              filteredCategoryData,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
          try {
            await fallbackBatch.commit(noResult: true);
          } catch (e2) {
            logDebug('降级批量插入分类再次失败: $e2');
            rethrow;
          }
        }

        // 恢复笔记数据（优化：使用batch批量插入）
        final quotes = actualData['quotes'] as List;
        final quoteBatch = txn.batch();
        final tagRelations = <Map<String, String>>[];
        final processedQuotes = <Map<String, dynamic>>[];

        for (final q in quotes) {
          final quoteData = _asMap(q);
          if (quoteData == null) continue;

          // 修复：处理旧版笔记数据字段名兼容性
          List<String> parsedTagIds = [];

          // 处理tag_ids字段的各种可能格式（逗号分隔字符串或数组）
          if (quoteData.containsKey('tag_ids')) {
            final raw = quoteData['tag_ids'];
            if (raw is String) {
              parsedTagIds =
                  StringUtils.parseCommaSeparatedString(raw).toSet().toList();
            } else if (raw is List) {
              parsedTagIds = raw
                  .map((e) => e.toString().trim())
                  .where((e) => e.isNotEmpty)
                  .toSet()
                  .toList();
            }
            quoteData.remove('tag_ids');
          } else if (quoteData.containsKey('taglds')) {
            // 处理错误的字段名 taglds -> tag_ids
            final raw = quoteData['taglds'];
            if (raw is String) {
              parsedTagIds =
                  StringUtils.parseCommaSeparatedString(raw).toSet().toList();
            } else if (raw is List) {
              parsedTagIds = raw
                  .map((e) => e.toString().trim())
                  .where((e) => e.isNotEmpty)
                  .toSet()
                  .toList();
            }
            quoteData.remove('taglds');
          }

          // 修复：处理字段名不匹配问题
          final fieldMappings = {
            // 旧字段名 -> 新字段名
            'sourceAuthor': 'source_author',
            'sourceWork': 'source_work',
            'categoryld': 'category_id', // 修复 categoryld -> category_id
            'categoryId': 'category_id',
            'aiAnalysis': 'ai_analysis',
            'colorHex': 'color_hex',
            'editSource': 'edit_source',
            'deltaContent': 'delta_content',
            'dayPeriod': 'day_period',
            'favoriteCount': 'favorite_count',
            'lastModified': 'last_modified',
            'isDeleted': 'is_deleted',
            'deletedAt': 'deleted_at',
            'poiName': 'poi_name',
            'extAttributes': 'ext_attributes',
          };

          // 应用字段名映射
          for (final mapping in fieldMappings.entries) {
            if (quoteData.containsKey(mapping.key)) {
              quoteData[mapping.value] = quoteData[mapping.key];
              quoteData.remove(mapping.key);
            }
          }

          // 若传入 ext_attributes 中包含已晋升为本地已知列的字段，先提升至顶层参与值域收敛
          final promotedSanitized = _promoteKnownColumnsFromExtAttributes(
            quoteData,
          );

          // 确保必要字段存在
          quoteData['id'] ??= _uuid.v4();
          quoteData['content'] ??= '';
          quoteData['date'] ??= DateTime.now().toIso8601String();
          quoteData['is_deleted'] = _parseDeletedFlag(quoteData['is_deleted']);
          _ensureDeletedAtIntegrity(quoteData);

          // 值域收敛：外来数据里应用词汇表之外的值必须在入库前处理掉，否则这条
          // 笔记要么存不回去、要么连整页都读不出来（见 [_sanitizeQuoteValues]）。
          final replaced = <String, Object?>{
            ...promotedSanitized,
            ..._sanitizeQuoteValues(quoteData),
          };
          // 计的是**字段数**而不是笔记数：同一条笔记的 sentiment、color_hex、date
          // 可能一起被清洗，报成 1 会瞒掉另外两处。合并路径用的也是 replaced.length。
          sanitizedFieldCount += replaced.length;
          final detail = _describeSanitized(quoteData['id'], replaced);
          if (detail != null && sanitizedPreview.length < _logPreviewLimit) {
            sanitizedPreview.add(detail);
          }

          final recoveredContent = _recoverContent(quoteData);
          if (recoveredContent.isEmpty) {
            // 正文为空的行读出来就会抛异常，连累整页笔记加载失败，不能入库。
            skippedEmptyQuoteCount++;
            if (skippedPreview.length < _logPreviewLimit) {
              skippedPreview.add(_logSafeValue(quoteData['id']));
            }
            continue;
          }
          quoteData['content'] = recoveredContent;

          // 收集标签信息（稍后批量插入）
          if (parsedTagIds.isNotEmpty) {
            final quoteId = quoteData['id'] as String;
            for (final tagId in parsedTagIds) {
              tagRelations.add({'quote_id': quoteId, 'tag_id': tagId});
            }
          }

          // 白名单过滤：去除本地 schema 不认识的字段，防止恶意备份字段影响 SQL 结构
          final filteredQuoteData = _filterKnownQuoteColumns(quoteData);

          // 添加到batch
          processedQuotes.add(filteredQuoteData);
          quoteBatch.insert(
            'quotes',
            filteredQuoteData,
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }

        _logSanitizedValues(
          sanitizedPreview,
          total: sanitizedFieldCount,
          source: 'BackupRestore',
        );
        if (skippedEmptyQuoteCount > 0) {
          logWarning(
            '导入时跳过 $skippedEmptyQuoteCount 条正文为空的笔记: '
            '${_previewLine(skippedPreview, skippedEmptyQuoteCount)}',
            source: 'BackupRestore',
          );
        }

        // 批量提交笔记数据（性能提升5-10倍）
        try {
          await quoteBatch.commit(noResult: true);
          logDebug('批量插入${processedQuotes.length}条笔记成功');
        } catch (e) {
          logError('批量插入笔记失败，降级为逐条插入: $e', error: e, source: 'BackupRestore');
          final fallbackQuoteBatch = txn.batch();
          for (final filteredQuoteData in processedQuotes) {
            fallbackQuoteBatch.insert(
              'quotes',
              filteredQuoteData,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
          try {
            await fallbackQuoteBatch.commit(noResult: true);
          } catch (e2) {
            logDebug('降级批量插入笔记再次失败: $e2');
            rethrow;
          }
        }

        // 批量插入标签关联（性能提升显著）
        if (tagRelations.isNotEmpty) {
          final tagBatch = txn.batch();
          const int chunkSize = 400;
          for (int i = 0; i < tagRelations.length; i += chunkSize) {
            final end = (i + chunkSize < tagRelations.length)
                ? i + chunkSize
                : tagRelations.length;
            final chunk = tagRelations.sublist(i, end);
            if (chunk.length == 1) {
              tagBatch.insert(
                'quote_tags',
                chunk.first,
                conflictAlgorithm: ConflictAlgorithm.ignore,
              );
            } else {
              final valuePlaceholders = List.filled(
                chunk.length,
                '(?, ?)',
              ).join(', ');
              final args = <Object?>[];
              for (final relation in chunk) {
                args.addAll([relation['quote_id'], relation['tag_id']]);
              }
              tagBatch.rawInsert(
                'INSERT OR IGNORE INTO quote_tags (quote_id, tag_id) VALUES $valuePlaceholders',
                args,
              );
            }
          }

          try {
            await tagBatch.commit(noResult: true);
            logDebug('批量插入${tagRelations.length}条标签关联成功');
          } catch (e) {
            logError('批量插入标签关联失败: $e', error: e, source: 'BackupRestore');
            final fallbackTagBatch = txn.batch();
            for (final relation in tagRelations) {
              fallbackTagBatch.insert(
                'quote_tags',
                relation,
                conflictAlgorithm: ConflictAlgorithm.ignore,
              );
            }
            try {
              await fallbackTagBatch.commit(noResult: true);
            } catch (e2) {
              logDebug('降级批量插入标签关联再次失败: $e2');
              rethrow;
            }
          }
        }

        final tombstones = data['tombstones'];
        if (tombstones is List) {
          final affectedQuoteIds = <String>{};

          final existingTombstoneRows = await txn.query('quote_tombstones');
          final Map<String, String> localTombstoneMap = {
            for (final r in existingTombstoneRows)
              if (r['quote_id'] != null)
                r['quote_id'] as String: r['deleted_at']?.toString() ?? '',
          };

          final tombstoneBatch = txn.batch();
          final tombstoneRows = <Map<String, dynamic>>[];
          for (final row in tombstones) {
            if (row is! Map<String, dynamic>) {
              continue;
            }
            final quoteId = row['quote_id']?.toString();
            final deletedAt = row['deleted_at']?.toString();
            if (quoteId == null ||
                quoteId.isEmpty ||
                deletedAt == null ||
                deletedAt.isEmpty ||
                !LWWUtils.isValidTimestamp(deletedAt)) {
              continue;
            }
            final normalizedDeletedAt = LWWUtils.normalizeTimestamp(deletedAt);
            if (LWWUtils.isExcessiveFutureTimestamp(normalizedDeletedAt)) {
              continue;
            }

            final localDeletedAt = localTombstoneMap[quoteId];
            if (localDeletedAt != null &&
                localDeletedAt.isNotEmpty &&
                _compareIsoTime(localDeletedAt, normalizedDeletedAt) >= 0) {
              continue;
            }

            final tombstoneData = {
              'quote_id': quoteId,
              'deleted_at': normalizedDeletedAt,
              'device_id': row['device_id']?.toString(),
            };
            tombstoneRows.add(tombstoneData);
            affectedQuoteIds.add(quoteId);
            localTombstoneMap[quoteId] = normalizedDeletedAt;
            tombstoneBatch.insert(
              'quote_tombstones',
              tombstoneData,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
          try {
            await tombstoneBatch.commit(noResult: true);
          } catch (e) {
            logDebug('tombstones批量提交失败，回退到严格批量插入: $e');
            final fallbackTombstoneBatch = txn.batch();
            for (final tombstoneData in tombstoneRows) {
              fallbackTombstoneBatch.insert(
                'quote_tombstones',
                tombstoneData,
                conflictAlgorithm: ConflictAlgorithm.replace,
              );
            }
            try {
              await fallbackTombstoneBatch.commit(noResult: true);
            } catch (e2) {
              logDebug('降级批量插入 tombstone 再次失败: $e2');
              rethrow;
            }
          }

          if (!clearExisting && affectedQuoteIds.isNotEmpty) {
            final quoteIdList = affectedQuoteIds.toList();
            const int batchSize = 500;
            final List<String> quotesToDelete = [];

            for (int i = 0; i < quoteIdList.length; i += batchSize) {
              final end = (i + batchSize < quoteIdList.length)
                  ? i + batchSize
                  : quoteIdList.length;
              final batchIds = quoteIdList.sublist(i, end);
              final placeholders = List.filled(batchIds.length, '?').join(',');

              final quoteRows = await txn.query(
                'quotes',
                columns: ['id', 'last_modified'],
                where: 'id IN ($placeholders)',
                whereArgs: batchIds,
              );

              for (final row in quoteRows) {
                final quoteId = row['id'] as String;
                final localLastModified = row['last_modified']?.toString();
                final tombstoneDeletedAt = localTombstoneMap[quoteId];

                if (tombstoneDeletedAt == null || tombstoneDeletedAt.isEmpty) {
                  continue;
                }

                if (localLastModified == null ||
                    localLastModified.isEmpty ||
                    _compareIsoTime(tombstoneDeletedAt, localLastModified) >=
                        0) {
                  quotesToDelete.add(quoteId);
                }
              }
            }

            if (quotesToDelete.isNotEmpty) {
              for (int i = 0; i < quotesToDelete.length; i += batchSize) {
                final end = (i + batchSize < quotesToDelete.length)
                    ? i + batchSize
                    : quotesToDelete.length;
                final batchIds = quotesToDelete.sublist(i, end);
                final placeholders = List.filled(
                  batchIds.length,
                  '?',
                ).join(',');
                await txn.delete(
                  'quotes',
                  where: 'id IN ($placeholders)',
                  whereArgs: batchIds,
                );
              }
            }
          }
        }
      });

      return ImportCleanupStats(
        sanitizedFields: sanitizedFieldCount,
        skippedEmptyQuotes: skippedEmptyQuoteCount,
      );
    } catch (e) {
      logDebug('从Map导入数据失败: $e');
      rethrow;
    }
  }

  /// 从 JSON 文件导入数据
  ///
  /// [filePath] - 导入文件的路径
  /// [clearExisting] - 是否清空现有数据，默认为 true
  Future<ImportCleanupStats> importData(
    Database db,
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
      return await importDataFromMap(db, data, clearExisting: clearExisting);
    } catch (e) {
      logDebug('数据导入失败: $e');
      rethrow;
    }
  }

  /// 检查是否可以导出数据（检测数据库是否可访问）
  Future<bool> checkCanExport(Database? db) async {
    try {
      // 尝试执行简单查询以验证数据库可访问
      if (db == null) {
        logDebug('数据库未初始化');
        return false;
      }

      // 修正：将'quote'改为正确的表名'quotes'
      await db.query('quotes', limit: 1);
      return true;
    } catch (e) {
      logDebug('数据库访问检查失败: $e');
      return false;
    }
  }

  /// 验证备份文件是否有效
  Future<bool> validateBackupFile(String filePath) async {
    try {
      final file = File(filePath);
      if (!await file.exists()) {
        throw Exception('文件不存在: $filePath');
      }

      // 使用流式JSON解析避免大文件OOM
      final data = await LargeFileManager.decodeJsonFromFileStreaming(file);

      // 支持两种顶层结构：
      // 1. 标准结构：顶层包含 "notes" 对象，内部包含 "categories" 和/或 "quotes"
      // 2. 扁平/旧版结构：顶层直接包含 "categories" 和/或 "quotes"（可选包含 "metadata"）
      final Map<String, dynamic> notesData;
      if (data.containsKey('notes') && data['notes'] is Map) {
        notesData = Map<String, dynamic>.from(data['notes'] as Map);
      } else if (data.containsKey('categories') || data.containsKey('quotes')) {
        notesData = data;
      } else {
        throw Exception(
          '备份文件格式无效，缺少必要的笔记数据结构 (需要包含 "notes" 对象或 "categories"/"quotes" 列表)',
        );
      }

      // 验证内部结构
      if (notesData.containsKey('categories') &&
          notesData['categories'] is! List) {
        throw Exception('备份文件中的 "categories" 必须是一个列表');
      }
      if (notesData.containsKey('quotes') && notesData['quotes'] is! List) {
        throw Exception('备份文件中的 "quotes" 必须是一个列表');
      }

      // 检查至少需要有 quotes 或 categories (空备份也允许但需键存在)
      if (!notesData.containsKey('categories') &&
          !notesData.containsKey('quotes')) {
        throw Exception('备份文件缺少 "categories" 或 "quotes" 数据');
      }

      final quotes = notesData['quotes'] as List?;
      final categories = notesData['categories'] as List?;

      if ((quotes == null || quotes.isEmpty) &&
          (categories == null || categories.isEmpty)) {
        logDebug('警告：备份文件不包含任何分类或笔记数据');
      }

      logDebug('备份文件验证通过: $filePath');
      return true;
    } catch (e) {
      logDebug('验证备份文件失败: $e');
      throw Exception('无法验证备份文件： $e');
    }
  }

  ///
  /// 使用时间戳比较来决定是否覆盖本地数据
  /// [data] - 远程数据Map
  /// [sourceDevice] - 源设备标识符（可选）
  /// 返回 [MergeReport] 包含合并统计信息
  Future<MergeReport> importDataWithLWWMerge(
    Database db,
    Map<String, dynamic> data, {
    String? sourceDevice,
  }) async {
    final reportBuilder = MergeReportBuilder(sourceDevice: sourceDevice);
    // 分类ID重映射：用于处理不同设备上相同名称分类(标签)导致的ID不一致与重复问题
    final Map<String, String> categoryIdRemap = {}; // remoteId -> localId
    final mediaCleanupCandidates = <String>{};

    try {
      final actualData = (data.containsKey('notes') && data['notes'] is Map)
          ? Map<String, dynamic>.from(data['notes'] as Map)
          : data;

      // 兼容解析 schema_version 元数据标记（旧版无此字段的载荷默认向后兼容）
      _logRemoteSchemaVersionIfNewer(data);

      // 验证数据格式
      if (!actualData.containsKey('categories') ||
          !actualData.containsKey('quotes')) {
        reportBuilder.addError('备份数据格式无效，缺少 "categories" 或 "quotes" 键');
        return reportBuilder.build();
      }

      await db.transaction((txn) async {
        await _mergeCategories(
          txn,
          actualData['categories'] as List,
          reportBuilder,
          categoryIdRemap,
        );
        await _mergeQuotes(
          txn,
          actualData['quotes'] as List,
          reportBuilder,
          categoryIdRemap,
        );

        final tombstones = actualData['tombstones'];
        if (tombstones is List) {
          await _applyTombstones(
            txn,
            tombstones,
            reportBuilder,
            mediaCleanupCandidates,
          );
        }
      });

      if (mediaCleanupCandidates.isNotEmpty) {
        final appDir = await getApplicationDocumentsDirectory();
        final appPath = normalize(appDir.path);
        final candidatePaths = <String>[];
        for (final mediaPath in mediaCleanupCandidates) {
          final candidatePath = normalize(
            isAbsolute(mediaPath) ? mediaPath : join(appPath, mediaPath),
          );
          if (candidatePath != appPath &&
              !candidatePath.startsWith('$appPath${Platform.pathSeparator}')) {
            continue;
          }
          candidatePaths.add(candidatePath);
        }

        try {
          await MediaReferenceService.quickCheckAndDeleteOrphans(
            candidatePaths,
            cachedAppPath: appPath,
          );
        } catch (cleanupErr) {
          reportBuilder.addError('清理墓碑删除后媒体文件失败: $cleanupErr');
        }
      }

      logInfo('LWW合并完成: ${reportBuilder.build().summary}');
    } catch (e) {
      reportBuilder.addError('合并过程发生错误: $e');
      logError('LWW合并失败: $e', error: e, source: 'DatabaseService');
    }

    return reportBuilder.build();
  }

  /// 合并分类数据（LWW策略）
  Future<void> _mergeCategories(
    Transaction txn,
    List categories,
    MergeReportBuilder reportBuilder,
    Map<String, String> categoryIdRemap,
  ) async {
    // 预先加载本地分类，建立名称(小写)->行、ID->行映射，便于避免 O(n^2) 查询
    final existingCategoryRows = await txn.query('categories');
    final Map<String, Map<String, dynamic>> idToRow = {
      for (final row in existingCategoryRows) (row['id'] as String): row,
    };
    final Map<String, Map<String, dynamic>> nameLowerToRow = {
      for (final row in existingCategoryRows)
        (row['name'] as String).toLowerCase(): row,
    };

    final batch = txn.batch();

    for (final c in categories) {
      try {
        final categoryData = _asMap(c);
        if (categoryData == null) continue;

        // 标准化字段名
        const categoryFieldMappings = {
          'isDefault': 'is_default',
          'iconName': 'icon_name',
          'icon': 'icon_name',
        };
        for (final mapping in categoryFieldMappings.entries) {
          if (categoryData.containsKey(mapping.key)) {
            categoryData[mapping.value] = categoryData[mapping.key];
            categoryData.remove(mapping.key);
          }
        }

        final remoteId = (categoryData['id'] as String?) ?? _uuid.v4();
        categoryData['id'] = remoteId; // 统一
        final remoteName = (categoryData['name'] as String?) ?? '未命名分类';
        categoryData['name'] = remoteName;
        categoryData['is_default'] ??= 0;
        // last_modified 参与 LWW 比较，必须统一为 UTC；对端旧版本可能携带本地时区裸时间戳
        final rawLastModified = categoryData['last_modified']?.toString();
        categoryData['last_modified'] =
            (rawLastModified == null || rawLastModified.isEmpty)
                ? DateTime.now().toUtc().toIso8601String()
                : LWWUtils.normalizeTimestamp(rawLastModified);

        // 过滤未知列名，防止对端版本较新时携带本地 schema 不认识的字段导致 SQLite 报错
        final filteredCategoryData = _filterKnownCategoryColumns(categoryData);

        // 1. 优先按ID匹配
        if (idToRow.containsKey(remoteId)) {
          final existing = idToRow[remoteId]!;
          final decision = LWWDecisionMaker.makeDecision(
            localTimestamp: existing['last_modified'] as String?,
            remoteTimestamp: categoryData['last_modified'] as String?,
          );
          if (decision.shouldUseRemote) {
            batch.update(
              'categories',
              filteredCategoryData,
              where: 'id = ?',
              whereArgs: [remoteId],
            );
            reportBuilder.addUpdatedCategory();
            // 更新缓存
            idToRow[remoteId] = filteredCategoryData;
            nameLowerToRow[remoteName.toLowerCase()] = filteredCategoryData;
          } else {
            reportBuilder.addSkippedCategory();
          }
          categoryIdRemap[remoteId] = remoteId; // identity
          continue;
        }

        // 2. 按名称(小写)匹配，处理不同设备相同名称但不同ID的情况 -> 复用本地ID，建立重映射
        final nameKey = remoteName.toLowerCase();
        if (nameLowerToRow.containsKey(nameKey)) {
          final existing = nameLowerToRow[nameKey]!;
          final existingId = existing['id'] as String;
          final decision = LWWDecisionMaker.makeDecision(
            localTimestamp: existing['last_modified'] as String?,
            remoteTimestamp: categoryData['last_modified'] as String?,
          );
          if (decision.shouldUseRemote) {
            // 仅更新可变字段（名称相同无需变更）；updateMap 的来源是本地行，字段已合规，
            // 追加的三个字段均在白名单内，无需再次过滤
            final updateMap = Map<String, dynamic>.from(existing)
              ..addAll({
                'icon_name': filteredCategoryData['icon_name'],
                'is_default': filteredCategoryData['is_default'],
                'last_modified': filteredCategoryData['last_modified'],
              });
            batch.update(
              'categories',
              updateMap,
              where: 'id = ?',
              whereArgs: [existingId],
            );
            idToRow[existingId] = updateMap;
            nameLowerToRow[nameKey] = updateMap;
            reportBuilder.addUpdatedCategory();
          } else {
            reportBuilder.addSkippedCategory();
          }
          categoryIdRemap[remoteId] = existingId;
          continue;
        }

        // 3. 新分类，直接插入
        final newCategoryLastModified =
            filteredCategoryData['last_modified']?.toString();
        if (LWWUtils.isExcessiveFutureTimestamp(newCategoryLastModified)) {
          final clampedLastModified = LWWUtils.clampFutureTimestamp(
            newCategoryLastModified,
          );
          filteredCategoryData['last_modified'] = clampedLastModified;
          categoryData['last_modified'] = clampedLastModified;
          reportBuilder.addSanitizedField();
        }
        batch.insert('categories', filteredCategoryData);
        idToRow[remoteId] = filteredCategoryData;
        nameLowerToRow[nameKey] = filteredCategoryData;
        categoryIdRemap[remoteId] = remoteId;
        reportBuilder.addInsertedCategory();
      } catch (e) {
        reportBuilder.addError('处理分类失败: $e');
      }
    }

    await batch.commit(noResult: true);
  }

  /// categories 表中本地 schema 已知的列名白名单。
  /// 导入/同步时过滤掉此列表之外的字段，防止恶意备份字段影响 SQL 结构。
  static const Set<String> _knownCategoryColumns = {
    'id',
    'name',
    'is_default',
    'icon_name',
    'last_modified',
  };

  /// quotes 表中本地 schema 已知的列名白名单。
  /// 同步/导入时未落在此白名单内的未知字段（对端版本更新引入的新列）将无损收容并合并
  /// 至 `ext_attributes` 保留列，而非丢弃或触发 SQLite 未知列错误。
  static const Set<String> _knownQuoteColumns = {
    'id',
    'content',
    'date',
    'source',
    'source_author',
    'source_work',
    'ai_analysis',
    'sentiment',
    'keywords',
    'summary',
    'category_id',
    'color_hex',
    'location',
    'latitude',
    'longitude',
    'poi_name',
    'weather',
    'temperature',
    'edit_source',
    'delta_content',
    'day_period',
    'last_modified',
    'weather_backup',
    'day_period_backup',
    'sentiment_backup',
    'favorite_count',
    'is_deleted',
    'deleted_at',
    'ext_attributes',
  };

  /// 过滤掉 categoryData 中本地 schema 不认识的字段。
  Map<String, dynamic> _filterKnownCategoryColumns(
    Map<String, dynamic> categoryData,
  ) {
    final unknown = categoryData.keys
        .where((k) => !_knownCategoryColumns.contains(k))
        .toList();
    if (unknown.isEmpty) return categoryData;
    logDebug(
      '导入时忽略 categories 中未知字段: $unknown',
      source: 'DatabaseBackupService',
    );
    return Map.fromEntries(
      categoryData.entries.where((e) => _knownCategoryColumns.contains(e.key)),
    );
  }

  /// 把一行外来笔记数据收敛到本地模型认得的值域，返回被清洗的字段个数。
  ///
  /// 导入侧原来只过滤不认识的**列**（[_filterKnownQuoteColumns]），从不看**值**。
  /// 于是外来数据里的越界值原样落库，而读和写对值域的要求并不一致，后果分两档：
  ///
  /// - `sentiment` 这种「读不查、写才查」的：笔记显示正常，一保存就被
  ///   [Quote.validationError] 拦下，变成只能看不能改的砖；
  /// - `date` / `content` 这种读就要查的：[Quote.fromJson] 直接抛异常，而
  ///   `database_query_mixin` 的反序列化没有逐行兜底，**整页笔记加载失败**。
  ///
  /// 所以洗在这里——数据进门这一次，洗完由调用方把计数报给用户（[MergeReport]
  /// 的 `sanitizedFields`）。读的时候不洗：那等于把库里的雷永远藏着。
  /// 返回「字段名 → 被替换掉的原值」，空 Map 表示这一行原样通过。
  static Map<String, Object?> _sanitizeQuoteValues(
    Map<String, dynamic> quoteData,
  ) {
    final replaced = <String, Object?>{};

    final rawSentiment = quoteData['sentiment'];
    if (rawSentiment != null) {
      final normalized = Quote.normalizeSentiment(rawSentiment);
      if (normalized != rawSentiment) {
        quoteData['sentiment'] = normalized;
        replaced['sentiment'] = rawSentiment;
      }
    }

    final rawColor = quoteData['color_hex'];
    if (rawColor != null) {
      final normalized = _normalizeColorHex(rawColor);
      if (normalized != rawColor) {
        quoteData['color_hex'] = normalized;
        replaced['color_hex'] = rawColor;
      }
    }

    final rawDate = quoteData['date']?.toString();
    if (rawDate == null || !Quote.isValidDate(rawDate)) {
      final lastModified = quoteData['last_modified']?.toString();
      quoteData['date'] =
          (lastModified != null && Quote.isValidDate(lastModified))
              ? lastModified
              : DateTime.now().toIso8601String();
      replaced['date'] = rawDate;
    }

    return replaced;
  }

  /// 把被替换掉的原值写进日志，让「清洗」这件事在导入之后还查得到。
  ///
  /// [preview] 是已经限量攒下的样本，[total] 是真实总数——两者分开，才能既报准
  /// 数量又不为此保留 O(n) 个字符串。
  ///
  /// 收敛是不可逆写入，源文件还在用户手里、同步时对端也还留着自己那份，但库内
  /// 得有个能追溯的落点。只记字段名和这三个字段的原值（都不是笔记内容），并且
  /// 限量，免得一份上万条的备份把日志刷爆。
  static void _logSanitizedValues(
    List<String> preview, {
    required int total,
    required String source,
  }) {
    if (total == 0) return;
    logWarning(
      '导入时忽略了 $total 处无法识别的字段值（非本应用产生的数据）：'
      '${_previewLine(preview, total)}',
      source: source,
    );
  }

  /// 预览行：只展示已经攒下的那几条，剩下的报数量。
  static String _previewLine(List<String> preview, int total) {
    final omitted = total - preview.length;
    final shown = preview.join('; ');
    return omitted > 0 ? '$shown …另有 $omitted 处' : shown;
  }

  /// 日志预览最多留几条。攒下的字符串数量必须有上限，否则一份很大的坏备份会把
  /// 详情本身变成内存压力。
  static const int _logPreviewLimit = 20;

  /// 把一行的清洗结果拼成可读的一条记录。
  ///
  /// 原值来自导入文件，长度和内容都不受本应用控制，所以进日志前要裁短并去掉控制
  /// 字符——否则一个超长或带换行的字段值就能把日志刷乱。
  static String? _describeSanitized(
    Object? quoteId,
    Map<String, Object?> replaced,
  ) {
    if (replaced.isEmpty) return null;
    final fields = replaced.entries
        .map((e) => '${e.key}=${_logSafeValue(e.value)}')
        .join(', ');
    return '${_logSafeValue(quoteId)}($fields)';
  }

  /// 单个外来值的日志安全形式：去控制字符 + 限长。
  static String _logSafeValue(Object? value) {
    const maxLength = 32;
    final cleaned =
        (value?.toString() ?? 'null').replaceAll(_controlChars, ' ').trim();
    return cleaned.length > maxLength
        ? '${cleaned.substring(0, maxLength)}…'
        : cleaned;
  }

  static final RegExp _controlChars = RegExp(r'[\x00-\x1F\x7F]');

  /// 收敛颜色值到 `#RRGGBB`，认不出来返回 null。
  ///
  /// 认 `RRGGBB`（缺 `#`）、`0xRRGGBB` 和 `#RGB` 缩写。**带 alpha 的 8 位一律丢弃**：
  /// `#RRGGBBAA` 和 `#AARRGGBB` 从字面上分不出来，猜错会把颜色改成另一个颜色，
  /// 比不上色更糟。
  static String? _normalizeColorHex(Object? raw) {
    var text = raw?.toString().trim() ?? '';
    if (text.isEmpty) return null;
    if (text.startsWith('0x') || text.startsWith('0X')) {
      text = text.substring(2);
    }
    if (!text.startsWith('#')) {
      text = '#$text';
    }
    if (RegExp(r'^#[0-9A-Fa-f]{3}$').hasMatch(text)) {
      text = '#${text[1]}${text[1]}${text[2]}${text[2]}${text[3]}${text[3]}';
    }
    return Quote.isValidColorHex(text) ? text : null;
  }

  /// 笔记正文为空时补一次：`content` 空字符串会让 [Quote.fromJson] 抛异常，
  /// 而那条异常会带着整页查询一起失败。能从 Delta 里捞回正文就捞，捞不回来的
  /// 交给调用方决定（当前是不导入这一条并记进报告）。
  static String _recoverContent(Map<String, dynamic> quoteData) {
    final content = quoteData['content']?.toString() ?? '';
    if (content.trim().isNotEmpty) return content;
    return DeltaBuilder.extractTextFromDelta(
      quoteData['delta_content']?.toString(),
    ).trim();
  }

  /// 提取备份或同步载荷中的 `schema_version`（兼容顶层字段与 `metadata.schema_version`）。
  static int? extractPayloadSchemaVersion(Map<String, dynamic> data) {
    int? parseVersion(Object? raw) {
      if (raw is int) return raw;
      if (raw is num) return raw.toInt();
      if (raw is String) return int.tryParse(raw.trim());
      return null;
    }

    final topLevel = parseVersion(data['schema_version']);
    if (topLevel != null && topLevel > 0) {
      return topLevel;
    }
    final metadata = data['metadata'];
    if (metadata is Map) {
      final metaSchema = parseVersion(metadata['schema_version']);
      if (metaSchema != null && metaSchema > 0) {
        return metaSchema;
      }
      final metaVersion = parseVersion(metadata['version']);
      if (metaVersion != null && metaVersion > 0) {
        return metaVersion;
      }
    }
    return null;
  }

  static void _logRemoteSchemaVersionIfNewer(Map<String, dynamic> data) {
    final remoteSchemaVersion = extractPayloadSchemaVersion(data);
    if (remoteSchemaVersion != null &&
        remoteSchemaVersion > DatabaseSchemaManager.schemaVersion) {
      logDebug(
        '检测到高版本备份/同步载荷 (schema_version=$remoteSchemaVersion > '
        '本地 v${DatabaseSchemaManager.schemaVersion})，未知扩展字段将无损收容至 ext_attributes',
        source: 'DatabaseBackupService',
      );
    }
  }

  /// 将传入 `ext_attributes` 中已晋升为本地已知列的键提升至顶层（仅当顶层缺失、为空或为默认值时），
  /// 并返回因类型转换失败而被丢弃的字段映射，供导入清洗统计记录。
  static Map<String, Object?> _promoteKnownColumnsFromExtAttributes(
    Map<String, dynamic> quoteData,
  ) {
    final rawExt = quoteData['ext_attributes'];
    if (rawExt == null) return const <String, Object?>{};

    Map<String, dynamic>? decodedExt;
    if (rawExt is Map) {
      decodedExt = rawExt.map((k, v) => MapEntry(k.toString(), v));
    } else if (rawExt is String && rawExt.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawExt);
        if (decoded is Map) {
          decodedExt = decoded.map((k, v) => MapEntry(k.toString(), v));
        }
      } catch (_) {
        return const <String, Object?>{};
      }
    }
    if (decodedExt == null || decodedExt.isEmpty) {
      return const <String, Object?>{};
    }

    var promoted = false;
    final sanitized = <String, Object?>{};
    final remaining = <String, dynamic>{};
    for (final entry in decodedExt.entries) {
      final key = entry.key;
      if (_knownQuoteColumns.contains(key) && key != 'ext_attributes') {
        if (DatabaseSchemaDefinitions.isQuoteColumnEmptyOrDefault(
          key,
          quoteData[key],
        )) {
          final coerced =
              DatabaseSchemaDefinitions.coercePromotedQuoteColumnValue(
            key,
            entry.value,
          );
          if (coerced != null) {
            quoteData[key] = coerced;
          } else if (entry.value != null) {
            sanitized[key] = '[已隐藏]';
          }
        }
        promoted = true;
      } else {
        remaining[key] = entry.value;
      }
    }

    if (promoted) {
      quoteData['ext_attributes'] =
          remaining.isEmpty ? null : Quote.encodeExtAttributesColumn(remaining);
    }
    return sanitized;
  }

  /// 清洗并打包 quoteData：已知列原样保留，未识别的未知扩展字段无损收容并合并到
  /// `ext_attributes` 列中（若提供 [existingExtAttributesRaw]，则以本地既有扩展属性为底，
  /// 再叠加上本次传入的扩展字段，确保 LWW 覆写不丢失高版本元数据）。
  Map<String, dynamic> _filterKnownQuoteColumns(
    Map<String, dynamic> quoteData, {
    Object? existingExtAttributesRaw,
  }) {
    final unknownKeys = <String>[];
    final unknownFields = <String, dynamic>{};
    final mergedExt = <String, dynamic>{};

    final existingExt = Quote.parseExtAttributesColumn(
      existingExtAttributesRaw,
    );
    if (existingExt != null) {
      mergedExt.addAll(existingExt);
    }

    final payloadExt = Quote.parseExtAttributesColumn(
      quoteData['ext_attributes'],
    );
    if (payloadExt != null) {
      mergedExt.addAll(payloadExt);
    }

    final filtered = <String, dynamic>{};
    for (final entry in quoteData.entries) {
      final key = entry.key;
      if (_knownQuoteColumns.contains(key)) {
        if (key != 'ext_attributes') {
          filtered[key] = entry.value;
        }
      } else {
        unknownKeys.add(key);
        unknownFields[key] = entry.value;
        mergedExt[key] = entry.value;
      }
    }

    if (unknownKeys.isNotEmpty) {
      logDebug(
        '导入/同步时将本地 schema 未知字段无损收容至 ext_attributes: $unknownKeys',
        source: 'DatabaseBackupService',
      );
    }

    var encodedExt = Quote.encodeExtAttributesColumn(mergedExt);
    if (encodedExt == null && mergedExt.isNotEmpty) {
      final fallbackExisting = Quote.encodeExtAttributesColumn(existingExt);
      final fallbackRemote = Quote.encodeExtAttributesColumn(<String, dynamic>{
        if (payloadExt != null) ...payloadExt,
        ...unknownFields,
      });
      final fallbackPayload = Quote.encodeExtAttributesColumn(payloadExt);
      final fallbackUnknown = Quote.encodeExtAttributesColumn(unknownFields);
      encodedExt = fallbackExisting ??
          fallbackRemote ??
          fallbackPayload ??
          fallbackUnknown;
      logWarning(
        encodedExt != null
            ? 'LWW 合并后 ext_attributes 超过 ${Quote.maxExtAttributesBytes} 字节上限，'
                '已回退保留既有的合法扩展属性 (quoteId=${_logSafeValue(quoteData['id'])})'
            : 'LWW 合并后 ext_attributes 超过 ${Quote.maxExtAttributesBytes} 字节上限，'
                '没有可保留的合法扩展属性，已丢弃 (quoteId=${_logSafeValue(quoteData['id'])})',
        source: 'DatabaseBackupService',
      );
    }

    filtered['ext_attributes'] = encodedExt;
    return filtered;
  }

  /// 合并笔记数据（LWW策略）
  Future<void> _mergeQuotes(
    Transaction txn,
    List quotes,
    MergeReportBuilder reportBuilder,
    Map<String, String> categoryIdRemap,
  ) async {
    // 预加载当前事务中有效的分类ID集合，用于过滤无效的远程标签引用，防止外键错误
    final existingCategoryIdRows = await txn.query(
      'categories',
      columns: ['id'],
    );
    final Set<String> validCategoryIds = existingCategoryIdRows
        .map((r) => r['id'] as String)
        .whereType<String>()
        .toSet();

    // ⚡ Bolt: 预加载本地笔记轻量元数据（不含 ext_attributes），避免将全表最大 64 KiB/条的扩展属性常驻内存
    final existingQuoteRows = await txn.query(
      'quotes',
      columns: ['id', 'last_modified', 'content'],
    );
    final Map<String, Map<String, dynamic>> idToQuote = {
      for (final row in existingQuoteRows)
        (row['id'] as String): Map<String, dynamic>.from(row),
    };

    // ⚡ Bolt: 预加载本地墓碑数据，避免循环中 N 次查询
    final existingTombstoneRows = await txn.query('quote_tombstones');
    final Map<String, Map<String, dynamic>> localTombstoneMap = {
      for (final row in existingTombstoneRows) (row['quote_id'] as String): row,
    };

    final batch = txn.batch();
    // 同上：只留固定长度的日志预览，总数走 reportBuilder。
    var sanitizedFieldCount = 0;
    final sanitizedPreview = <String>[];

    // 仅对实际判定为远端胜出更新的行收集待更新队列，随后按批惰性查询本地 ext_attributes。
    final pendingUpdates = <({
      String quoteId,
      Map<String, dynamic> quoteData,
      bool hasTagIdsField,
      Set<String> remappedTagIds,
    })>[];
    // 缓存本批次内已写入的 ext_attributes，正确处理同一输入载荷中重复 quoteId 的叠加合并。
    final inBatchExtAttributes = <String, Object?>{};

    void recordSanitized(Object? quoteId, Map<String, Object?> replaced) {
      if (replaced.isEmpty) return;
      reportBuilder.addSanitizedField(replaced.length);
      sanitizedFieldCount += replaced.length;
      final detail = _describeSanitized(quoteId, replaced);
      if (detail != null && sanitizedPreview.length < _logPreviewLimit) {
        sanitizedPreview.add(detail);
      }
    }

    void clampFutureFieldsAndReport(
      String quoteId,
      Map<String, dynamic> quoteData,
      Map<String, dynamic> targetData,
    ) {
      final clampNow = DateTime.now().toUtc();
      final clampedFields = <String, Object?>{};
      for (final field in const ['last_modified', 'date', 'deleted_at']) {
        final value = targetData[field]?.toString();
        if (value != null &&
            value.isNotEmpty &&
            LWWUtils.isExcessiveFutureTimestamp(value, now: clampNow)) {
          final clamped = LWWUtils.clampFutureTimestamp(
            value,
            now: clampNow,
          );
          quoteData[field] = clamped;
          targetData[field] = clamped;
          clampedFields[field] = value;
        }
      }
      recordSanitized(quoteId, clampedFields);
    }

    void syncQuoteTagsInBatch({
      required String quoteId,
      required bool inserted,
      required bool hasTagIdsField,
      required Set<String> remappedTagIds,
    }) {
      if (!(hasTagIdsField || remappedTagIds.isNotEmpty)) return;
      if (!inserted) {
        batch.delete(
          'quote_tags',
          where: 'quote_id = ?',
          whereArgs: [quoteId],
        );
      }
      if (remappedTagIds.isNotEmpty) {
        final tagIdList = remappedTagIds.toList();
        const int chunkSize = 400;
        for (int i = 0; i < tagIdList.length; i += chunkSize) {
          final end = (i + chunkSize < tagIdList.length)
              ? i + chunkSize
              : tagIdList.length;
          final chunk = tagIdList.sublist(i, end);
          if (chunk.length == 1) {
            batch.insert(
              'quote_tags',
              {
                'quote_id': quoteId,
                'tag_id': chunk.first,
              },
              conflictAlgorithm: ConflictAlgorithm.ignore,
            );
          } else {
            final valuePlaceholders = List.filled(
              chunk.length,
              '(?, ?)',
            ).join(', ');
            final args = <Object?>[];
            for (final tagId in chunk) {
              args.addAll([quoteId, tagId]);
            }
            batch.rawInsert(
              'INSERT OR IGNORE INTO quote_tags (quote_id, tag_id) VALUES $valuePlaceholders',
              args,
            );
          }
        }
      }
    }

    for (final q in quotes) {
      try {
        final quoteData = _asMap(q);
        if (quoteData == null) continue;

        // 标准化字段名
        const fieldMappings = {
          'sourceAuthor': 'source_author',
          'sourceWork': 'source_work',
          'categoryld': 'category_id',
          'categoryId': 'category_id',
          'aiAnalysis': 'ai_analysis',
          'colorHex': 'color_hex',
          'editSource': 'edit_source',
          'deltaContent': 'delta_content',
          'dayPeriod': 'day_period',
          'favoriteCount': 'favorite_count',
          'lastModified': 'last_modified',
          'isDeleted': 'is_deleted',
          'deletedAt': 'deleted_at',
          'poiName': 'poi_name',
          'extAttributes': 'ext_attributes',
        };

        for (final mapping in fieldMappings.entries) {
          if (quoteData.containsKey(mapping.key)) {
            quoteData[mapping.value] = quoteData[mapping.key];
            quoteData.remove(mapping.key);
          }
        }

        // 仅在顶层缺失决定 LWW/正文判定的关键字段且携带 ext_attributes 时才提前晋升，
        // 常规记录将 ext_attributes 晋升与重编码推迟到 LWW 胜出之后，避免对未变更记录做无效解析。
        Map<String, Object?> earlyPromotedSanitized = const <String, Object?>{};
        final needsEarlyPromotion = quoteData['ext_attributes'] != null &&
            (quoteData['date'] == null ||
                quoteData['last_modified'] == null ||
                (quoteData['content']?.toString().trim().isEmpty ?? true));
        if (needsEarlyPromotion) {
          earlyPromotedSanitized = _promoteKnownColumnsFromExtAttributes(
            quoteData,
          );
        }

        // 提取并解析 tag_ids (字符串或列表)，稍后写入 quote_tags
        final rawTagIds = quoteData['tag_ids'];
        final hasTagIdsField = rawTagIds is String || rawTagIds is List;
        List<String> parsedTagIds = [];
        if (quoteData.containsKey('tag_ids')) {
          final raw = rawTagIds;
          if (raw is String) {
            if (raw.isNotEmpty) {
              parsedTagIds =
                  StringUtils.parseCommaSeparatedString(raw).toSet().toList();
            }
          } else if (raw is List) {
            parsedTagIds = raw
                .map((e) => e.toString().trim())
                .where((e) => e.isNotEmpty)
                .toSet()
                .toList();
          }
          quoteData.remove('tag_ids'); // 不存储在 quotes 表
        }

        // 重映射 category_id （如果存在）
        void remapCategoryId(Map<String, dynamic> target) {
          final originalCategoryId = target['category_id'] as String?;
          if (originalCategoryId != null &&
              categoryIdRemap.containsKey(originalCategoryId)) {
            target['category_id'] = categoryIdRemap[originalCategoryId];
          }
        }

        remapCategoryId(quoteData);

        // 重映射标签ID并去重
        final remappedTagIds = <String>{};
        for (final tid in parsedTagIds) {
          final mapped = categoryIdRemap[tid] ?? tid; // 若未重映射则保持原ID
          if (validCategoryIds.contains(mapped)) {
            remappedTagIds.add(mapped);
          }
        }

        // 确保必要字段存在
        final quoteId = (quoteData['id'] ??= _uuid.v4()).toString();
        quoteData['id'] = quoteId;
        quoteData['content'] ??= '';
        quoteData['date'] ??= DateTime.now().toIso8601String();

        final recoveredContent = _recoverContent(quoteData);
        if (recoveredContent.isEmpty) {
          // 正文为空的行读出来就会抛异常，连累整页笔记加载失败，不能入库。
          reportBuilder.addError('跳过正文为空的笔记: ${_logSafeValue(quoteId)}');
          reportBuilder.addSkippedEmptyQuote();
          continue;
        }
        quoteData['content'] = recoveredContent;

        // 用于 LWW 比较与墓碑判定的规范化时间戳（不修改其他可选字段，直到确认胜出入库）
        final rawDateForCompare = quoteData['date']?.toString();
        final rawLastModifiedForCompare =
            quoteData['last_modified']?.toString();
        final effectiveCompareTimestamp = (rawLastModifiedForCompare != null &&
                Quote.isValidDate(rawLastModifiedForCompare))
            ? LWWUtils.normalizeTimestamp(rawLastModifiedForCompare)
            : (rawDateForCompare != null &&
                    Quote.isValidDate(rawDateForCompare))
                ? LWWUtils.normalizeTimestamp(rawDateForCompare)
                : DateTime.now().toIso8601String();

        final localTombstone = localTombstoneMap[quoteId];
        if (localTombstone != null) {
          final tombstoneAt = localTombstone['deleted_at']?.toString();
          final quoteLastModified = effectiveCompareTimestamp;

          // Defensive check: tombstone must have a valid timestamp to block import
          // If remote quote lacks last_modified, keep the tombstone decision.
          if (tombstoneAt == null || tombstoneAt.isEmpty) {
            // Invalid tombstone without timestamp - remove it and allow import
            batch.delete(
              'quote_tombstones',
              where: 'quote_id = ?',
              whereArgs: [quoteId],
            );
            localTombstoneMap.remove(quoteId);
          } else if (quoteLastModified.isEmpty) {
            // Missing remote timestamp must not revive a permanently deleted quote.
            reportBuilder.addSkippedQuote();
            continue;
          } else if (LWWUtils.isExcessiveFutureTimestamp(quoteLastModified)) {
            // Excessive future remote timestamp must not revive a permanently deleted quote.
            reportBuilder.addSkippedQuote();
            continue;
          } else if (_compareIsoTime(quoteLastModified, tombstoneAt) <= 0) {
            // Tombstone is newer or equal - skip the quote
            reportBuilder.addSkippedQuote();
            continue;
          } else {
            // Quote is newer - delete the tombstone and allow import
            batch.delete(
              'quote_tombstones',
              where: 'quote_id = ?',
              whereArgs: [quoteId],
            );
            localTombstoneMap.remove(quoteId);
          }
        }

        // ⚡ Bolt: 使用预加载的轻量 map 进行 LWW 匹配，避免全表 ext_attributes 常驻内存
        if (!idToQuote.containsKey(quoteId)) {
          final hadTopLevelCategoryId = quoteData['category_id'] != null;
          final promotedSanitized = needsEarlyPromotion
              ? earlyPromotedSanitized
              : _promoteKnownColumnsFromExtAttributes(quoteData);
          if (!needsEarlyPromotion && !hadTopLevelCategoryId) {
            remapCategoryId(quoteData);
          }
          quoteData['is_deleted'] = _parseDeletedFlag(quoteData['is_deleted']);
          _ensureDeletedAtIntegrity(quoteData);
          final replaced = <String, Object?>{
            ...promotedSanitized,
            ..._sanitizeQuoteValues(quoteData),
          };
          recordSanitized(quoteId, replaced);

          final rawLastModified = quoteData['last_modified']?.toString();
          quoteData['last_modified'] =
              (rawLastModified != null && Quote.isValidDate(rawLastModified))
                  ? LWWUtils.normalizeTimestamp(rawLastModified)
                  : quoteData['date'];

          final filteredData = _filterKnownQuoteColumns(quoteData);
          clampFutureFieldsAndReport(quoteId, quoteData, filteredData);
          batch.insert('quotes', filteredData);
          reportBuilder.addInsertedQuote(quoteId);
          syncQuoteTagsInBatch(
            quoteId: quoteId,
            inserted: true,
            hasTagIdsField: hasTagIdsField,
            remappedTagIds: remappedTagIds,
          );
          idToQuote[quoteId] = <String, dynamic>{
            'id': quoteId,
            'last_modified': filteredData['last_modified'],
            'content': filteredData['content'],
          };
          inBatchExtAttributes[quoteId] = filteredData['ext_attributes'];
        } else {
          final existingQuote = idToQuote[quoteId]!;
          final decision = LWWDecisionMaker.makeDecision(
            localTimestamp: existingQuote['last_modified'] as String?,
            remoteTimestamp: effectiveCompareTimestamp,
            localContent: existingQuote['content'] as String?,
            remoteContent: quoteData['content'] as String?,
            checkContentSimilarity: true,
          );
          if (decision.shouldUseRemote) {
            if (needsEarlyPromotion && earlyPromotedSanitized.isNotEmpty) {
              recordSanitized(quoteId, earlyPromotedSanitized);
            }
            pendingUpdates.add((
              quoteId: quoteId,
              quoteData: quoteData,
              hasTagIdsField: hasTagIdsField,
              remappedTagIds: remappedTagIds,
            ));
            // 更新轻量缓存，确保同一输入载荷内出现重复 quoteId 时按最新时间戳判定
            idToQuote[quoteId] = <String, dynamic>{
              'id': quoteId,
              'last_modified': effectiveCompareTimestamp,
              'content': quoteData['content'],
            };
          } else if (decision.hasConflict) {
            reportBuilder.addSameTimestampDiffQuote();
          } else {
            reportBuilder.addSkippedQuote();
          }
        }
      } catch (e) {
        reportBuilder.addError('处理笔记失败: $e');
      }
    }

    // 阶段 2：仅对实际判定为远端胜出更新的笔记 ID 按批惰性查询本地 ext_attributes 并执行无损合并
    if (pendingUpdates.isNotEmpty) {
      final idsToFetch = <String>{
        for (final item in pendingUpdates)
          if (!inBatchExtAttributes.containsKey(item.quoteId)) item.quoteId,
      }.toList(growable: false);

      final localExtById = <String, Object?>{...inBatchExtAttributes};
      const int chunkSize = 500;
      for (int i = 0; i < idsToFetch.length; i += chunkSize) {
        final end = (i + chunkSize < idsToFetch.length)
            ? i + chunkSize
            : idsToFetch.length;
        final idChunk = idsToFetch.sublist(i, end);
        final placeholders = List.filled(idChunk.length, '?').join(',');
        final extRows = await txn.query(
          'quotes',
          columns: ['id', 'ext_attributes'],
          where: 'id IN ($placeholders)',
          whereArgs: idChunk,
        );
        for (final row in extRows) {
          final id = row['id'] as String?;
          if (id != null) {
            localExtById[id] = row['ext_attributes'];
          }
        }
      }

      for (final item in pendingUpdates) {
        try {
          final quoteId = item.quoteId;
          final quoteData = item.quoteData;

          final hadTopLevelCategoryId = quoteData['category_id'] != null;
          final promotedSanitized = _promoteKnownColumnsFromExtAttributes(
            quoteData,
          );
          if (!hadTopLevelCategoryId) {
            final promotedCategoryId = quoteData['category_id'] as String?;
            if (promotedCategoryId != null &&
                categoryIdRemap.containsKey(promotedCategoryId)) {
              quoteData['category_id'] = categoryIdRemap[promotedCategoryId];
            }
          }
          quoteData['is_deleted'] = _parseDeletedFlag(quoteData['is_deleted']);
          _ensureDeletedAtIntegrity(quoteData);
          final replaced = <String, Object?>{
            ...promotedSanitized,
            ..._sanitizeQuoteValues(quoteData),
          };
          recordSanitized(quoteId, replaced);

          final rawLastModified = quoteData['last_modified']?.toString();
          quoteData['last_modified'] =
              (rawLastModified != null && Quote.isValidDate(rawLastModified))
                  ? LWWUtils.normalizeTimestamp(rawLastModified)
                  : quoteData['date'];

          // LWW 覆盖更新时保留本地既有的高版本 ext_attributes 并与远端未知字段无损合并
          final filteredData = _filterKnownQuoteColumns(
            quoteData,
            existingExtAttributesRaw: localExtById[quoteId],
          );
          clampFutureFieldsAndReport(quoteId, quoteData, filteredData);
          batch.update(
            'quotes',
            filteredData,
            where: 'id = ?',
            whereArgs: [quoteId],
          );
          localExtById[quoteId] = filteredData['ext_attributes'];
          reportBuilder.addUpdatedQuote(quoteId);
          syncQuoteTagsInBatch(
            quoteId: quoteId,
            inserted: false,
            hasTagIdsField: item.hasTagIdsField,
            remappedTagIds: item.remappedTagIds,
          );
        } catch (e) {
          reportBuilder.addError('处理笔记失败: $e');
        }
      }
    }

    _logSanitizedValues(
      sanitizedPreview,
      total: sanitizedFieldCount,
      source: 'BackupRestore',
    );

    await batch.commit(noResult: true);
  }

  Future<void> _applyTombstones(
    Transaction txn,
    List tombstones,
    MergeReportBuilder reportBuilder,
    Set<String> mediaCleanupCandidates,
  ) async {
    // ⚡ Bolt: 预加载本地墓碑数据，避免循环中 N 次查询
    final existingTombstoneRows = await txn.query('quote_tombstones');
    final Map<String, Map<String, dynamic>> localTombstoneMap = {
      for (final row in existingTombstoneRows) (row['quote_id'] as String): row,
    };

    // ⚡ Bolt: 提取有效的 quote_id 进行批量查询，避免 N+1
    final validQuoteIds = <String>[];
    for (final item in tombstones) {
      if (item is! Map<String, dynamic>) continue;
      final quoteId = item['quote_id']?.toString();
      final incomingDeletedAt = item['deleted_at']?.toString();
      if (quoteId != null &&
          quoteId.isNotEmpty &&
          incomingDeletedAt != null &&
          incomingDeletedAt.isNotEmpty &&
          LWWUtils.isValidTimestamp(incomingDeletedAt)) {
        validQuoteIds.add(quoteId);
      }
    }

    final Map<String, Map<String, dynamic>> existingQuotesMap = {};
    final Map<String, List<String>> existingMediaRefsMap = {};

    if (validQuoteIds.isNotEmpty) {
      final queryBatch = txn.batch();
      const int batchSize = 500;
      for (int i = 0; i < validQuoteIds.length; i += batchSize) {
        final end = (i + batchSize < validQuoteIds.length)
            ? i + batchSize
            : validQuoteIds.length;
        final batchIds = validQuoteIds.sublist(i, end);
        final placeholders = List.filled(batchIds.length, '?').join(',');

        queryBatch.query(
          'quotes',
          columns: ['id', 'last_modified', 'delta_content', 'content'],
          where: 'id IN ($placeholders)',
          whereArgs: batchIds,
        );
        queryBatch.query(
          'media_references',
          columns: ['quote_id', 'file_path'],
          where: 'quote_id IN ($placeholders)',
          whereArgs: batchIds,
        );
      }

      final queryResults = await queryBatch.commit();
      // queryResults contains results for quotes and media_references alternately
      for (int i = 0; i < queryResults.length; i += 2) {
        final quotesResult = queryResults[i] as List<Object?>;
        final refsResult = queryResults[i + 1] as List<Object?>;

        for (final rowObj in quotesResult) {
          final row = _asMap(rowObj);
          if (row == null) continue;
          final id = row['id']?.toString();
          if (id != null && id.isNotEmpty) {
            existingQuotesMap[id] = row;
          }
        }

        for (final rowObj in refsResult) {
          final row = _asMap(rowObj);
          if (row == null) continue;
          final qId = row['quote_id']?.toString();
          final fp = row['file_path']?.toString();
          if (qId != null && qId.isNotEmpty && fp != null && fp.isNotEmpty) {
            existingMediaRefsMap.putIfAbsent(qId, () => []).add(fp);
          }
        }
      }
    }

    final batch = txn.batch();

    for (final item in tombstones) {
      try {
        if (item is! Map<String, dynamic>) {
          continue;
        }

        final quoteId = item['quote_id']?.toString();
        final incomingDeletedAt = item['deleted_at']?.toString();
        if (quoteId == null ||
            quoteId.isEmpty ||
            incomingDeletedAt == null ||
            incomingDeletedAt.isEmpty ||
            !LWWUtils.isValidTimestamp(incomingDeletedAt)) {
          continue;
        }

        final normalizedIncoming = LWWUtils.normalizeTimestamp(
          incomingDeletedAt,
        );

        if (LWWUtils.isExcessiveFutureTimestamp(normalizedIncoming)) {
          continue;
        }

        final localTombstone = localTombstoneMap[quoteId];
        if (localTombstone != null) {
          final localDeletedAt = localTombstone['deleted_at']?.toString() ?? '';
          if (_compareIsoTime(localDeletedAt, normalizedIncoming) >= 0) {
            continue;
          }
        }

        final quoteRow = existingQuotesMap[quoteId];

        if (quoteRow != null) {
          final quoteDeltaContent = quoteRow['delta_content']?.toString();
          final quoteContent = quoteRow['content']?.toString() ?? '';

          final tempQuote = Quote(
            content: quoteContent,
            date: DateTime.now().toIso8601String(),
            deltaContent: quoteDeltaContent,
          );
          final extracted =
              await MediaReferenceService.extractMediaPathsFromQuote(tempQuote);
          mediaCleanupCandidates.addAll(extracted);

          final refs = existingMediaRefsMap[quoteId];
          if (refs != null) {
            mediaCleanupCandidates.addAll(refs);
          }

          final quoteLastModified = quoteRow['last_modified']?.toString();
          if (quoteLastModified == null || quoteLastModified.isEmpty) {
            batch.delete('quotes', where: 'id = ?', whereArgs: [quoteId]);
            reportBuilder.addDeletedByTombstone(quoteId);
          } else if (_compareIsoTime(normalizedIncoming, quoteLastModified) >=
              0) {
            batch.delete('quotes', where: 'id = ?', whereArgs: [quoteId]);
            reportBuilder.addDeletedByTombstone(quoteId);
          } else {
            continue;
          }
        }

        batch.insert(
            'quote_tombstones',
            {
              'quote_id': quoteId,
              'deleted_at': normalizedIncoming,
              'device_id': item['device_id']?.toString(),
            },
            conflictAlgorithm: ConflictAlgorithm.replace);

        localTombstoneMap[quoteId] = {
          'quote_id': quoteId,
          'deleted_at': normalizedIncoming,
        };
      } catch (e) {
        reportBuilder.addError('处理 tombstone 失败: $e');
      }
    }

    await batch.commit(noResult: true);
  }

  /// 保证软删除笔记的 deleted_at 元数据完整性。
  ///
  /// 若 is_deleted 为 1 且 deleted_at 为空，回填有效时间戳（遵循 COALESCE(last_modified, date, now)），
  /// 确保回收站 autoCleanupExpiredTrash 能判定过期并防止幽灵数据滞留。
  static void _ensureDeletedAtIntegrity(Map<String, dynamic> quoteData) {
    quoteData['deleted_at'] = quoteData['deleted_at']?.toString();
    if (quoteData['is_deleted'] == 1 &&
        (quoteData['deleted_at'] == null ||
            (quoteData['deleted_at'] as String).isEmpty)) {
      final lastModified = quoteData['last_modified']?.toString();
      final date = quoteData['date']?.toString();
      final candidate = (lastModified != null && lastModified.isNotEmpty)
          ? lastModified
          : (date != null && date.isNotEmpty)
              ? date
              : null;
      if (candidate != null && DateTime.tryParse(candidate) != null) {
        quoteData['deleted_at'] = candidate;
      } else {
        quoteData['deleted_at'] = DateTime.now().toUtc().toIso8601String();
      }
    }
  }

  int _parseDeletedFlag(dynamic value) {
    if (value == null) {
      return 0;
    }
    if (value is bool) {
      return value ? 1 : 0;
    }
    if (value is num) {
      return value.toInt() == 0 ? 0 : 1;
    }
    final parsed = int.tryParse(value.toString());
    if (parsed != null) {
      return parsed == 0 ? 0 : 1;
    }
    final text = value.toString().trim().toLowerCase();
    return text == 'true' ? 1 : 0;
  }

  int _compareIsoTime(String? left, String? right) {
    final leftTs = LWWUtils.normalizeTimestamp(left);
    final rightTs = LWWUtils.normalizeTimestamp(right);
    try {
      return DateTime.parse(leftTs).compareTo(DateTime.parse(rightTs));
    } on FormatException {
      // 回退到Unix纪元时间进行比较
      final leftDt = DateTime.tryParse(leftTs) ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      final rightDt = DateTime.tryParse(rightTs) ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      return leftDt.compareTo(rightDt);
    }
  }
}
