import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/services/chat_session_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('主库 Schema v25 与复合游标索引 idx_quotes_date_id', () {
    test('全新建库与 v24 -> v25 增量升级均创建 idx_quotes_date_id 且复合游标查询命中索引无 TEMP B-TREE',
        () async {
      final manager = DatabaseSchemaManager();

      // 1. 全新建库
      final freshDb = await databaseFactory.openDatabase(inMemoryDatabasePath);
      addTearDown(freshDb.close);
      await manager.createTables(freshDb);

      final freshIndexes = await freshDb.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'idx_quotes_date_id'",
      );
      expect(freshIndexes, hasLength(1));

      // 插入多条同日期与跨日期记录以验证 EXPLAIN QUERY PLAN
      for (var i = 0; i < 20; i++) {
        await freshDb.insert('quotes', {
          'id': 'q-${i.toString().padLeft(3, '0')}',
          'content': '内容 $i',
          'date':
              '2026-04-${(10 + (i ~/ 4)).toString().padLeft(2, '0')}T10:00:00.000Z',
          'last_modified': '2026-04-15T10:00:00.000Z',
          'is_deleted': 0,
        });
      }

      final firstPagePlan = await freshDb.rawQuery(
        'EXPLAIN QUERY PLAN '
        'SELECT * FROM quotes ORDER BY date DESC, id DESC LIMIT ?',
        [10],
      );
      final firstPageDetails =
          firstPagePlan.map((r) => r['detail'].toString()).join(' | ');
      expect(firstPageDetails, contains('idx_quotes_date_id'));
      expect(firstPageDetails.toUpperCase(), isNot(contains('TEMP B-TREE')));

      final cursorPagePlan = await freshDb.rawQuery(
        'EXPLAIN QUERY PLAN '
        'SELECT * FROM quotes '
        'WHERE (date, id) < (?, ?) '
        'ORDER BY date DESC, id DESC LIMIT ?',
        ['2026-04-12T10:00:00.000Z', 'q-010', 10],
      );
      final cursorDetails =
          cursorPagePlan.map((r) => r['detail'].toString()).join(' | ');
      expect(cursorDetails, contains('idx_quotes_date_id'));
      expect(cursorDetails.toUpperCase(), isNot(contains('TEMP B-TREE')));

      // 2. 模拟 v24 存量库（无 idx_quotes_date_id）升级到 v25
      final legacyDb = await databaseFactory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      addTearDown(legacyDb.close);
      await manager.createTables(legacyDb);
      await legacyDb.execute('DROP INDEX IF EXISTS idx_quotes_date_id');
      await legacyDb.insert('quotes', {
        'id': 'legacy-v24-q1',
        'content': 'v24 存量笔记',
        'date': '2026-04-01T08:00:00.000Z',
        'last_modified': '2026-04-01T08:00:00.000Z',
        'is_deleted': 0,
      });

      await manager.upgradeDatabase(legacyDb, 24, 25);

      final upgradedIndexes = await legacyDb.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'idx_quotes_date_id'",
      );
      expect(upgradedIndexes, hasLength(1));

      final preserved = await legacyDb.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['legacy-v24-q1'],
      );
      expect(preserved, hasLength(1));
      expect(preserved.first['content'], equals('v24 存量笔记'));
    });

    test('只读连接（PRAGMA query_only = ON）下不会在 validateSchema 中执行写 DDL', () async {
      final manager = DatabaseSchemaManager();
      final db = await databaseFactory.openDatabase(inMemoryDatabasePath);
      addTearDown(db.close);
      await manager.createTables(db);
      await db.execute('PRAGMA query_only = ON');
      try {
        await expectLater(manager.validateSchema(db), completes);
      } finally {
        await db.execute('PRAGMA query_only = OFF');
      }
    });
  });

  group('chat.db Schema v5 与复合游标索引 idx_chat_messages_created_id', () {
    test('v4 -> v5 升级建立 idx_chat_messages_created_id 且游标分页命中索引无 TEMP B-TREE',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('chat_v5_cursor_test_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
      final legacyV4Path = p.join(tempDir.path, 'legacy_v4.db');

      // 构造 v4 存量 chat.db（无 idx_chat_messages_created_id）
      final rawDb = await openDatabase(
        legacyV4Path,
        version: 4,
        singleInstance: false,
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE chat_sessions (
              id TEXT PRIMARY KEY,
              session_type TEXT NOT NULL DEFAULT 'note',
              note_id TEXT,
              title TEXT NOT NULL,
              created_at TEXT NOT NULL,
              last_active_at TEXT NOT NULL,
              updated_at TEXT NOT NULL,
              is_pinned INTEGER NOT NULL DEFAULT 0
            )
          ''');
          await db.execute('''
            CREATE TABLE chat_messages (
              id TEXT PRIMARY KEY,
              session_id TEXT NOT NULL,
              role TEXT NOT NULL,
              content TEXT NOT NULL,
              created_at TEXT NOT NULL,
              updated_at TEXT NOT NULL,
              included_in_context INTEGER NOT NULL DEFAULT 1,
              FOREIGN KEY (session_id) REFERENCES chat_sessions (id) ON DELETE CASCADE
            )
          ''');
          await db.execute('''
            CREATE TABLE chat_tombstones (
              entity_type TEXT NOT NULL,
              entity_id TEXT NOT NULL,
              deleted_at TEXT NOT NULL,
              session_id TEXT,
              PRIMARY KEY (entity_type, entity_id)
            )
          ''');
          await db.execute('''
            CREATE TABLE chat_metadata (
              key TEXT PRIMARY KEY,
              value TEXT NOT NULL
            )
          ''');
          await db.execute(
            'CREATE INDEX idx_chat_sessions_last_active ON chat_sessions(last_active_at DESC)',
          );
          await db.execute(
            'CREATE INDEX idx_chat_messages_content ON chat_messages(content)',
          );
          await db.execute(
            'CREATE INDEX idx_chat_messages_session_created ON chat_messages(session_id, created_at ASC)',
          );
          await db.execute(
            'CREATE INDEX idx_chat_sessions_pinned_active ON chat_sessions(is_pinned DESC, last_active_at DESC)',
          );
          await db.execute(
            'CREATE INDEX idx_chat_sessions_type_active ON chat_sessions(session_type, is_pinned DESC, last_active_at DESC)',
          );
          await db.execute(
            'CREATE INDEX idx_chat_sessions_note_active ON chat_sessions(note_id, is_pinned DESC, last_active_at DESC)',
          );

          await db.insert('chat_sessions', {
            'id': 's-v4',
            'session_type': 'agent',
            'note_id': null,
            'title': 'V4 会话',
            'created_at': '2026-04-01T10:00:00.000Z',
            'last_active_at': '2026-04-01T10:05:00.000Z',
            'updated_at': '2026-04-01T10:05:00.000Z',
            'is_pinned': 0,
          });
          await db.insert('chat_messages', {
            'id': 'm-v4-1',
            'session_id': 's-v4',
            'role': 'user',
            'content': 'V4 消息',
            'created_at': '2026-04-01T10:01:00.000Z',
            'updated_at': '2026-04-01T10:01:00.000Z',
            'included_in_context': 1,
          });
        },
      );
      await rawDb.close();

      final service = ChatSessionService(databasePath: legacyV4Path);
      addTearDown(service.close);
      await service.init();

      final msgs = await service.getMessages('s-v4');
      expect(msgs, hasLength(1));
      expect(msgs.first.content, equals('V4 消息'));

      await service.close();

      final verifyDb = await openDatabase(legacyV4Path, singleInstance: false);
      addTearDown(verifyDb.close);
      final plan = await verifyDb.rawQuery(
        'EXPLAIN QUERY PLAN '
        'SELECT * FROM chat_messages '
        'WHERE (created_at, id) > (?, ?) '
        'ORDER BY created_at ASC, id ASC LIMIT ?',
        ['2026-04-01T10:00:00.000Z', 'm-0', 200],
      );
      final planText = plan.map((r) => r['detail'].toString()).join(' | ');
      expect(planText, contains('idx_chat_messages_created_id'));
      expect(planText.toUpperCase(), isNot(contains('TEMP B-TREE')));
    });
  });
}
