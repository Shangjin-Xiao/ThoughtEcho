import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/services/database_backup_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/media_path_repair_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('惰性 ext_attributes 合并与增量变更集追踪', () {
    late Database db;
    late DatabaseBackupService backupService;

    setUp(() async {
      db = await databaseFactory.openDatabase(inMemoryDatabasePath);
      await DatabaseSchemaManager().createTables(db);
      backupService = DatabaseBackupService();
    });

    tearDown(() async {
      await db.close();
    });

    test('无胜出变更时 hasQuoteChanges 为 false 且保留本地既有 ext_attributes', () async {
      await db.insert('quotes', {
        'id': 'q-unchanged',
        'content': '本地较新正文',
        'date': '2026-05-01T10:00:00.000Z',
        'last_modified': '2026-05-02T10:00:00.000Z',
        'ext_attributes': jsonEncode({'custom_flag': 'keep-me'}),
        'is_deleted': 0,
      });

      final report = await backupService.importDataWithLWWMerge(db, {
        'schema_version': DatabaseSchemaManager.schemaVersion,
        'categories': <Map<String, dynamic>>[],
        'quotes': [
          {
            'id': 'q-unchanged',
            'content': '远端较旧正文',
            'date': '2026-05-01T10:00:00.000Z',
            'last_modified': '2026-05-01T12:00:00.000Z',
            'ext_attributes': jsonEncode({'custom_flag': 'stale-remote'}),
          },
        ],
      });

      expect(report.hasErrors, isFalse);
      expect(report.insertedQuotes, equals(0));
      expect(report.updatedQuotes, equals(0));
      expect(report.skippedQuotes, equals(1));
      expect(report.hasQuoteChanges, isFalse);
      expect(report.changedQuoteIds, isEmpty);

      final row = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-unchanged'],
      ))
          .single;
      expect(row['content'], equals('本地较新正文'));
      expect(
        jsonDecode(row['ext_attributes'] as String),
        equals({'custom_flag': 'keep-me'}),
      );
    });

    test('仅胜出更新惰性拉取本地 ext_attributes 并精确记录 insertedQuoteIds / updatedQuoteIds',
        () async {
      await db.insert('quotes', {
        'id': 'q-skip',
        'content': '跳过条目',
        'date': '2026-05-01T10:00:00.000Z',
        'last_modified': '2026-05-10T10:00:00.000Z',
        'ext_attributes': jsonEncode({'local_only': 1}),
        'is_deleted': 0,
      });
      await db.insert('quotes', {
        'id': 'q-win',
        'content': '旧正文',
        'date': '2026-05-01T10:00:00.000Z',
        'last_modified': '2026-05-01T10:00:00.000Z',
        'ext_attributes': jsonEncode({'local_preserved': 'yes'}),
        'is_deleted': 0,
      });

      final report = await backupService.importDataWithLWWMerge(db, {
        'schema_version': DatabaseSchemaManager.schemaVersion,
        'categories': <Map<String, dynamic>>[],
        'quotes': [
          {
            'id': 'q-skip',
            'content': '旧远端',
            'date': '2026-05-01T10:00:00.000Z',
            'last_modified': '2026-05-01T10:00:00.000Z',
          },
          {
            'id': 'q-win',
            'content': '新远端正文',
            'date': '2026-05-01T10:00:00.000Z',
            'last_modified': '2026-05-05T10:00:00.000Z',
            'ext_attributes': jsonEncode({'remote_added': 'ok'}),
          },
          {
            'id': 'q-new',
            'content': '全新插入正文',
            'date': '2026-05-06T10:00:00.000Z',
            'last_modified': '2026-05-06T10:00:00.000Z',
          },
        ],
      });

      expect(report.hasQuoteChanges, isTrue);
      expect(report.insertedQuoteIds, equals(['q-new']));
      expect(report.updatedQuoteIds, equals(['q-win']));
      expect(report.upsertedQuoteIds, equals({'q-new', 'q-win'}));

      final updatedRow = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-win'],
      ))
          .single;
      expect(updatedRow['content'], equals('新远端正文'));
      expect(
        jsonDecode(updatedRow['ext_attributes'] as String),
        equals({'local_preserved': 'yes', 'remote_added': 'ok'}),
      );
    });

    test('getUserQuotesPageByCursor 跨页与同时间戳记录不漏不重', () async {
      for (var i = 0; i < 12; i++) {
        await db.insert('quotes', {
          'id': 'cursor-q-${i.toString().padLeft(2, '0')}',
          'content': '游标笔记 $i',
          // 刻意制造 3 条相同时间戳以覆盖 (date, id) 复合游标边界
          'date':
              '2026-05-${(10 + (i ~/ 3)).toString().padLeft(2, '0')}T09:00:00.000Z',
          'last_modified': '2026-05-20T09:00:00.000Z',
          'is_deleted': 0,
        });
      }

      DatabaseService.setTestDatabase(db);
      final dbService = DatabaseService();
      final collectedIds = <String>[];
      String? cursorDate;
      String? cursorId;
      while (true) {
        final page = await dbService.getUserQuotesPageByCursor(
          cursorDate: cursorDate,
          cursorId: cursorId,
          limit: 5,
        );
        if (page.isEmpty) break;
        collectedIds.addAll(page.map((q) => q.id!));
        cursorDate = page.last.date;
        cursorId = page.last.id;
        if (page.length < 5) break;
      }

      expect(collectedIds, hasLength(12));
      expect(collectedIds.toSet(), hasLength(12));
    });

    test('MediaPathRepairService.repairQuotesByIds 仅处理目标 ID 子集', () async {
      final delta = jsonEncode([
        {'insert': '图片笔记\n'},
        {
          'insert': {
            'image': '/old/container/media/images/sample.jpg',
          },
        },
        {'insert': '\n'},
      ]);
      await db.insert('quotes', {
        'id': 'q-target',
        'content': '普通笔记',
        'delta_content': delta,
        'date': '2026-05-01T10:00:00.000Z',
        'last_modified': '2026-05-01T10:00:00.000Z',
        'is_deleted': 0,
      });
      await db.insert('quotes', {
        'id': 'q-untouched',
        'content': '未变更笔记',
        'delta_content': delta,
        'date': '2026-05-01T10:00:00.000Z',
        'last_modified': '2026-05-01T10:00:00.000Z',
        'is_deleted': 0,
      });

      final stats = await MediaPathRepairService.repairQuotesByIds(
        const ['q-target'],
        database: db,
        appPath: '/tmp/thoughtecho_test_app',
      );
      expect(stats.scanned, equals(1));
      expect(stats.repaired, equals(1));

      final untouched = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-untouched'],
      ))
          .single;
      expect(
        untouched['delta_content'],
        contains('/old/container/media/images/sample.jpg'),
      );
    });
  });
}
