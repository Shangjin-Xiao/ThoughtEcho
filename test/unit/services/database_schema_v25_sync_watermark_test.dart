import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/services/agent_memory_service.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/chat_session_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/sync_change_log_service.dart';

import '../../test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await TestHarness.initialize();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await AppPreferencesService().init();
  });

  tearDownAll(TestHarness.tearDown);

  Future<Database> openIsolatedMemoryDb() {
    return databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
  }

  Future<Set<String>> listTriggerNames(Database db) async {
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'trigger'",
    );
    return rows.map((r) => r['name'] as String).toSet();
  }

  Future<Set<String>> listIndexNames(Database db) async {
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'index' "
      "AND name NOT LIKE 'sqlite_autoindex_%'",
    );
    return rows.map((r) => r['name'] as String).toSet();
  }

  group('Schema v25 三域变更水位与触发器测试', () {
    test('新库建表包含 sync_change_log、idx_quotes_date_id 及全部 10 个触发器', () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(db.close);

      await DatabaseSchemaManager().createTables(db);

      final indexes = await listIndexNames(db);
      expect(indexes, contains('idx_quotes_date_id'));

      final triggers = await listTriggerNames(db);
      expect(
        triggers,
        containsAll(<String>[
          'trg_sync_quotes_insert',
          'trg_sync_quotes_update',
          'trg_sync_quotes_delete',
          'trg_sync_categories_insert',
          'trg_sync_categories_update',
          'trg_sync_categories_delete',
          'trg_sync_quote_tags_insert',
          'trg_sync_quote_tags_delete',
          'trg_sync_quote_tombstones_insert',
          'trg_sync_quote_tombstones_update',
        ]),
      );
    });

    test('v24 升级到 v25 与 schema 自愈补齐 sync_change_log 和索引，fast-path 可复用',
        () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(db.close);

      // 构造 v24 数据库状态（不含 sync_change_log、触发器和 idx_quotes_date_id）
      await DatabaseSchemaManager().createTables(db);
      await db.execute('DROP TABLE IF EXISTS sync_change_log');
      await db.execute('DROP INDEX IF EXISTS idx_quotes_date_id');
      for (final trg in await listTriggerNames(db)) {
        await db.execute('DROP TRIGGER IF EXISTS $trg');
      }

      // 执行 v24 -> v25 升级
      await DatabaseSchemaManager().upgradeDatabase(db, 24, 25);

      expect(await listIndexNames(db), contains('idx_quotes_date_id'));
      expect((await listTriggerNames(db)).length, greaterThanOrEqualTo(10));

      // 模拟触发器缺失后调用修复（应检测缺失并补齐）
      await db.execute('DROP TRIGGER IF EXISTS trg_sync_quotes_insert');
      await DatabaseSchemaManager().checkAndFixDatabaseStructure(db);
      expect(
        await listTriggerNames(db),
        contains('trg_sync_quotes_insert'),
      );
    });

    test('quotes/categories/quote_tags/tombstones 写入单调推进水位并正确处理级联删除防抖',
        () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(db.close);
      await DatabaseSchemaManager().createTables(db);

      expect(await SyncChangeLogService.getCurrentNotesWatermark(db), 0);

      await db.insert('categories', {'id': 'cat-1', 'name': 'TagA'});
      final wm1 = await SyncChangeLogService.getCurrentNotesWatermark(db);
      expect(wm1, greaterThan(0));

      await db.insert('quotes', {
        'id': 'q-1',
        'content': 'hello',
        'date': '2026-01-01T00:00:00Z',
        'last_modified': '2026-01-01T00:00:00Z',
        'is_deleted': 0,
      });
      final wm2 = await SyncChangeLogService.getCurrentNotesWatermark(db);
      expect(wm2, greaterThan(wm1));

      await db.insert('quote_tags', {'quote_id': 'q-1', 'tag_id': 'cat-1'});
      final wm3 = await SyncChangeLogService.getCurrentNotesWatermark(db);
      expect(wm3, greaterThan(wm2));

      // 插入墓碑应推进水位
      await db.insert('quote_tombstones', {
        'quote_id': 'q-deleted',
        'deleted_at': '2026-01-02T00:00:00Z',
      });
      final wm4 = await SyncChangeLogService.getCurrentNotesWatermark(db);
      expect(wm4, greaterThan(wm3));

      // 删除 quote：应写入 delete 日志，且级联删除 quote_tags 不应再产生重复的 quote upsert
      await db.delete('quotes', where: 'id = ?', whereArgs: ['q-1']);
      final deltaAfterDelete =
          await SyncChangeLogService.readNotesChangesSince(db, wm4);
      final q1Entries =
          deltaAfterDelete.where((e) => e.entityId == 'q-1').toList();
      expect(q1Entries.length, 1);
      expect(q1Entries.single.op, 'delete');
    });

    test(
        'EXPLAIN QUERY PLAN 验证 sync_change_log、quotes 与 chat_messages 游标查询零 TEMP B-TREE',
        () async {
      final db = await openIsolatedMemoryDb();
      addTearDown(db.close);
      await DatabaseSchemaManager().createTables(db);

      // 填充足够数据让查询优化器选择索引扫描
      final batch = db.batch();
      for (var i = 0; i < 200; i++) {
        batch.insert('quotes', {
          'id': 'q-${i.toString().padLeft(4, '0')}',
          'content': 'Note $i',
          'date':
              '2026-01-${((i % 28) + 1).toString().padLeft(2, '0')}T00:00:00Z',
          'last_modified': '2026-01-01T00:00:00Z',
          'is_deleted': 0,
        });
      }
      await batch.commit(noResult: true);

      // 1) sync_change_log 范围查询走主键（无 TEMP B-TREE）
      final changeLogPlan = await db.rawQuery(
        'EXPLAIN QUERY PLAN '
        'SELECT seq, entity_type, entity_id, op, changed_at '
        'FROM sync_change_log WHERE seq > ? ORDER BY seq ASC LIMIT 500',
        [10],
      );
      final changeLogDetail =
          changeLogPlan.map((r) => '${r['detail']}').join(' | ');
      expect(changeLogDetail.toUpperCase(), isNot(contains('TEMP B-TREE')));

      // 2) quotes keyset 游标分页走 idx_quotes_date_id（无 TEMP B-TREE、无 OFFSET）
      final quotesPlan = await db.rawQuery(
        'EXPLAIN QUERY PLAN '
        'SELECT id, content, date FROM quotes '
        'WHERE (date > ? OR (date = ? AND id > ?)) '
        'ORDER BY date ASC, id ASC LIMIT 200',
        ['2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z', 'q-0000'],
      );
      final quotesDetail = quotesPlan.map((r) => '${r['detail']}').join(' | ');
      expect(quotesDetail, contains('idx_quotes_date_id'));
      expect(quotesDetail.toUpperCase(), isNot(contains('TEMP B-TREE')));

      // 3) chat_messages keyset 游标分页走 idx_chat_messages_created_id
      final tempDir = await Directory.systemTemp.createTemp('v25_chat_plan_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final chatPath = p.join(tempDir.path, 'chat.db');
      final chatService = ChatSessionService(databasePath: chatPath);
      await chatService.init();
      addTearDown(() async {
        await chatService.close();
        chatService.dispose();
      });

      final chatDb = await openDatabase(chatPath, singleInstance: true);
      final chatPlan = await chatDb.rawQuery(
        'EXPLAIN QUERY PLAN '
        'SELECT id, session_id, created_at FROM chat_messages '
        'WHERE (created_at > ? OR (created_at = ? AND id > ?)) '
        'ORDER BY created_at ASC, id ASC LIMIT 200',
        ['2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z', 'm-0000'],
      );
      final chatDetail = chatPlan.map((r) => '${r['detail']}').join(' | ');
      expect(chatDetail, contains('idx_chat_messages_created_id'));
      expect(chatDetail.toUpperCase(), isNot(contains('TEMP B-TREE')));
    });

    test('chat.db 与 agent_memory.db 变更水位表与触发器独立运作', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('v25_three_domain_');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final chatService = ChatSessionService(
        databasePath: p.join(tempDir.path, 'chat.db'),
      );
      await chatService.init();
      addTearDown(() async {
        await chatService.close();
        chatService.dispose();
      });

      final chatWm0 = await chatService.getCurrentChatSyncWatermark();
      final session = await chatService.createSession(
        title: 'Test Session',
        sessionType: 'general',
      );
      final chatWm1 = await chatService.getCurrentChatSyncWatermark();
      expect(chatWm1, greaterThan(chatWm0));

      final chatDelta = await chatService.exportChatDeltaSince(chatWm0);
      expect(chatDelta, isNotNull);
      expect(
        (chatDelta!.section['sessions'] as List)
            .any((s) => s['id'] == session.id),
        isTrue,
      );

      SharedPreferences.resetStatic();
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final settingsService =
          SettingsService(await SharedPreferences.getInstance());
      await settingsService.setAgentMemoryEnabled(true);
      final memoryService = AgentMemoryService(
        settingsService: settingsService,
        databasePath: p.join(tempDir.path, 'agent_memory.db'),
      );
      addTearDown(() async {
        memoryService.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });

      final memWm0 = await memoryService.getCurrentMemorySyncWatermark();
      final fact = await memoryService.addFact(
        content: 'Prefers concise answers',
      );
      final memWm1 = await memoryService.getCurrentMemorySyncWatermark();
      expect(memWm1, greaterThan(memWm0));

      final memDelta = await memoryService.exportMemoryDeltaSince(memWm0);
      expect(memDelta, isNotNull);
      expect(
        (memDelta!.section['facts'] as List).any((f) => f['id'] == fact.id),
        isTrue,
      );
    });
  });
}
