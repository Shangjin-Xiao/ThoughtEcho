/// Basic unit tests for DatabaseService
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';

import '../../test_harness.dart';

void main() {
  setUpAll(() async {
    await TestHarness.initialize();
  });

  group('DatabaseService Tests', () {
    late DatabaseService databaseService;

    setUp(() {
      databaseService = DatabaseService();
    });

    test('should create DatabaseService instance', () {
      expect(databaseService, isNotNull);
    });

    test('should create Quote model correctly', () {
      final quote = Quote(
        content: '测试内容',
        date: DateTime.now().toIso8601String(),
      );

      expect(quote.content, equals('测试内容'));
      expect(quote.date, isNotEmpty);
    });

    test('should create NoteTag model correctly', () {
      final category = NoteTag(id: 'test-id', name: '测试分类');

      expect(category.id, equals('test-id'));
      expect(category.name, equals('测试分类'));
    });

    test(
        'init keeps corrupt empty-name category row non-fatal and advances dataMutationEpoch',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('db_service_tag_fallback_');
      final originalDbPath = await databaseFactory.getDatabasesPath();
      Database? seedDb;
      Database? dirtyDb;
      addTearDown(() async {
        if (seedDb != null && seedDb.isOpen) {
          await seedDb.close();
        }
        if (dirtyDb != null && dirtyDb.isOpen) {
          await dirtyDb.close();
        }
        DatabaseService.clearTestDatabase();
        await databaseFactory.setDatabasesPath(originalDbPath);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      await databaseFactory.setDatabasesPath(tempDir.path);
      DatabaseService.clearTestDatabase();

      final dbPath = p.join(tempDir.path, 'thoughtecho.db');
      seedDb = await databaseFactory.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: DatabaseSchemaManager.schemaVersion,
          onCreate: (db, version) async {
            await DatabaseSchemaLifecycle.standard().createCurrentSchema(db);
          },
        ),
      );
      await seedDb.close();
      seedDb = null;

      final service = DatabaseService.forTesting();
      final initialEpoch = DatabaseService.tryGetDataMutationEpoch(service);
      try {
        await service.init();
        expect(service.isInitialized, isTrue);
        expect(
          DatabaseService.tryGetDataMutationEpoch(service),
          greaterThan(initialEpoch ?? -1),
        );
      } finally {
        service.dispose();
        await DatabaseService.closeDatabase();
        DatabaseService.clearTestDatabase();
      }

      // 写入含空名称的脏分类行，验证快速路径 NoteTag.fromMap 抛错时 init 仍可正常完成
      dirtyDb = await databaseFactory.openDatabase(dbPath);
      await dirtyDb.insert('categories', <String, Object?>{
        'id': 'corrupt-empty-name',
        'name': '',
        'is_default': 0,
      });
      await dirtyDb.close();
      dirtyDb = null;

      final secondService = DatabaseService.forTesting();
      try {
        await secondService.init();
        expect(secondService.isInitialized, isTrue);
      } finally {
        secondService.dispose();
        await DatabaseService.closeDatabase();
        DatabaseService.clearTestDatabase();
      }
    });

    test('refreshAllData publishes latest categories to watchTags subscribers',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('db_service_refresh_tags_');
      final originalDbPath = await databaseFactory.getDatabasesPath();
      addTearDown(() async {
        DatabaseService.clearTestDatabase();
        await databaseFactory.setDatabasesPath(originalDbPath);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      await databaseFactory.setDatabasesPath(tempDir.path);
      DatabaseService.clearTestDatabase();

      final service = DatabaseService.forTesting();
      try {
        // 未初始化时调用 refreshAllData 不应抛错或误建连。
        expect(() => service.refreshAllData(), returnsNormally);

        await service.init();
        expect(service.isInitialized, isTrue);

        final emissions = <List<NoteTag>>[];
        final sub = service.watchTags().listen(emissions.add);
        addTearDown(sub.cancel);

        // 等待 watchTags() 首次推送。
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(emissions, isNotEmpty);
        final initialCount = emissions.length;

        // 模拟外部同步/恢复直接写入 categories 后仅调用 refreshAllData()。
        await service.database.insert('categories', <String, Object?>{
          'id': 'synced-tag-1',
          'name': '同步标签',
          'is_default': 0,
        });

        service.refreshAllData();

        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (emissions.length <= initialCount &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        expect(emissions.length, greaterThan(initialCount));
        expect(
          emissions.last.any((tag) => tag.id == 'synced-tag-1'),
          isTrue,
        );

        // 验证删除同样会同步推送，避免弹窗保留已删除标签缓存。
        final countBeforeDelete = emissions.length;
        await service.database.delete(
          'categories',
          where: 'id = ?',
          whereArgs: ['synced-tag-1'],
        );
        service.refreshAllData();

        final deleteDeadline = DateTime.now().add(const Duration(seconds: 3));
        while (emissions.length <= countBeforeDelete &&
            DateTime.now().isBefore(deleteDeadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        expect(emissions.length, greaterThan(countBeforeDelete));
        expect(
          emissions.last.any((tag) => tag.id == 'synced-tag-1'),
          isFalse,
        );
      } finally {
        service.dispose();
        // dispose 后再次调用 refreshAllData 不应抛错。
        expect(() => service.refreshAllData(), returnsNormally);
        await DatabaseService.closeDatabase();
        DatabaseService.clearTestDatabase();
      }
    });
  });
}
