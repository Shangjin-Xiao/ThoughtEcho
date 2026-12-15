import 'dart:io';
import 'dart:convert';
import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:thoughtecho/services/ai_analysis_database_service.dart';
import 'package:thoughtecho/services/assistant_data_sync_service.dart';
import 'package:thoughtecho/services/biometric_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/sync_change_log_service.dart';
import 'package:thoughtecho/utils/backup_media_processor.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/large_file_manager.dart';
import 'package:thoughtecho/utils/zip_stream_processor.dart';
import 'package:thoughtecho/utils/app_logger.dart';
import 'package:thoughtecho/utils/path_security_utils.dart';
import 'package:thoughtecho/utils/device_memory_manager.dart';
import 'package:thoughtecho/utils/localization_resolver.dart';
import 'package:thoughtecho/models/import_cleanup_stats.dart';
import 'package:thoughtecho/models/merge_report.dart';
import 'package:thoughtecho/services/media_sync_manifest.dart';
import 'streaming_backup_processor.dart';
import 'package:meta/meta.dart';

/// 备份与恢复服务
///
/// 负责协调各个数据服务，将应用数据打包成一个.zip文件进行备份，
/// 或从备份文件中恢复数据。
class BackupService {
  final DatabaseService _databaseService;
  final SettingsService _settingsService;
  final AIAnalysisDatabaseService _aiAnalysisDbService;
  final AssistantDataSyncService? _assistantDataSyncService;

  BackupService({
    required DatabaseService databaseService,
    required SettingsService settingsService,
    required AIAnalysisDatabaseService aiAnalysisDbService,
    AssistantDataSyncService? assistantDataSyncService,
  })  : _databaseService = databaseService,
        _settingsService = settingsService,
        _aiAnalysisDbService = aiAnalysisDbService,
        _assistantDataSyncService = assistantDataSyncService;

  /// 最近一次导出中富文本媒体路径转换失败的笔记ID列表
  ///
  /// 转换失败时会退回写入原始 delta（可能含本机绝对路径），不会中止导出，
  /// 但失败信息会记录在这里并输出 warning 日志，供调用方在导出完成后提示用户。
  final List<String> _lastExportDeltaConversionFailures = <String>[];

  /// 只读访问：最近一次导出中富文本路径转换失败的笔记ID
  List<String> get lastExportDeltaConversionFailures =>
      List.unmodifiable(_lastExportDeltaConversionFailures);

  static const String _backupDataFile = 'backup_data.json';
  static const String _backupVersion = '1.2.0'; // 版本更新，因为数据结构变化
  static const int stageCollectEnd = 15;
  static const int stageNoteEnd = 35;
  static const int stageMediaEnd = 60;
  static const int stageZipEnd = 95;
  static const int _defaultMaxShardJsonBytes = 8 * 1024 * 1024;

  @visibleForTesting
  static int? maxShardJsonBytesForTesting;

  /// 读取当前三域（笔记、对话、长期记忆）单调变更水位。
  Future<ThreeDomainWatermarks> readCurrentThreeDomainWatermarks() async {
    final db = await _databaseService.ensureReadyDatabase();
    final notesSeq = await SyncChangeLogService.getCurrentNotesWatermark(db);
    final chatSeq =
        await _assistantDataSyncService?.getCurrentChatSyncWatermark() ?? 0;
    final memorySeq =
        await _assistantDataSyncService?.getCurrentMemorySyncWatermark() ?? 0;
    return ThreeDomainWatermarks(
      notesSeq: notesSeq,
      chatSeq: chatSeq,
      memorySeq: memorySeq,
    );
  }

  /// 面向局域网同步的增量/多条目分片基线导出入口。
  ///
  /// - 当 [sinceWatermarks] 非零时，仅导出水位之后的三域增量载荷与缺失媒体；
  /// - 当首次配对或水位为零且对端支持分片同步（[supportsShardedSync] == true）时，
  ///   流式生成受单分片字节预算约束的 `backup_manifest.json + backup_shard_*.json` 多条目分片 ZIP，
  ///   突破单条 JSON 32 MiB 上限；
  /// - 启用隐藏笔记生物识别保护时与 [exportAllData] 同样执行导出前鉴权。
  Future<({String filePath, ThreeDomainWatermarks watermarks, bool isDelta})>
      exportIncrementalOrShardedSyncPackage({
    required bool includeMediaFiles,
    MediaSyncManifest? receiverMediaManifest,
    ThreeDomainWatermarks? sinceWatermarks,
    bool supportsShardedSync = true,
    Function(int current, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    cancelToken?.throwIfCancelled();
    if (_settingsService.requireBiometricForHidden) {
      await _requireBiometricAuthToken();
    }

    final db = await _databaseService.ensureReadyDatabase();
    final appDir = await getApplicationDocumentsDirectory();
    final appPath = appDir.path;
    final tempDir = await getTemporaryDirectory();
    final stamp = DateTime.now().millisecondsSinceEpoch;
    final workDir = Directory(
      path.join(tempDir.path, 'localsend_sync_pkg_$stamp'),
    );
    await workDir.create(recursive: true);

    String convertDeltaIfNeeded(String rawDelta) {
      if (!includeMediaFiles || rawDelta.isEmpty) return rawDelta;
      try {
        final decoded = jsonDecode(rawDelta);
        final converted = _convertDeltaMediaPaths(decoded, appPath, true);
        return jsonEncode(converted);
      } catch (_) {
        return rawDelta;
      }
    }

    try {
      onProgress?.call(5, 100);
      final currentWatermarks = await readCurrentThreeDomainWatermarks();
      final isDeltaMode = sinceWatermarks != null && !sinceWatermarks.isZero;
      final zipPath = path.join(
        tempDir.path,
        'thoughtecho_sync_${isDeltaMode ? 'delta' : 'sharded'}_$stamp.zip',
      );
      final encoder = ZipFileEncoder();
      encoder.create(zipPath);

      try {
        if (isDeltaMode) {
          final notesDelta = await SyncChangeLogService.exportNotesDeltaSince(
            db,
            sinceWatermarks.notesSeq,
            deltaConverter: includeMediaFiles ? convertDeltaIfNeeded : null,
          );
          final chatDelta = _assistantDataSyncService != null
              ? await _assistantDataSyncService.exportChatDeltaSince(
                  sinceWatermarks.chatSeq,
                  cancelToken: cancelToken,
                )
              : null;
          final memoryDelta = _assistantDataSyncService != null
              ? await _assistantDataSyncService.exportMemoryDeltaSince(
                  sinceWatermarks.memorySeq,
                  cancelToken: cancelToken,
                )
              : null;

          final deltaPayload = <String, dynamic>{
            'version': _backupVersion,
            'schema_version': DatabaseSchemaManager.schemaVersion,
            'createdAt': DateTime.now().toUtc().toIso8601String(),
            'device_id': _settingsService.getOrCreateDeviceId(),
            'sync_mode': 'delta',
            'notes': notesDelta?.payload ??
                <String, dynamic>{
                  'categories': const <dynamic>[],
                  'quotes': const <dynamic>[],
                  'tombstones': const <dynamic>[],
                },
            if (chatDelta != null) 'chat': chatDelta.section,
            if (memoryDelta != null) 'agent_memory': memoryDelta.section,
            'settings': <String, dynamic>{
              'requireBiometricForHidden':
                  _settingsService.requireBiometricForHidden,
            },
          };

          final dataFile = File(path.join(workDir.path, _backupDataFile));
          await dataFile.writeAsString(jsonEncode(deltaPayload), flush: true);
          await encoder.addFile(dataFile, _backupDataFile);
          onProgress?.call(55, 100);
        } else {
          final maxShardBytes =
              maxShardJsonBytesForTesting ?? _defaultMaxShardJsonBytes;
          final manifestShards = <Map<String, dynamic>>[];
          var shardSeq = 0;

          // 1. 笔记域分片（使用 (date DESC, id DESC) 游标分页）
          final notesExport =
              await SyncChangeLogService.exportNotesBaselineShardJsonFiles(
            db,
            workDir,
            maxShardJsonBytes: maxShardBytes,
            deltaConverter: includeMediaFiles ? convertDeltaIfNeeded : null,
          );
          for (final rawFile in notesExport.files) {
            final entryName = 'backup_shard_$shardSeq.json';
            shardSeq++;
            await encoder.addFile(rawFile, entryName);
            manifestShards.add(<String, dynamic>{
              'domain': 'notes',
              'entry': entryName,
            });
          }
          onProgress?.call(30, 100);

          // 2. 对话域分片（头片 + 游标切分消息分片）
          if (_assistantDataSyncService != null) {
            final chatHeadFile = File(
              path.join(workDir.path, 'chat_head.json'),
            );
            final headSink = chatHeadFile.openWrite(encoding: utf8);
            try {
              headSink.write('{"chat":');
              await _assistantDataSyncService.exportChatSectionStreaming(
                headSink,
                cancelToken: cancelToken,
                includeInlineMessages: false,
              );
              headSink.write('}');
              await headSink.flush();
            } finally {
              await headSink.close();
            }
            final headEntry = 'backup_shard_$shardSeq.json';
            shardSeq++;
            await encoder.addFile(chatHeadFile, headEntry);
            manifestShards.add(<String, dynamic>{
              'domain': 'chat',
              'entry': headEntry,
            });

            final chatMsgFiles =
                await _assistantDataSyncService.exportChatMessageShardJsonFiles(
              workDir,
              maxShardJsonBytes: maxShardBytes,
              cancelToken: cancelToken,
            );
            for (final msgFile in chatMsgFiles) {
              final wrappedFile = File(
                path.join(workDir.path, 'chat_msg_wrapped_$shardSeq.json'),
              );
              final rawStr = await msgFile.readAsString();
              await wrappedFile.writeAsString('{"chat":$rawStr}', flush: true);
              final entryName = 'backup_shard_$shardSeq.json';
              shardSeq++;
              await encoder.addFile(wrappedFile, entryName);
              manifestShards.add(<String, dynamic>{
                'domain': 'chat',
                'entry': entryName,
              });
            }

            // 3. 长期记忆域（仅在开启记忆时导出）
            final encodedMemory = await _assistantDataSyncService
                .encodeMemorySectionIfEnabled(cancelToken: cancelToken);
            if (encodedMemory != null && encodedMemory.isNotEmpty) {
              final memFile = File(
                path.join(workDir.path, 'memory_shard.json'),
              );
              await memFile.writeAsString(
                '{"agent_memory":$encodedMemory}',
                flush: true,
              );
              final entryName = 'backup_shard_$shardSeq.json';
              shardSeq++;
              await encoder.addFile(memFile, entryName);
              manifestShards.add(<String, dynamic>{
                'domain': 'memory',
                'entry': entryName,
              });
            }
          }
          onProgress?.call(55, 100);

          final manifestPayload = <String, dynamic>{
            'format': 'sharded_sync_v1',
            'version': _backupVersion,
            'schema_version': DatabaseSchemaManager.schemaVersion,
            'createdAt': DateTime.now().toUtc().toIso8601String(),
            'device_id': _settingsService.getOrCreateDeviceId(),
            'shards': manifestShards,
            'settings': <String, dynamic>{
              'requireBiometricForHidden':
                  _settingsService.requireBiometricForHidden,
            },
          };
          final manifestFile = File(
            path.join(workDir.path,
                StreamingBackupProcessor.shardedManifestEntryName),
          );
          await manifestFile.writeAsString(
            jsonEncode(manifestPayload),
            flush: true,
          );
          await encoder.addFile(
            manifestFile,
            StreamingBackupProcessor.shardedManifestEntryName,
          );
        }

        // 4. 增量附加缺失媒体文件（按接收端 mediaManifest 过滤已有文件）
        if (includeMediaFiles) {
          final mediaDir = Directory(path.join(appPath, 'media'));
          if (await mediaDir.exists()) {
            await for (final entity in mediaDir.list(recursive: true)) {
              cancelToken?.throwIfCancelled();
              if (entity is! File) continue;
              final relPath = path
                  .relative(entity.path, from: appPath)
                  .replaceAll('\\', '/');
              if (receiverMediaManifest != null) {
                final fileLen = await entity.length();
                if (!receiverMediaManifest.shouldTransfer(relPath, fileLen)) {
                  continue;
                }
              }
              await encoder.addFile(entity, relPath);
            }
          }
        }
        onProgress?.call(95, 100);
      } finally {
        encoder.closeSync();
      }

      onProgress?.call(100, 100);
      return (
        filePath: zipPath,
        watermarks: currentWatermarks,
        isDelta: isDeltaMode,
      );
    } finally {
      try {
        if (await workDir.exists()) {
          await workDir.delete(recursive: true);
        }
      } catch (_) {}
    }
  }

  /// 导出所有应用数据（增强版，支持大文件安全处理）
  ///
  /// 备份包含隐藏笔记，启用身份验证保护时必须先验证，失败则不导出任何数据。
  ///
  /// [includeMediaFiles] - 是否在备份中包含媒体文件（图片等）
  /// [customPath] - 可选的自定义保存路径。如果提供，将保存到指定路径；否则创建在临时目录
  /// [onProgress] - 进度回调函数，接收 (current, total) 参数
  /// [cancelToken] - 取消令牌，支持取消操作
  /// 返回最终备份文件的路径
  Future<String> exportAllData({
    required bool includeMediaFiles,
    MediaSyncManifest? receiverMediaManifest,
    String? customPath,
    Function(int current, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    cancelToken?.throwIfCancelled();
    // 在读取或写出任何备份数据前统一验证，覆盖备份页面和局域网同步等调用方。
    if (_settingsService.requireBiometricForHidden) {
      await _requireBiometricAuthToken();
    }

    // 预先检查内存状态
    final memoryManager = DeviceMemoryManager();
    final memoryPressure = await memoryManager.getMemoryPressureLevel();

    if (memoryPressure >= 3) {
      // 临界状态
      throw Exception('内存不足，无法执行备份操作。请关闭其他应用后重试。');
    }

    return await LargeFileManager.executeWithMemoryProtection(
          () async => _performExportWithProtection(
            includeMediaFiles: includeMediaFiles,
            receiverMediaManifest: receiverMediaManifest,
            customPath: customPath,
            onProgress: onProgress,
            cancelToken: cancelToken,
          ),
          operationName: '数据备份',
          maxRetries: memoryPressure >= 2 ? 0 : 1, // 高内存压力时不重试
        ) ??
        (throw Exception('备份操作失败'));
  }

  /// 执行受保护的导出操作
  Future<String> _performExportWithProtection({
    required bool includeMediaFiles,
    MediaSyncManifest? receiverMediaManifest,
    String? customPath,
    Function(int current, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    _lastExportDeltaConversionFailures.clear();
    final tempDir = await getTemporaryDirectory();
    final backupId = DateTime.now().millisecondsSinceEpoch;
    final archivePath = customPath ??
        path.join(
          tempDir.path,
          'thoughtecho_backup_$backupId.${includeMediaFiles ? 'zip' : 'json'}',
        );

    File? jsonFile;

    try {
      cancelToken?.throwIfCancelled();

      // 1. 使用流式导出结构化数据，避免内存溢出
      logDebug('开始流式导出结构化数据...');
      onProgress?.call(5, 100);

      // 让UI有机会更新
      await Future.delayed(const Duration(milliseconds: 50));

      jsonFile = File(path.join(tempDir.path, 'backup_data_$backupId.json'));

      // 修复 P1-2：流式导出数据到JSON文件
      await _exportStructuredDataStreaming(
        jsonFile,
        includeMediaFiles,
        onProgress: (progress) {
          // JSON导出进度占总进度的30% (5% - 35%)
          final jsonProgress = (progress * 30).round();
          onProgress?.call(5 + jsonProgress, 100);
        },
        cancelToken: cancelToken,
      );

      cancelToken?.throwIfCancelled();
      onProgress?.call(stageNoteEnd, 100); // 更新进度

      if (!includeMediaFiles) {
        await LargeFileManager.copyFileInChunks(
          jsonFile.path,
          archivePath,
          onProgress: (current, total) {
            final copyProgress =
                total <= 0 ? 0 : (current / total * 60).round();
            onProgress?.call(stageNoteEnd + copyProgress, 100);
          },
          cancelToken: cancelToken,
        );

        if (!await StreamingBackupProcessor.validateBackupFile(archivePath)) {
          throw Exception('生成的备份文件验证失败');
        }

        onProgress?.call(100, 100);
        return archivePath;
      }

      // 2. 准备ZIP文件列表
      final filesToZip = <String, String>{};

      // 添加JSON文件
      filesToZip[_backupDataFile] = jsonFile.path;

      // 3. (可选) 收集媒体文件 - 使用优化的媒体处理器
      final mediaFilesMap =
          await BackupMediaProcessor.collectMediaFilesForBackup(
        includeMediaFiles: includeMediaFiles,
        receiverManifest: receiverMediaManifest,
        onProgress: (current, total) {
          // 媒体文件收集进度占总进度的25% (35% - 60%)
          final mediaProgress = (current / 100 * 25).round();
          onProgress?.call(stageNoteEnd + mediaProgress, 100);
        },
        onStatusUpdate: (status) {
          logDebug('媒体处理状态: $status');
        },
        cancelToken: cancelToken,
      );

      // 将媒体文件添加到ZIP列表
      filesToZip.addAll(mediaFilesMap);

      logDebug(
        '准备备份 ${filesToZip.length} 个文件 (包含 ${mediaFilesMap.length} 个媒体文件)',
      );

      cancelToken?.throwIfCancelled();
      onProgress?.call(stageMediaEnd, 100); // 更新进度

      // 4. 使用流式ZIP创建
      logDebug('开始创建ZIP文件，包含 ${filesToZip.length} 个文件...');

      // 让UI有机会更新
      await Future.delayed(const Duration(milliseconds: 50));

      await ZipStreamProcessor.createZipStreaming(
        archivePath,
        filesToZip,
        onProgress: (current, total) {
          // ZIP创建进度占总进度的35%
          final zipProgress = (current / total * 35).round();
          onProgress?.call(stageMediaEnd + zipProgress, 100);
        },
        cancelToken: cancelToken,
      );

      onProgress?.call(stageZipEnd, 100); // 更新进度
      logDebug('数据导出成功，路径: $archivePath');

      // 让UI有机会更新
      await Future.delayed(const Duration(milliseconds: 50));

      // 验证生成的ZIP文件
      final isValid = await ZipStreamProcessor.validateZipFile(archivePath);
      if (!isValid) {
        throw Exception('生成的备份文件验证失败');
      }

      onProgress?.call(100, 100); // 完成
      return archivePath;
    } catch (e, s) {
      // 清理可能创建的不完整文件
      try {
        final archiveFile = File(archivePath);
        if (await archiveFile.exists()) {
          await archiveFile.delete();
        }
      } catch (e) {
        logDebug('[BackupService] cleanup incomplete archive failed: $e');
      }

      if (e is CancelledException) {
        logDebug('备份操作已取消');
        rethrow;
      }

      AppLogger.e('数据导出失败', error: e, stackTrace: s, source: 'BackupService');
      rethrow;
    } finally {
      // 清理临时JSON文件
      try {
        if (jsonFile != null && await jsonFile.exists()) {
          await jsonFile.delete();
        }
      } catch (e) {
        logDebug('[BackupService] cleanup temp JSON file failed: $e');
      }
    }
  }

  /// 流式导出结构化数据到JSON文件
  Future<void> _exportStructuredDataStreaming(
    File outputFile,
    bool includeMediaFiles, {
    Function(double progress)? onProgress,
    CancelToken? cancelToken,
  }) async {
    IOSink? sink;
    try {
      await outputFile.parent.create(recursive: true);
      sink = outputFile.openWrite();

      final deviceId = _settingsService.getOrCreateDeviceId();
      final appDir = await getApplicationDocumentsDirectory();
      final appPath = appDir.path;

      // 写入JSON头部（含 schema_version 元数据标记）
      sink.write('{"version":"$_backupVersion",');
      sink.write('"schema_version":${DatabaseSchemaManager.schemaVersion},');
      sink.write('"createdAt":"${DateTime.now().toIso8601String()}",');
      sink.write('"device_id":"$deviceId",');
      sink.write('"notes":{');

      // 1. 导出分类
      logDebug('正在导出分类数据...');
      final categories = await _databaseService.getAllTagMaps(); // 假设分类数据量不大
      sink.write('"categories":${jsonEncode(categories)},');
      sink.write('"quotes":[');

      // 2. 流式导出笔记
      logDebug('正在流式导出笔记数据...');
      const int pageSize = 50;
      int offset = 0;
      int totalQuotes = 0;
      bool isFirstQuote = true;

      // 先获取总数用于进度计算
      final allQuotesCount = await _databaseService.getQuotesCount(
        excludeHiddenNotes: false,
        includeDeleted: true,
      );

      while (true) {
        cancelToken?.throwIfCancelled();

        final quotes = await _databaseService.getUserQuotes(
          offset: offset,
          limit: pageSize,
          excludeHiddenNotes: false, // 备份包含隐藏笔记
          includeDeleted: true,
        );

        if (quotes.isEmpty) break;

        for (final quote in quotes) {
          if (!isFirstQuote) {
            sink.write(',');
          }
          isFirstQuote = false;

          // 转换为JSON并处理tag_ids
          final quoteMap = quote.toJson();
          if (quote.tagIds.isNotEmpty) {
            quoteMap['tag_ids'] = quote.tagIds.join(',');
          }

          // 处理媒体路径
          if (includeMediaFiles &&
              quoteMap['delta_content'] != null &&
              quoteMap['delta_content'].toString().isNotEmpty) {
            final deltaContent = quoteMap['delta_content'] as String;
            try {
              // 暂时简单处理：如果不包含超大JSON，直接转换
              // 对于超大JSON，可能需要更复杂的流式处理，但这里先假设单个笔记Delta不会导致OOM
              // 如果确实很大，BackupService原有逻辑也是在内存中处理单个笔记的
              final deltaJson = jsonDecode(deltaContent);
              final convertedDelta = _convertDeltaMediaPaths(
                deltaJson,
                appPath,
                true,
              );
              quoteMap['delta_content'] = jsonEncode(convertedDelta);
            } catch (e) {
              // 不中止整个导出，但绝不静默：记录 warning 并累计失败笔记ID，
              // 该笔记的 delta 将以原始内容（可能含本机绝对路径）写入备份。
              final quoteId = quote.id ?? '(未知ID)';
              _lastExportDeltaConversionFailures.add(quoteId);
              AppLogger.w(
                '导出时笔记 $quoteId 富文本媒体路径转换失败，已回退写入原始delta（可能包含本机绝对路径）: $e',
                source: 'BackupService',
              );
            }
          }

          sink.write(jsonEncode(quoteMap));
        }

        totalQuotes += quotes.length;
        offset += quotes.length;

        // 报告进度 (0.0 - 0.8)
        if (allQuotesCount > 0) {
          onProgress?.call((totalQuotes / allQuotesCount) * 0.8);
        }

        // 定期刷新缓冲区
        await sink.flush();

        // 让出CPU
        await Future.delayed(const Duration(milliseconds: 1));
      }

      final tombstones = await _databaseService.getTombstonesForBackup();
      sink.write('],');
      sink.write('"tombstones":${jsonEncode(tombstones)}');

      final trashSettings = {
        'retention_days': _settingsService.trashRetentionDays,
        'last_modified': _settingsService.trashRetentionLastModified,
      };
      sink.write(',"trash_settings":${jsonEncode(trashSettings)}');
      sink.write('},');

      cancelToken?.throwIfCancelled();
      onProgress?.call(0.85);

      // 3. 导出设置
      logDebug('正在导出设置数据...');
      final settingsData = _settingsService.getAllSettingsForBackup();
      sink.write('"settings":${jsonEncode(settingsData)},');

      // 4. 流式导出AI分析数据（分页写入，避免全量加载到内存）
      logDebug('正在流式导出AI分析数据...');
      sink.write('"ai_analysis":[');
      const int aiPageSize = 20;
      int aiOffset = 0;
      bool isFirstAnalysis = true;
      while (true) {
        cancelToken?.throwIfCancelled();
        final page = await _aiAnalysisDbService.exportAnalysesPage(
          aiOffset,
          aiPageSize,
        );
        if (page.isEmpty) break;
        for (final item in page) {
          if (!isFirstAnalysis) sink.write(',');
          isFirstAnalysis = false;
          sink.write(jsonEncode(item));
        }
        await sink.flush();
        aiOffset += page.length;
        if (page.length < aiPageSize) break;
        await Future.delayed(const Duration(milliseconds: 1));
      }
      sink.write(']'); // 结束 ai_analysis 数组
      await _assistantDataSyncService?.writeSections(
        sink,
        cancelToken: cancelToken,
      );
      sink.write('}'); // 结束顶层 JSON 对象

      await sink.flush();
      onProgress?.call(1.0);

      // 导出完成后汇总富文本路径转换失败情况（不静默降级）
      if (_lastExportDeltaConversionFailures.isNotEmpty) {
        final failedIds = _lastExportDeltaConversionFailures;
        final preview =
            failedIds.take(20).join(', ') + (failedIds.length > 20 ? ' …' : '');
        AppLogger.w(
          '备份导出完成，但有 ${failedIds.length} 条笔记富文本路径转换失败，'
          '这些笔记的媒体路径在备份中仍为本机绝对路径，跨设备恢复时可能失效。'
          '失败笔记ID: $preview',
          source: 'BackupService',
        );
      }
    } finally {
      await sink?.close();
    }
  }

  Future<BiometricAuthToken> _requireBiometricAuthToken() async {
    final l10n = resolveAppLocalizations(_settingsService.localeCode);
    final token = await BiometricService().authenticateWithToken(
      localizedReason: l10n.biometricAuthReason,
    );
    if (token == null) {
      throw BiometricAuthFailedError(l10n.biometricAuthFailed);
    }
    return token;
  }

  static bool _backupEnablesBiometricForHidden(
    Map<String, dynamic> backupData,
  ) {
    final rawSettings = backupData['settings'];
    if (rawSettings is! Map) return false;
    final rawAppSettings = rawSettings['app_settings'];
    if (rawAppSettings is! Map) return false;
    return rawAppSettings['requireBiometricForHidden'] == true;
  }

  /// 计算本次恢复前的有效生物识别要求：
  /// - 本机已开启生物识别锁时无条件要求验证（硬件异常时保持失败关闭）；
  /// - 本机未开启但备份包开启生物识别锁，且本机硬件可用时，提前在任何写入前要求验证。
  Future<bool> _shouldRequireBiometricForImport(
    Map<String, dynamic> backupData,
  ) async {
    if (_settingsService.requireBiometricForHidden) {
      return true;
    }
    if (_backupEnablesBiometricForHidden(backupData)) {
      return await BiometricService().isBiometricAvailable();
    }
    return false;
  }

  /// 从备份文件导入数据（增强版，支持大文件安全处理）
  ///
  /// [filePath] - 备份文件的路径 (.zip 或旧版 .json)
  /// [clearExisting] - 是否在导入前清空现有数据
  /// [onProgress] - 进度回调函数，接收 (current, total) 参数
  /// [cancelToken] - 取消令牌，支持取消操作
  Future<MergeReport?> importData(
    String filePath, {
    bool clearExisting = true,
    bool merge = false, // 新增：是否使用LWW合并；与 clearExisting=true 互斥
    Function(int current, int total)? onProgress,
    CancelToken? cancelToken,
    String? sourceDevice,
    BiometricAuthToken? authToken,
  }) async {
    cancelToken?.throwIfCancelled();
    if (merge && clearExisting) {
      // 合并模式不允许清空现有数据
      logDebug(
        'importData 参数冲突: merge=true 与 clearExisting=true 互斥，自动将 clearExisting 设为 false',
      );
      clearExisting = false;
    }

    if (merge) {
      // 走 LWW 合并路径（无论本地合并还是局域网同步，均在 importDataWithLWWMerge 统一校验生物识别凭据）
      return await importDataWithLWWMerge(
        filePath,
        onProgress: onProgress,
        cancelToken: cancelToken,
        sourceDevice: sourceDevice,
        authToken: authToken,
      );
    } else {
      BiometricAuthToken? authToken;
      if (_settingsService.requireBiometricForHidden) {
        authToken = await _requireBiometricAuthToken();
      }
      final stats = await LargeFileManager.executeWithMemoryProtection(
        () async => _performImportWithProtection(
          filePath,
          clearExisting: clearExisting,
          onProgress: onProgress,
          cancelToken: cancelToken,
          authToken: authToken,
        ),
        operationName: '数据导入',
      );
      try {
        _databaseService.refreshAllData();
      } catch (e) {
        logWarning('导入后刷新数据库失败: $e', source: 'BackupService');
      }
      // 覆盖导入不是合并，没有 LWW 统计；但入库前清洗/跳过了什么必须报上去，
      // 否则「不静默」只停在日志里，用户不主动翻日志页就等于没说。
      return stats == null || stats.isClean
          ? null
          : MergeReport.start().copyWith(
              sanitizedFields: stats.sanitizedFields,
              skippedEmptyQuotes: stats.skippedEmptyQuotes,
              endTime: DateTime.now(),
            );
    }
  }

  /// 执行受保护的导入操作。
  Future<ImportCleanupStats> _performImportWithProtection(
    String filePath, {
    bool clearExisting = true,
    Function(int current, int total)? onProgress,
    CancelToken? cancelToken,
    BiometricAuthToken? authToken,
  }) async {
    logDebug('开始导入备份文件: $filePath');

    // 检查内存状态
    final memoryManager = DeviceMemoryManager();
    final memoryPressure = await memoryManager.getMemoryPressureLevel();

    if (memoryPressure >= 3) {
      throw Exception('内存不足，无法执行导入操作。请关闭其他应用后重试。');
    }

    // 获取备份文件信息
    onProgress?.call(5, 100);
    final backupInfo = await StreamingBackupProcessor.getBackupInfo(filePath);
    logDebug('备份文件信息: $backupInfo');

    // 验证备份文件
    if (!await StreamingBackupProcessor.validateBackupFile(filePath)) {
      throw Exception('备份文件损坏或格式不正确');
    }

    Map<String, dynamic> backupData;

    // 根据文件类型使用相应的后台处理器
    var mediaExtracted = false;
    if (backupInfo['type'] == 'json') {
      logDebug('使用后台JSON处理器...');
      backupData = await StreamingBackupProcessor.parseJsonBackupStreaming(
        filePath,
        onStatusUpdate: (status) => logDebug('JSON处理状态: $status'),
        shouldCancel: () => cancelToken?.isCancelled == true,
      );
    } else if (backupInfo['type'] == 'zip') {
      logDebug('使用后台ZIP处理器...');
      // 当入口尚未持有 authToken（例如 local=false）时，先仅解析 JSON 载荷而不落盘媒体，
      // 确保备份包开启生物识别锁的场景在任何媒体解压或数据库写入前完成唯一一次鉴权。
      final extractDuringDecode = authToken != null;
      backupData = await StreamingBackupProcessor.processZipBackupStreaming(
        filePath,
        onStatusUpdate: (status) => logDebug('ZIP处理状态: $status'),
        onProgress: extractDuringDecode
            ? (current, total) {
                final safeTotal = total <= 0 ? 1 : total;
                onProgress?.call(5 + (current / safeTotal * 50).round(), 100);
              }
            : null,
        shouldCancel: () => cancelToken?.isCancelled == true,
        extractMediaFiles: extractDuringDecode,
        validateRestoreSections: extractDuringDecode && clearExisting,
      );
      mediaExtracted = extractDuringDecode;
    } else {
      throw Exception('不支持的备份文件格式: ${backupInfo['type']}');
    }

    if (authToken == null &&
        await _shouldRequireBiometricForImport(backupData)) {
      authToken = await _requireBiometricAuthToken();
    }

    if (clearExisting) {
      AssistantDataSyncService.validateRestorePayload(
        backupData,
        requireNotesSection: true,
      );
    }

    if (backupInfo['type'] == 'zip' && !mediaExtracted) {
      await StreamingBackupProcessor.extractZipMediaStreaming(
        filePath,
        onProgress: (current, total) {
          final safeTotal = total <= 0 ? 1 : total;
          onProgress?.call(5 + (current / safeTotal * 50).round(), 100);
        },
        shouldCancel: () => cancelToken?.isCancelled == true,
      );
    }

    // 处理导入数据
    onProgress?.call(60, 100);
    final stats = await _processImportData(
      backupData,
      clearExisting,
      cancelToken,
      authToken: authToken,
    );
    onProgress?.call(100, 100);
    return stats;
  }

  /// 处理已解析的导入数据。
  Future<ImportCleanupStats> _processImportData(
    Map<String, dynamic> backupData,
    bool clearExisting,
    CancelToken? cancelToken, {
    BiometricAuthToken? authToken,
  }) async {
    logDebug('开始处理导入数据...');

    try {
      cancelToken?.throwIfCancelled();

      if (authToken == null &&
          await _shouldRequireBiometricForImport(backupData)) {
        authToken = await _requireBiometricAuthToken();
      }

      // 覆盖恢复前置非破坏性结构预检：在清空/改写任何笔记、设置、AI分析与媒体路径前，
      // 提前验证 notes、chat 与 agent_memory 容器结构，防止空 notes 跳过清库或后置校验抛错导致半途抹除。
      if (clearExisting) {
        AssistantDataSyncService.validateRestorePayload(
          backupData,
          requireNotesSection: true,
        );
      }

      // 恢复笔记数据
      Map<String, dynamic>? notesData;
      final rawNotes = backupData['notes'];
      if (rawNotes is Map &&
          (rawNotes['quotes'] is List || rawNotes['categories'] is List)) {
        notesData = Map<String, dynamic>.from(rawNotes);
        notesData['categories'] ??= <dynamic>[];
        notesData['quotes'] ??= <dynamic>[];
      } else if (backupData['quotes'] is List ||
          backupData['categories'] is List) {
        notesData = <String, dynamic>{
          'categories': backupData['categories'] ?? <dynamic>[],
          'quotes': backupData['quotes'] ?? <dynamic>[],
          if (backupData['tombstones'] is List)
            'tombstones': backupData['tombstones'],
        };
      }

      var cleanupStats = const ImportCleanupStats();
      if (notesData != null) {
        logDebug('恢复笔记数据...');

        // 检查是否包含媒体文件
        final hasMediaFiles = await _checkBackupHasMediaFiles(backupData);
        if (hasMediaFiles) {
          notesData = await _convertMediaPathsInNotesForRestore(notesData);
        }

        cleanupStats = await _databaseService.importDataFromMap(
          notesData,
          clearExisting: clearExisting,
        );
      }

      cancelToken?.throwIfCancelled();

      if (clearExisting) {
        await _aiAnalysisDbService.deleteAllAnalyses();
      }

      // 恢复设置（使用现有的方法）
      if (backupData.containsKey('settings')) {
        logDebug('恢复设置数据...');
        final rawSettings = backupData['settings'];
        if (rawSettings is Map) {
          final settingsMap = rawSettings is Map<String, dynamic>
              ? Map<String, dynamic>.from(rawSettings)
              : rawSettings.map((k, v) => MapEntry(k.toString(), v));
          // 防御性夹紧：若恢复前本机未开启生物识别锁且未签发 authToken
          // （例如前置预检时硬件不可用），禁止在恢复中途将锁状态翻转为 true，杜绝半程弹窗。
          if (!_settingsService.requireBiometricForHidden &&
              authToken == null &&
              settingsMap['app_settings'] is Map) {
            final appSettingsMap = Map<String, dynamic>.from(
              settingsMap['app_settings'] as Map,
            );
            if (appSettingsMap['requireBiometricForHidden'] == true) {
              appSettingsMap['requireBiometricForHidden'] = false;
              settingsMap['app_settings'] = appSettingsMap;
            }
          }
          await _settingsService.restoreAllSettingsFromBackup(settingsMap);
        } else if (rawSettings != null) {
          logWarning(
            '跳过非 Map 格式的 settings 备份节点 (${rawSettings.runtimeType})',
            source: 'BackupService',
          );
        }
      }

      cancelToken?.throwIfCancelled();

      // 恢复AI分析数据（使用现有的方法）
      if (backupData.containsKey('ai_analysis')) {
        logDebug('恢复AI分析数据...');
        final rawAiAnalysis = backupData['ai_analysis'];
        if (rawAiAnalysis is List) {
          await _aiAnalysisDbService.importAnalysesFromList(rawAiAnalysis);
        } else if (rawAiAnalysis != null) {
          logWarning(
            '跳过非 List 格式的 AI 分析节点 (${rawAiAnalysis.runtimeType})',
            source: 'BackupService',
          );
        }
      }

      cancelToken?.throwIfCancelled();

      // 恢复对话记录与长期记忆（旧格式备份无对应键时保持本地不动）
      if (clearExisting) {
        await _assistantDataSyncService?.restoreSections(
          backupData,
          authToken: authToken,
        );
      } else {
        await _assistantDataSyncService?.mergeSections(
          backupData,
          throwOnError: false,
        );
      }

      logDebug('导入数据处理完成');
      return cleanupStats;
    } catch (e) {
      logDebug('导入数据处理失败: $e');
      rethrow;
    } finally {
      authToken?.consume();
    }
  }

  /// 验证备份文件是否有效
  Future<bool> validateBackupFile(String filePath) async {
    try {
      final file = File(filePath);
      if (!await file.exists()) return false;

      // 验证新的 zip 格式：一次性检查 ZIP 结构与必需文件
      if (path.extension(filePath).toLowerCase() == '.zip') {
        return await ZipStreamProcessor.containsFile(
              filePath,
              _backupDataFile,
            ) ||
            await ZipStreamProcessor.containsFile(
              filePath,
              'data.json',
            );
      }

      // 验证旧的 json 格式
      if (path.extension(filePath).toLowerCase() == '.json') {
        return await _databaseService.validateBackupFile(filePath);
      }

      return false;
    } catch (e) {
      AppLogger.e('无效的备份文件', error: e, source: 'BackupService');
      return false;
    }
  }

  /// 检查备份数据是否包含媒体文件
  Future<bool> _checkBackupHasMediaFiles(
    Map<String, dynamic> backupData,
  ) async {
    // 优先：当前版本备份默认包含媒体相对路径，需要转换
    final version = backupData['version'] as String?;
    if (version == _backupVersion) {
      return true;
    }

    // 兼容旧版本：扫描 Delta 中是否存在相对媒体路径（media/ 或 media\）
    final notes = backupData['notes'];
    if (notes is! Map<String, dynamic>) {
      return false;
    }

    final quotesRaw = notes['quotes'];
    if (quotesRaw is! List) {
      return false;
    }

    for (final quote in quotesRaw) {
      if (quote is! Map) {
        continue;
      }

      final quoteMap = Map<String, dynamic>.from(quote);
      final deltaField = _resolveQuoteDeltaField(quoteMap);
      if (deltaField == null) {
        continue;
      }

      final deltaContent = quoteMap[deltaField];
      if (deltaContent is String &&
          (deltaContent.contains('media/') ||
              RegExp(r'media\\+').hasMatch(deltaContent))) {
        return true;
      }
    }

    return false;
  }

  /// 在还原时将笔记数据中的媒体文件相对路径转换为当前环境的绝对路径
  Future<Map<String, dynamic>> _convertMediaPathsInNotesForRestore(
    Map<String, dynamic> notesData,
  ) async {
    final appDir = await getApplicationDocumentsDirectory();
    final appPath = appDir.path;

    // 深拷贝数据
    final processedData = Map<String, dynamic>.from(notesData);

    if (processedData.containsKey('quotes')) {
      final quotes = List<Map<String, dynamic>>.from(processedData['quotes']);
      int successCount = 0;
      int failureCount = 0;
      int skippedCount = 0;

      for (final quote in quotes) {
        final deltaField = _resolveQuoteDeltaField(quote);
        if (deltaField == null) {
          skippedCount++;
          continue;
        }

        if (quote[deltaField] == null) {
          skippedCount++;
          continue;
        }

        final deltaContent = quote[deltaField] as String;
        try {
          final deltaJson = await LargeFileManager.processLargeJson<dynamic>(
            deltaContent,
            encode: false,
          );
          final convertedDelta = _convertDeltaMediaPaths(
            deltaJson,
            appPath,
            false,
          );
          quote[deltaField] = jsonEncode(convertedDelta);
          successCount++;
          logDebug(
            '还原笔记 ${quote['id']} 的富文本内容成功 (field: $deltaField)',
          );
        } catch (e) {
          failureCount++;
          logDebug(
            '还原笔记 ${quote['id']} 的富文本内容时出错 (field: $deltaField): $e',
          );
          // 如果处理失败，保持原内容不变
        }
      }

      logDebug(
        '媒体路径还原完成 - 成功: $successCount, 失败: $failureCount, 跳过: $skippedCount',
      );

      processedData['quotes'] = quotes;
    }

    return processedData;
  }

  @visibleForTesting
  Future<ImportCleanupStats> testProcessImportData(
    Map<String, dynamic> backupData, {
    bool clearExisting = false,
    CancelToken? cancelToken,
  }) =>
      _processImportData(backupData, clearExisting, cancelToken);

  @visibleForTesting
  static String? testResolveQuoteDeltaField(Map<String, dynamic> quote) {
    return _resolveQuoteDeltaField(quote);
  }

  static String? _resolveQuoteDeltaField(Map<String, dynamic> quote) {
    if (quote.containsKey('delta_content')) {
      return 'delta_content';
    }
    if (quote.containsKey('deltaContent')) {
      return 'deltaContent';
    }
    return null;
  }

  /// 递归处理 Delta JSON 中的媒体文件路径
  // 提取为 static 便于测试；递归转换 Delta 中的媒体路径
  static dynamic _convertDeltaMediaPaths(
    dynamic deltaJson,
    String appPath,
    bool toRelative,
  ) {
    if (deltaJson is Map) {
      final convertedMap = <String, dynamic>{};
      for (final entry in deltaJson.entries) {
        if (entry.key == 'insert' && entry.value is Map) {
          final insertMap = entry.value as Map;
          if (insertMap.containsKey('image') ||
              insertMap.containsKey('video')) {
            final convertedInsert = Map<String, dynamic>.from(insertMap);

            // 处理图片路径
            if (convertedInsert.containsKey('image')) {
              convertedInsert['image'] = _convertSingleMediaPath(
                convertedInsert['image'] as String,
                appPath,
                toRelative,
              );
            }

            // 处理视频路径
            if (convertedInsert.containsKey('video')) {
              convertedInsert['video'] = _convertSingleMediaPath(
                convertedInsert['video'] as String,
                appPath,
                toRelative,
              );
            }

            convertedMap[entry.key] = convertedInsert;
          } else if (insertMap.containsKey('custom')) {
            // 处理自定义embed (如音频)
            final customMap = insertMap['custom'] as Map?;
            if (customMap?.containsKey('audio') == true) {
              final convertedCustom = Map<String, dynamic>.from(customMap!);
              convertedCustom['audio'] = _convertSingleMediaPath(
                convertedCustom['audio'] as String,
                appPath,
                toRelative,
              );

              final convertedInsert = Map<String, dynamic>.from(insertMap);
              convertedInsert['custom'] = convertedCustom;
              convertedMap[entry.key] = convertedInsert;
            } else {
              convertedMap[entry.key] = entry.value;
            }
          } else {
            convertedMap[entry.key] = entry.value;
          }
        } else {
          convertedMap[entry.key] = _convertDeltaMediaPaths(
            entry.value,
            appPath,
            toRelative,
          );
        }
      }
      return convertedMap;
    } else if (deltaJson is List) {
      return deltaJson
          .map((item) => _convertDeltaMediaPaths(item, appPath, toRelative))
          .toList();
    } else {
      return deltaJson;
    }
  }

  /// 测试辅助：直接转换一段 Delta JSON 的媒体路径（不访问文件系统）
  /// toRelative=true 模拟备份阶段，false 模拟还原阶段。
  @visibleForTesting
  static dynamic testConvertDeltaMediaPaths(
    dynamic deltaJson, {
    required String appPath,
    required bool toRelative,
  }) {
    return _convertDeltaMediaPaths(deltaJson, appPath, toRelative);
  }

  /// 转换单个媒体文件路径 (static 便于测试)
  static String _convertSingleMediaPath(
    String originalPath,
    String appPath,
    bool toRelative,
  ) {
    try {
      if (toRelative) {
        // 备份时：绝对路径 -> 相对路径
        if (originalPath.startsWith(appPath)) {
          // 生成相对路径，并统一使用正斜杠以确保跨平台兼容
          final relativePath = path.relative(originalPath, from: appPath);
          final converted = relativePath.replaceAll(r'\', '/');
          logDebug('媒体路径转换: $originalPath -> $converted');
          return converted;
        }
        logDebug('媒体路径保持不变(非应用路径): $originalPath');
        return originalPath; // 如果不是应用内路径，保持不变
      } else {
        // 还原时：相对路径 -> 绝对路径
        if (!path.isAbsolute(originalPath)) {
          // 将路径中的正斜杠转换为当前平台的路径分隔符
          final normalizedPath = originalPath.replaceAll('/', path.separator);
          final absolutePath = path.join(appPath, normalizedPath);
          // 路径遍历防护：使用 PathSecurityUtils 深度验证
          try {
            PathSecurityUtils.validateExtractionPath(absolutePath, appPath);
          } catch (e) {
            logError('路径安全检查失败，拒绝还原: $originalPath ($e)');
            return originalPath;
          }
          logDebug('媒体路径还原: $originalPath -> $absolutePath');
          return absolutePath;
        }
        logDebug('媒体路径保持不变(已是绝对路径): $originalPath');
        return originalPath; // 如果已经是绝对路径，保持不变
      }
    } catch (e) {
      logDebug('转换媒体文件路径失败: $originalPath, 错误: $e');
      return originalPath; // 如果转换失败，返回原路径
    }
  }

  /// 使用LWW策略导入数据
  ///
  /// [filePath] - 备份文件路径
  /// [onProgress] - 进度回调
  /// [cancelToken] - 取消令牌
  /// [sourceDevice] - 源设备标识符（可选）
  /// [authToken] - 调用方在本次同步/导入流程中预先签发的单次生物识别凭据（可选）
  /// 返回 [MergeReport] 包含合并统计信息
  Future<MergeReport> importDataWithLWWMerge(
    String filePath, {
    Function(int current, int total)? onProgress,
    CancelToken? cancelToken,
    String? sourceDevice,
    BiometricAuthToken? authToken,
  }) async {
    cancelToken?.throwIfCancelled();
    var biometricAuthorized = false;
    if (_settingsService.requireBiometricForHidden) {
      if (authToken != null && authToken.consume()) {
        biometricAuthorized = true;
      } else {
        final freshToken = await _requireBiometricAuthToken();
        freshToken.consume();
        biometricAuthorized = true;
      }
    }

    try {
      final result = await LargeFileManager.executeWithMemoryProtection(
        () async => _performLWWImportWithProtection(
          filePath,
          onProgress: onProgress,
          cancelToken: cancelToken,
          sourceDevice: sourceDevice,
          authToken: authToken,
          biometricAuthorized: biometricAuthorized,
        ),
        operationName: 'LWW数据导入',
      );
      return result ??
          MergeReport.start(
            sourceDevice: sourceDevice,
          ).addError('内存保护操作返回空结果').completed();
    } on BiometricAuthFailedError {
      rethrow;
    } catch (e) {
      logError('LWW导入包装过程出错: $e', error: e, source: 'BackupService');
      return MergeReport.start(
        sourceDevice: sourceDevice,
      ).addError('导入包装过程出错: $e').completed();
    } finally {
      // 无论成功失败都尝试刷新，以确保UI更新
      try {
        _databaseService.refreshAllData();
      } catch (e) {
        logWarning('LWW导入后刷新数据库失败: $e', source: 'BackupService');
      }
    }
  }

  /// 执行受保护的LWW导入操作
  Future<MergeReport> _performLWWImportWithProtection(
    String filePath, {
    Function(int current, int total)? onProgress,
    CancelToken? cancelToken,
    String? sourceDevice,
    BiometricAuthToken? authToken,
    bool biometricAuthorized = false,
  }) async {
    logDebug('开始LWW导入备份文件: $filePath');
    cancelToken?.throwIfCancelled();

    // 检查内存状态
    final memoryManager = DeviceMemoryManager();
    final memoryPressure = await memoryManager.getMemoryPressureLevel();

    if (memoryPressure >= 3) {
      final report = MergeReport.start(sourceDevice: sourceDevice);
      return report.addError('内存不足，无法执行导入操作。请关闭其他应用后重试。').completed();
    }

    // 获取并验证备份文件
    onProgress?.call(5, 100);
    final backupInfo = await StreamingBackupProcessor.getBackupInfo(filePath);
    logDebug('备份文件信息: $backupInfo');

    if (!await StreamingBackupProcessor.validateBackupFile(filePath)) {
      final report = MergeReport.start(sourceDevice: sourceDevice);
      return report.addError('备份文件损坏或格式不正确').completed();
    }

    try {
      Map<String, dynamic> backupData;
      var mediaExtracted = false;

      // 多条目分片同步包：先校验清单并执行单次生物识别门禁，随后按 笔记 → 对话 → 记忆 固定顺序逐片独立合并
      if (backupInfo['type'] == 'zip' &&
          await StreamingBackupProcessor.isShardedZip(filePath)) {
        return await _performShardedLWWImport(
          filePath,
          onProgress: onProgress,
          cancelToken: cancelToken,
          sourceDevice: sourceDevice,
          authToken: authToken,
          biometricAuthorized: biometricAuthorized,
        );
      }

      // 根据文件类型使用相应的后台处理器
      if (backupInfo['type'] == 'json') {
        logDebug('使用后台JSON处理器...');
        backupData = await StreamingBackupProcessor.parseJsonBackupStreaming(
          filePath,
          onStatusUpdate: (status) => logDebug('JSON处理状态: $status'),
          shouldCancel: () => cancelToken?.isCancelled == true,
        );
      } else if (backupInfo['type'] == 'zip') {
        logDebug('使用后台ZIP处理器...');
        // 当入口尚未完成生物识别鉴权（例如本机未开启锁但导入包可能开启生物识别锁）时，
        // 先仅解析 JSON 载荷而不落盘媒体，待鉴权通过后再解压媒体并写入三库。
        final extractDuringDecode = biometricAuthorized;
        backupData = await StreamingBackupProcessor.processZipBackupStreaming(
          filePath,
          onStatusUpdate: (status) => logDebug('ZIP处理状态: $status'),
          onProgress: extractDuringDecode
              ? (current, total) {
                  final safeTotal = total <= 0 ? 1 : total;
                  onProgress?.call(5 + (current / safeTotal * 50).round(), 100);
                }
              : null,
          shouldCancel: () => cancelToken?.isCancelled == true,
          extractMediaFiles: extractDuringDecode,
        );
        mediaExtracted = extractDuringDecode;
      } else {
        final report = MergeReport.start(sourceDevice: sourceDevice);
        return report.addError('不支持的备份文件格式: ${backupInfo['type']}').completed();
      }

      if (!biometricAuthorized &&
          await _shouldRequireBiometricForImport(backupData)) {
        if (authToken != null && authToken.consume()) {
          biometricAuthorized = true;
        } else {
          final freshToken = await _requireBiometricAuthToken();
          freshToken.consume();
          biometricAuthorized = true;
        }
      }

      if (backupInfo['type'] == 'zip' && !mediaExtracted) {
        await StreamingBackupProcessor.extractZipMediaStreaming(
          filePath,
          onProgress: (current, total) {
            final safeTotal = total <= 0 ? 1 : total;
            onProgress?.call(5 + (current / safeTotal * 50).round(), 100);
          },
          shouldCancel: () => cancelToken?.isCancelled == true,
        );
      }

      // 处理媒体文件路径转换
      if (backupData.containsKey('notes')) {
        final hasMediaFiles = await _checkBackupHasMediaFiles(backupData);
        if (hasMediaFiles) {
          final notesData = Map<String, dynamic>.from(backupData['notes']);
          backupData['notes'] = await _convertMediaPathsInNotesForRestore(
            notesData,
          );
        }
      }

      final notesData = backupData['notes'];
      final rawTrashSettings = notesData is Map<String, dynamic>
          ? notesData['trash_settings']
          : null;
      final incomingTrashSettings =
          rawTrashSettings is Map<String, dynamic> ? rawTrashSettings : null;

      // 使用LWW策略合并数据（固定顺序：笔记 → 对话 → 记忆）
      cancelToken?.throwIfCancelled();
      onProgress?.call(60, 100);
      var report = await _databaseService.importDataWithLWWMerge(
        backupData.containsKey('notes') ? backupData['notes'] : backupData,
        sourceDevice: sourceDevice,
      );

      cancelToken?.throwIfCancelled();
      if (_assistantDataSyncService != null) {
        final assistantStats = await _assistantDataSyncService.mergeSections(
          backupData,
          throwOnError: false,
        );
        report = report.copyWith(
          assistantStats: assistantStats,
          errors: assistantStats.hasErrors
              ? <String>[...report.errors, ...assistantStats.errors]
              : report.errors,
        );
      }
      onProgress?.call(100, 100);

      // 数据库合并成功后，尝试应用设置
      // 设置应用失败不应阻止整体导入成功，仅记录警告
      if (incomingTrashSettings != null) {
        try {
          await _settingsService
              .applyIncomingTrashSettings(incomingTrashSettings);
        } catch (settingsError, settingsStackTrace) {
          logError(
            '应用回收站设置失败（数据已成功导入）: $settingsError',
            error: settingsError,
            stackTrace: settingsStackTrace,
            source: 'BackupService',
          );
          // 不添加错误到报告，因为核心数据已成功导入
        }
      }
      return report;
    } on BiometricAuthFailedError {
      rethrow;
    } catch (e) {
      logError('LWW导入过程出错: $e', error: e, source: 'BackupService');
      final report = MergeReport.start(sourceDevice: sourceDevice);
      return report.addError('导入过程出错: $e').completed();
    }
  }

  /// 执行多条目分片同步包的流式 LWW 合并。
  ///
  /// 严守单次 [BiometricAuthToken] 门禁、单次媒体解压以及「笔记 → 对话 → 长期记忆」固定合并顺序，
  /// 每个分片在后台 Isolate 独立解压校验（单片 <= 32 MiB），彻底突破总包 32 MiB 限制。
  Future<MergeReport> _performShardedLWWImport(
    String filePath, {
    Function(int current, int total)? onProgress,
    CancelToken? cancelToken,
    String? sourceDevice,
    BiometricAuthToken? authToken,
    bool biometricAuthorized = false,
  }) async {
    cancelToken?.throwIfCancelled();
    final manifest = await StreamingBackupProcessor.readShardedZipManifest(
      filePath,
    );

    if (!biometricAuthorized &&
        await _shouldRequireBiometricForImport(manifest)) {
      if (authToken != null && authToken.consume()) {
        biometricAuthorized = true;
      } else {
        final freshToken = await _requireBiometricAuthToken();
        freshToken.consume();
        biometricAuthorized = true;
      }
    }

    // 单次解压媒体文件（位于生物识别门禁之后）
    await StreamingBackupProcessor.extractZipMediaStreaming(
      filePath,
      onProgress: (current, total) {
        final safeTotal = total <= 0 ? 1 : total;
        onProgress?.call(5 + (current / safeTotal * 35).round(), 100);
      },
      shouldCancel: () => cancelToken?.isCancelled == true,
    );

    final rawShards = manifest['shards'] as List? ?? const <dynamic>[];
    final notesEntries = <String>[];
    final chatEntries = <String>[];
    final memoryEntries = <String>[];
    for (final item in rawShards) {
      if (item is! Map) continue;
      final domain = item['domain']?.toString() ?? '';
      final entry = item['entry']?.toString() ?? '';
      if (entry.isEmpty) continue;
      switch (domain) {
        case 'notes':
          notesEntries.add(entry);
          break;
        case 'chat':
          chatEntries.add(entry);
          break;
        case 'memory':
          memoryEntries.add(entry);
          break;
      }
    }

    final totalShards =
        notesEntries.length + chatEntries.length + memoryEntries.length;
    var processedShards = 0;

    final startTime = DateTime.now();
    var insertedQuotes = 0;
    var updatedQuotes = 0;
    var skippedQuotes = 0;
    var deletedQuotes = 0;
    var deletedByTombstoneQuotes = 0;
    var insertedCategories = 0;
    var updatedCategories = 0;
    var skippedCategories = 0;
    final errors = <String>[];
    final changedQuoteIds = <String>{};
    final deletedQuoteIds = <String>{};

    // 1. 笔记域分片
    for (final entry in notesEntries) {
      cancelToken?.throwIfCancelled();
      var shardMap = await StreamingBackupProcessor.decodeShardedZipEntry(
        filePath,
        entry,
      );
      if (await _checkBackupHasMediaFiles(
          <String, dynamic>{'notes': shardMap})) {
        shardMap = await _convertMediaPathsInNotesForRestore(shardMap);
      }
      final shardReport = await _databaseService.importDataWithLWWMerge(
        shardMap,
        sourceDevice: sourceDevice,
      );
      insertedQuotes += shardReport.insertedQuotes;
      updatedQuotes += shardReport.updatedQuotes;
      skippedQuotes += shardReport.skippedQuotes;
      deletedQuotes += shardReport.deletedQuotes;
      deletedByTombstoneQuotes += shardReport.deletedByTombstoneQuotes;
      insertedCategories += shardReport.insertedCategories;
      updatedCategories += shardReport.updatedCategories;
      skippedCategories += shardReport.skippedCategories;
      errors.addAll(shardReport.errors);
      changedQuoteIds.addAll(shardReport.changedQuoteIds);
      deletedQuoteIds.addAll(shardReport.deletedQuoteIds);
      processedShards++;
      onProgress?.call(
        40 +
            (processedShards / (totalShards > 0 ? totalShards : 1) * 55)
                .round(),
        100,
      );
      if (shardReport.hasErrors) {
        return MergeReport(
          insertedQuotes: insertedQuotes,
          updatedQuotes: updatedQuotes,
          skippedQuotes: skippedQuotes,
          deletedQuotes: deletedQuotes,
          deletedByTombstoneQuotes: deletedByTombstoneQuotes,
          insertedCategories: insertedCategories,
          updatedCategories: updatedCategories,
          skippedCategories: skippedCategories,
          errors: errors,
          startTime: startTime,
          endTime: DateTime.now(),
          sourceDevice: sourceDevice,
          changedQuoteIds: changedQuoteIds,
          deletedQuoteIds: deletedQuoteIds,
        );
      }
    }

    // 2. 对话域分片
    if (_assistantDataSyncService != null) {
      for (final entry in chatEntries) {
        cancelToken?.throwIfCancelled();
        final shardMap = await StreamingBackupProcessor.decodeShardedZipEntry(
          filePath,
          entry,
        );
        final stats = await _assistantDataSyncService.mergeSections(
          shardMap,
          throwOnError: false,
        );
        if (stats.hasErrors) {
          errors.addAll(stats.errors);
        }
        processedShards++;
        onProgress?.call(
          40 +
              (processedShards / (totalShards > 0 ? totalShards : 1) * 55)
                  .round(),
          100,
        );
      }

      // 3. 长期记忆域分片
      for (final entry in memoryEntries) {
        cancelToken?.throwIfCancelled();
        final shardMap = await StreamingBackupProcessor.decodeShardedZipEntry(
          filePath,
          entry,
        );
        final stats = await _assistantDataSyncService.mergeSections(
          shardMap,
          throwOnError: false,
        );
        if (stats.hasErrors) {
          errors.addAll(stats.errors);
        }
        processedShards++;
        onProgress?.call(
          40 +
              (processedShards / (totalShards > 0 ? totalShards : 1) * 55)
                  .round(),
          100,
        );
      }
    }

    onProgress?.call(100, 100);
    return MergeReport(
      insertedQuotes: insertedQuotes,
      updatedQuotes: updatedQuotes,
      skippedQuotes: skippedQuotes,
      deletedQuotes: deletedQuotes,
      deletedByTombstoneQuotes: deletedByTombstoneQuotes,
      insertedCategories: insertedCategories,
      updatedCategories: updatedCategories,
      skippedCategories: skippedCategories,
      errors: errors,
      startTime: startTime,
      endTime: DateTime.now(),
      sourceDevice: sourceDevice,
      changedQuoteIds: changedQuoteIds,
      deletedQuoteIds: deletedQuoteIds,
    );
  }
}
