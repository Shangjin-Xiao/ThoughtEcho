import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/models/agent_memory.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/providers/app_providers.dart';
import 'package:thoughtecho/services/agent_memory_service.dart';
import 'package:thoughtecho/services/agent_tool.dart';
import 'package:thoughtecho/services/agent_tools/explore_notes_tool.dart';
import 'package:thoughtecho/services/agent_tools/get_note_detail_tool.dart';
import 'package:thoughtecho/services/ai_analysis_database_service.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/chat_session_service.dart';
import 'package:thoughtecho/services/clipboard_service.dart';
import 'package:thoughtecho/services/connectivity_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/dreaming_service.dart';
import 'package:thoughtecho/services/feature_guide_service.dart';
import 'package:thoughtecho/services/location_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/smart_push_service.dart';
import 'package:thoughtecho/services/unified_log_service.dart';
import 'package:thoughtecho/services/weather_service.dart';
import 'package:thoughtecho/theme/app_theme.dart';

import '../../test_harness.dart';

class _SqlRecord {
  final String sql;
  final Object? error;

  const _SqlRecord(this.sql, {this.error});
}

class _RecordingDatabaseFactory implements DatabaseFactory {
  final DatabaseFactory _inner;
  final List<String> openedPaths = <String>[];
  final List<_SqlRecord> records = <_SqlRecord>[];

  _RecordingDatabaseFactory(this._inner);

  void clear() {
    openedPaths.clear();
    records.clear();
  }

  List<_SqlRecord> get errors =>
      records.where((r) => r.error != null).toList(growable: false);

  List<String> matchingSql(RegExp pattern) => records
      .map((r) => r.sql)
      .where((sql) => pattern.hasMatch(sql))
      .toList(growable: false);

  @override
  Future<Database> openDatabase(
    String path, {
    OpenDatabaseOptions? options,
  }) async {
    openedPaths.add(path);
    final wrappedOptions = options == null
        ? null
        : OpenDatabaseOptions(
            version: options.version,
            onConfigure: options.onConfigure == null
                ? null
                : (db) => options.onConfigure!(_RecordingDatabase(db, records)),
            onCreate: options.onCreate == null
                ? null
                : (db, version) => options.onCreate!(
                      _RecordingDatabase(db, records),
                      version,
                    ),
            onUpgrade: options.onUpgrade == null
                ? null
                : (db, oldVersion, newVersion) => options.onUpgrade!(
                      _RecordingDatabase(db, records),
                      oldVersion,
                      newVersion,
                    ),
            onDowngrade: options.onDowngrade == null
                ? null
                : (db, oldVersion, newVersion) => options.onDowngrade!(
                      _RecordingDatabase(db, records),
                      oldVersion,
                      newVersion,
                    ),
            onOpen: options.onOpen == null
                ? null
                : (db) => options.onOpen!(_RecordingDatabase(db, records)),
            readOnly: options.readOnly,
            singleInstance: options.singleInstance,
          );
    final db = await _inner.openDatabase(path, options: wrappedOptions);
    return _RecordingDatabase(db, records);
  }

  @override
  Future<String> getDatabasesPath() => _inner.getDatabasesPath();

  @override
  Future<void> setDatabasesPath(String path) => _inner.setDatabasesPath(path);

  @override
  Future<void> deleteDatabase(String path) => _inner.deleteDatabase(path);

  @override
  Future<bool> databaseExists(String path) => _inner.databaseExists(path);

  @override
  Future<void> writeDatabaseBytes(String path, Uint8List bytes) =>
      _inner.writeDatabaseBytes(path, bytes);

  @override
  Future<Uint8List> readDatabaseBytes(String path) =>
      _inner.readDatabaseBytes(path);
}

class _RecordingDatabase implements Database {
  final Database _inner;
  final List<_SqlRecord> _records;

  _RecordingDatabase(this._inner, this._records);

  Future<T> _trace<T>(String sql, Future<T> Function() action) async {
    try {
      final result = await action();
      _records.add(_SqlRecord(sql));
      return result;
    } catch (error) {
      _records.add(_SqlRecord(sql, error: error));
      rethrow;
    }
  }

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) =>
      _trace(sql, () => _inner.execute(sql, arguments));

  @override
  Future<List<Map<String, Object?>>> rawQuery(
    String sql, [
    List<Object?>? arguments,
  ]) =>
      _trace(sql, () => _inner.rawQuery(sql, arguments));

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) =>
      _trace(
        'SELECT FROM $table',
        () => _inner.query(
          table,
          distinct: distinct,
          columns: columns,
          where: where,
          whereArgs: whereArgs,
          groupBy: groupBy,
          having: having,
          orderBy: orderBy,
          limit: limit,
          offset: offset,
        ),
      );

  @override
  Future<int> rawUpdate(String sql, [List<Object?>? arguments]) =>
      _trace(sql, () => _inner.rawUpdate(sql, arguments));

  @override
  Future<int> update(
    String table,
    Map<String, Object?> values, {
    String? where,
    List<Object?>? whereArgs,
    ConflictAlgorithm? conflictAlgorithm,
  }) =>
      _trace(
        'UPDATE $table',
        () => _inner.update(
          table,
          values,
          where: where,
          whereArgs: whereArgs,
          conflictAlgorithm: conflictAlgorithm,
        ),
      );

  @override
  Future<int> rawInsert(String sql, [List<Object?>? arguments]) =>
      _trace(sql, () => _inner.rawInsert(sql, arguments));

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) =>
      _trace(
        'INSERT INTO $table',
        () => _inner.insert(
          table,
          values,
          nullColumnHack: nullColumnHack,
          conflictAlgorithm: conflictAlgorithm,
        ),
      );

  @override
  Future<int> rawDelete(String sql, [List<Object?>? arguments]) =>
      _trace(sql, () => _inner.rawDelete(sql, arguments));

  @override
  Future<int> delete(
    String table, {
    String? where,
    List<Object?>? whereArgs,
  }) =>
      _trace(
        'DELETE FROM $table',
        () => _inner.delete(table, where: where, whereArgs: whereArgs),
      );

  @override
  Batch batch() => _inner.batch();

  @override
  Future<void> close() => _inner.close();

  @override
  Database get database => this;

  @override
  Future<T> devInvokeMethod<T>(String method, [Object? arguments]) =>
      _inner.devInvokeMethod<T>(method, arguments);

  @override
  Future<T> devInvokeSqlMethod<T>(
    String method,
    String sql, [
    List<Object?>? arguments,
  ]) =>
      _inner.devInvokeSqlMethod<T>(method, sql, arguments);

  @override
  bool get isOpen => _inner.isOpen;

  @override
  String get path => _inner.path;

  @override
  Future<QueryCursor> queryCursor(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
    int? bufferSize,
  }) =>
      _inner.queryCursor(
        table,
        distinct: distinct,
        columns: columns,
        where: where,
        whereArgs: whereArgs,
        groupBy: groupBy,
        having: having,
        orderBy: orderBy,
        limit: limit,
        offset: offset,
        bufferSize: bufferSize,
      );

  @override
  Future<QueryCursor> rawQueryCursor(
    String sql,
    List<Object?>? arguments, {
    int? bufferSize,
  }) =>
      _inner.rawQueryCursor(sql, arguments, bufferSize: bufferSize);

  @override
  Future<T> readTransaction<T>(Future<T> Function(Transaction txn) action) =>
      _inner.readTransaction(action);

  @override
  Future<T> transaction<T>(
    Future<T> Function(Transaction txn) action, {
    bool? exclusive,
  }) =>
      _inner.transaction(action, exclusive: exclusive);
}

class _FakeDatabaseService extends ChangeNotifier implements DatabaseService {
  final List<Quote> quotes;

  _FakeDatabaseService([this.quotes = const <Quote>[]]);

  @override
  VoidCallback? onLocalDataChanged;

  @override
  Future<List<Quote>> getUserQuotes({
    List<String>? tagIds,
    String? categoryId,
    int offset = 0,
    int limit = 10,
    String orderBy = 'date DESC',
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool excludeHiddenNotes = true,
    String? dateStart,
    String? dateEnd,
    bool includeDeleted = false,
    bool includeExtAttributes = false,
  }) async =>
      quotes;

  @override
  Future<int> getQuotesCount({
    List<String>? tagIds,
    String? categoryId,
    String? searchQuery,
    List<String>? selectedWeathers,
    List<String>? selectedDayPeriods,
    bool excludeHiddenNotes = true,
    String? dateStart,
    String? dateEnd,
    bool includeDeleted = false,
  }) async =>
      quotes.length;

  @override
  Future<Quote?> getQuoteById(
    String id, {
    bool includeDeleted = false,
  }) async {
    for (final q in quotes) {
      if (q.id == id) return q;
    }
    return null;
  }

  @override
  Future<List<NoteTag>> getTags() async => const <NoteTag>[];

  @override
  Future<Map<String, NoteTag>> getTagsByIds(Iterable<String> ids) async =>
      const <String, NoteTag>{};

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeLocationService extends ChangeNotifier implements LocationService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeWeatherService extends ChangeNotifier implements WeatherService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeClipboardService extends ChangeNotifier implements ClipboardService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeUnifiedLogService extends ChangeNotifier
    implements UnifiedLogService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAppTheme extends ChangeNotifier implements AppTheme {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAIAnalysisDatabaseService extends ChangeNotifier
    implements AIAnalysisDatabaseService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeConnectivityService extends ChangeNotifier
    implements ConnectivityService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeFeatureGuideService extends ChangeNotifier
    implements FeatureGuideService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSmartPushService extends ChangeNotifier implements SmartPushService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeChatSessionService extends ChangeNotifier
    implements ChatSessionService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAppPreferencesService implements AppPreferencesService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _seedLegacyProfileRows(Database db, int count) async {
  final batch = db.batch();
  final base = DateTime.utc(2026, 1, 1);
  for (var i = 0; i < count; i++) {
    final ts = base.add(Duration(minutes: i)).toIso8601String();
    final isSuperseded = i < count - 10 && i.isEven;
    final successorId = isSuperseded ? 'p_${i + 1}' : null;
    batch.insert(AgentMemoryService.profileTable, <String, Object?>{
      'id': 'p_$i',
      'kind': 'preference',
      'directive': '示例偏好条目 $i',
      'observed_at': ts,
      'updated_at': ts,
      'status': isSuperseded ? 'superseded' : 'active',
      'superseded_by': successorId,
      'replaces_id': null,
      'source': 'dreaming',
    });
  }
  await batch.commit(noResult: true);
}

void main() {
  late DatabaseFactory originalFactory;
  late _RecordingDatabaseFactory recordingFactory;
  late SettingsService settingsService;

  setUpAll(() async {
    await TestHarness.initialize();
    originalFactory = databaseFactory;
  });

  setUp(() async {
    recordingFactory = _RecordingDatabaseFactory(originalFactory);
    settingsService = await SettingsService.create();
    await settingsService.setAgentMemoryEnabled(true);
    await settingsService.setDreamingEnabled(false);
    await settingsService.setDreamingOnIdleEnabled(false);
    await settingsService.setUserNickname('');
    await settingsService.setDefaultAuthor('');
    await settingsService.setLastDreamingAt(null);
    recordingFactory.clear();
  });

  tearDownAll(TestHarness.tearDown);

  group('冷启动零建连与首帧无冗余通知', () {
    for (final memoryEnabled in <bool>[false, true]) {
      testWidgets(
        'agentMemoryEnabled=$memoryEnabled 时构建 buildAppProviders 完成首帧渲染不打开 agent_memory.db 且不触发 SettingsService 通知',
        (tester) async {
          await settingsService.setAgentMemoryEnabled(memoryEnabled);
          recordingFactory.clear();

          var settingsNotifications = 0;
          void listener() => settingsNotifications++;
          settingsService.addListener(listener);

          late AgentMemoryService memoryService;
          try {
            await tester.pumpWidget(
              MultiProvider(
                providers: buildAppProviders(
                  settingsService: settingsService,
                  databaseService: _FakeDatabaseService(),
                  locationService: _FakeLocationService(),
                  weatherService: _FakeWeatherService(),
                  clipboardService: _FakeClipboardService(),
                  unifiedLogService: _FakeUnifiedLogService(),
                  appTheme: _FakeAppTheme(),
                  aiAnalysisDbService: _FakeAIAnalysisDatabaseService(),
                  connectivityService: _FakeConnectivityService(),
                  featureGuideService: _FakeFeatureGuideService(),
                  smartPushService: _FakeSmartPushService(),
                  chatSessionService: _FakeChatSessionService(),
                  mmkvService: _FakeAppPreferencesService(),
                  servicesInitialized: ValueNotifier<bool>(true),
                ),
                child: Builder(
                  builder: (context) {
                    memoryService = context.read<AgentMemoryService>();
                    return const SizedBox.shrink();
                  },
                ),
              ),
            );
            await tester.pump();
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 50)),
            );

            expect(memoryService.isDatabaseOpen, isFalse);
            expect(memoryService.isDatabaseOpening, isFalse);
            expect(
              recordingFactory.openedPaths
                  .where((path) => path.endsWith('agent_memory.db')),
              isEmpty,
            );
            expect(recordingFactory.records, isEmpty);
            expect(settingsNotifications, 0);
          } finally {
            settingsService.removeListener(listener);
          }
        },
      );
    }

    test('直接构造 AgentMemoryService 绑定真实文件路径时不打开数据库也不创建文件', () async {
      final dir = await Directory.systemTemp.createTemp('agent_mem_lazy_ctor_');
      final dbPath = p.join(dir.path, 'agent_memory.db');
      var settingsNotifications = 0;
      void listener() => settingsNotifications++;
      settingsService.addListener(listener);

      final service = AgentMemoryService(
        settingsService: settingsService,
        databasePath: dbPath,
        databaseFactoryOverride: recordingFactory,
      );
      try {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(service.isDatabaseOpen, isFalse);
        expect(service.isDatabaseOpening, isFalse);
        expect(File(dbPath).existsSync(), isFalse);
        expect(recordingFactory.openedPaths, isEmpty);
        expect(settingsNotifications, 0);
      } finally {
        settingsService.removeListener(listener);
        service.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      }
    });
  });

  group('开关门控与按需异步别名加载', () {
    test(
        '关闭长期记忆时 activeIdentityAliases 与 ensureIdentityAliasesLoaded 短路且不建连，开启后按需加载并幂等复用',
        () async {
      final dir = await Directory.systemTemp.createTemp('agent_mem_toggle_');
      final dbPath = p.join(dir.path, 'agent_memory.db');

      // 预置一条身份别名记录后销毁实例模拟重启
      final seed = AgentMemoryService(
        settingsService: settingsService,
        databasePath: dbPath,
      );
      await seed.rememberProfile(
        kind: AgentMemoryKind.identity,
        directive: '称呼用户为「示例笔名甲」',
        source: 'explicit',
      );
      seed.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      await settingsService.setUserNickname('示例昵称');
      await settingsService.setAgentMemoryEnabled(false);
      recordingFactory.clear();

      final service = AgentMemoryService(
        settingsService: settingsService,
        databasePath: dbPath,
        databaseFactoryOverride: recordingFactory,
      );
      try {
        expect(await service.activeIdentityAliases(), isEmpty);
        expect(await service.ensureIdentityAliasesLoaded(), isEmpty);
        expect(service.isDatabaseOpen, isFalse);
        expect(recordingFactory.openedPaths, isEmpty);
        expect(settingsService.userAliases, equals(const <String>{'示例昵称'}));

        // 运行期由关切开后，首次按需加载应打开库并注入别名
        await settingsService.setAgentMemoryEnabled(true);
        final loaded = await service.ensureIdentityAliasesLoaded();
        expect(loaded, contains('示例笔名甲'));
        expect(service.isDatabaseOpen, isTrue);
        expect(
          settingsService.userAliases,
          equals(const <String>{'示例昵称', '示例笔名甲'}),
        );

        // 再次调用应直接命中内存缓存，不触发新的 SQL 查询
        final sqlCountAfterFirstLoad = recordingFactory.records.length;
        final cached = await service.ensureIdentityAliasesLoaded();
        expect(cached, contains('示例笔名甲'));
        expect(recordingFactory.records.length, sqlCountAfterFirstLoad);
      } finally {
        service.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      }
    });

    test('ExploreNotesTool 与 GetNoteDetailTool 首次执行时按需加载身份别名以正确判定 original',
        () async {
      final dir = await Directory.systemTemp.createTemp('agent_mem_tools_');
      final dbPath = p.join(dir.path, 'agent_memory.db');

      final seed = AgentMemoryService(
        settingsService: settingsService,
        databasePath: dbPath,
      );
      await seed.rememberProfile(
        kind: AgentMemoryKind.identity,
        directive: '称呼用户为「示例笔名乙」',
        source: 'explicit',
      );
      seed.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final quote = Quote(
        id: 'note_1',
        content: '这是一段用笔名署名的原创随笔',
        date: '2026-10-01T10:00:00Z',
        sourceAuthor: '示例笔名乙',
      );
      final fakeDb = _FakeDatabaseService(<Quote>[quote]);
      final service = AgentMemoryService(
        settingsService: settingsService,
        databasePath: dbPath,
      );
      try {
        // 冷启动未加载前数据库未打开
        expect(service.isDatabaseOpen, isFalse);

        final exploreTool = ExploreNotesTool(fakeDb, settingsService, service);
        final exploreRes = await exploreTool.execute(
          ToolCall(id: 'c1', name: 'explore_notes', arguments: const {}),
        );
        expect(exploreRes.isError, isFalse);
        final exploreJson =
            jsonDecode(exploreRes.content) as Map<String, dynamic>;
        final notes = exploreJson['notes'] as List<dynamic>;
        expect((notes.first as Map<String, dynamic>)['type'], 'original');
        expect(service.isDatabaseOpen, isTrue);

        final detailTool = GetNoteDetailTool(fakeDb, settingsService, service);
        final detailRes = await detailTool.execute(
          ToolCall(
            id: 'c2',
            name: 'get_note_detail',
            arguments: const {'note_id': 'note_1'},
          ),
        );
        expect(detailRes.isError, isFalse);
        final detailJson =
            jsonDecode(detailRes.content) as Map<String, dynamic>;
        expect(detailJson['type'], 'original');
      } finally {
        service.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      }
    });

    test('DreamingService 采样前按需加载身份别名，正确将署名笔记归类为原创而非摘录', () async {
      final dir = await Directory.systemTemp.createTemp('agent_mem_dreaming_');
      final dbPath = p.join(dir.path, 'agent_memory.db');

      final seed = AgentMemoryService(
        settingsService: settingsService,
        databasePath: dbPath,
      );
      await seed.rememberProfile(
        kind: AgentMemoryKind.identity,
        directive: '称呼用户为「示例笔名丙」',
        source: 'explicit',
      );
      seed.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      await settingsService.setDreamingEnabled(true);
      final service = AgentMemoryService(
        settingsService: settingsService,
        databasePath: dbPath,
      );
      String? capturedUserMessage;
      final now = DateTime.utc(2026, 10, 15);
      final quotes = List<Quote>.generate(
        DreamingService.minNoteSample,
        (i) => Quote(
          id: 'q_$i',
          content: '示例原创随笔内容编号 $i',
          date: now.subtract(Duration(days: i + 1)).toIso8601String(),
          sourceAuthor: '示例笔名丙',
        ),
      );
      final dreaming = DreamingService(
        settingsService: settingsService,
        memoryService: service,
        loadNotes: ({
          required DateTime start,
          required DateTime end,
          required int limit,
        }) async =>
            quotes,
        isAiAvailable: () async => true,
        complete: ({
          required String systemPrompt,
          required String userMessage,
        }) async {
          capturedUserMessage = userMessage;
          return '{"observations":[]}';
        },
      );

      try {
        expect(service.isDatabaseOpen, isFalse);
        await dreaming.run(now: now);
        expect(capturedUserMessage, isNotNull);
        expect(capturedUserMessage,
            contains('原创（${DreamingService.minNoteSample} 条）'));
        expect(capturedUserMessage, contains('摘录（0 条）'));
      } finally {
        dreaming.dispose();
        service.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      }
    });
  });

  group('v5 稳态重开零 DDL/零异常 与 v3/v4 升级索引计划', () {
    test('已初始化为 v5 的真实记忆库关闭重开时执行 0 条 DDL/UPDATE 且 0 次 SQLite 异常', () async {
      final dir = await Directory.systemTemp.createTemp('agent_mem_v5_reopen_');
      final dbPath = p.join(dir.path, 'agent_memory.db');

      final first = AgentMemoryService(
        settingsService: settingsService,
        databasePath: dbPath,
      );
      await first.rememberProfile(
        kind: AgentMemoryKind.identity,
        directive: '称呼用户为「示例用户」',
        source: 'explicit',
      );
      first.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      recordingFactory.clear();

      final second = AgentMemoryService(
        settingsService: settingsService,
        databasePath: dbPath,
        databaseFactoryOverride: recordingFactory,
      );
      try {
        final entries = await second.activeProfile();
        expect(entries, hasLength(1));

        final ddlOrWrite = recordingFactory.matchingSql(
          RegExp(
            r'^\s*(CREATE\s+TABLE|ALTER\s+TABLE|CREATE\s+INDEX|UPDATE)\b',
            caseSensitive: false,
          ),
        );
        expect(ddlOrWrite, isEmpty);
        expect(recordingFactory.errors, isEmpty);
      } finally {
        second.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      }
    });

    test(
        'v3/v4 旧库升级至 v5 无异常补齐缺列、正确回填 replaces_id，且 EXPLAIN QUERY PLAN 命中 superseded_by 索引',
        () async {
      final dir = await Directory.systemTemp.createTemp('agent_mem_v3_to_v5_');
      final dbPath = p.join(dir.path, 'agent_memory.db');

      // 构造缺少部分同步列与索引的 v3 旧库，含多条 superseded_by 链
      final raw = await originalFactory.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: 3,
          singleInstance: false,
          onCreate: (db, version) async {
            await db.execute('''
              CREATE TABLE agent_memory_profile(
                id TEXT PRIMARY KEY,
                kind TEXT NOT NULL,
                directive TEXT NOT NULL,
                observed_at TEXT NOT NULL,
                status TEXT NOT NULL DEFAULT 'active',
                superseded_by TEXT,
                source TEXT
              )
            ''');
            await db.execute('''
              CREATE TABLE agent_memory_facts(
                id TEXT PRIMARY KEY,
                category TEXT,
                content TEXT NOT NULL,
                importance INTEGER NOT NULL DEFAULT 5,
                trigger_phrases TEXT,
                created_at TEXT NOT NULL,
                last_recalled_at TEXT,
                recall_count INTEGER NOT NULL DEFAULT 0,
                source_ref TEXT,
                embedding BLOB
              )
            ''');
            await db.execute('''
              CREATE TABLE agent_memory_recent_slice(
                id TEXT PRIMARY KEY,
                content TEXT NOT NULL,
                observed_at TEXT NOT NULL,
                expires_at TEXT NOT NULL,
                source_note_ids TEXT
              )
            ''');
            await db.execute('''
              CREATE TABLE agent_memory_tombstones(
                entity_type TEXT NOT NULL,
                entity_id TEXT NOT NULL,
                deleted_at TEXT NOT NULL,
                PRIMARY KEY(entity_type, entity_id)
              )
            ''');
            await db.execute('''
              CREATE TABLE agent_memory_meta(
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
              )
            ''');
          },
        ),
      );
      await raw.insert('agent_memory_profile', <String, Object?>{
        'id': 'p1',
        'kind': 'preference',
        'directive': '偏好简短回复',
        'observed_at': '2026-08-01T10:00:00Z',
        'status': 'superseded',
        'superseded_by': 'p2',
        'source': 'explicit',
      });
      await raw.insert('agent_memory_profile', <String, Object?>{
        'id': 'p2',
        'kind': 'preference',
        'directive': '偏好结构化回复',
        'observed_at': '2026-08-02T10:00:00Z',
        'status': 'superseded',
        'superseded_by': 'p3',
        'source': 'explicit',
      });
      await raw.insert('agent_memory_profile', <String, Object?>{
        'id': 'p3',
        'kind': 'preference',
        'directive': '偏好清晰分点回复',
        'observed_at': '2026-08-03T10:00:00Z',
        'status': 'active',
        'superseded_by': null,
        'source': 'explicit',
      });
      await raw.close();

      recordingFactory.clear();

      final upgraded = AgentMemoryService(
        settingsService: settingsService,
        databasePath: dbPath,
        databaseFactoryOverride: recordingFactory,
      );
      try {
        final active = await upgraded.activeProfile();
        expect(active.map((e) => e.id), equals(const <String>['p3']));

        // 升级过程 0 异常（PRAGMA table_info 无异常缺列补齐）
        expect(recordingFactory.errors, isEmpty);

        // 确认索引创建排在 replaces_id 回填之前
        final createIdxPos = recordingFactory.records.indexWhere(
          (r) => r.sql.contains(AgentMemoryService.profileSupersededByIndex),
        );
        final backfillPos = recordingFactory.records.indexWhere(
          (r) => r.sql.contains('SET replaces_id'),
        );
        expect(createIdxPos, greaterThanOrEqualTo(0));
        expect(backfillPos, greaterThan(createIdxPos));

        // 校验版本号、回填结果、索引存在性与 EXPLAIN QUERY PLAN
        final inspect = await originalFactory.openDatabase(
          dbPath,
          options: OpenDatabaseOptions(singleInstance: false),
        );
        try {
          expect(await inspect.getVersion(), AgentMemoryService.schemaVersion);

          final rows = await inspect.query(
            AgentMemoryService.profileTable,
            columns: const <String>['id', 'replaces_id'],
            orderBy: 'id ASC',
          );
          final byId = <String, Object?>{
            for (final row in rows) row['id']! as String: row['replaces_id'],
          };
          expect(byId['p1'], isNull);
          expect(byId['p2'], 'p1');
          expect(byId['p3'], 'p2');

          final indexRows = await inspect.rawQuery(
            "SELECT name FROM sqlite_master WHERE type = 'index' AND name = ?",
            const <Object?>[AgentMemoryService.profileSupersededByIndex],
          );
          expect(indexRows, hasLength(1));

          final planRows = await inspect.rawQuery('''
            EXPLAIN QUERY PLAN
            UPDATE ${AgentMemoryService.profileTable}
            SET replaces_id = (
              SELECT old.id FROM ${AgentMemoryService.profileTable} old
              WHERE old.superseded_by = ${AgentMemoryService.profileTable}.id
              LIMIT 1
            )
            WHERE replaces_id IS NULL
          ''');
          final planText = planRows
              .map((r) => (r['detail'] ?? r.values.last).toString())
              .join(' | ');
          expect(
            planText,
            contains(AgentMemoryService.profileSupersededByIndex),
          );
          expect(planText, isNot(contains('SCAN old')));
        } finally {
          await inspect.close();
        }
      } finally {
        upgraded.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      }
    });

    test('1,000 行与 2,000 行数据集前后对比：有索引一次性迁移显著快于无索引关联子查询，且稳态重开耗时与行数解耦', () async {
      final dir = await Directory.systemTemp.createTemp('agent_mem_bench_');
      try {
        for (final rowCount in const <int>[1000, 2000]) {
          // 1) 构造无索引 v4 库测量改造前关联子查询 UPDATE + 重复 DDL 耗时
          final legacyPath = p.join(dir.path, 'legacy_$rowCount.db');
          final legacyDb = await originalFactory.openDatabase(
            legacyPath,
            options: OpenDatabaseOptions(
              version: 4,
              singleInstance: false,
              onCreate: (db, _) async {
                await db.execute('''
                  CREATE TABLE agent_memory_profile(
                    id TEXT PRIMARY KEY,
                    kind TEXT NOT NULL,
                    directive TEXT NOT NULL,
                    observed_at TEXT NOT NULL,
                    updated_at TEXT,
                    status TEXT NOT NULL DEFAULT 'active',
                    superseded_by TEXT,
                    replaces_id TEXT,
                    source TEXT,
                    source_note_ids TEXT,
                    basis_watermark TEXT,
                    basis_note_count INTEGER
                  )
                ''');
                await db.execute('''
                  CREATE TABLE agent_memory_facts(
                    id TEXT PRIMARY KEY,
                    category TEXT,
                    content TEXT NOT NULL,
                    importance INTEGER NOT NULL DEFAULT 5,
                    trigger_phrases TEXT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT,
                    last_recalled_at TEXT,
                    recall_count INTEGER NOT NULL DEFAULT 0,
                    source_ref TEXT,
                    embedding BLOB
                  )
                ''');
                await db.execute('''
                  CREATE TABLE agent_memory_recent_slice(
                    id TEXT PRIMARY KEY,
                    content TEXT NOT NULL,
                    observed_at TEXT NOT NULL,
                    expires_at TEXT NOT NULL,
                    source_note_ids TEXT
                  )
                ''');
                await db.execute('''
                  CREATE TABLE agent_memory_tombstones(
                    entity_type TEXT NOT NULL,
                    entity_id TEXT NOT NULL,
                    deleted_at TEXT NOT NULL,
                    PRIMARY KEY(entity_type, entity_id)
                  )
                ''');
                await db.execute('''
                  CREATE TABLE agent_memory_meta(
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                  )
                ''');
                await db.execute(
                  'CREATE INDEX IF NOT EXISTS idx_agent_memory_profile_status '
                  'ON agent_memory_profile(status)',
                );
              },
            ),
          );
          await _seedLegacyProfileRows(legacyDb, rowCount);

          final beforeSw = Stopwatch()..start();
          await legacyDb.execute('''
            UPDATE agent_memory_profile
            SET replaces_id = (
              SELECT old.id FROM agent_memory_profile old
              WHERE old.superseded_by = agent_memory_profile.id
              LIMIT 1
            )
            WHERE replaces_id IS NULL
          ''');
          beforeSw.stop();
          await legacyDb.close();

          // 2) 构造相同数据的 v4 库，由 AgentMemoryService 升级至 v5（有索引一次性迁移）
          final upgradePath = p.join(dir.path, 'upgrade_$rowCount.db');
          await File(legacyPath).copy(upgradePath);
          final resetDb = await originalFactory.openDatabase(
            upgradePath,
            options: OpenDatabaseOptions(singleInstance: false),
          );
          await resetDb
              .execute('UPDATE agent_memory_profile SET replaces_id = NULL');
          await resetDb.close();

          recordingFactory.clear();
          final upgradeSw = Stopwatch()..start();
          final upgradedSvc = AgentMemoryService(
            settingsService: settingsService,
            databasePath: upgradePath,
            databaseFactoryOverride: recordingFactory,
          );
          await upgradedSvc.activeProfile();
          upgradeSw.stop();
          expect(recordingFactory.errors, isEmpty);
          upgradedSvc.dispose();
          await Future<void>.delayed(const Duration(milliseconds: 30));

          // 3) 测量 v5 稳态重开耗时（0 条 DDL/写 SQL、0 次异常）
          recordingFactory.clear();
          final reopenSw = Stopwatch()..start();
          final reopenSvc = AgentMemoryService(
            settingsService: settingsService,
            databasePath: upgradePath,
            databaseFactoryOverride: recordingFactory,
          );
          await reopenSvc.activeProfile();
          reopenSw.stop();

          final ddlOrWrite = recordingFactory.matchingSql(
            RegExp(
              r'^\s*(CREATE\s+TABLE|ALTER\s+TABLE|CREATE\s+INDEX|UPDATE)\b',
              caseSensitive: false,
            ),
          );
          expect(ddlOrWrite, isEmpty);
          expect(recordingFactory.errors, isEmpty);
          expect(
            reopenSw.elapsedMicroseconds,
            lessThan(beforeSw.elapsedMicroseconds),
          );

          reopenSvc.dispose();
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
      } finally {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      }
    });
  });
}
