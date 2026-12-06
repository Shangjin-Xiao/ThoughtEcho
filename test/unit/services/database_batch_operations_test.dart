import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:uuid/uuid.dart';

import '../../test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('DatabaseService Batch Operations', () {
    late DatabaseService service;
    late Database db;
    final invalidatedSets = <Set<String>>[];

    setUp(() async {
      await TestHarness.initialize();
      DatabaseService.clearTestDatabase();
      invalidatedSets.clear();
      DatabaseService.onQuoteCachesInvalidate = (ids) {
        invalidatedSets.add(Set<String>.from(ids));
      };

      service = DatabaseService();
      db = await databaseFactory.openDatabase(inMemoryDatabasePath);
      await DatabaseSchemaDefinitions().createCurrentSchema(db);
      DatabaseService.setTestDatabase(db);
      await service.init();
    });

    tearDown(() async {
      DatabaseService.onQuoteCachesInvalidate = null;
      DatabaseService.clearTestDatabase();
      await db.close();
    });

    Future<String> insertQuote({
      required String content,
      String? deltaContent,
      List<String> tagIds = const [],
      bool isDeleted = false,
      String? lastModified,
    }) async {
      final id = const Uuid().v4();
      final now = DateTime.now().toUtc().toIso8601String();
      await db.insert('quotes', {
        'id': id,
        'content': content,
        'delta_content': deltaContent,
        'date': now,
        'last_modified': lastModified ?? '2026-01-01T00:00:00.000Z',
        'is_deleted': isDeleted ? 1 : 0,
        'deleted_at': isDeleted ? now : null,
      });
      for (final tagId in tagIds) {
        await db.insert('quote_tags', {'quote_id': id, 'tag_id': tagId});
      }
      return id;
    }

    Future<void> insertTag(String id, String name) async {
      await db.insert('categories', {
        'id': id,
        'name': name,
        'is_default': 0,
      });
    }

    test(
        'batchSoftDeleteQuotes soft-deletes only active notes and returns exact affected ids',
        () async {
      final active1 = await insertQuote(content: 'Active 1');
      final active2 = await insertQuote(content: 'Active 2');
      final alreadyDeleted =
          await insertQuote(content: 'Already Trash', isDeleted: true);

      final deletedIds = await service.batchSoftDeleteQuotes([
        active1,
        active2,
        alreadyDeleted,
        'non-existent',
        active1,
      ]);

      expect(deletedIds, unorderedEquals([active1, active2]));
      expect(await service.getDeletedQuotesCount(), 3);
      expect(invalidatedSets, [
        {active1, active2},
      ]);

      final q1 = await service.getQuoteById(active1, includeDeleted: true);
      expect(q1?.isDeleted, isTrue);
      expect(q1?.deletedAt, isNotNull);
    });

    test(
        'batchRestoreQuotes restores deleted notes and skips tombstoned or active ones',
        () async {
      final del1 = await insertQuote(content: 'Del 1', isDeleted: true);
      final del2 = await insertQuote(content: 'Del 2', isDeleted: true);
      final active = await insertQuote(content: 'Active', isDeleted: false);
      final tombstonedId = await insertQuote(
        content: 'Tombstoned Trash',
        isDeleted: true,
      );
      await db.insert('quote_tombstones', {
        'quote_id': tombstonedId,
        'deleted_at': DateTime.now().toUtc().toIso8601String(),
      });

      final restoredCount = await service.batchRestoreQuotes([
        del1,
        del2,
        active,
        tombstonedId,
      ]);

      expect(restoredCount, 2);
      expect(await service.getDeletedQuotesCount(), 1);
      final q1 = await service.getQuoteById(del1);
      final q2 = await service.getQuoteById(del2);
      final tombstoned = await service.getQuoteById(
        tombstonedId,
        includeDeleted: true,
      );
      expect(q1?.isDeleted, isFalse);
      expect(q2?.isDeleted, isFalse);
      expect(tombstoned?.isDeleted, isTrue);
    });

    test(
        'batchPermanentlyDeleteQuotes hard-deletes trashed notes and writes tombstones without touching active notes',
        () async {
      final del1 = await insertQuote(content: 'Del 1', isDeleted: true);
      final del2 = await insertQuote(content: 'Del 2', isDeleted: true);
      final active = await insertQuote(content: 'Active', isDeleted: false);

      final count = await service.batchPermanentlyDeleteQuotes([
        del1,
        del2,
        active,
      ]);

      expect(count, 2);
      expect(await service.getQuoteById(del1, includeDeleted: true), isNull);
      expect(await service.getQuoteById(del2, includeDeleted: true), isNull);
      expect(await service.getQuoteById(active), isNotNull);

      final tombstones = await service.getTombstonesForBackup();
      final tombstoneIds = tombstones.map((t) => t['quote_id']).toSet();
      expect(tombstoneIds, containsAll([del1, del2]));
      expect(tombstoneIds, isNot(contains(active)));
    });

    test(
        'batchUpdateQuoteTags incrementally adds and removes tags without overwriting existing tags or content',
        () async {
      await insertTag('t1', '读书');
      await insertTag('t2', '灵感');
      await insertTag('t3', '日记');

      final deltaJson = jsonEncode([
        {'insert': '保留富文本正文\n'},
      ]);
      final q1 = await insertQuote(
        content: '保留富文本正文',
        deltaContent: deltaJson,
        tagIds: const ['t1'],
        lastModified: '2026-01-01T00:00:00.000Z',
      );
      final q2 = await insertQuote(
        content: '第二条笔记',
        tagIds: const ['t1', 't2'],
        lastModified: '2026-01-01T00:00:00.000Z',
      );
      final deleted = await insertQuote(
        content: '回收站笔记',
        tagIds: const ['t1'],
        isDeleted: true,
      );

      // Add t3 and ignore non-existent tag 'ghost'
      final updatedAdd = await service.batchUpdateQuoteTags(
        quoteIds: [q1, q2, deleted],
        addTagIds: const ['t3', 'ghost'],
      );
      expect(updatedAdd, 2);

      final afterAdd1 = await service.getQuoteById(q1);
      final afterAdd2 = await service.getQuoteById(q2);
      final afterAddDel =
          await service.getQuoteById(deleted, includeDeleted: true);

      expect(afterAdd1?.tagIds.toSet(), {'t1', 't3'});
      expect(afterAdd1?.content, '保留富文本正文');
      expect(afterAdd1?.deltaContent, deltaJson);
      expect(afterAdd1?.lastModified, isNot('2026-01-01T00:00:00.000Z'));

      expect(afterAdd2?.tagIds.toSet(), {'t1', 't2', 't3'});
      // Soft-deleted note must remain untouched
      expect(afterAddDel?.tagIds.toSet(), {'t1'});

      // Incrementally remove t1 without touching t2 or t3
      final updatedRemove = await service.batchUpdateQuoteTags(
        quoteIds: [q1, q2],
        removeTagIds: const ['t1'],
      );
      expect(updatedRemove, 2);

      final afterRemove1 = await service.getQuoteById(q1);
      final afterRemove2 = await service.getQuoteById(q2);
      expect(afterRemove1?.tagIds.toSet(), {'t3'});
      expect(afterRemove2?.tagIds.toSet(), {'t2', 't3'});

      // No-op tag updates (re-adding existing tag or removing absent tag)
      // must return 0 and preserve last_modified for WebDAV sync accuracy.
      final tsBeforeNoop1 = afterRemove1!.lastModified;
      final tsBeforeNoop2 = afterRemove2!.lastModified;
      invalidatedSets.clear();
      final noopAdd = await service.batchUpdateQuoteTags(
        quoteIds: [q1, q2],
        addTagIds: const ['t3'],
      );
      final noopRemove = await service.batchUpdateQuoteTags(
        quoteIds: [q1, q2],
        removeTagIds: const ['t1'],
      );
      expect(noopAdd, 0);
      expect(noopRemove, 0);
      expect(invalidatedSets, isEmpty);
      expect((await service.getQuoteById(q1))?.lastModified, tsBeforeNoop1);
      expect((await service.getQuoteById(q2))?.lastModified, tsBeforeNoop2);

      // Partial mutation: adding t2 only changes q1 (q2 already has t2)
      final partialAdd = await service.batchUpdateQuoteTags(
        quoteIds: [q1, q2],
        addTagIds: const ['t2'],
      );
      expect(partialAdd, 1);
      expect(invalidatedSets, [
        {q1},
      ]);
      expect((await service.getQuoteById(q2))?.lastModified, tsBeforeNoop2);
    });
  });
}
