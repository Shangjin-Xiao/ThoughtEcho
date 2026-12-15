import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../models/quote_model.dart';
import 'database_schema_manager.dart';

/// 单条同步变更日志记录。
class SyncChangeLogEntry {
  const SyncChangeLogEntry({
    required this.seq,
    required this.entityType,
    required this.entityId,
    required this.op,
    required this.changedAt,
  });

  final int seq;
  final String entityType;
  final String entityId;
  final String op;
  final String changedAt;
}

/// 三域（笔记、对话、长期记忆）单调变更水位快照。
class ThreeDomainWatermarks {
  const ThreeDomainWatermarks({
    this.notesSeq = 0,
    this.chatSeq = 0,
    this.memorySeq = 0,
  });

  final int notesSeq;
  final int chatSeq;
  final int memorySeq;

  factory ThreeDomainWatermarks.fromJson(Map<String, dynamic> json) {
    int parseInt(Object? raw) {
      if (raw is int) return raw < 0 ? 0 : raw;
      if (raw is num) return raw.toInt() < 0 ? 0 : raw.toInt();
      final parsed = int.tryParse(raw?.toString() ?? '');
      return (parsed == null || parsed < 0) ? 0 : parsed;
    }

    return ThreeDomainWatermarks(
      notesSeq: parseInt(json['notes_seq']),
      chatSeq: parseInt(json['chat_seq']),
      memorySeq: parseInt(json['memory_seq']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'notes_seq': notesSeq,
        'chat_seq': chatSeq,
        'memory_seq': memorySeq,
      };

  bool get isZero => notesSeq == 0 && chatSeq == 0 && memorySeq == 0;

  bool hasAnyAdvanceBeyond(ThreeDomainWatermarks baseline) =>
      notesSeq > baseline.notesSeq ||
      chatSeq > baseline.chatSeq ||
      memorySeq > baseline.memorySeq;
}

/// 笔记域变更水位查询、差量导出与基于 `(date, id)` 复合游标的分片基线导出服务。
///
/// 设计为无状态静态服务，不向 `DatabaseService` 新增实例方法，保持全部测试替身兼容。
class SyncChangeLogService {
  const SyncChangeLogService._();

  static const int defaultCursorPageSize = 100;
  static const int _maxInClauseChunk = 400;

  /// 读取主库 `sync_change_log` 当前最大单调水位（表为空或未初始化时返回 0）。
  static Future<int> getCurrentNotesWatermark(DatabaseExecutor executor) async {
    try {
      final rows = await executor.rawQuery(
        'SELECT COALESCE(MAX(seq), 0) AS max_seq FROM sync_change_log',
      );
      if (rows.isEmpty) return 0;
      final raw = rows.first['max_seq'];
      return raw is int ? raw : int.tryParse(raw?.toString() ?? '') ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// 按主键范围扫描（无 OFFSET、无 TEMP B-TREE）读取水位严格大于 [sinceSeq] 的变更记录。
  static Future<List<SyncChangeLogEntry>> readNotesChangesSince(
    DatabaseExecutor executor,
    int sinceSeq, {
    int limit = 500,
  }) async {
    final rows = await executor.rawQuery(
      'SELECT seq, entity_type, entity_id, op, changed_at '
      'FROM sync_change_log WHERE seq > ? ORDER BY seq ASC LIMIT ?',
      <Object?>[sinceSeq, limit],
    );
    return rows
        .map(
          (row) => SyncChangeLogEntry(
            seq: (row['seq'] as num?)?.toInt() ?? 0,
            entityType: row['entity_type'] as String? ?? '',
            entityId: row['entity_id'] as String? ?? '',
            op: row['op'] as String? ?? '',
            changedAt: row['changed_at'] as String? ?? '',
          ),
        )
        .toList(growable: false);
  }

  /// 收集水位大于 [sinceSeq] 的本地脏实体 ID（用于在合并远端变更前记录本机待上传集合）。
  static Future<
      ({
        Set<String> quoteIds,
        Set<String> categoryIds,
        Set<String> tombstoneIds,
        int maxSeq,
      })> collectDirtyNotesEntitiesSince(
    DatabaseExecutor executor,
    int sinceSeq,
  ) async {
    final quoteIds = <String>{};
    final categoryIds = <String>{};
    final tombstoneIds = <String>{};
    var cursor = sinceSeq;

    for (;;) {
      final batch = await readNotesChangesSince(executor, cursor, limit: 500);
      if (batch.isEmpty) break;
      for (final entry in batch) {
        if (entry.seq > cursor) cursor = entry.seq;
        if (entry.entityId.isEmpty) continue;
        switch (entry.entityType) {
          case 'quote':
            if (entry.op != 'delete') {
              quoteIds.add(entry.entityId);
            }
            break;
          case 'category':
            if (entry.op != 'delete') {
              categoryIds.add(entry.entityId);
            }
            break;
          case 'tombstone':
            tombstoneIds.add(entry.entityId);
            break;
        }
      }
      if (batch.length < 500) break;
    }

    return (
      quoteIds: quoteIds,
      categoryIds: categoryIds,
      tombstoneIds: tombstoneIds,
      maxSeq: cursor,
    );
  }

  /// 仅导出主库水位大于 [sinceSeq]（或显式指定 [extraQuoteIds] / [extraCategoryIds]）
  /// 的笔记域增量载荷；无任何实际可导出实体时返回 `null`。
  static Future<({Map<String, dynamic> payload, int watermark})?>
      exportNotesDeltaSince(
    Database db,
    int sinceSeq, {
    Set<String> extraQuoteIds = const <String>{},
    Set<String> extraCategoryIds = const <String>{},
    Set<String> extraTombstoneIds = const <String>{},
    String Function(String deltaContent)? deltaConverter,
  }) async {
    return db.transaction<({Map<String, dynamic> payload, int watermark})?>(
      (txn) async {
        final dirty = await collectDirtyNotesEntitiesSince(txn, sinceSeq);
        final quoteIds = <String>{...dirty.quoteIds, ...extraQuoteIds};
        final categoryIds = <String>{...dirty.categoryIds, ...extraCategoryIds};
        final tombstoneIds = <String>{
          ...dirty.tombstoneIds,
          ...extraTombstoneIds,
        };

        if (quoteIds.isEmpty && categoryIds.isEmpty && tombstoneIds.isEmpty) {
          return null;
        }

        final quotes = <Map<String, dynamic>>[];
        final quoteIdList = quoteIds.toList(growable: false);
        final referencedCategoryIds = <String>{};

        for (var i = 0; i < quoteIdList.length; i += _maxInClauseChunk) {
          final end = (i + _maxInClauseChunk < quoteIdList.length)
              ? i + _maxInClauseChunk
              : quoteIdList.length;
          final chunk = quoteIdList.sublist(i, end);
          final placeholders = List.filled(chunk.length, '?').join(',');
          final rows = await txn.query(
            'quotes',
            where: 'id IN ($placeholders)',
            whereArgs: chunk,
          );
          final tagRows = await txn.query(
            'quote_tags',
            columns: const <String>['quote_id', 'tag_id'],
            where: 'quote_id IN ($placeholders)',
            whereArgs: chunk,
          );
          final tagsByQuoteId = <String, List<String>>{};
          for (final t in tagRows) {
            final qid = t['quote_id'] as String?;
            final tid = t['tag_id'] as String?;
            if (qid != null && tid != null) {
              tagsByQuoteId.putIfAbsent(qid, () => <String>[]).add(tid);
              referencedCategoryIds.add(tid);
            }
          }

          for (final row in rows) {
            final m = Map<String, dynamic>.from(row);
            final qid = row['id'] as String;
            final catId = row['category_id'] as String?;
            if (catId != null && catId.isNotEmpty) {
              referencedCategoryIds.add(catId);
            }
            m['tag_ids'] = (tagsByQuoteId[qid] ?? const <String>[]).join(',');
            Quote.unpackExtAttributesIntoMap(m);
            if (deltaConverter != null &&
                m['delta_content'] is String &&
                (m['delta_content'] as String).isNotEmpty) {
              m['delta_content'] = deltaConverter(m['delta_content'] as String);
            }
            quotes.add(m);
          }
        }

        final allCategoryIds = <String>{
          ...categoryIds,
          ...referencedCategoryIds,
        }.toList(growable: false);
        final categories = <Map<String, Object?>>[];
        for (var i = 0; i < allCategoryIds.length; i += _maxInClauseChunk) {
          final end = (i + _maxInClauseChunk < allCategoryIds.length)
              ? i + _maxInClauseChunk
              : allCategoryIds.length;
          final chunk = allCategoryIds.sublist(i, end);
          final placeholders = List.filled(chunk.length, '?').join(',');
          final rows = await txn.query(
            'categories',
            where: 'id IN ($placeholders)',
            whereArgs: chunk,
          );
          categories.addAll(rows);
        }

        final tombstones = <Map<String, Object?>>[];
        final tombstoneList = tombstoneIds.toList(growable: false);
        for (var i = 0; i < tombstoneList.length; i += _maxInClauseChunk) {
          final end = (i + _maxInClauseChunk < tombstoneList.length)
              ? i + _maxInClauseChunk
              : tombstoneList.length;
          final chunk = tombstoneList.sublist(i, end);
          final placeholders = List.filled(chunk.length, '?').join(',');
          final rows = await txn.query(
            'quote_tombstones',
            where: 'quote_id IN ($placeholders)',
            whereArgs: chunk,
          );
          tombstones.addAll(rows);
        }

        if (quotes.isEmpty && categories.isEmpty && tombstones.isEmpty) {
          return null;
        }

        final dbVersion = await txn.getVersion();
        final schemaVer =
            dbVersion > 0 ? dbVersion : DatabaseSchemaManager.schemaVersion;
        return (
          payload: <String, dynamic>{
            'metadata': <String, dynamic>{
              'app': '心迹',
              'version': dbVersion,
              'schema_version': schemaVer,
              'exportTime': DateTime.now().toUtc().toIso8601String(),
              'delta': true,
            },
            'schema_version': schemaVer,
            'categories': categories,
            'quotes': quotes,
            'tombstones': tombstones,
          },
          watermark: dirty.maxSeq,
        );
      },
    );
  }

  /// 基于 `(date DESC, id DESC)` 复合游标索引分页流式写出全部笔记，避免 `OFFSET` 二次方扫描。
  static Future<void> writeAllQuotesCursorStreaming(
    Transaction txn,
    IOSink sink, {
    int pageSize = defaultCursorPageSize,
    String Function(String deltaContent)? deltaConverter,
  }) async {
    final effectivePageSize = pageSize > 0 ? pageSize : defaultCursorPageSize;
    String? lastDate;
    String? lastId;
    var isFirstQuote = true;

    for (;;) {
      final page = lastDate == null
          ? await txn.rawQuery(
              'SELECT * FROM quotes ORDER BY date DESC, id DESC LIMIT ?',
              <Object?>[effectivePageSize],
            )
          : await txn.rawQuery(
              'SELECT * FROM quotes '
              'WHERE (date, id) < (?, ?) '
              'ORDER BY date DESC, id DESC LIMIT ?',
              <Object?>[lastDate, lastId, effectivePageSize],
            );
      if (page.isEmpty) break;

      final ids = page.map((q) => q['id'] as String).toList(growable: false);
      final placeholders = List.filled(ids.length, '?').join(',');
      final tagRows = await txn.query(
        'quote_tags',
        columns: const <String>['quote_id', 'tag_id'],
        where: 'quote_id IN ($placeholders)',
        whereArgs: ids,
      );
      final tagsByQuoteId = <String, List<String>>{};
      for (final t in tagRows) {
        final qid = t['quote_id'] as String?;
        final tid = t['tag_id'] as String?;
        if (qid != null && tid != null) {
          tagsByQuoteId.putIfAbsent(qid, () => <String>[]).add(tid);
        }
      }

      for (final q in page) {
        if (!isFirstQuote) sink.write(',');
        isFirstQuote = false;
        final m = Map<String, dynamic>.from(q);
        m['tag_ids'] =
            (tagsByQuoteId[q['id'] as String] ?? const <String>[]).join(',');
        Quote.unpackExtAttributesIntoMap(m);
        if (deltaConverter != null &&
            m['delta_content'] is String &&
            (m['delta_content'] as String).isNotEmpty) {
          m['delta_content'] = deltaConverter(m['delta_content'] as String);
        }
        sink.write(json.encode(m));
      }

      lastDate = page.last['date'] as String? ?? '';
      lastId = page.last['id'] as String? ?? '';
      if (page.length < effectivePageSize) break;
    }
  }

  /// 按单分片未压缩字节预算，使用 `(date DESC, id DESC)` 游标将笔记域导出为多个独立 JSON 分片文件。
  ///
  /// 每个分片本身均是完整的 LWW 兼容载荷（`{metadata, schema_version, categories, quotes, tombstones}`），
  /// 首片携带全部分类与墓碑，后续分片仅携带对应批次笔记，从而彻底突破 32 MiB 单包容量上限。
  static Future<({List<File> files, int watermark})>
      exportNotesBaselineShardJsonFiles(
    Database db,
    Directory outputDir, {
    required int maxShardJsonBytes,
    int pageSize = defaultCursorPageSize,
    String Function(String deltaContent)? deltaConverter,
  }) async {
    final effectiveMaxBytes =
        maxShardJsonBytes > 8192 ? maxShardJsonBytes : 8192;
    final effectivePageSize = pageSize > 0 ? pageSize : defaultCursorPageSize;
    final shardFiles = <File>[];
    var watermark = 0;

    await db.transaction((txn) async {
      watermark = await getCurrentNotesWatermark(txn);
      final dbVersion = await txn.getVersion();
      final schemaVer =
          dbVersion > 0 ? dbVersion : DatabaseSchemaManager.schemaVersion;
      final metadataJson = json.encode(<String, dynamic>{
        'app': '心迹',
        'version': dbVersion,
        'schema_version': schemaVer,
        'exportTime': DateTime.now().toUtc().toIso8601String(),
        'baseline_shard': true,
      });
      final categories = await txn.query('categories');
      final tombstones = await txn.query('quote_tombstones');
      final categoriesJson = json.encode(categories);
      final tombstonesJson = json.encode(tombstones);

      var shardIndex = 0;
      IOSink? currentSink;
      var currentBytes = 0;
      var currentHasQuote = false;
      var wroteCategoriesAndTombstones = false;

      Future<void> closeCurrentShard({required bool includeTombstones}) async {
        final sink = currentSink;
        if (sink == null) return;
        sink.write(
          includeTombstones
              ? '],"tombstones":$tombstonesJson}'
              : '],"tombstones":[]}',
        );
        await sink.flush();
        await sink.close();
        currentSink = null;
        currentBytes = 0;
        currentHasQuote = false;
      }

      void openNewShard() {
        final file = File(
          p.join(outputDir.path, 'notes_baseline_shard_$shardIndex.json'),
        );
        shardIndex++;
        shardFiles.add(file);
        final sink = file.openWrite(encoding: utf8);
        final includeMetaCollections = !wroteCategoriesAndTombstones;
        final prefix = '{"metadata":$metadataJson,"schema_version":$schemaVer,'
            '"categories":${includeMetaCollections ? categoriesJson : '[]'},'
            '"quotes":[';
        sink.write(prefix);
        currentSink = sink;
        final suffixBytes = includeMetaCollections
            ? utf8.encode('],"tombstones":$tombstonesJson}').length
            : 20;
        currentBytes = utf8.encode(prefix).length + suffixBytes;
        currentHasQuote = false;
      }

      String? lastDate;
      String? lastId;
      try {
        for (;;) {
          final page = lastDate == null
              ? await txn.rawQuery(
                  'SELECT * FROM quotes ORDER BY date DESC, id DESC LIMIT ?',
                  <Object?>[effectivePageSize],
                )
              : await txn.rawQuery(
                  'SELECT * FROM quotes '
                  'WHERE (date, id) < (?, ?) '
                  'ORDER BY date DESC, id DESC LIMIT ?',
                  <Object?>[lastDate, lastId, effectivePageSize],
                );
          if (page.isEmpty) break;

          final ids =
              page.map((q) => q['id'] as String).toList(growable: false);
          final placeholders = List.filled(ids.length, '?').join(',');
          final tagRows = await txn.query(
            'quote_tags',
            columns: const <String>['quote_id', 'tag_id'],
            where: 'quote_id IN ($placeholders)',
            whereArgs: ids,
          );
          final tagsByQuoteId = <String, List<String>>{};
          for (final t in tagRows) {
            final qid = t['quote_id'] as String?;
            final tid = t['tag_id'] as String?;
            if (qid != null && tid != null) {
              tagsByQuoteId.putIfAbsent(qid, () => <String>[]).add(tid);
            }
          }

          for (final q in page) {
            final m = Map<String, dynamic>.from(q);
            m['tag_ids'] =
                (tagsByQuoteId[q['id'] as String] ?? const <String>[])
                    .join(',');
            Quote.unpackExtAttributesIntoMap(m);
            if (deltaConverter != null &&
                m['delta_content'] is String &&
                (m['delta_content'] as String).isNotEmpty) {
              m['delta_content'] = deltaConverter(m['delta_content'] as String);
            }
            final encoded = json.encode(m);
            final itemBytes = utf8.encode(encoded).length;
            final sepBytes = currentHasQuote ? 1 : 0;

            if (currentSink != null &&
                currentHasQuote &&
                currentBytes + sepBytes + itemBytes > effectiveMaxBytes) {
              final includeTombstones = !wroteCategoriesAndTombstones;
              wroteCategoriesAndTombstones = true;
              await closeCurrentShard(includeTombstones: includeTombstones);
            }
            if (currentSink == null) {
              openNewShard();
            }
            if (currentHasQuote) {
              currentSink!.write(',');
              currentBytes += 1;
            }
            currentSink!.write(encoded);
            currentBytes += itemBytes;
            currentHasQuote = true;
          }

          lastDate = page.last['date'] as String? ?? '';
          lastId = page.last['id'] as String? ?? '';
          if (page.length < effectivePageSize) break;
        }

        // 空库或仅有分类/墓碑时也生成一片有效基线
        if (shardFiles.isEmpty) {
          openNewShard();
        }
      } finally {
        if (currentSink != null) {
          final includeTombstones = !wroteCategoriesAndTombstones;
          wroteCategoriesAndTombstones = true;
          await closeCurrentShard(includeTombstones: includeTombstones);
        }
      }
    });

    return (files: shardFiles, watermark: watermark);
  }
}
