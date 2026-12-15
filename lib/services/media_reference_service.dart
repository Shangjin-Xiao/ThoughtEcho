import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../models/quote_model.dart';
import '../utils/app_logger.dart';
import '../utils/media_path_resolver.dart';
import 'database_service.dart';

/// 媒体文件引用管理服务
///
/// 负责管理媒体文件的引用关系，包括：
/// - 添加和移除媒体文件引用
/// - 计算引用计数
/// - 检测和清理未关联媒体文件
/// - 提供垃圾回收机制
class MediaReferenceService {
  static const String _tableName = 'media_references';
  static Database? _database;

  /// 是否为测试显式注入的数据库句柄。注入句柄始终原样使用（即使已关闭），
  /// 以便测试能验证查询异常会向上抛出，而不是被悄悄切换到主库。
  static bool _isInjectedForTesting = false;

  /// 设置测试用的数据库实例
  @visibleForTesting
  static void setDatabaseForTesting(Database db) {
    _database = db;
    _isInjectedForTesting = true;
  }

  /// 清除测试用的数据库实例
  ///
  /// 测试在 `tearDown` 关闭数据库后必须调用，否则静态字段会继续指向已关闭的
  /// 句柄，同进程内后续用例会拿到失效连接。
  @visibleForTesting
  static void clearDatabaseForTesting() {
    _database = null;
    _isInjectedForTesting = false;
  }

  static int _countFromRows(
    List<Map<String, Object?>> rows, [
    String key = 'count',
  ]) {
    return (rows.firstOrNull?[key] as num?)?.toInt() ?? 0;
  }

  @visibleForTesting
  static int countFromRowsForTest(
    List<Map<String, Object?>> rows, [
    String key = 'count',
  ]) =>
      _countFromRows(rows, key);

  /// 获取数据库实例
  ///
  /// 不能使用同步的 `DatabaseService.database`：主库启动失败、被关闭或仍在
  /// 初始化时它会直接抛出"数据库未初始化或已关闭"。这里改用
  /// `safeDatabase`，它会等待进行中的初始化，必要时重新初始化。
  /// 缓存的句柄也只在仍处于打开状态时复用，避免拿到已关闭的旧连接。
  static Future<Database> get database async {
    final cached = _database;
    if (cached != null && (_isInjectedForTesting || cached.isOpen)) {
      return cached;
    }

    final db = await DatabaseService().safeDatabase;
    _database = db;
    return db;
  }

  /// 初始化媒体引用表
  static Future<void> initializeTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_tableName (
        id TEXT PRIMARY KEY,
        file_path TEXT NOT NULL,
        quote_id TEXT NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY (quote_id) REFERENCES quotes (id) ON DELETE CASCADE,
        UNIQUE(file_path, quote_id)
      )
    ''');

    // 创建索引以提高查询性能
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_media_references_file_path 
      ON $_tableName (file_path)
    ''');

    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_media_references_quote_id 
      ON $_tableName (quote_id)
    ''');

    logDebug('媒体引用表初始化完成');
  }

  /// 添加媒体文件引用
  static Future<bool> addReference(
    String filePath,
    String quoteId, {
    String? cachedAppPath,
  }) async {
    try {
      final db = await database;

      // 标准化文件路径
      final normalizedPath = await _normalizeFilePath(
        filePath,
        cachedAppPath: cachedAppPath,
      );

      await db.insert(
        _tableName,
        {
          'id': const Uuid().v4(),
          'file_path': normalizedPath,
          'quote_id': quoteId,
          'created_at': DateTime.now().toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.ignore, // 忽略重复引用
      );

      logDebug('添加媒体文件引用: $normalizedPath -> $quoteId');
      return true;
    } catch (e) {
      logDebug('添加媒体文件引用失败: $e');
      return false;
    }
  }

  /// 移除媒体文件引用
  static Future<bool> removeReference(
    String filePath,
    String quoteId, {
    String? cachedAppPath,
  }) async {
    try {
      final db = await database;

      // 标准化文件路径
      final normalizedPath = await _normalizeFilePath(
        filePath,
        cachedAppPath: cachedAppPath,
      );

      final candidates = _candidateStoredFilePaths(normalizedPath);
      final placeholders = List.filled(candidates.length, '?').join(', ');
      final result = await db.delete(
        _tableName,
        where: 'file_path IN ($placeholders) AND quote_id = ?',
        whereArgs: [...candidates, quoteId],
      );

      logDebug('移除媒体文件引用: $normalizedPath -> $quoteId (删除了 $result 条记录)');
      return result > 0;
    } catch (e) {
      logDebug('移除媒体文件引用失败: $e');
      return false;
    }
  }

  /// 移除笔记的所有媒体文件引用
  static Future<int> removeAllReferencesForQuote(String quoteId) async {
    try {
      final db = await database;

      final result = await db.delete(
        _tableName,
        where: 'quote_id = ?',
        whereArgs: [quoteId],
      );

      logDebug('移除笔记的所有媒体文件引用: $quoteId (删除了 $result 条记录)');
      return result;
    } catch (e) {
      logDebug('移除笔记媒体文件引用失败: $e');
      return 0;
    }
  }

  /// 获取媒体文件的引用计数
  static Future<int> getReferenceCount(
    String filePath, {
    String? cachedAppPath,
  }) async {
    try {
      final db = await database;

      // 标准化文件路径
      final normalizedPath = await _normalizeFilePath(
        filePath,
        cachedAppPath: cachedAppPath,
      );

      final candidates = _candidateStoredFilePaths(normalizedPath);
      final placeholders = List.filled(candidates.length, '?').join(', ');
      final result = await db.rawQuery(
        'SELECT COUNT(*) as count FROM $_tableName WHERE file_path IN ($placeholders)',
        candidates,
      );

      final count = _countFromRows(result);
      return count;
    } catch (e, stackTrace) {
      logError(
        '获取媒体文件引用计数失败: $filePath ($e)',
        error: e,
        stackTrace: stackTrace,
        source: 'MediaReferenceService',
      );
      rethrow;
    }
  }

  /// 统计云端媒体文件在本地的引用数。
  ///
  /// [relativeToMediaRoot] 是相对 `media/` 目录的路径（如 `images/a.jpg`），
  /// 也就是 WebDAV 上的附件路径。除按本机标准路径精确匹配外，还会兜底匹配
  /// 尾段相同的历史引用行——老版本会把其它设备的绝对路径原样写进引用表，
  /// 这类记录无法精确命中，却同样说明"本地有笔记在用这个附件"。
  ///
  /// 仅按完整尾段（`media/<子目录>/<文件名>`）匹配，不做同名兜底，
  /// 因此不会让用户已删除的附件被重新下载。
  static Future<int> getReferenceCountForMediaRelativePath(
    String relativeToMediaRoot,
  ) async {
    final posixTail = MediaPathResolver.mediaRelativeTail(
      'media/$relativeToMediaRoot',
    );
    if (posixTail == null) return 0;

    try {
      final windowsTail = posixTail.replaceAll('/', r'\');
      final db = await database;

      // 先用可命中 idx_media_references_file_path 的精确匹配。修复后的引用都是
      // 标准相对路径，绝大多数查询到此为止，不会退到下面的全表扫描。
      // 同时兼容历史数据中可能保留尾部分隔符的存储形态。
      final exact = await db.rawQuery(
        'SELECT COUNT(*) as count FROM $_tableName '
        'WHERE file_path = ? OR file_path = ? '
        'OR file_path = ? OR file_path = ?',
        [posixTail, windowsTail, '$posixTail/', '$windowsTail\\'],
      );
      final exactCount = _countFromRows(exact);
      if (exactCount > 0) return exactCount;

      // 兜底：老版本写入的外来绝对路径引用行只能按尾段匹配。这里用
      // substr 做大小写敏感的后缀相等比较——SQLite 的 LIKE 对 ASCII
      // 默认不区分大小写，会把 `.../images/A.jpg` 误算成 `images/a.jpg`
      // 的引用，而这在区分大小写的文件系统上是两个不同的文件。
      // 尾段带上前导分隔符，保证匹配的是完整路径段而非文件名片段。
      // 该比较用不上索引，因此只在精确匹配落空时才付这次扫描的代价。
      final posixSuffix = '/$posixTail';
      final windowsSuffix = '\\$windowsTail';
      final posixTrailingSuffix = '$posixSuffix/';
      final windowsTrailingSuffix = '$windowsSuffix\\';
      final fallback = await db.rawQuery(
        'SELECT COUNT(*) as count FROM $_tableName '
        'WHERE substr(file_path, -length(?)) = ? '
        'OR substr(file_path, -length(?)) = ? '
        'OR substr(file_path, -length(?)) = ? '
        'OR substr(file_path, -length(?)) = ?',
        [
          posixSuffix,
          posixSuffix,
          windowsSuffix,
          windowsSuffix,
          posixTrailingSuffix,
          posixTrailingSuffix,
          windowsTrailingSuffix,
          windowsTrailingSuffix,
        ],
      );

      return _countFromRows(fallback);
    } catch (e, stackTrace) {
      logError(
        '统计云端媒体引用计数失败: $relativeToMediaRoot ($e)',
        error: e,
        stackTrace: stackTrace,
        source: 'MediaReferenceService',
      );
      rethrow;
    }
  }

  /// 批量提取本地所有媒体引用的规范化 Posix 相对尾段集合。
  ///
  /// 通过单条 SQL 查询 (`SELECT DISTINCT file_path FROM media_references`) 加载全量路径，
  /// 并在内存中通过 [MediaPathResolver.mediaRelativeTail] 统一归一化为 Posix 相对尾段，
  /// 供 WebDAV 同步等模块进行 O(1) 复杂度的本地引用判定，避免循环逐项数据库查询及全表扫描。
  static Future<Set<String>> getAllReferencedMediaTailSet() async {
    try {
      final db = await database;
      final rows = await db.rawQuery(
        'SELECT DISTINCT file_path FROM $_tableName',
      );
      final tailSet = <String>{};
      for (final row in rows) {
        final rawPath = row['file_path'] as String?;
        if (rawPath == null || rawPath.isEmpty) continue;
        final tail = MediaPathResolver.mediaRelativeTail(rawPath);
        if (tail != null) {
          tailSet.add(tail);
        }
      }
      return tailSet;
    } catch (e, stackTrace) {
      logError(
        '批量提取所有媒体相对路径尾段失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'MediaReferenceService',
      );
      rethrow;
    }
  }

  /// 获取笔记引用的所有媒体文件
  static Future<List<String>> getReferencedFiles(String quoteId) async {
    try {
      final db = await database;

      final result = await db.query(
        _tableName,
        columns: ['file_path'],
        where: 'quote_id = ?',
        whereArgs: [quoteId],
      );

      return result.map((row) => row['file_path'] as String).toList();
    } catch (e) {
      logDebug('获取笔记引用的媒体文件失败: $e');
      return [];
    }
  }

  /// 批量获取多个笔记引用的媒体文件
  static Future<Map<String, List<String>>> getReferencedFilesBatch(
    Iterable<String> quoteIds,
  ) async {
    const int maxChunkSize = 900;
    final uniqueIds = quoteIds.where((id) => id.isNotEmpty).toSet().toList();
    if (uniqueIds.isEmpty) {
      return {};
    }

    try {
      final db = await database;
      final grouped = <String, List<String>>{};

      if (uniqueIds.length <= maxChunkSize) {
        // 没超 SQLite 参数上限就不必付 Batch 的分配和事务开销
        _collectReferencedFiles([
          await db.query(
            _tableName,
            columns: ['quote_id', 'file_path'],
            where:
                'quote_id IN (${List.filled(uniqueIds.length, '?').join(',')})',
            whereArgs: uniqueIds,
          ),
        ], grouped);
      } else {
        // 超上限必须分块。逐块 await 是 N 次数据库往返，打包成一次提交压到 1 次；
        // 未开 continueOnError 时任一块查询失败整个 batch 抛出去，不会静默少数据。
        final batch = db.batch();
        for (var start = 0; start < uniqueIds.length; start += maxChunkSize) {
          final end = math.min(start + maxChunkSize, uniqueIds.length);
          final chunk = uniqueIds.sublist(start, end);
          batch.query(
            _tableName,
            columns: ['quote_id', 'file_path'],
            where: 'quote_id IN (${List.filled(chunk.length, '?').join(',')})',
            whereArgs: chunk,
          );
        }
        _collectReferencedFiles(
          (await batch.commit(noResult: false))
              .whereType<List<Map<String, Object?>>>(),
          grouped,
        );
      }
      return grouped;
    } catch (e, stackTrace) {
      logError(
        '批量获取笔记引用的媒体文件失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'MediaReferenceService',
      );
      rethrow;
    }
  }

  /// 把若干查询结果集按 quote_id 归并进 [grouped]，缺列的行跳过。
  ///
  /// 单块和多块两条路径共用这一个归并步骤，两者的返回形状因此不可能分叉。
  static void _collectReferencedFiles(
    Iterable<Iterable<Map<String, Object?>>> resultSets,
    Map<String, List<String>> grouped,
  ) {
    for (final rows in resultSets) {
      for (final row in rows) {
        final quoteId = row['quote_id'] as String?;
        final filePath = row['file_path'] as String?;
        if (quoteId == null || filePath == null) {
          continue;
        }
        grouped.putIfAbsent(quoteId, () => <String>[]).add(filePath);
      }
    }
  }

  /// 检测未关联媒体文件（没有被任何笔记引用的文件）
  static Future<List<String>> detectOrphanFiles() async {
    try {
      final plan = await _planOrphanCleanupStreamed();
      logDebug(
        '检测到 ${plan.candidates.length} 个未关联媒体文件，待修复引用 ${plan.missingReferencePairs} 条',
      );
      return plan.candidates.map((c) => c.absolutePath).toList();
    } catch (e) {
      logDebug('检测未关联媒体文件失败: $e');
      return [];
    }
  }

  /// 清理未关联媒体文件
  static Future<int> cleanupOrphanFiles({bool dryRun = false}) async {
    try {
      final plan = await _planOrphanCleanupStreamed();

      if (plan.missingReferencePairs > 0) {
        if (dryRun) {
          logDebug('检测到 ${plan.missingReferencePairs} 条缺失的引用记录，实际执行时将自动修复');
        } else {
          final healed = await _healMissingReferences(
            plan.missingReferenceIndex,
          );
          if (healed > 0) {
            logDebug('已自动修复 $healed 条缺失的媒体引用记录');
          }
        }
      }

      if (plan.candidates.isEmpty) {
        logDebug('${dryRun ? '模拟' : '实际'}清理完成：未发现未关联媒体文件');
        return 0;
      }

      int cleanedCount = 0;

      if (dryRun) {
        for (final candidate in plan.candidates) {
          logDebug('(模拟) 将删除未关联媒体文件: ${candidate.absolutePath}');
        }
        cleanedCount = plan.candidates.length;
      } else {
        const chunkSize = 50;
        for (var i = 0; i < plan.candidates.length; i += chunkSize) {
          final chunk = plan.candidates.sublist(
            i,
            i + chunkSize > plan.candidates.length
                ? plan.candidates.length
                : i + chunkSize,
          );

          final results = await Future.wait(
            chunk.map((candidate) async {
              try {
                final file = File(candidate.absolutePath);
                if (await file.exists()) {
                  await file.delete();
                  logDebug('已删除未关联媒体文件: ${candidate.absolutePath}');
                  return true;
                }
              } catch (e) {
                logDebug('删除未关联媒体文件失败: ${candidate.absolutePath}, 错误: $e');
              }
              return false;
            }),
          );

          cleanedCount += results.where((deleted) => deleted).length;
        }
      }

      logDebug('${dryRun ? '模拟' : '实际'}清理完成，共处理 $cleanedCount 个未关联媒体文件');
      return cleanedCount;
    } catch (e) {
      logDebug('清理未关联媒体文件失败: $e');
      return 0;
    }
  }

  /// 迭代式构建清理计划，避免一次性加载所有笔记
  static Future<_CleanupPlan> _planOrphanCleanupStreamed() async {
    final storedIndex = await _fetchStoredReferenceIndex();
    final quoteIndex = await _collectQuoteReferenceIndex();
    final snapshot = ReferenceSnapshot(
      storedIndex: storedIndex,
      quoteIndex: quoteIndex,
    );
    final allMediaFiles = await _getAllMediaFiles();
    final candidates = <_OrphanCandidate>[];
    final missingReferences = <String, Map<String, Set<String>>>{};

    // 获取应用目录路径缓存
    final appDir = await getApplicationDocumentsDirectory();
    final appPath = path.normalize(appDir.path);

    for (final filePath in allMediaFiles) {
      final normalizedPath = await _normalizeFilePath(
        filePath,
        cachedAppPath: appPath,
      );
      final canonicalKey = _canonicalComparisonKey(normalizedPath);

      final storedVariants = snapshot.storedIndex[canonicalKey];
      final quoteVariants = snapshot.quoteIndex[canonicalKey];

      final hasStoredRefs = storedVariants != null &&
          storedVariants.values.any((refs) => refs.isNotEmpty);
      final hasQuoteRefs = quoteVariants != null &&
          quoteVariants.values.any((refs) => refs.isNotEmpty);

      if (hasQuoteRefs) {
        final variants = quoteVariants;
        if (!hasStoredRefs) {
          missingReferences[canonicalKey] = variants.map(
            (variantPath, ids) => MapEntry(variantPath, Set<String>.from(ids)),
          );
        }
        continue;
      }

      if (hasStoredRefs) {
        continue;
      }

      candidates.add(
        _OrphanCandidate(
          absolutePath: filePath,
          normalizedPath: normalizedPath,
          canonicalKey: canonicalKey,
        ),
      );
    }

    return _CleanupPlan(
      candidates: candidates,
      missingReferenceIndex: missingReferences,
    );
  }

  /// 提供给备份使用的引用快照（避免重复全量扫描）
  static Future<ReferenceSnapshot> buildReferenceSnapshotForBackup() async {
    return _buildReferenceSnapshot();
  }

  /// 备份/恢复使用的路径标准化（避免重复获取目录）
  static Future<String> normalizePathForBackup(
    String filePath, {
    required String appPath,
  }) async {
    try {
      if (filePath.isEmpty) {
        return filePath;
      }

      var sanitized = filePath.trim();

      if (sanitized.startsWith('file://')) {
        final uri = Uri.tryParse(sanitized);
        if (uri != null && uri.scheme == 'file') {
          sanitized = uri.toFilePath();
        }
      }

      sanitized = path.normalize(sanitized);

      if (sanitized.startsWith(appPath)) {
        return path.normalize(path.relative(sanitized, from: appPath));
      }

      return sanitized;
    } catch (_) {
      return filePath;
    }
  }

  /// 备份/恢复使用的统一比较Key
  static String canonicalKeyForBackup(String value) {
    return _canonicalComparisonKey(value);
  }

  static Future<ReferenceSnapshot> _buildReferenceSnapshot() async {
    final storedIndex = await _fetchStoredReferenceIndex();
    final quoteIndex = await _collectQuoteReferenceIndex();
    return ReferenceSnapshot(storedIndex: storedIndex, quoteIndex: quoteIndex);
  }

  static Future<Map<String, Map<String, Set<String>>>>
      _fetchStoredReferenceIndex() async {
    final db = await database;
    final rows = await db.query(_tableName, columns: ['file_path', 'quote_id']);

    final index = <String, Map<String, Set<String>>>{};

    for (final row in rows) {
      final filePath = row['file_path'] as String?;
      final quoteId = row['quote_id'] as String?;
      if (filePath == null || quoteId == null || quoteId.isEmpty) {
        continue;
      }

      final variantPath = path.normalize(filePath);
      final key = _canonicalComparisonKey(variantPath);

      final variants = index.putIfAbsent(key, () => <String, Set<String>>{});
      final quoteSet = variants.putIfAbsent(variantPath, () => <String>{});
      quoteSet.add(quoteId);
    }

    return index;
  }

  /// 流式收集引用索引，避免一次性加载全部笔记，防止内存溢出
  static Future<Map<String, Map<String, Set<String>>>>
      _collectQuoteReferenceIndex() async {
    final databaseService = DatabaseService();
    final index = <String, Map<String, Set<String>>>{};
    const int pageSize = 200;
    var offset = 0;

    // 获取应用目录路径缓存，避免循环中多次获取
    final appDir = await getApplicationDocumentsDirectory();
    final appPath = path.normalize(appDir.path);

    while (true) {
      final quotes = await databaseService.getUserQuotes(
        offset: offset,
        limit: pageSize,
        excludeHiddenNotes: false,
        includeDeleted: true,
      );
      if (quotes.isEmpty) break;

      const int chunkSize = 50;
      for (var i = 0; i < quotes.length; i++) {
        final quote = quotes[i];
        final quoteId = quote.id;
        if (quoteId == null || quoteId.isEmpty) {
          continue;
        }

        final mediaPaths = extractMediaPathsFromQuoteSync(
          quote,
          cachedAppPath: appPath,
        );

        for (final mediaPath in mediaPaths) {
          final variantPath = path.normalize(mediaPath);
          final key = _canonicalComparisonKey(variantPath);

          final variants = index.putIfAbsent(
            key,
            () => <String, Set<String>>{},
          );
          final quoteSet = variants.putIfAbsent(variantPath, () => <String>{});
          quoteSet.add(quoteId);
        }

        if ((i + 1) % chunkSize == 0) {
          // 让出事件循环，避免长时间阻塞
          await Future.delayed(Duration.zero);
        }
      }

      offset += quotes.length;
      if (quotes.length < pageSize) break;
    }

    return index;
  }

  static Future<int> _healMissingReferences(
    Map<String, Map<String, Set<String>>> missingIndex,
  ) async {
    int healed = 0;

    try {
      final db = await database;
      final batch = db.batch();

      // 获取应用目录路径缓存，避免循环中多次获取
      final appDir = await getApplicationDocumentsDirectory();
      final appPath = path.normalize(appDir.path);

      int batchCount = 0;

      // 1. 提取所有唯一的路径
      final uniquePaths = <String>{};
      for (final variants in missingIndex.values) {
        uniquePaths.addAll(variants.keys);
      }
      final pathsList = uniquePaths.toList(growable: false);

      // 2. 并发标准化所有路径
      final normalizedList = await Future.wait(
        pathsList.map((p) => _normalizeFilePath(p, cachedAppPath: appPath)),
      );
      final normalizedPathMap = Map<String, String>.fromIterables(
        pathsList,
        normalizedList,
      );

      // 3. 同步构建批处理，避免在循环中等待
      for (final variants in missingIndex.values) {
        for (final entry in variants.entries) {
          final filePath = entry.key;
          final normalizedPath = normalizedPathMap[filePath]!;

          for (final quoteId in entry.value) {
            batch.insert(
              _tableName,
              {
                'id': const Uuid().v4(),
                'file_path': normalizedPath,
                'quote_id': quoteId,
                'created_at': DateTime.now().toIso8601String(),
              },
              conflictAlgorithm: ConflictAlgorithm.ignore, // 忽略重复引用
            );
            batchCount++;
          }
        }
      }

      if (batchCount > 0) {
        await batch.commit(noResult: true);
        healed = batchCount;
        logDebug('批量修复完成，共处理 $healed 条引用');
      }
    } catch (e) {
      logDebug('批量修复媒体引用失败: $e');
    }

    return healed;
  }

  static String _canonicalComparisonKey(String value) {
    if (value.isEmpty) {
      return value;
    }

    var key = value.trim();
    key = key.replaceAll('\\', '/');

    while (key.contains('//')) {
      key = key.replaceAll('//', '/');
    }

    if (key.startsWith('./')) {
      key = key.substring(2);
    }

    return _stripTrailingSeparators(key);
  }

  /// 轻量级检查单个文件是否仍被引用（双重校验：引用表 + 笔记内容）
  /// 返回 true 表示文件已被安全删除，false 表示文件仍被引用或删除失败
  static Future<bool> quickCheckAndDeleteIfOrphan(
    String filePath, {
    String? cachedAppPath,
  }) async {
    try {
      // 获取应用目录路径缓存
      final appPath = cachedAppPath ??
          path.normalize((await getApplicationDocumentsDirectory()).path);

      final normalizedPath = await _normalizeFilePath(
        filePath,
        cachedAppPath: appPath,
      );

      // 1. 优先查引用表（高性能）
      final refCount = await getReferenceCount(
        normalizedPath,
        cachedAppPath: appPath,
      );
      if (refCount > 0) {
        return false; // 仍被引用，不删除
      }

      // 2. 二次确认：即使引用表说没有，也从笔记内容中全文搜索一次（防止引用表损坏/不同步导致的误删）
      // 注意：这步对于数据安全至关重要
      // 修复：搜索所有笔记（含回收站），避免误删仍可恢复笔记引用的媒体
      final dbService = DatabaseService();
      final quoteIdsWithFile = await dbService.searchQuoteIdsByContent(
        normalizedPath,
        includeDeleted: true,
      );

      if (quoteIdsWithFile.isNotEmpty) {
        logDebug(
          '警告：文件 $filePath 在引用表中无记录，但在 ${quoteIdsWithFile.length} 条笔记内容中发现引用。正在自动修复引用表并跳过删除。',
        );
        // 自动修复逻辑：重建引用记录
        for (final quoteId in quoteIdsWithFile) {
          if (quoteId.isNotEmpty) {
            await addReference(normalizedPath, quoteId, cachedAppPath: appPath);
          }
        }
        return false;
      }

      // 引用计数为0且内容中未搜到，执行删除
      final file = File(filePath);
      if (await file.exists()) {
        await file.delete();
        logDebug('已删除无引用文件: $filePath');
        return true;
      }

      return false;
    } catch (e) {
      logDebug('检查并删除文件失败: $filePath, 错误: $e');
      return false;
    }
  }

  /// 批量检查媒体文件是否仍被引用，并删除确认无引用的文件。
  ///
  /// 用于回收站清空、备份合并后的媒体清理，避免每个文件分别查询引用表和全文搜索。
  static Future<int> quickCheckAndDeleteOrphans(
    Iterable<String> filePaths, {
    String? cachedAppPath,
  }) async {
    final uniquePaths = filePaths
        .where((filePath) => filePath.trim().isNotEmpty)
        .toSet()
        .toList(growable: false);
    if (uniquePaths.isEmpty) return 0;

    try {
      final appPath = cachedAppPath ??
          path.normalize((await getApplicationDocumentsDirectory()).path);

      final candidatesByKey = <String, _OrphanCandidate>{};
      for (final filePath in uniquePaths) {
        final ownedPath = await _resolveOwnedMediaPath(filePath, appPath);
        if (ownedPath == null) continue;
        final normalizedPath = await _normalizeFilePath(
          ownedPath,
          cachedAppPath: appPath,
        );
        final canonicalKey = _canonicalComparisonKey(normalizedPath);
        candidatesByKey.putIfAbsent(
          canonicalKey,
          () => _OrphanCandidate(
            absolutePath: ownedPath,
            normalizedPath: normalizedPath,
            canonicalKey: canonicalKey,
          ),
        );
      }

      final candidates = candidatesByKey.values.toList(growable: false);
      if (candidates.isEmpty) return 0;
      final db = await database;
      final storedKeys = await _fetchStoredReferenceKeysForCandidates(
        db,
        candidates,
      );
      final candidatesWithoutStoredRefs = candidates
          .where((candidate) => !storedKeys.contains(candidate.canonicalKey))
          .toList(growable: false);

      final quoteRefs = await _findQuoteReferencesForCandidates(
        db,
        candidatesWithoutStoredRefs,
      );
      if (quoteRefs.isNotEmpty) {
        final healed = await _healMissingReferences(quoteRefs);
        if (healed > 0) {
          logDebug('已自动修复 $healed 条缺失的媒体引用记录');
        }
      }

      var deletedCount = 0;
      final orphanCandidates = candidates
          .where(
            (candidate) =>
                !storedKeys.contains(candidate.canonicalKey) &&
                !quoteRefs.containsKey(candidate.canonicalKey),
          )
          .toList(growable: false);

      const chunkSize = 50;
      for (var i = 0; i < orphanCandidates.length; i += chunkSize) {
        final chunk = orphanCandidates.sublist(
          i,
          i + chunkSize > orphanCandidates.length
              ? orphanCandidates.length
              : i + chunkSize,
        );

        final results = await Future.wait(
          chunk.map((candidate) async {
            try {
              // Recheck ownership after the asynchronous reference queries.
              final ownedPath = await _resolveOwnedMediaPath(
                candidate.absolutePath,
                appPath,
              );
              if (ownedPath == null) return false;
              final file = File(ownedPath);
              if (await file.exists()) {
                await file.delete();
                logDebug('已删除无引用文件: ${candidate.absolutePath}');
                return true;
              }
            } catch (e) {
              logDebug('删除无引用文件失败: ${candidate.absolutePath}, 错误: $e');
            }
            return false;
          }),
        );

        deletedCount += results.where((deleted) => deleted).length;
      }

      return deletedCount;
    } catch (e) {
      logDebug('批量检查并删除文件失败: $e');
      return 0;
    }
  }

  /// Attachment paths authorize deletion only inside the dedicated media tree.
  /// Resolve the app root to allow platform aliases, but reject links below it.
  static Future<String?> _resolveOwnedMediaPath(
    String filePath,
    String appPath,
  ) async {
    try {
      var localPath = filePath.trim();
      if (localPath.startsWith('file://')) {
        localPath = Uri.parse(localPath).toFilePath();
      }
      final appRoot = path.normalize(path.absolute(appPath));
      final absolutePath = path.normalize(
        path.isAbsolute(localPath) ? localPath : path.join(appRoot, localPath),
      );
      if (!path.isWithin(path.join(appRoot, 'media'), absolutePath)) {
        return null;
      }

      final canonicalAppRoot = await Directory(appRoot).resolveSymbolicLinks();
      final canonicalFile = await File(absolutePath).resolveSymbolicLinks();
      final expectedPath = path.join(
        canonicalAppRoot,
        path.relative(absolutePath, from: appRoot),
      );
      if (!path.equals(canonicalFile, expectedPath)) return null;
      return absolutePath;
    } catch (_) {
      // Missing files and paths that cannot be resolved are never disposable.
      return null;
    }
  }

  static Future<Set<String>> _fetchStoredReferenceKeysForCandidates(
    Database db,
    List<_OrphanCandidate> candidates,
  ) async {
    const maxChunkSize = 900;
    final keys = <String>{};
    final lookupPaths = candidates
        .expand(
          (candidate) => <String>{
            ..._candidateStoredFilePaths(candidate.normalizedPath),
            ..._candidateStoredFilePaths(candidate.canonicalKey),
          },
        )
        .toList(growable: false);
    for (var start = 0; start < lookupPaths.length; start += maxChunkSize) {
      final end = math.min(start + maxChunkSize, lookupPaths.length);
      final chunk = lookupPaths.sublist(start, end);
      final placeholders = List.filled(chunk.length, '?').join(',');
      final rows = await db.query(
        _tableName,
        columns: ['file_path'],
        where: 'file_path IN ($placeholders)',
        whereArgs: chunk,
      );
      for (final row in rows) {
        final filePath = row['file_path'] as String?;
        if (filePath != null && filePath.isNotEmpty) {
          keys.add(_canonicalComparisonKey(filePath));
        }
      }
    }
    return keys;
  }

  static Future<Map<String, Map<String, Set<String>>>>
      _findQuoteReferencesForCandidates(
    Database db,
    List<_OrphanCandidate> candidates,
  ) async {
    const maxChunkSize = 50;
    final references = <String, Map<String, Set<String>>>{};
    if (candidates.isEmpty) return references;

    for (var start = 0; start < candidates.length; start += maxChunkSize) {
      final end = math.min(start + maxChunkSize, candidates.length);
      final chunk = candidates.sublist(start, end);
      final args = <Object?>[];
      final conditions = <String>[];
      for (final candidate in chunk) {
        for (final searchTerm in _contentSearchTermsForCandidate(candidate)) {
          conditions.add('(content LIKE ? OR delta_content LIKE ?)');
          args.add('%$searchTerm%');
          args.add('%$searchTerm%');
        }
      }

      final whereClause = conditions.join(' OR ');
      final rows = await db.rawQuery(
        'SELECT id, content, delta_content FROM quotes WHERE $whereClause',
        args,
      );

      for (final row in rows) {
        final quoteId = row['id'] as String?;
        if (quoteId == null || quoteId.isEmpty) continue;

        final content = row['content']?.toString() ?? '';
        final deltaContent = row['delta_content']?.toString() ?? '';
        for (final candidate in chunk) {
          final searchTerms = _contentSearchTermsForCandidate(candidate);
          if (searchTerms.any(
            (term) => content.contains(term) || deltaContent.contains(term),
          )) {
            final variants = references.putIfAbsent(
              candidate.canonicalKey,
              () => <String, Set<String>>{},
            );
            variants
                .putIfAbsent(candidate.normalizedPath, () => <String>{})
                .add(quoteId);
          }
        }
      }
    }

    return references;
  }

  static Set<String> _contentSearchTermsForCandidate(
    _OrphanCandidate candidate,
  ) {
    final terms = <String>{
      candidate.normalizedPath,
      candidate.canonicalKey,
      candidate.absolutePath,
    };

    final uri = Uri.file(candidate.absolutePath).toString();
    terms.add(uri);

    return terms.where((term) => term.isNotEmpty).toSet();
  }

  /// 安全检查并清理单个媒体文件（使用快照机制，避免误删）
  /// 返回 true 表示文件已被安全删除，false 表示文件仍被引用或删除失败
  static Future<bool> safeCheckAndDeleteOrphan(
    String filePath, {
    String? cachedAppPath,
  }) async {
    try {
      // 获取应用目录路径缓存
      final appPath = cachedAppPath ??
          path.normalize((await getApplicationDocumentsDirectory()).path);

      final snapshot = await _buildReferenceSnapshot();
      final normalizedPath = await _normalizeFilePath(
        filePath,
        cachedAppPath: appPath,
      );
      final canonicalKey = _canonicalComparisonKey(normalizedPath);

      final storedVariants = snapshot.storedIndex[canonicalKey];
      final quoteVariants = snapshot.quoteIndex[canonicalKey];

      final hasStoredRefs = storedVariants != null &&
          storedVariants.values.any((refs) => refs.isNotEmpty);
      final hasQuoteRefs = quoteVariants != null &&
          quoteVariants.values.any((refs) => refs.isNotEmpty);

      // 如果在笔记内容中找到引用，先尝试修复缺失的引用记录
      if (hasQuoteRefs) {
        final variants = quoteVariants;
        if (!hasStoredRefs) {
          logDebug('检测到文件 $filePath 在笔记中有引用但缺失引用记录，尝试修复...');
          for (final entry in variants.entries) {
            final variantPath = entry.key;
            for (final quoteId in entry.value) {
              await addReference(variantPath, quoteId, cachedAppPath: appPath);
            }
          }
          logDebug('已修复文件 $filePath 的引用记录');
        }
        // 文件仍被引用，不删除
        return false;
      }

      // 如果在引用表中有记录，不删除
      if (hasStoredRefs) {
        return false;
      }

      // 确认是未关联媒体文件，执行删除
      final file = File(filePath);
      if (await file.exists()) {
        await file.delete();
        logDebug('安全删除未关联媒体文件: $filePath');
        return true;
      }

      return false;
    } catch (e) {
      logDebug('安全检查并删除文件失败: $filePath, 错误: $e');
      return false;
    }
  }

  /// 从笔记内容中同步提取媒体文件路径（需传入已缓存的应用根目录）
  static List<String> extractMediaPathsFromQuoteSync(
    Quote quote, {
    required String cachedAppPath,
  }) {
    final mediaPaths = <String>[];

    try {
      // 如果有富文本内容，从Delta中提取
      if (quote.deltaContent != null && quote.deltaContent!.isNotEmpty) {
        final deltaJson = jsonDecode(quote.deltaContent!);
        if (deltaJson is List) {
          for (final op in deltaJson) {
            if (op is Map && op.containsKey('insert')) {
              final insert = op['insert'];
              if (insert is Map) {
                // 检查图片
                if (insert.containsKey('image')) {
                  final imagePath = insert['image'] as String?;
                  if (imagePath != null) {
                    final normalizedPath = normalizeFilePathSync(
                      imagePath,
                      cachedAppPath: cachedAppPath,
                    );
                    mediaPaths.add(normalizedPath);
                  }
                }

                // 检查视频
                if (insert.containsKey('video')) {
                  final videoPath = insert['video'] as String?;
                  if (videoPath != null) {
                    final normalizedPath = normalizeFilePathSync(
                      videoPath,
                      cachedAppPath: cachedAppPath,
                    );
                    mediaPaths.add(normalizedPath);
                  }
                }

                // 检查自定义嵌入（如音频）
                if (insert.containsKey('custom')) {
                  final custom = insert['custom'];
                  if (custom is Map && custom.containsKey('audio')) {
                    final audioPath = custom['audio'] as String?;
                    if (audioPath != null) {
                      final normalizedPath = normalizeFilePathSync(
                        audioPath,
                        cachedAppPath: cachedAppPath,
                      );
                      mediaPaths.add(normalizedPath);
                    }
                  }
                }
              }
            }
          }
        }
      }
    } catch (e) {
      logDebug('从笔记内容提取媒体文件路径失败: $e');
    }

    return mediaPaths.toSet().toList(); // 去重
  }

  /// 从笔记内容中提取媒体文件路径
  static Future<List<String>> extractMediaPathsFromQuote(
    Quote quote, {
    String? cachedAppPath,
  }) async {
    final deltaContent = quote.deltaContent;
    if (deltaContent == null || deltaContent.isEmpty) {
      return const [];
    }

    String appPath = cachedAppPath ?? '';
    if (appPath.isEmpty) {
      try {
        appPath = path.normalize(
          (await getApplicationDocumentsDirectory()).path,
        );
      } catch (e) {
        logDebug('获取应用文档目录失败: $e');
        appPath = '';
      }
    }

    return extractMediaPathsFromQuoteSync(quote, cachedAppPath: appPath);
  }

  /// 同步笔记的媒体文件引用
  static Future<bool> syncQuoteMediaReferences(
    Quote quote, {
    String? cachedAppPath,
  }) async {
    try {
      final quoteId = quote.id;
      if (quoteId == null) {
        logDebug('笔记ID为空，跳过媒体引用同步');
        return false;
      }

      // 获取应用目录路径缓存，避免循环中多次获取
      final appPath = cachedAppPath ??
          path.normalize((await getApplicationDocumentsDirectory()).path);

      // 先移除该笔记的所有现有引用
      await removeAllReferencesForQuote(quoteId);

      // 从笔记内容中提取媒体文件路径
      final mediaPaths = extractMediaPathsFromQuoteSync(
        quote,
        cachedAppPath: appPath,
      );

      // 添加新的引用
      final db = await database;
      final batch = db.batch();
      for (final mediaPath in mediaPaths) {
        final normalizedPath = await _normalizeFilePath(
          mediaPath,
          cachedAppPath: appPath,
        );
        batch.insert(
            _tableName,
            {
              'id': const Uuid().v4(),
              'file_path': normalizedPath,
              'quote_id': quoteId,
              'created_at': DateTime.now().toIso8601String(),
            },
            conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      if (mediaPaths.isNotEmpty) {
        await batch.commit(noResult: true);
      }

      logDebug('同步笔记媒体文件引用完成: $quoteId, 共 ${mediaPaths.length} 个文件');
      return true;
    } catch (e) {
      logDebug('同步笔记媒体文件引用失败: $e');
      return false;
    }
  }

  /// 同步笔记的媒体文件引用（事务内版本）
  static Future<bool> syncQuoteMediaReferencesWithTransaction(
    DatabaseExecutor txn,
    Quote quote, {
    String? cachedAppPath,
  }) async {
    try {
      final quoteId = quote.id;
      if (quoteId == null) {
        logDebug('笔记ID为空，跳过媒体引用同步');
        return false;
      }

      // 获取应用目录路径缓存，避免循环中多次获取
      final appPath = cachedAppPath ??
          path.normalize((await getApplicationDocumentsDirectory()).path);

      // 先移除该笔记的所有现有引用
      await txn.delete(_tableName, where: 'quote_id = ?', whereArgs: [quoteId]);

      // 从笔记内容中提取媒体文件路径
      final mediaPaths = extractMediaPathsFromQuoteSync(
        quote,
        cachedAppPath: appPath,
      );

      // 添加新的引用
      final batch = txn.batch();
      for (final mediaPath in mediaPaths) {
        final normalizedPath = await _normalizeFilePath(
          mediaPath,
          cachedAppPath: appPath,
        );
        batch.insert(
            _tableName,
            {
              'id': const Uuid().v4(),
              'file_path': normalizedPath,
              'quote_id': quoteId,
              'created_at': DateTime.now().toIso8601String(),
            },
            conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      if (mediaPaths.isNotEmpty) {
        await batch.commit(noResult: true);
      }

      logDebug('同步笔记媒体文件引用完成: $quoteId, 共 ${mediaPaths.length} 个文件');
      return true;
    } catch (e) {
      logDebug('同步笔记媒体文件引用失败: $e');
      return false;
    }
  }

  /// 获取所有媒体文件路径
  static Future<List<String>> _getAllMediaFiles() async {
    final mediaFiles = <String>[];

    try {
      final appDir = await getApplicationDocumentsDirectory();
      final mediaDir = Directory(path.join(appDir.path, 'media'));

      if (!await mediaDir.exists()) {
        return mediaFiles;
      }

      await for (final entity in mediaDir.list(recursive: true)) {
        if (entity is File) {
          mediaFiles.add(entity.path);
        }
      }
    } catch (e) {
      logDebug('获取所有媒体文件失败: $e');
    }

    return mediaFiles;
  }

  static List<String> _candidateStoredFilePaths(String normalizedPath) {
    if (normalizedPath.isEmpty ||
        normalizedPath.endsWith('/') ||
        normalizedPath.endsWith(r'\')) {
      return <String>[normalizedPath];
    }
    return <String>[normalizedPath, '$normalizedPath/', '$normalizedPath\\'];
  }

  static String _stripTrailingSeparators(String value) {
    var end = value.length;
    while (end > 1) {
      final code = value.codeUnitAt(end - 1);
      if (code != 47 /* '/' */ && code != 92 /* '\\' */) {
        break;
      }
      // 保留 Windows 盘符根目录（如 `C:\\` 或 `C:/`）
      if (end == 3 && value.codeUnitAt(1) == 58 /* ':' */) {
        break;
      }
      end--;
    }
    return end == value.length ? value : value.substring(0, end);
  }

  /// 同步标准化文件路径（需传入已缓存的应用根目录）
  static String normalizeFilePathSync(
    String filePath, {
    required String cachedAppPath,
  }) {
    try {
      if (filePath.isEmpty) {
        return filePath;
      }

      var sanitized = filePath.trim();

      if (sanitized.startsWith('file://')) {
        final uri = Uri.tryParse(sanitized);
        if (uri != null && uri.scheme == 'file') {
          sanitized = uri.toFilePath();
        }
      }

      sanitized = _stripTrailingSeparators(path.normalize(sanitized));

      if (sanitized.startsWith(cachedAppPath)) {
        return _stripTrailingSeparators(
          path.normalize(path.relative(sanitized, from: cachedAppPath)),
        );
      }

      return sanitized;
    } catch (_) {
      return filePath;
    }
  }

  /// 标准化文件路径（转换为相对路径）
  static Future<String> _normalizeFilePath(
    String filePath, {
    String? cachedAppPath,
  }) async {
    try {
      if (cachedAppPath != null) {
        return normalizeFilePathSync(filePath, cachedAppPath: cachedAppPath);
      }
      final appPath = path.normalize(
        (await getApplicationDocumentsDirectory()).path,
      );
      return normalizeFilePathSync(filePath, cachedAppPath: appPath);
    } catch (e) {
      logDebug('标准化文件路径失败: $e');
      return filePath;
    }
  }

  /// 获取媒体引用统计信息
  static Future<Map<String, dynamic>> getMediaReferenceStats() async {
    try {
      final db = await database;

      // 总引用数
      final totalRefsResult = await db.rawQuery(
        'SELECT COUNT(*) as count FROM $_tableName',
      );
      final totalRefs = _countFromRows(totalRefsResult);

      // 被引用的文件数
      final referencedFilesResult = await db.rawQuery(
        'SELECT COUNT(DISTINCT file_path) as count FROM $_tableName',
      );
      final referencedFiles = _countFromRows(referencedFilesResult);

      // 总媒体文件数
      final allMediaFiles = await _getAllMediaFiles();
      final totalFiles = allMediaFiles.length;

      // 未关联媒体文件数
      final orphanFiles = totalFiles - referencedFiles;

      return {
        'totalReferences': totalRefs,
        'referencedFiles': referencedFiles,
        'totalFiles': totalFiles,
        'orphanFiles': orphanFiles,
      };
    } catch (e) {
      logDebug('获取媒体引用统计信息失败: $e');
      return {
        'totalReferences': 0,
        'referencedFiles': 0,
        'totalFiles': 0,
        'orphanFiles': 0,
      };
    }
  }

  /// 批量同步多条笔记的媒体文件引用（单事务）
  ///
  /// 先用 `quote_id IN (...)` 一次性删除这批笔记的旧引用，再用一个 batch
  /// 插入全部新引用，数据库往返次数不随笔记数量线性增长。
  /// 返回成功同步的笔记数量（ID 为空的笔记会被跳过）。
  static Future<int> syncQuoteMediaReferencesBatch(
    List<Quote> quotes, {
    String? cachedAppPath,
  }) async {
    final validQuotes =
        quotes.where((q) => q.id != null).toList(growable: false);
    if (validQuotes.isEmpty) return 0;

    final hasAnyDelta = validQuotes.any(
      (q) => q.deltaContent != null && q.deltaContent!.isNotEmpty,
    );
    final appPath = cachedAppPath ??
        (hasAnyDelta
            ? path.normalize((await getApplicationDocumentsDirectory()).path)
            : '');

    // 在事务外完成纯计算，缩短持有写锁的时间
    final createdAt = DateTime.now().toIso8601String();
    final rows = <Map<String, Object?>>[];
    for (final quote in validQuotes) {
      final mediaPaths = extractMediaPathsFromQuoteSync(
        quote,
        cachedAppPath: appPath,
      );
      for (final mediaPath in mediaPaths) {
        rows.add({
          'id': const Uuid().v4(),
          'file_path': normalizeFilePathSync(mediaPath, cachedAppPath: appPath),
          'quote_id': quote.id,
          'created_at': createdAt,
        });
      }
    }

    final quoteIds = validQuotes.map((q) => q.id!).toList(growable: false);
    final db = await database;
    var syncedCount = 0;
    await db.transaction((txn) async {
      // SQLite 参数上限保守取 500
      const int maxParams = 500;
      // 读出分页后笔记可能已被永久删除（如回收站清理），向其插入引用会触发
      // 外键错误并回滚整页，因此在同一事务内确认笔记仍存在。
      final existingIds = <String>{};
      for (var i = 0; i < quoteIds.length; i += maxParams) {
        final idChunk = quoteIds.sublist(
          i,
          math.min(i + maxParams, quoteIds.length),
        );
        final placeholders = List.filled(idChunk.length, '?').join(',');
        final existingRows = await txn.query(
          'quotes',
          columns: ['id'],
          where: 'id IN ($placeholders)',
          whereArgs: idChunk,
        );
        existingIds.addAll(existingRows.map((r) => r['id'] as String));
        await txn.delete(
          _tableName,
          where: 'quote_id IN ($placeholders)',
          whereArgs: idChunk,
        );
      }

      final skipped = quoteIds.length - existingIds.length;
      if (skipped > 0) {
        logDebug('批量同步媒体引用时跳过 $skipped 条已不存在的笔记');
      }
      syncedCount = existingIds.length;

      final liveRows = rows
          .where((row) => existingIds.contains(row['quote_id']))
          .toList(growable: false);
      if (liveRows.isNotEmpty) {
        final batch = txn.batch();
        for (final row in liveRows) {
          batch.insert(
            _tableName,
            row,
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
        await batch.commit(noResult: true);
      }
    });

    logDebug('批量同步媒体文件引用完成: $syncedCount 条笔记');
    return syncedCount;
  }

  /// 迁移现有笔记的媒体文件引用
  static Future<int> migrateExistingQuotes() async {
    try {
      logDebug('开始迁移现有笔记的媒体文件引用...');

      final databaseService = DatabaseService();
      // 媒体引用迁移需要处理所有笔记（包括隐藏笔记）
      // 修复：使用分页加载以避免内存溢出
      int migratedCount = 0;
      const int pageSize = 200;
      var offset = 0;

      // 获取应用目录路径缓存
      final appDir = await getApplicationDocumentsDirectory();
      final appPath = path.normalize(appDir.path);

      while (true) {
        final quotes = await databaseService.getUserQuotes(
          offset: offset,
          limit: pageSize,
          excludeHiddenNotes: false,
          includeDeleted: true,
        );
        if (quotes.isEmpty) break;

        // 整页在单个事务内批量重建：一次 IN 删除 + 一次 batch 插入，
        // 避免逐条笔记 DELETE/INSERT 造成的 N+1 往返与并发写锁竞争。
        final pageMigratedCount = await syncQuoteMediaReferencesBatch(
          quotes,
          cachedAppPath: appPath,
        );
        migratedCount += pageMigratedCount;

        // 让出事件循环，避免长时间阻塞
        await Future.delayed(Duration.zero);

        offset += quotes.length;
        if (quotes.length < pageSize) break;
      }

      logDebug('迁移完成，共处理 $migratedCount 个笔记');
      return migratedCount;
    } catch (e, stackTrace) {
      logError(
        '迁移现有笔记媒体文件引用失败: $e',
        error: e,
        stackTrace: stackTrace,
        source: 'MediaReferenceService',
      );
      return 0;
    }
  }
}

class ReferenceSnapshot {
  final Map<String, Map<String, Set<String>>> storedIndex;
  final Map<String, Map<String, Set<String>>> quoteIndex;

  const ReferenceSnapshot({
    required this.storedIndex,
    required this.quoteIndex,
  });
}

class _CleanupPlan {
  final List<_OrphanCandidate> candidates;
  final Map<String, Map<String, Set<String>>> missingReferenceIndex;

  const _CleanupPlan({
    required this.candidates,
    required this.missingReferenceIndex,
  });

  int get missingReferencePairs {
    var total = 0;
    for (final variants in missingReferenceIndex.values) {
      for (final ids in variants.values) {
        total += ids.length;
      }
    }
    return total;
  }
}

class _OrphanCandidate {
  final String absolutePath;
  final String normalizedPath;
  final String canonicalKey;

  const _OrphanCandidate({
    required this.absolutePath,
    required this.normalizedPath,
    required this.canonicalKey,
  });
}
