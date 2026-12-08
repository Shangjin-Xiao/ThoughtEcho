import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/database_health_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('DatabaseHealthService Query Tracking Tests', () {
    late DatabaseHealthService service;

    setUp(() {
      service = DatabaseHealthService();
    });

    test('initial state should be empty', () {
      final report = service.getQueryPerformanceReport();
      expect(report['totalQueries'], 0);
      expect(report['cacheHits'], 0);
      expect(report['cacheHitRate'], '0%');
      expect(report['queryTypes'], isEmpty);
    });

    test('recordQueryStats should track multiple query types correctly', () {
      service.recordQueryStats('SELECT', 10);
      service.recordQueryStats('SELECT', 20);
      service.recordQueryStats('INSERT', 30);

      final report = service.getQueryPerformanceReport();
      expect(report['totalQueries'], 3);

      final queryTypes = report['queryTypes'] as Map<String, dynamic>;
      expect(queryTypes.containsKey('SELECT'), true);
      expect(queryTypes.containsKey('INSERT'), true);

      expect(queryTypes['SELECT']['count'], 2);
      expect(queryTypes['SELECT']['totalTime'], '30ms');
      expect(queryTypes['SELECT']['avgTime'], '15.00ms');

      expect(queryTypes['INSERT']['count'], 1);
      expect(queryTypes['INSERT']['totalTime'], '30ms');
      expect(queryTypes['INSERT']['avgTime'], '30.00ms');
    });

    test('recordCacheHit should update cache hit rate correctly', () {
      service.recordQueryStats('SELECT', 10); // total 1
      service.recordCacheHit(); // hit 1

      var report = service.getQueryPerformanceReport();
      expect(report['totalQueries'], 1);
      expect(report['cacheHits'], 1);
      expect(report['cacheHitRate'], '100.00%');

      service.recordQueryStats('SELECT', 10); // total 2
      report = service.getQueryPerformanceReport();
      expect(report['totalQueries'], 2);
      expect(report['cacheHits'], 1);
      expect(report['cacheHitRate'], '50.00%');

      service.recordQueryStats('SELECT', 10); // total 3
      service.recordQueryStats('SELECT', 10); // total 4
      report = service.getQueryPerformanceReport();
      expect(report['totalQueries'], 4);
      expect(report['cacheHits'], 1);
      expect(report['cacheHitRate'], '25.00%');
    });

    test('avgTime should handle query stats correctly', () {
      service.recordQueryStats('DELETE', 100);
      final report = service.getQueryPerformanceReport();
      expect(report['queryTypes']['DELETE']['avgTime'], '100.00ms');
    });
  });

  group('DatabaseHealthService Local Quote Selection', () {
    late DatabaseHealthService service;

    setUp(() {
      service = DatabaseHealthService();
    });

    test('allNotes 仅接受短且单行的笔记', () {
      final longContent = '长内容' * 40;

      expect(
        service.isEligibleOfflineQuoteContent(
          '这是一条适合首页展示的短笔记',
          offlineQuoteSource: 'allNotes',
        ),
        isTrue,
      );
      expect(
        service.isEligibleOfflineQuoteContent(
          longContent,
          offlineQuoteSource: 'allNotes',
        ),
        isFalse,
      );
      expect(
        service.isEligibleOfflineQuoteContent(
          '第一行\n第二行',
          offlineQuoteSource: 'allNotes',
        ),
        isFalse,
      );
    });

    test('tagOnly 需要每日一言标签且内容足够短', () {
      expect(
        service.isEligibleOfflineQuoteContent(
          '带标签的短笔记',
          offlineQuoteSource: 'tagOnly',
          requiresHitokotoTag: true,
        ),
        isTrue,
      );
      expect(
        service.isEligibleOfflineQuoteContent(
          '未带标签的短笔记',
          offlineQuoteSource: 'tagOnly',
          requiresHitokotoTag: false,
        ),
        isFalse,
      );
      expect(
        service.isEligibleOfflineQuoteContent(
          '超长内容' * 40,
          offlineQuoteSource: 'tagOnly',
          requiresHitokotoTag: true,
        ),
        isFalse,
      );
    });

    test('allNotes 与仅使用本地笔记开关无关', () {
      expect(
        service.isEligibleOfflineQuoteContent(
          '离线回退时也能展示的短笔记',
          offlineQuoteSource: 'allNotes',
        ),
        isTrue,
      );
    });
  });

  group('DatabaseHealthService Startup Diagnostic', () {
    late DatabaseHealthService service;
    late Directory tempDirectory;
    late Database database;
    late String databasePath;

    setUp(() async {
      service = DatabaseHealthService();
      tempDirectory = await Directory.systemTemp.createTemp(
        'thoughtecho_database_diagnostic_',
      );
      databasePath = path.join(tempDirectory.path, 'thoughtecho.db');
      database = await databaseFactory.openDatabase(databasePath);
      await database.execute('CREATE TABLE quotes (id TEXT PRIMARY KEY)');
      await database.execute('CREATE TABLE categories (id TEXT PRIMARY KEY)');
      await database.execute(
        'CREATE TABLE quote_tags (quote_id TEXT, tag_id TEXT)',
      );
      await database.setVersion(20);
    });

    tearDown(() async {
      await database.close();
      await tempDirectory.delete(recursive: true);
    });

    test('匹配路径的合法空库不会被判定为异常', () async {
      final diagnostic = await service.inspectStartupDatabase(
        database,
        expectedPath: databasePath,
      );

      expect(diagnostic.pathsMatch, isTrue);
      expect(diagnostic.fileExists, isTrue);
      expect(diagnostic.requiredTablesPresent, isTrue);
      expect(diagnostic.quoteCount, 0);
      expect(diagnostic.isSuspicious, isFalse);
    });

    test('路径不匹配时报告异常且日志不泄露完整路径', () async {
      final expectedPath = path.join(tempDirectory.path, 'expected.db');

      final diagnostic = await service.inspectStartupDatabase(
        database,
        expectedPath: expectedPath,
      );
      final safeMessage = diagnostic.toSafeLogMessage();

      expect(diagnostic.pathsMatch, isFalse);
      expect(diagnostic.isSuspicious, isTrue);
      expect(safeMessage, isNot(contains(tempDirectory.path)));
      expect(safeMessage, contains('expectedFingerprint='));
      expect(safeMessage, contains('actualFingerprint='));
    });

    test('诊断只读取数据并返回笔记数量和数据库版本', () async {
      await database.insert('quotes', {'id': 'quote-1'});

      final diagnostic = await service.inspectStartupDatabase(
        database,
        expectedPath: databasePath,
      );

      expect(diagnostic.quoteCount, 1);
      expect(diagnostic.databaseVersion, 20);
      expect(diagnostic.isSuspicious, isFalse);
    });

    test('getDatabaseHealthInfo 与 performStartupHealthCheck 能够安全处理数据库统计返回的数据类型',
        () async {
      await database.insert('categories', {'id': 'cat-1'});
      await database
          .insert('quote_tags', {'quote_id': 'quote-1', 'tag_id': 'cat-1'});

      final info = await service.getDatabaseHealthInfo(database);
      expect(info['category_count'], 1);
      expect(info['tag_relation_count'], 1);

      await expectLater(
        service.performStartupHealthCheck(database, expectedPath: databasePath),
        completes,
      );
    });

    test('getDatabaseHealthInfo 在 COUNT 返回非 int 数值类型时安全转换而不崩溃', () async {
      final fakeDb = _NonIntCountDatabase();
      final info = await service.getDatabaseHealthInfo(fakeDb);
      expect(info['category_count'], 3);
      expect(info['tag_relation_count'], 7);
    });

    test('readCountForTest 能安全解析各种数值和空值类型', () {
      expect(service.readCountForTest({'count': 42}, 'count'), 42);
      expect(service.readCountForTest({'count': 42.0}, 'count'), 42);
      expect(service.readCountForTest({'count': 0}, 'count'), 0);
      expect(service.readCountForTest({'count': null}, 'count'), 0);
      expect(service.readCountForTest({'count': '42'}, 'count'), 42);
      expect(service.readCountForTest({'count': '42.5'}, 'count'), 42);
      expect(service.readCountForTest({'count': 'invalid'}, 'count'), 0);
      expect(service.readCountForTest({'count': 'NaN'}, 'count'), 0);
      expect(service.readCountForTest({'count': 'Infinity'}, 'count'), 0);
      expect(service.readCountForTest({'count': '-Infinity'}, 'count'), 0);
      expect(service.readCountForTest({'count': double.nan}, 'count'), 0);
      expect(service.readCountForTest({'count': double.infinity}, 'count'), 0);
      expect(service.readCountForTest({}, 'count'), 0);
    });
  });

  group('DatabaseHealthService Tag Consistency and Cleanup', () {
    late DatabaseHealthService service;
    late Database database;

    setUp(() async {
      service = DatabaseHealthService();
      database = await databaseFactory.openDatabase(inMemoryDatabasePath);
      await database.execute('''
        CREATE TABLE quotes (
          id TEXT PRIMARY KEY,
          content TEXT,
          category_id TEXT
        )
      ''');
      await database.execute('''
        CREATE TABLE categories (
          id TEXT PRIMARY KEY,
          name TEXT
        )
      ''');
      await database.execute('''
        CREATE TABLE quote_tags (
          quote_id TEXT,
          tag_id TEXT
        )
      ''');
    });

    tearDown(() async {
      await database.close();
    });

    test('checkTagDataConsistency 检测孤立关联、重复关联与无效分类引用', () async {
      // 插入正常分类和笔记
      await database.insert('categories', {'id': 'cat-1', 'name': '分类1'});
      await database.insert(
          'quotes', {'id': 'q-1', 'content': '内容1', 'category_id': 'cat-1'});

      // 1. 孤立 quote_tags（引用不存在的 quote_id）
      await database.insert(
          'quote_tags', {'quote_id': 'non-existent-quote', 'tag_id': 'cat-1'});

      // 2. 孤立 quote_tags（引用不存在的 tag_id）
      await database.insert(
          'quote_tags', {'quote_id': 'q-1', 'tag_id': 'non-existent-cat'});

      // 3. 重复标签关联
      await database
          .insert('quote_tags', {'quote_id': 'q-1', 'tag_id': 'cat-1'});
      await database
          .insert('quote_tags', {'quote_id': 'q-1', 'tag_id': 'cat-1'});

      // 4. 无效分类引用
      await database.insert('quotes',
          {'id': 'q-2', 'content': '内容2', 'category_id': 'invalid-cat'});

      final report = await service.checkTagDataConsistency(database);

      expect(report['orphanedQuoteTags'], 1);
      expect(report['orphanedCategoryReferences'], 1);
      expect(report['duplicateTagRelations'], 1);
      final issues = report['issues'] as List;
      expect(issues.length, 4);
    });

    test('cleanupTagDataInconsistencies 正确清理不一致的数据', () async {
      await database.insert('categories', {'id': 'cat-1', 'name': '分类1'});
      await database.insert(
          'quotes', {'id': 'q-1', 'content': '内容1', 'category_id': 'cat-1'});

      // 孤立关联
      await database.insert(
          'quote_tags', {'quote_id': 'non-existent-quote', 'tag_id': 'cat-1'});
      await database.insert(
          'quote_tags', {'quote_id': 'q-1', 'tag_id': 'non-existent-cat'});

      // 重复关联
      await database
          .insert('quote_tags', {'quote_id': 'q-1', 'tag_id': 'cat-1'});
      await database
          .insert('quote_tags', {'quote_id': 'q-1', 'tag_id': 'cat-1'});

      // 无效分类引用
      await database.insert('quotes',
          {'id': 'q-2', 'content': '内容2', 'category_id': 'invalid-cat'});

      final success = await service.cleanupTagDataInconsistencies(database);
      expect(success, isTrue);

      // 再次检查一致性，应无异常
      final report = await service.checkTagDataConsistency(database);
      expect(report['orphanedQuoteTags'], 0);
      expect(report['orphanedCategoryReferences'], 0);
      expect(report['duplicateTagRelations'], 0);
      final issues = report['issues'] as List;
      expect(issues, isEmpty);

      // 确认无效分类引用已置空
      final q2Result =
          await database.query('quotes', where: 'id = ?', whereArgs: ['q-2']);
      expect(q2Result.first['category_id'], isNull);

      // 确认重复关联保留了1条
      final tagRelations = await database.query('quote_tags',
          where: 'quote_id = ? AND tag_id = ?', whereArgs: ['q-1', 'cat-1']);
      expect(tagRelations.length, 1);
    });
  });

  group('DatabaseHealthService Maintenance and Memory Store Quote Selection',
      () {
    late DatabaseHealthService service;
    late Database database;

    setUp(() async {
      service = DatabaseHealthService();
      database = await databaseFactory.openDatabase(inMemoryDatabasePath);
    });

    tearDown(() async {
      await database.close();
    });

    test('performDatabaseMaintenance 执行 VACUUM, ANALYZE, REINDEX 并触发进度回调',
        () async {
      final progressLog = <String>[];
      final result = await service.performDatabaseMaintenance(
        database,
        onProgress: (msg) => progressLog.add(msg),
      );

      expect(result['success'], isTrue);
      expect(result['message'], '数据库维护完成');
      expect(progressLog, contains('正在更新数据库统计信息...'));
      expect(progressLog, contains('正在整理数据库碎片...'));
      expect(progressLog, contains('正在优化索引...'));
      expect(progressLog, contains('维护完成！'));
    });

    test('performDatabaseMaintenance 失败时返回结构化错误而不是字符串插值', () async {
      await database.close();
      final result = await service.performDatabaseMaintenance(database);

      expect(result['success'], isFalse);
      expect(result['error'], isNotNull);
      expect(result['errorCode'], 'maintenance_failed');
      expect(result['statusCode'], 'maintenance_failed');
      expect(result['message'], '维护失败');
      expect(result['message'], isNot(contains('DatabaseException')));
    });

    test('内存引用逻辑过滤规则验证', () {
      final eligibleQuote = Quote(
        id: '1',
        content: '短内容',
        date: '2023-01-01',
        tagIds: [DatabaseHealthService.dailyQuoteTagId],
      );

      expect(
        service.isEligibleOfflineQuoteContent(
          eligibleQuote.content,
          offlineQuoteSource: 'tagOnly',
          requiresHitokotoTag: true,
        ),
        isTrue,
      );

      final multiLineQuote = Quote(
        id: '2',
        content: '第一行\n第二行',
        date: '2023-01-01',
      );

      expect(
        service.isEligibleOfflineQuoteContent(
          multiLineQuote.content,
          offlineQuoteSource: 'allNotes',
        ),
        isFalse,
      );
    });

    test('runBoundedQueryPlannerOptimize 校验只读标志、SQLite 版本并复位 analysis_limit',
        () async {
      final spy = _FakePlannerDatabase(database, sqliteVersion: '3.22.0');
      expect(
        await service.runBoundedQueryPlannerOptimize(
          spy,
          isReadOnlyConnection: true,
        ),
        isFalse,
      );
      expect(spy.executedSql, isEmpty);

      // SQLite 3.22 (Android API 28) 不支持 analysis_limit，必须跳过 PRAGMA optimize
      expect(await service.runBoundedQueryPlannerOptimize(spy), isFalse);
      expect(
        spy.executedSql.any((sql) => sql.contains('PRAGMA optimize')),
        isFalse,
      );

      // 可写且 SQLite >= 3.32.0 时执行并在 finally 中复位 analysis_limit = 0
      final ran = await service.runBoundedQueryPlannerOptimize(database);
      expect(ran, isTrue);
      final limitRows = await database.rawQuery('PRAGMA analysis_limit');
      expect(limitRows.first.values.first, equals(0));
    });
  });
}

class _FakePlannerDatabase implements Database {
  _FakePlannerDatabase(this._inner, {required this.sqliteVersion});

  final Database _inner;
  final String sqliteVersion;
  final List<String> executedSql = <String>[];

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) {
    executedSql.add(sql);
    return _inner.execute(sql, arguments);
  }

  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) async {
    if (sql.contains('sqlite_version()')) {
      return <Map<String, Object?>>[
        <String, Object?>{'ver': sqliteVersion},
      ];
    }
    return _inner.rawQuery(sql, arguments);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NonIntCountDatabase implements Database {
  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) async {
    if (sql.contains('FROM categories')) {
      return [
        {'count': 3.0}
      ];
    }
    if (sql.contains('FROM quote_tags')) {
      return [
        {'count': 7.0}
      ];
    }
    return [{}];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
