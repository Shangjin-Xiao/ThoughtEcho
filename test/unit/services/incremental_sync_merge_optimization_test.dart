import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/services/database_backup_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/unified_log_service.dart';
import 'package:thoughtecho/utils/app_logger.dart';

class _RecordingLogService extends Fake implements UnifiedLogService {
  final List<String> warnings = <String>[];

  @override
  void debug(
    String message, {
    String? source,
    Object? error,
    StackTrace? stackTrace,
  }) {}

  @override
  void info(
    String message, {
    String? source,
    Object? error,
    StackTrace? stackTrace,
  }) {}

  @override
  void warning(
    String message, {
    String? source,
    Object? error,
    StackTrace? stackTrace,
  }) {
    warnings.add(message);
  }

  @override
  void error(
    String message, {
    String? source,
    Object? error,
    StackTrace? stackTrace,
  }) {}

  @override
  void log(
    UnifiedLogLevel level,
    String message, {
    String? source,
    Object? error,
    StackTrace? stackTrace,
  }) {
    if (level == UnifiedLogLevel.warning) {
      warnings.add(message);
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  Future<Database> openIsolatedMemoryDb() async {
    final db = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    await DatabaseSchemaManager().createTables(db);
    return db;
  }

  group('Stage B 懒加载 ext_attributes 与增量合并后置维护测试', () {
    test('LWW 合并中跳过/本地胜出行零加载 ext_attributes，仅远端胜出更新行懒加载并无损合并', () async {
      final recorder = _RecordingLogService();
      AppLogger.serviceForTesting = recorder;
      addTearDown(
        () => AppLogger.serviceForTesting = UnifiedLogService.instance,
      );

      final db = await openIsolatedMemoryDb();
      addTearDown(db.close);

      // 构造 3 条本地笔记：
      // q-skip 和 q-local-win 故意写入非法 JSON 的 ext_attributes：
      // 若 LWW 预取或解码了它们，会触发解析警告；懒加载模式下绝不会读取它们。
      await db.insert('quotes', {
        'id': 'q-skip',
        'content': 'same content',
        'date': '2026-01-01T00:00:00Z',
        'last_modified': '2026-01-05T00:00:00Z',
        'ext_attributes': '{corrupted_should_not_be_loaded',
        'is_deleted': 0,
      });
      await db.insert('quotes', {
        'id': 'q-local-win',
        'content': 'newer local',
        'date': '2026-01-01T00:00:00Z',
        'last_modified': '2026-01-10T00:00:00Z',
        'ext_attributes': '{corrupted_should_not_be_loaded',
        'is_deleted': 0,
      });
      await db.insert('quotes', {
        'id': 'q-remote-win',
        'content': 'old local',
        'date': '2026-01-01T00:00:00Z',
        'last_modified': '2026-01-02T00:00:00Z',
        'ext_attributes': jsonEncode({
          'local_key': 'preserve_me',
          'shared_key': 'old_val',
        }),
        'is_deleted': 0,
      });

      final backupService = DatabaseBackupService();
      final report = await backupService.importDataWithLWWMerge(
        db,
        {
          'categories': <Map<String, dynamic>>[],
          'quotes': [
            {
              'id': 'q-skip',
              'content': 'same content',
              'date': '2026-01-01T00:00:00Z',
              'last_modified': '2026-01-05T00:00:00Z',
              'ext_attributes': jsonEncode({'remote_key': 'ignored'}),
            },
            {
              'id': 'q-local-win',
              'content': 'older remote',
              'date': '2026-01-01T00:00:00Z',
              'last_modified': '2026-01-03T00:00:00Z',
              'ext_attributes': jsonEncode({'remote_key': 'ignored'}),
            },
            {
              'id': 'q-remote-win',
              'content': 'newer remote',
              'date': '2026-01-01T00:00:00Z',
              'last_modified': '2026-01-08T00:00:00Z',
              'ext_attributes': jsonEncode({
                'shared_key': 'new_val',
                'remote_key': 'added_val',
              }),
            },
          ],
        },
      );

      // 关键断言：q-skip 和 q-local-win 的损坏 ext_attributes 未被读取解析（无相关警告）
      expect(
        recorder.warnings.where((w) => w.contains('ext_attributes')),
        isEmpty,
      );
      expect(report.updatedQuotes, 1);
      expect(report.skippedQuotes, 2);
      expect(report.changedQuoteIds, equals(['q-remote-win']));

      // 验证 q-remote-win 的 ext_attributes 保留了本地独有键并覆盖了共享键
      final rows = await db.query(
        'quotes',
        columns: ['content', 'ext_attributes'],
        where: 'id = ?',
        whereArgs: ['q-remote-win'],
      );
      expect(rows.single['content'], 'newer remote');
      final mergedExt =
          jsonDecode(rows.single['ext_attributes'] as String) as Map;
      expect(mergedExt['local_key'], 'preserve_me');
      expect(mergedExt['shared_key'], 'new_val');
      expect(mergedExt['remote_key'], 'added_val');
    });

    test('零变更 LWW 合并跳过全量后置维护，且增量合并仅更新受影响子集的 media_references', () async {
      final db = await openIsolatedMemoryDb();
      DatabaseService.setTestDatabase(db);
      final dbService = DatabaseService();
      await dbService.init();
      addTearDown(() async {
        DatabaseService.clearTestDatabase();
        await db.close();
      });

      await db.insert('quotes', {
        'id': 'q-existing',
        'content': 'unchanged note',
        'date': '2026-01-01T00:00:00Z',
        'last_modified': '2026-01-05T00:00:00Z',
        'is_deleted': 0,
      });

      // 手动写入一条 media_references 哨兵记录（如果触发全表重建会被清掉）
      await db.insert('media_references', {
        'id': 'sentinel-ref',
        'file_path': 'media/images/sentinel.jpg',
        'quote_id': 'q-existing',
        'created_at': '2026-01-01T00:00:00Z',
      });

      // 1) 零变更 LWW 合并：hasAnyNoteDomainChanges == false，应完全跳过后置维护
      final zeroReport = await dbService.importDataWithLWWMerge({
        'categories': <Map<String, dynamic>>[],
        'quotes': [
          {
            'id': 'q-existing',
            'content': 'unchanged note',
            'date': '2026-01-01T00:00:00Z',
            'last_modified': '2026-01-05T00:00:00Z',
          },
        ],
      });
      expect(zeroReport.hasAnyNoteDomainChanges, isFalse);

      // 哨兵记录应保持原样（证明未触发全库 media_references 重建）
      final sentinelRows = await db.query(
        'media_references',
        where: 'id = ?',
        whereArgs: ['sentinel-ref'],
      );
      expect(sentinelRows.length, 1);

      // 2) 仅新增一条带媒体的笔记：增量后置维护只同步新笔记，不破坏 q-existing 的哨兵记录
      final deltaReport = await dbService.importDataWithLWWMerge({
        'categories': <Map<String, dynamic>>[],
        'quotes': [
          {
            'id': 'q-new',
            'content': 'new note',
            'delta_content': jsonEncode([
              {
                'insert': {'image': 'media/images/new_pic.jpg'},
              },
              {'insert': '\n'},
            ]),
            'date': '2026-01-06T00:00:00Z',
            'last_modified': '2026-01-06T00:00:00Z',
          },
        ],
      });
      expect(deltaReport.insertedQuotes, 1);
      expect(deltaReport.changedQuoteIds, equals(['q-new']));

      // 等待异步增量维护完成
      await Future<void>.delayed(const Duration(milliseconds: 200));

      final afterSentinel = await db.query(
        'media_references',
        where: 'id = ?',
        whereArgs: ['sentinel-ref'],
      );
      expect(afterSentinel.length, 1);
    });
  });
}
