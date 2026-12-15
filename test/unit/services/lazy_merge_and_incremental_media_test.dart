import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/database_backup_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/media_path_repair_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory testSandboxDir;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    testSandboxDir = await Directory.systemTemp.createTemp('lazy_merge_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      return testSandboxDir.path;
    });
  });

  tearDownAll(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
    if (await testSandboxDir.exists()) {
      await testSandboxDir.delete(recursive: true);
    }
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

    test('惰性提升 ext_attributes 中的 category_id 在插入与更新分支均正确重映射 (#9)', () async {
      await db.insert('categories', {
        'id': 'local-cat-1',
        'name': '随笔',
        'is_default': 0,
        'icon_name': 'edit',
        'last_modified': '2026-05-01T10:00:00.000Z',
      });
      await db.insert('quotes', {
        'id': 'q-update-ext-cat',
        'content': '旧正文',
        'date': '2026-05-01T10:00:00.000Z',
        'last_modified': '2026-05-01T10:00:00.000Z',
        'category_id': null,
        'is_deleted': 0,
      });

      final report = await backupService.importDataWithLWWMerge(db, {
        'schema_version': DatabaseSchemaManager.schemaVersion,
        'categories': [
          {
            'id': 'remote-cat-1',
            'name': '随笔',
            'is_default': 0,
            'icon_name': 'edit',
            'last_modified': '2026-05-02T10:00:00.000Z',
          },
        ],
        'quotes': [
          {
            'id': 'q-insert-ext-cat',
            'content': '新插入带扩展分类',
            'date': '2026-05-03T10:00:00.000Z',
            'last_modified': '2026-05-03T10:00:00.000Z',
            'ext_attributes': jsonEncode({'category_id': 'remote-cat-1'}),
          },
          {
            'id': 'q-update-ext-cat',
            'content': '更新后带扩展分类',
            'date': '2026-05-01T10:00:00.000Z',
            'last_modified': '2026-05-04T10:00:00.000Z',
            'ext_attributes': jsonEncode({'category_id': 'remote-cat-1'}),
          },
        ],
      });

      expect(report.hasErrors, isFalse);
      final inserted = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-insert-ext-cat'],
      ))
          .single;
      final updated = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-update-ext-cat'],
      ))
          .single;
      expect(inserted['category_id'], equals('local-cat-1'));
      expect(updated['category_id'], equals('local-cat-1'));
    });

    test('getUserQuotesCursorPage 遇到损坏行跳过解析时仍按原始行数推进游标不提前终止 (#7)', () async {
      // 写入 6 条记录，第 3 条 content 为非字符串（通过关闭约束或直接写入 NULL 触发解析失败）
      // quotes.content 为 NOT NULL，但 date/content 可通过创建损坏字段或临时表测试；
      // 这里通过插入非法 JSON/畸形列值触发 Quote.fromJson 异常（tag_ids 为非预期类型或 date 为空）
      // 实际上 Quote.fromJson 在 content 为 null 或非 String 时会抛出 TypeError
      final rawDb = await databaseFactory.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      addTearDown(rawDb.close);
      await rawDb.execute('''
        CREATE TABLE quotes (
          id TEXT PRIMARY KEY,
          content TEXT,
          date TEXT,
          source TEXT,
          source_author TEXT,
          source_work TEXT,
          tag_ids TEXT,
          ai_analysis TEXT,
          category_id TEXT,
          color_hex TEXT,
          location TEXT,
          weather TEXT,
          temperature TEXT,
          edit_source TEXT,
          delta_content TEXT,
          day_period TEXT,
          last_modified TEXT,
          is_deleted INTEGER DEFAULT 0,
          is_favorite INTEGER DEFAULT 0,
          favorite_count INTEGER DEFAULT 0,
          ext_attributes TEXT
        )
      ''');
      await rawDb.execute('''
        CREATE TABLE quote_tags (
          quote_id TEXT,
          tag_id TEXT,
          PRIMARY KEY (quote_id, tag_id)
        )
      ''');

      for (var i = 0; i < 6; i++) {
        await rawDb.insert('quotes', {
          'id': 'corrupt-page-q-$i',
          // 第 4 条（按 DESC 排在第一页第 3 行）写入 null 触发 Quote.fromJson 解析失败
          'content': i == 3 ? null : '正常笔记 $i',
          'date': '2026-05-0${i + 1}T10:00:00.000Z',
          'last_modified': '2026-05-0${i + 1}T10:00:00.000Z',
          'is_deleted': 0,
        });
      }

      DatabaseService.setTestDatabase(rawDb);
      final dbService = DatabaseService();

      final collectedIds = <String>[];
      String? cursorDate;
      String? cursorId;
      var pageCalls = 0;
      while (true) {
        pageCalls++;
        final page = await dbService.getUserQuotesCursorPage(
          cursorDate: cursorDate,
          cursorId: cursorId,
          limit: 3,
        );
        if (page.rawRowCount == 0) break;
        collectedIds.addAll(page.quotes.map((q) => q.id!));
        cursorDate = page.nextCursorDate;
        cursorId = page.nextCursorId;
        if (!page.hasMore) break;
      }

      // 第一页 3 行中 1 行损坏，解析出 2 条，但 rawRowCount=3、hasMore=true，因此继续读取第二页拿到其余 3 条
      expect(pageCalls, equals(2));
      expect(collectedIds, hasLength(5));
      expect(collectedIds, isNot(contains('corrupt-page-q-3')));
      expect(
        collectedIds,
        containsAll([
          'corrupt-page-q-5',
          'corrupt-page-q-4',
          'corrupt-page-q-2',
          'corrupt-page-q-1',
          'corrupt-page-q-0',
        ]),
      );
    });

    test('增量后置迁移规范化中文 day_period/weather 并回填缺失的 day_period (#10)', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await AppPreferencesService().init();
      DatabaseService.setTestDatabase(db);
      final dbService = DatabaseService();

      final report = await dbService.importDataWithLWWMerge(
        {
          'schema_version': DatabaseSchemaManager.schemaVersion,
          'categories': <Map<String, dynamic>>[],
          'quotes': [
            {
              'id': 'q-legacy-norm',
              'content': '历史中文时间段与天气',
              'date': '2026-05-10T09:30:00.000Z',
              'last_modified': '2026-05-10T09:30:00.000Z',
              'day_period': '上午',
              'weather': '晴',
            },
            {
              'id': 'q-missing-period',
              'content': '缺失 day_period 待回填',
              'date': '2026-05-10T21:15:00.000Z',
              'last_modified': '2026-05-10T21:15:00.000Z',
            },
          ],
        },
        notifyLocalChange: false,
      );

      expect(report.hasErrors, isFalse);
      final row1 = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-legacy-norm'],
      ))
          .single;
      expect(row1['day_period'], equals('morning'));
      expect(row1['weather'], equals('clear'));

      final row2 = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-missing-period'],
      ))
          .single;
      expect(row2['day_period'], isNotNull);
      expect((row2['day_period'] as String).isNotEmpty, isTrue);
    });

    test('增量媒体路径修复失败回滚时持久化失败 ID 并传播错误，下次合并自动重试修复并清空队列 (#8)', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await AppPreferencesService().init();
      DatabaseService.setTestDatabase(db);
      final dbService = DatabaseService();

      final delta = jsonEncode([
        {'insert': '图片笔记\n'},
        {
          'insert': {
            'image': '/old/container/media/images/retry_sample.jpg',
          },
        },
        {'insert': '\n'},
      ]);

      // 注入临时 SQLite 触发器，模拟 media_references 重建失败导致该条修复回滚
      await db.execute('''
        CREATE TRIGGER fail_media_ref_insert
        BEFORE INSERT ON media_references
        WHEN NEW.quote_id = 'q-media-fail'
        BEGIN
          SELECT RAISE(ABORT, 'simulated media_references failure');
        END;
      ''');

      final firstReport = await dbService.importDataWithLWWMerge(
        {
          'schema_version': DatabaseSchemaManager.schemaVersion,
          'categories': <Map<String, dynamic>>[],
          'quotes': [
            {
              'id': 'q-media-fail',
              'content': '含待修复媒体路径',
              'delta_content': delta,
              'date': '2026-05-11T10:00:00.000Z',
              'last_modified': '2026-05-11T10:00:00.000Z',
            },
          ],
        },
        notifyLocalChange: false,
      );

      expect(firstReport.hasErrors, isTrue);
      expect(
        AppPreferencesService()
            .getString('pending_media_path_repair_quote_ids'),
        contains('q-media-fail'),
      );
      final rowAfterFail = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-media-fail'],
      ))
          .single;
      expect(
        rowAfterFail['delta_content'],
        contains('/old/container/media/images/retry_sample.jpg'),
        reason: '回滚后数据库中的旧路径应保持原样等待下次重试',
      );

      // 移除故障触发器后，即使下次合并没有任何新变更，也应自动重试并清空待修复队列
      await db.execute('DROP TRIGGER fail_media_ref_insert;');
      final retryReport = await dbService.importDataWithLWWMerge(
        {
          'schema_version': DatabaseSchemaManager.schemaVersion,
          'categories': <Map<String, dynamic>>[],
          'quotes': <Map<String, dynamic>>[],
        },
        notifyLocalChange: false,
      );

      expect(retryReport.hasErrors, isFalse);
      expect(
        AppPreferencesService()
            .getString('pending_media_path_repair_quote_ids'),
        isNull,
      );
      final rowAfterRetry = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-media-fail'],
      ))
          .single;
      expect(
        rowAfterRetry['delta_content'],
        isNot(contains('/old/container/media/images/retry_sample.jpg')),
      );
    });

    test(
        '非 WebDAV 合并默认触发 onLocalDataChanged，WebDAV 合并传 notifyLocalChange=false 不触发 (#1)',
        () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await AppPreferencesService().init();
      DatabaseService.setTestDatabase(db);
      final dbService = DatabaseService();

      var notifyCount = 0;
      final prevCallback = dbService.onLocalDataChanged;
      dbService.onLocalDataChanged = () => notifyCount++;
      addTearDown(() => dbService.onLocalDataChanged = prevCallback);

      await dbService.importDataWithLWWMerge(
        {
          'schema_version': DatabaseSchemaManager.schemaVersion,
          'categories': <Map<String, dynamic>>[],
          'quotes': [
            {
              'id': 'q-webdav-silent',
              'content': 'WebDAV 远端拉取合并',
              'date': '2026-05-12T10:00:00.000Z',
              'last_modified': '2026-05-12T10:00:00.000Z',
            },
          ],
        },
        notifyLocalChange: false,
      );
      expect(notifyCount, equals(0));

      await dbService.importDataWithLWWMerge({
        'schema_version': DatabaseSchemaManager.schemaVersion,
        'categories': <Map<String, dynamic>>[],
        'quotes': [
          {
            'id': 'q-localsend-notify',
            'content': 'LocalSend 本地导入合并',
            'date': '2026-05-13T10:00:00.000Z',
            'last_modified': '2026-05-13T10:00:00.000Z',
          },
        ],
      });
      expect(notifyCount, equals(1));
    });
  });
}
