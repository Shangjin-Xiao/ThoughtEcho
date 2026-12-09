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
  });
}
