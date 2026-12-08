import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/models/chat_message.dart';
import 'package:thoughtecho/services/chat_session_service.dart';

import '../../test_harness.dart';

class _FakeDatabase implements Database, Transaction {
  _FakeDatabase({this.sessionsQueryResult = const <Map<String, Object?>>[]});

  final List<Map<String, Object?>> sessionsQueryResult;
  int chatSessionsInsertCount = 0;
  int chatMessagesInsertCount = 0;
  int chatSessionsUpdateCount = 0;
  final Completer<void> unblockWrites = Completer<void>();

  @override
  Future<T> transaction<T>(Future<T> Function(Transaction txn) action,
      {bool? exclusive}) async {
    return await action(this);
  }

  @override
  Future<int> insert(
    String table,
    Map<String, Object?> values, {
    String? nullColumnHack,
    ConflictAlgorithm? conflictAlgorithm,
  }) async {
    await unblockWrites.future;
    if (table == 'chat_sessions') {
      chatSessionsInsertCount++;
    } else if (table == 'chat_messages') {
      chatMessagesInsertCount++;
    }
    return 1;
  }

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
  }) async {
    if (table == 'chat_sessions') {
      return sessionsQueryResult;
    }
    return const <Map<String, Object?>>[];
  }

  @override
  Future<int> update(
    String table,
    Map<String, Object?> values, {
    String? where,
    List<Object?>? whereArgs,
    ConflictAlgorithm? conflictAlgorithm,
  }) async {
    await unblockWrites.future;
    if (table == 'chat_sessions') {
      chatSessionsUpdateCount++;
    }
    return 1;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(milliseconds: 400),
  Duration interval = const Duration(milliseconds: 10),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (condition()) return;
    await Future<void>.delayed(interval);
  }
  fail('Condition not met within $timeout');
}

void main() {
  setUpAll(() async {
    await TestHarness.initialize();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('ChatSessionService startup race handling', () {
    test(
      'read waits and restores session after database is injected',
      () async {
        final service = ChatSessionService(openOwnDatabase: false);
        final now = DateTime.now().toIso8601String();
        final db = _FakeDatabase(
          sessionsQueryResult: <Map<String, Object?>>[
            <String, Object?>{
              'id': 'session-1',
              'session_type': 'note',
              'note_id': 'note-1',
              'title': 'Recovered',
              'created_at': now,
              'last_active_at': now,
              'is_pinned': 0,
            },
          ],
        );

        var resolved = false;
        final pending = service.getLatestSessionForNote('note-1').then((value) {
          resolved = true;
          return value;
        });

        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(resolved, isFalse);

        service.setDatabase(db);

        final result = await pending;
        expect(result, isNotNull);
        expect(result!.id, equals('session-1'));
        expect(resolved, isTrue);
      },
    );

    test('createSession waits and persists after database injection', () async {
      final service = ChatSessionService(openOwnDatabase: false);
      final db = _FakeDatabase();
      db.unblockWrites.complete();
      final sessionFuture = service.createSession(
        sessionType: 'note',
        noteId: 'note-2',
        title: 'Early chat',
      );

      var finished = false;
      sessionFuture.then((_) => finished = true);

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(finished, isFalse);

      service.setDatabase(db);
      final session = await sessionFuture;
      expect(session.noteId, equals('note-2'));
      expect(db.chatSessionsInsertCount, equals(1));
    });

    test('addMessage waits and persists after database injection', () async {
      final service = ChatSessionService(openOwnDatabase: false);
      final db = _FakeDatabase();
      db.unblockWrites.complete();
      final messageFuture = service.addMessage(
        'session-pending',
        ChatMessage(
          id: 'msg-1',
          content: 'hello',
          isUser: true,
          role: 'user',
          timestamp: DateTime.now(),
        ),
      );

      var messageFinished = false;
      messageFuture.then((_) => messageFinished = true);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(messageFinished, isFalse);

      service.setDatabase(db);
      await messageFuture;
      await _waitFor(() => messageFinished);
      expect(db.chatMessagesInsertCount, equals(1));
      expect(db.chatSessionsUpdateCount, equals(1));
    });

    test(
      'write operations queue when database not ready and flush later',
      () async {
        final service = ChatSessionService(openOwnDatabase: false);
        final message = ChatMessage(
          id: 'queued-msg',
          content: 'queued',
          isUser: true,
          role: 'user',
          timestamp: DateTime.now(),
        );

        final messageFuture = service.addMessage('queued-session', message);

        final db = _FakeDatabase();
        service.setDatabase(db);
        db.unblockWrites.complete();

        await messageFuture;

        await _waitFor(() => db.chatMessagesInsertCount == 1);
        expect(db.chatMessagesInsertCount, equals(1));
        expect(db.chatSessionsUpdateCount, equals(1));
      },
    );
  });

  group('ChatSessionService independent chat database', () {
    late Directory tempDir;
    late String databasePath;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('chat_session_test_');
      databasePath = path.join(tempDir.path, 'chat.db');
    });

    tearDown(() async {
      await deleteDatabase(databasePath);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('opens its own chat database without main database injection',
        () async {
      final service = ChatSessionService(databasePath: databasePath);

      final session = await service.createSession(
        sessionType: 'agent',
        title: 'AI Chat',
      );
      await service.addMessage(
        session.id,
        ChatMessage(
          id: 'message-1',
          content: 'hello from independent chat db',
          isUser: true,
          role: 'user',
          timestamp: DateTime.now(),
        ),
      );

      final messages = await service.getMessages(session.id);
      final db = await openDatabase(databasePath);
      final tables = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table'",
      );
      await db.close();

      expect(messages, hasLength(1));
      expect(messages.single.content, contains('independent chat db'));
      expect(tables.map((row) => row['name']), contains('chat_sessions'));
      expect(tables.map((row) => row['name']), isNot(contains('quotes')));
      await service.close();
    });

    test(
        'getMessages filters out corrupted message rows while returning valid ones',
        () async {
      final db = await openDatabase(databasePath);
      await db.execute('''
        CREATE TABLE chat_sessions(
          id TEXT PRIMARY KEY,
          session_type TEXT NOT NULL DEFAULT 'note',
          note_id TEXT,
          title TEXT NOT NULL DEFAULT '',
          created_at TEXT NOT NULL,
          last_active_at TEXT NOT NULL,
          is_pinned INTEGER NOT NULL DEFAULT 0
        )
      ''');
      await db.execute('''
        CREATE TABLE chat_messages(
          id TEXT PRIMARY KEY,
          session_id TEXT NOT NULL,
          role TEXT NOT NULL DEFAULT 'user',
          content TEXT NOT NULL DEFAULT '',
          created_at TEXT NOT NULL,
          included_in_context INTEGER NOT NULL DEFAULT 1,
          meta_json TEXT,
          content_format TEXT,
          delta_json TEXT
        )
      ''');

      final now = DateTime.now().toIso8601String();
      await db.insert('chat_sessions', {
        'id': 'session-1',
        'session_type': 'agent',
        'title': 'Mixed Row Session',
        'created_at': now,
        'last_active_at': now,
        'is_pinned': 0,
      });

      // 插入一条合法记录
      await db.insert('chat_messages', {
        'id': 'valid-msg-1',
        'session_id': 'session-1',
        'role': 'user',
        'content': 'valid message content',
        'created_at': now,
        'included_in_context': 1,
      });
      // 插入一条空 ID 的损坏记录
      await db.insert('chat_messages', {
        'id': '',
        'session_id': 'session-1',
        'role': 'assistant',
        'content': 'corrupted message without id',
        'created_at': now,
        'included_in_context': 1,
      });
      await db.close();

      final service = ChatSessionService(databasePath: databasePath);
      final messages = await service.getMessages('session-1');
      expect(messages, hasLength(1));
      expect(messages.first.id, equals('valid-msg-1'));
      expect(messages.first.content, equals('valid message content'));

      await service.close();
    });

    test('repairs legacy chat_messages missing rich content columns', () async {
      final legacyDb = await openDatabase(databasePath);
      await legacyDb.execute('''
        CREATE TABLE chat_sessions(
          id TEXT PRIMARY KEY,
          session_type TEXT NOT NULL DEFAULT 'note',
          note_id TEXT,
          title TEXT NOT NULL DEFAULT '',
          created_at TEXT NOT NULL,
          last_active_at TEXT NOT NULL,
          is_pinned INTEGER NOT NULL DEFAULT 0
        )
      ''');
      await legacyDb.execute('''
        CREATE TABLE chat_messages(
          id TEXT PRIMARY KEY,
          session_id TEXT NOT NULL,
          role TEXT NOT NULL DEFAULT 'user',
          content TEXT NOT NULL DEFAULT '',
          created_at TEXT NOT NULL,
          included_in_context INTEGER NOT NULL DEFAULT 1,
          meta_json TEXT
        )
      ''');
      await legacyDb.setVersion(1);
      await legacyDb.close();

      final service = ChatSessionService(databasePath: databasePath);
      final session = await service.createSession(
        sessionType: 'agent',
        title: 'Migrated chat',
      );
      await service.addMessage(
        session.id,
        ChatMessage(
          id: 'message-1',
          content: 'hello',
          isUser: true,
          role: 'user',
          timestamp: DateTime.now(),
        ),
      );

      final messages = await service.getMessages(session.id);

      expect(messages, hasLength(1));
      expect(messages.single.contentFormat, isNull);
      expect(messages.single.deltaJson, isNull);
      await service.close();
    });

    test('searches titles and message bodies with hit snippets', () async {
      final service = ChatSessionService(databasePath: databasePath);
      final session = await service.createSession(
        sessionType: 'agent',
        title: 'Weekly reflection',
      );
      await service.addMessage(
        session.id,
        ChatMessage(
          id: 'message-1',
          content:
              'A long prefix that should not be returned as the only preview. '
              'The important keyword appears near the end with useful context.',
          isUser: false,
          role: 'assistant',
          timestamp: DateTime.now(),
        ),
      );

      final results = await service.searchSessions('keyword');

      expect(results, hasLength(1));
      expect(results.single.session.id, session.id);
      expect(results.single.snippet, contains('keyword'));
      expect(results.single.snippet, contains('important'));
      expect(results.single.snippet.startsWith('A long prefix'), isFalse);
      expect(results.single.isTruncated, isTrue);
      await service.close();
    });

    test('loads history overviews for multiple sessions in one batch',
        () async {
      final service = ChatSessionService(databasePath: databasePath);
      final first = await service.createSession(
        sessionType: 'agent',
        title: 'First',
      );
      final second = await service.createSession(
        sessionType: 'agent',
        title: 'Second',
      );
      await service.addMessage(
        first.id,
        ChatMessage(
          id: 'first-message',
          content: '第一段对话正文',
          isUser: true,
          timestamp: DateTime.now(),
        ),
      );
      await service.addMessage(
        second.id,
        ChatMessage(
          id: 'second-message',
          content: '第二段对话正文',
          isUser: false,
          timestamp: DateTime.now(),
        ),
      );

      final overviews = await service.getSessionOverviews([
        first.id,
        second.id,
      ]);

      expect(overviews[first.id]?.messageCount, 1);
      expect(overviews[first.id]?.snippet, '第一段对话正文');
      expect(overviews[second.id]?.messageCount, 1);
      expect(overviews[second.id]?.snippet, '第二段对话正文');
      await service.close();
    });

    test(
        'loads history overviews across multiple chunks (>500 sessions) via batch',
        () async {
      final testDir =
          Directory.systemTemp.createTempSync('chat_db_test_batch_overviews_');
      final dbPath = path.join(testDir.path, 'chat.db');
      var service = ChatSessionService(
        databasePath: dbPath,
        openOwnDatabase: true,
      );
      await service.init();
      try {
        final db = await databaseFactory.openDatabase(dbPath);
        final batch = db.batch();
        const totalSessions = 505;
        final ids = <String>[];
        final now = DateTime.now().toIso8601String();

        for (var i = 0; i < totalSessions; i++) {
          final id = 'session-$i';
          ids.add(id);
          batch.insert('chat_sessions', {
            'id': id,
            'session_type': 'agent',
            'title': 'Session $i',
            'created_at': now,
            'last_active_at': now,
            'is_pinned': 0,
          });
          batch.insert('chat_messages', {
            'id': 'msg-$i',
            'session_id': id,
            'role': 'user',
            'content': 'Content $i',
            'created_at': now,
            'included_in_context': 1,
          });
        }
        await batch.commit(noResult: true);
        await db.close();
        await service.close();

        service = ChatSessionService(
          databasePath: dbPath,
          openOwnDatabase: true,
        );
        await service.init();

        final overviews = await service.getSessionOverviews(ids);
        expect(overviews.length, totalSessions);
        expect(overviews['session-0']?.messageCount, 1);
        expect(overviews['session-0']?.snippet, 'Content 0');
        expect(overviews['session-504']?.messageCount, 1);
        expect(overviews['session-504']?.snippet, 'Content 504');
      } finally {
        await service.close();
        await deleteDatabase(dbPath);
        if (testDir.existsSync()) {
          testDir.deleteSync(recursive: true);
        }
      }
    });

    test('migrates legacy chat tables from main database idempotently',
        () async {
      final mainDbPath = path.join(tempDir.path, 'main.db');
      final mainDb = await openDatabase(mainDbPath);
      await mainDb.execute('''
        CREATE TABLE chat_sessions(
          id TEXT PRIMARY KEY,
          session_type TEXT NOT NULL DEFAULT 'note',
          note_id TEXT,
          title TEXT NOT NULL DEFAULT '',
          created_at TEXT NOT NULL,
          last_active_at TEXT NOT NULL,
          is_pinned INTEGER NOT NULL DEFAULT 0
        )
      ''');
      await mainDb.execute('''
        CREATE TABLE chat_messages(
          id TEXT PRIMARY KEY,
          session_id TEXT NOT NULL,
          role TEXT NOT NULL DEFAULT 'user',
          content TEXT NOT NULL DEFAULT '',
          created_at TEXT NOT NULL,
          included_in_context INTEGER NOT NULL DEFAULT 1,
          meta_json TEXT,
          content_format TEXT,
          delta_json TEXT
        )
      ''');
      final now = DateTime.now().toIso8601String();
      await mainDb.insert('chat_sessions', {
        'id': 'legacy-session',
        'session_type': 'agent',
        'note_id': null,
        'title': 'Legacy chat',
        'created_at': now,
        'last_active_at': now,
        'is_pinned': 0,
      });
      await mainDb.insert('chat_messages', {
        'id': 'legacy-message',
        'session_id': 'legacy-session',
        'role': 'user',
        'content': 'old chat content',
        'created_at': now,
        'included_in_context': 1,
        'meta_json': null,
        'content_format': null,
        'delta_json': null,
      });

      final service = ChatSessionService(databasePath: databasePath);
      await service.init();
      await service.migrateFromMainDatabase(mainDb);
      await mainDb.insert('chat_sessions', {
        'id': 'late-legacy-session',
        'session_type': 'agent',
        'note_id': null,
        'title': 'Late legacy chat',
        'created_at': now,
        'last_active_at': now,
        'is_pinned': 0,
      });
      await service.migrateFromMainDatabase(mainDb);

      final sessions = await service.getAllSessions();
      final messages = await service.getMessages('legacy-session');

      expect(sessions.map((s) => s.id), contains('legacy-session'));
      expect(sessions.map((s) => s.id), isNot(contains('late-legacy-session')));
      expect(messages, hasLength(1));
      expect(messages.single.content, 'old chat content');

      await service.close();
      await mainDb.close();
      await deleteDatabase(mainDbPath);
    });

    test('migration repairs injected target database before reading metadata',
        () async {
      final mainDbPath = path.join(tempDir.path, 'main_injected.db');
      final injectedDbPath = path.join(tempDir.path, 'injected_chat.db');
      final mainDb = await openDatabase(mainDbPath);
      final injectedDb = await openDatabase(injectedDbPath);
      await mainDb.execute('''
        CREATE TABLE chat_sessions(
          id TEXT PRIMARY KEY,
          session_type TEXT NOT NULL DEFAULT 'note',
          note_id TEXT,
          title TEXT NOT NULL DEFAULT '',
          created_at TEXT NOT NULL,
          last_active_at TEXT NOT NULL,
          is_pinned INTEGER NOT NULL DEFAULT 0
        )
      ''');
      await mainDb.execute('''
        CREATE TABLE chat_messages(
          id TEXT PRIMARY KEY,
          session_id TEXT NOT NULL,
          role TEXT NOT NULL DEFAULT 'user',
          content TEXT NOT NULL DEFAULT '',
          created_at TEXT NOT NULL,
          included_in_context INTEGER NOT NULL DEFAULT 1,
          meta_json TEXT,
          content_format TEXT,
          delta_json TEXT
        )
      ''');
      final now = DateTime.now().toIso8601String();
      await mainDb.insert('chat_sessions', {
        'id': 'legacy-injected-session',
        'session_type': 'agent',
        'note_id': null,
        'title': 'Legacy injected chat',
        'created_at': now,
        'last_active_at': now,
        'is_pinned': 0,
      });

      final service = ChatSessionService(openOwnDatabase: false);
      service.setDatabase(injectedDb);
      await service.migrateFromMainDatabase(mainDb);

      final sessions = await service.getAllSessions();
      final metadata = await injectedDb.query('chat_metadata');

      expect(sessions.map((s) => s.id), contains('legacy-injected-session'));
      expect(
        metadata.map((row) => row['key']),
        contains('legacy_main_db_chat_migration_complete'),
      );

      await mainDb.close();
      await injectedDb.close();
      await deleteDatabase(mainDbPath);
      await deleteDatabase(injectedDbPath);
    });

    test(
        'deleteSessions deletes multiple sessions and their messages in a single batch',
        () async {
      final dbPath = path.join(
        Directory.systemTemp.createTempSync('chat_db_test_batch_').path,
        'chat.db',
      );
      final service = ChatSessionService(
        databasePath: dbPath,
        openOwnDatabase: true,
      );

      final s1 = await service.createSession(
        sessionType: 'agent',
        title: 'Session 1',
      );
      final s2 = await service.createSession(
        sessionType: 'agent',
        title: 'Session 2',
      );
      final s3 = await service.createSession(
        sessionType: 'agent',
        title: 'Session 3',
      );

      await service.addMessage(
        s1.id,
        ChatMessage(
          id: 'msg-1',
          content: 'Hello in session 1',
          isUser: true,
          role: 'user',
          timestamp: DateTime.now(),
        ),
      );
      await service.addMessage(
        s2.id,
        ChatMessage(
          id: 'msg-2',
          content: 'Hello in session 2',
          isUser: true,
          role: 'user',
          timestamp: DateTime.now(),
        ),
      );
      await service.addMessage(
        s3.id,
        ChatMessage(
          id: 'msg-3',
          content: 'Hello in session 3',
          isUser: true,
          role: 'user',
          timestamp: DateTime.now(),
        ),
      );

      expect((await service.getMessages(s1.id)).length, 1);
      expect((await service.getMessages(s2.id)).length, 1);
      expect((await service.getMessages(s3.id)).length, 1);

      await service.deleteSessions([s1.id, s2.id]);

      final remainingSessions = await service.getAllSessions();
      final remainingIds = remainingSessions.map((s) => s.id).toList();
      expect(remainingIds, contains(s3.id));
      expect(remainingIds, isNot(contains(s1.id)));
      expect(remainingIds, isNot(contains(s2.id)));

      expect(await service.getMessages(s1.id), isEmpty);
      expect(await service.getMessages(s2.id), isEmpty);
      expect((await service.getMessages(s3.id)).length, 1);

      await service.close();
      await deleteDatabase(dbPath);
    });

    test('deleteSessions with empty list does nothing', () async {
      final dbPath = path.join(
        Directory.systemTemp.createTempSync('chat_db_test_empty_').path,
        'chat.db',
      );
      final service = ChatSessionService(
        databasePath: dbPath,
        openOwnDatabase: true,
      );

      await service.deleteSessions([]);

      await service.close();
      await deleteDatabase(dbPath);
    });

    test('getMessageCount and getSessionOverviews safely handle message counts',
        () async {
      final tempDir =
          Directory.systemTemp.createTempSync('chat_db_test_counts_');
      final dbPath = path.join(tempDir.path, 'chat.db');
      final service = ChatSessionService(
        databasePath: dbPath,
        openOwnDatabase: true,
      );

      try {
        final session = await service.createSession(
          sessionType: 'note',
          title: 'Count Test Session',
        );

        expect(await service.getMessageCount(session.id), equals(0));

        await service.addMessage(
          session.id,
          ChatMessage(
            id: 'msg-1',
            isUser: true,
            content: 'Hello world',
            timestamp: DateTime.now(),
          ),
        );

        expect(await service.getMessageCount(session.id), equals(1));

        final overviews = await service.getSessionOverviews([session.id]);
        expect(overviews[session.id]?.messageCount, equals(1));
        expect(overviews[session.id]?.snippet, equals('Hello world'));

        // 验证 togglePin 切换状态无异常
        await service.togglePin(session.id);
        final sessionsPinned = await service.getAllSessions();
        expect(sessionsPinned.firstWhere((s) => s.id == session.id).isPinned,
            isTrue);

        await service.togglePin(session.id);
        final sessionsUnpinned = await service.getAllSessions();
        expect(sessionsUnpinned.firstWhere((s) => s.id == session.id).isPinned,
            isFalse);
      } finally {
        await service.close();
        await deleteDatabase(dbPath);
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      }
    });

    test('addColumnIfMissing 严格验证表名、列名与列定义防止 SQL 注入', () async {
      final service = ChatSessionService();
      final db = await openDatabase(inMemoryDatabasePath);
      await db.execute('CREATE TABLE chat_sessions (id TEXT PRIMARY KEY)');
      try {
        // 非法表名
        expect(
          () => service.addColumnIfMissing(
            db,
            tableName: 'sessions; DROP TABLE sessions;--',
            columnName: 'valid_col',
            definition: 'TEXT',
          ),
          throwsArgumentError,
        );

        // 非法列名
        expect(
          () => service.addColumnIfMissing(
            db,
            tableName: 'chat_sessions',
            columnName: 'bad col',
            definition: 'TEXT',
          ),
          throwsArgumentError,
        );

        // 非法列定义注入载荷
        expect(
          () => service.addColumnIfMissing(
            db,
            tableName: 'chat_sessions',
            columnName: 'col1',
            definition: 'TEXT; DROP TABLE chat_sessions;--',
          ),
          throwsArgumentError,
        );
        expect(
          () => service.addColumnIfMissing(
            db,
            tableName: 'chat_sessions',
            columnName: 'col2',
            definition: 'TEXT DEFAULT (SELECT sql FROM sqlite_master)',
          ),
          throwsArgumentError,
        );

        // 合法列添加
        await service.addColumnIfMissing(
          db,
          tableName: 'chat_sessions',
          columnName: 'test_safe_col',
          definition: "TEXT DEFAULT 'safe'",
        );
        final columns = await db
            .rawQuery('SELECT * FROM pragma_table_info(?)', ['chat_sessions']);
        expect(columns.any((c) => c['name'] == 'test_safe_col'), isTrue);
      } finally {
        await service.close();
        await db.close();
      }
    });

    test('safeParseIntForTest 能够正确解析跨平台 String 计数并在坏值时安全兜底', () {
      expect(ChatSessionService.safeParseIntForTest(42), 42);
      expect(ChatSessionService.safeParseIntForTest('42'), 42);
      expect(ChatSessionService.safeParseIntForTest('42.0'), 42);
      expect(ChatSessionService.safeParseIntForTest(null), 0);
      expect(ChatSessionService.safeParseIntForTest('invalid', 5), 5);
      expect(ChatSessionService.safeParseIntForTest('NaN', 0), 0);
      expect(ChatSessionService.safeParseIntForTest('Infinity', 0), 0);
    });

    test('tryCreateSession 在底层数据库写入失败时返回 null 且不触发 notifyListeners', () async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      final service = ChatSessionService(openOwnDatabase: false);
      var notifyCount = 0;
      service.addListener(() => notifyCount++);
      try {
        // 未建 chat_sessions 表，写入必然触发真实 SQLite DatabaseException
        service.setDatabase(db);
        final failed = await service.tryCreateSession(
          sessionType: 'agent',
          title: '写入失败会话',
        );
        expect(failed, isNull);
        expect(notifyCount, 0);

        // 恢复表结构后再次调用应正常落库并通知监听者
        await db.execute('''
          CREATE TABLE chat_sessions (
            id TEXT PRIMARY KEY,
            session_type TEXT NOT NULL,
            note_id TEXT,
            title TEXT NOT NULL,
            created_at TEXT NOT NULL,
            last_active_at TEXT NOT NULL,
            updated_at TEXT,
            is_pinned INTEGER DEFAULT 0
          )
        ''');
        final created = await service.tryCreateSession(
          sessionType: 'agent',
          title: '恢复后正常会话',
        );
        expect(created, isNotNull);
        expect(notifyCount, 1);
        expect(await service.sessionExists(created!.id), isTrue);
      } finally {
        await service.close();
        await db.close();
      }
    });

    test(
        'chat.db v3 persists rowid watermark metadata and getRecentAgentSessions honors limit with activity order',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('chat_v3_watermark_');
      final chatPath = path.join(tempDir.path, 'chat.db');
      final mainDb = await openDatabase(inMemoryDatabasePath);
      ChatSessionService? first;
      ChatSessionService? reopened;
      ChatSessionService? third;
      Database? rawDb;
      Database? verifyDb;
      try {
        first = ChatSessionService(databasePath: chatPath);
        for (var i = 0; i < 5; i++) {
          final session = await first.createSession(
            sessionType: 'agent',
            title: 'Agent-$i',
          );
          if (i == 3) {
            await first.togglePin(session.id);
          }
          await first.addMessage(
            session.id,
            ChatMessage(
              id: 'm-$i',
              content: 'hello $i',
              isUser: true,
              role: 'user',
              timestamp: DateTime.utc(2026, 3, 1, 10, i),
            ),
          );
        }
        await first.migrateFromMainDatabase(mainDb);
        await first.close();
        first = null;

        // Re-open on steady-state v3 database and verify persisted watermark + bounded query
        reopened = ChatSessionService(databasePath: chatPath);
        final limited = await ChatSessionService.getRecentAgentSessions(
          reopened,
          limit: 2,
        );
        expect(limited, hasLength(2));
        expect(
          limited.map((s) => s.title).toList(),
          equals(['Agent-4', 'Agent-3']),
        );
        final allPaged = await reopened.getAllSessions(limit: 2);
        expect(allPaged.first.isPinned, isTrue);
        expect(allPaged.first.title, equals('Agent-3'));
        await reopened.close();
        reopened = null;

        // Append a raw offsetless legacy row directly and verify incremental rowid > watermark detects & normalizes it on next open
        rawDb = await openDatabase(chatPath);
        final metaBefore = await rawDb.query(
          'chat_metadata',
          where: 'key = ?',
          whereArgs: const ['chat_schema_v3_state'],
        );
        expect(metaBefore, hasLength(1));
        final decodedBefore = jsonDecode(metaBefore.first['value'] as String)
            as Map<String, dynamic>;
        expect(decodedBefore['v'], equals(ChatSessionService.schemaVersion));
        expect(decodedBefore['sMax'], greaterThanOrEqualTo(5));
        expect(decodedBefore['mMax'], greaterThanOrEqualTo(5));
        expect(decodedBefore['sOff'], equals(0));
        expect(decodedBefore['mOff'], equals(0));
        final oldSMax = decodedBefore['sMax'] as int;

        await rawDb.insert('chat_sessions', {
          'id': 'legacy-appended',
          'session_type': 'agent',
          'title': 'Legacy Offsetless',
          'created_at': '2026-03-02T12:00:00.000',
          'last_active_at': '2026-03-02T12:00:00.000',
          'updated_at': '',
          'is_pinned': 0,
        });
        await rawDb.close();
        rawDb = null;

        third = ChatSessionService(databasePath: chatPath);
        final boundedMixed = await ChatSessionService.getRecentAgentSessions(
          third,
          limit: 2,
        );
        expect(boundedMixed, hasLength(2));
        final all = await third.getAgentSessions();
        expect(all.any((s) => s.id == 'legacy-appended'), isTrue);
        await third.close();
        third = null;

        verifyDb = await openDatabase(chatPath);
        final normalizedRows = await verifyDb.query(
          'chat_sessions',
          where: 'id = ?',
          whereArgs: const ['legacy-appended'],
        );
        expect(normalizedRows, hasLength(1));
        expect(
          normalizedRows.first['created_at'],
          equals('2026-03-02T12:00:00.000000'),
        );
        expect(
          normalizedRows.first['last_active_at'],
          equals('2026-03-02T12:00:00.000000'),
        );
        expect(
          normalizedRows.first['updated_at'],
          equals('2026-03-02T12:00:00.000000'),
        );

        final metaAfter = await verifyDb.query(
          'chat_metadata',
          where: 'key = ?',
          whereArgs: const ['chat_schema_v3_state'],
        );
        expect(metaAfter, hasLength(1));
        final decodedAfter = jsonDecode(metaAfter.first['value'] as String)
            as Map<String, dynamic>;
        expect(decodedAfter['sMax'], greaterThan(oldSMax));
        expect(decodedAfter['sOff'], equals(1));
      } finally {
        await first?.close();
        await reopened?.close();
        await third?.close();
        if (rawDb != null && rawDb.isOpen) {
          await rawDb.close();
        }
        if (verifyDb != null && verifyDb.isOpen) {
          await verifyDb.close();
        }
        await mainDb.close();
        await deleteDatabase(chatPath);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    test(
        'chat.db v3 detects MAX(rowid) reuse after deleting tail session and keeps getRecentAgentSessions accurate with offsetless rows',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('chat_v3_rowid_reuse_');
      final chatPath = path.join(tempDir.path, 'chat.db');
      ChatSessionService? first;
      ChatSessionService? reopened;
      Database? rawDb;
      Database? verifyDb;
      try {
        first = ChatSessionService(databasePath: chatPath);
        final s1 = await first.createSession(sessionType: 'agent', title: 'S1');
        final s2 = await first.createSession(sessionType: 'agent', title: 'S2');
        expect(s1.id, isNotEmpty);
        await first.close();
        first = null;

        // 删除最大 rowid 行后再插入新行以复用相同 MAX(rowid)
        rawDb = await openDatabase(chatPath);
        final maxBeforeRow = await rawDb.rawQuery(
          'SELECT rowid, id FROM chat_sessions WHERE id = ?',
          <Object?>[s2.id],
        );
        final reusedRowid = maxBeforeRow.first['rowid'] as int;
        await rawDb.delete(
          'chat_sessions',
          where: 'id = ?',
          whereArgs: <Object?>[s2.id],
        );
        await rawDb.insert('chat_sessions', <String, Object?>{
          'rowid': reusedRowid,
          'id': 'reused-offsetless-tail',
          'session_type': 'agent',
          'title': 'Reused Rowid',
          'created_at': '2099-01-01T00:00:00.000',
          'last_active_at': '2099-01-01T00:00:00.000',
          'updated_at': '',
          'is_pinned': 0,
        });
        await rawDb.close();
        rawDb = null;

        reopened = ChatSessionService(databasePath: chatPath);
        final recent = await ChatSessionService.getRecentAgentSessions(
          reopened,
          limit: 1,
        );
        expect(recent, hasLength(1));
        expect(recent.first.id, equals('reused-offsetless-tail'));
        await reopened.close();
        reopened = null;

        verifyDb = await openDatabase(chatPath);
        final normalizedRows = await verifyDb.query(
          'chat_sessions',
          where: 'id = ?',
          whereArgs: const <Object?>['reused-offsetless-tail'],
        );
        expect(
          normalizedRows.first['created_at'],
          equals('2099-01-01T00:00:00.000000'),
        );
        final metaAfter = await verifyDb.query(
          'chat_metadata',
          where: 'key = ?',
          whereArgs: const <Object?>['chat_schema_v3_state'],
        );
        final decodedAfter = jsonDecode(metaAfter.first['value'] as String)
            as Map<String, dynamic>;
        expect(decodedAfter['sOff'], equals(1));
      } finally {
        await first?.close();
        await reopened?.close();
        if (rawDb != null && rawDb.isOpen) {
          await rawDb.close();
        }
        if (verifyDb != null && verifyDb.isOpen) {
          await verifyDb.close();
        }
        await deleteDatabase(chatPath);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });
  });
}
