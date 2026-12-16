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
          whereArgs: const [ChatSessionService.schemaStateKeyForTest],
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
          whereArgs: const [ChatSessionService.schemaStateKeyForTest],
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
          whereArgs: const <Object?>[ChatSessionService.schemaStateKeyForTest],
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

    test('chat.db Schema v4 新库初始化与 v3 存量库增量升级精确包含复合索引、清理冗余单列索引并命中快速校验',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('chat_v4_upgrade_test_');
      final freshPath = path.join(tempDir.path, 'fresh_v4.db');
      final legacyV3Path = path.join(tempDir.path, 'legacy_v3.db');
      ChatSessionService? freshService;
      ChatSessionService? upgradedService;
      ChatSessionService? reopenedService;
      Database? rawDb;
      Database? verifyDb;

      const expectedIndexes = <String>{
        'idx_chat_sessions_last_active',
        'idx_chat_messages_session_created',
        'idx_chat_sessions_pinned_active',
        'idx_chat_sessions_type_active',
        'idx_chat_sessions_note_active',
      };
      const droppedRedundantIndexes = <String>{
        'idx_chat_sessions_note_id',
        'idx_chat_sessions_type',
        'idx_chat_messages_session_id',
        'idx_chat_messages_content',
      };

      Future<Set<String>> readCustomIndexNames(Database db) async {
        final rows = await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type = 'index' AND name LIKE 'idx_%'",
        );
        return <String>{
          for (final row in rows) row['name'] as String,
        };
      }

      try {
        expect(ChatSessionService.schemaVersion, equals(5));

        // 1. 验证新库初始化直接落盘 Schema v4 索引集合
        freshService = ChatSessionService(databasePath: freshPath);
        await freshService.init();
        expect(await freshService.tryFastVerifySchemaForTest(), isTrue);
        await freshService.close();
        freshService = null;

        verifyDb = await openDatabase(freshPath);
        expect(await readCustomIndexNames(verifyDb), equals(expectedIndexes));
        await verifyDb.close();
        verifyDb = null;

        // 2. 构造真实 Schema v3 存量库（含会话、消息、墓碑与 chat_schema_v3_state）
        rawDb = await openDatabase(
          legacyV3Path,
          version: 3,
          singleInstance: false,
          onCreate: (db, _) async {
            await db.execute('''
              CREATE TABLE chat_sessions(
                id TEXT PRIMARY KEY,
                session_type TEXT NOT NULL DEFAULT 'note',
                note_id TEXT,
                title TEXT NOT NULL DEFAULT '',
                created_at TEXT NOT NULL,
                last_active_at TEXT NOT NULL,
                updated_at TEXT,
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
                updated_at TEXT,
                included_in_context INTEGER NOT NULL DEFAULT 1,
                meta_json TEXT,
                content_format TEXT,
                delta_json TEXT,
                FOREIGN KEY (session_id) REFERENCES chat_sessions(id) ON DELETE CASCADE
              )
            ''');
            await db.execute('''
              CREATE TABLE chat_metadata(
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
              )
            ''');
            await db.execute('''
              CREATE TABLE chat_tombstones(
                entity_type TEXT NOT NULL,
                entity_id TEXT NOT NULL,
                deleted_at TEXT NOT NULL,
                session_id TEXT,
                PRIMARY KEY(entity_type, entity_id)
              )
            ''');
            await db.execute(
              'CREATE INDEX idx_chat_sessions_note_id ON chat_sessions(note_id)',
            );
            await db.execute(
              'CREATE INDEX idx_chat_sessions_last_active ON chat_sessions(last_active_at DESC)',
            );
            await db.execute(
              'CREATE INDEX idx_chat_sessions_type ON chat_sessions(session_type)',
            );
            await db.execute(
              'CREATE INDEX idx_chat_messages_session_id ON chat_messages(session_id)',
            );
            await db.execute(
              'CREATE INDEX idx_chat_messages_content ON chat_messages(content)',
            );

            await db.insert('chat_sessions', <String, Object?>{
              'id': 'v3-s1',
              'session_type': 'note',
              'note_id': 'note-1',
              'title': 'V3 会话',
              'created_at': '2026-03-01T10:00:00.000000Z',
              'last_active_at': '2026-03-01T10:05:00.000000Z',
              'updated_at': '2026-03-01T10:05:00.000000Z',
              'is_pinned': 1,
            });
            await db.insert('chat_messages', <String, Object?>{
              'id': 'v3-m1',
              'session_id': 'v3-s1',
              'role': 'user',
              'content': 'V3 历史消息',
              'created_at': '2026-03-01T10:05:00.000000Z',
              'updated_at': '2026-03-01T10:05:00.000000Z',
              'included_in_context': 1,
            });
            await db.insert('chat_tombstones', <String, Object?>{
              'entity_type': 'session',
              'entity_id': 'v3-deleted',
              'deleted_at': '2026-03-01T09:00:00.000000Z',
            });
            await db.insert('chat_metadata', <String, Object?>{
              'key': 'chat_schema_v3_state',
              'value': jsonEncode(<String, Object>{
                'v': 3,
                'sMax': 1,
                'mMax': 1,
                'tMax': 1,
                'sTail': 'v3-s1\x1f2026-03-01T10:00:00.000000Z',
                'mTail': 'v3-m1\x1f2026-03-01T10:05:00.000000Z',
                'tTail': 'session\x1fv3-deleted\x1f2026-03-01T09:00:00.000000Z',
                'sOff': 0,
                'mOff': 0,
              }),
            });
          },
        );
        await rawDb.close();
        rawDb = null;

        // 3. 打开 v3 存量库触发 v3 -> v4 增量升级，验证数据与墓碑完整保留
        upgradedService = ChatSessionService(databasePath: legacyV3Path);
        await upgradedService.init();
        final sessions = await upgradedService.getSessionsForNote('note-1');
        expect(sessions, hasLength(1));
        expect(sessions.first.id, equals('v3-s1'));
        final messages = await upgradedService.getMessages('v3-s1');
        expect(messages, hasLength(1));
        expect(messages.first.content, equals('V3 历史消息'));
        await upgradedService.close();
        upgradedService = null;

        // 4. 校验升级后的索引集合、冗余单列索引已移除、墓碑保留且元数据已更新至 v4
        verifyDb = await openDatabase(legacyV3Path);
        final upgradedIndexes = await readCustomIndexNames(verifyDb);
        expect(upgradedIndexes, equals(expectedIndexes));
        for (final redundant in droppedRedundantIndexes) {
          expect(upgradedIndexes.contains(redundant), isFalse);
        }
        final tombstones = await verifyDb.query('chat_tombstones');
        expect(tombstones, hasLength(1));
        expect(tombstones.first['entity_id'], equals('v3-deleted'));
        final v4Meta = await verifyDb.query(
          'chat_metadata',
          where: 'key = ?',
          whereArgs: const <Object?>[ChatSessionService.schemaStateKeyForTest],
        );
        expect(v4Meta, hasLength(1));
        final decodedV4 =
            jsonDecode(v4Meta.first['value'] as String) as Map<String, dynamic>;
        expect(decodedV4['v'], equals(ChatSessionService.schemaVersion));
        expect(decodedV4['sMax'], equals(1));
        expect(decodedV4['mMax'], equals(1));
        expect(decodedV4['tMax'], equals(1));
        await verifyDb.close();
        verifyDb = null;

        // 5. 再次冷启动同一数据库，验证命中快速校验路径
        reopenedService = ChatSessionService(databasePath: legacyV3Path);
        await reopenedService.init();
        expect(await reopenedService.tryFastVerifySchemaForTest(), isTrue);
      } finally {
        await freshService?.close();
        await upgradedService?.close();
        await reopenedService?.close();
        if (rawDb != null && rawDb.isOpen) {
          await rawDb.close();
        }
        if (verifyDb != null && verifyDb.isOpen) {
          await verifyDb.close();
        }
        await deleteDatabase(freshPath);
        await deleteDatabase(legacyV3Path);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    test('EXPLAIN QUERY PLAN 验证目标 6 类查询消除 TEMP B-TREE 并命中复合索引与 NOT EXISTS 覆盖索引',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('chat_v4_eqp_test_');
      final dbPath = path.join(tempDir.path, 'chat_eqp.db');
      ChatSessionService? service;
      Database? rawDb;

      Future<String> explainPlan(
        Database db,
        String sql, [
        List<Object?>? args,
      ]) async {
        final rows = await db.rawQuery('EXPLAIN QUERY PLAN $sql', args);
        return rows.map((r) => '${r['detail']}').join('\n');
      }

      try {
        service = ChatSessionService(databasePath: dbPath);
        await service.init();
        await service.close();
        service = null;

        rawDb = await openDatabase(dbPath);
        // 写入适量样本行并执行 ANALYZE，让查询优化器拥有真实统计信息
        final batch = rawDb.batch();
        for (var i = 0; i < 30; i++) {
          final sid = 's-$i';
          final ts = DateTime.utc(2026, 3, 1, 10, i).toIso8601String();
          batch.insert('chat_sessions', <String, Object?>{
            'id': sid,
            'session_type': i.isEven ? 'agent' : 'note',
            'note_id': i.isOdd ? 'note-${i % 5}' : null,
            'title': 'Session $i',
            'created_at': ts,
            'last_active_at': ts,
            'updated_at': ts,
            'is_pinned': i < 3 ? 1 : 0,
          });
          for (var j = 0; j < 20; j++) {
            final mts = DateTime.utc(2026, 3, 1, 10, i, j).toIso8601String();
            batch.insert('chat_messages', <String, Object?>{
              'id': 'm-$i-$j',
              'session_id': sid,
              'role': j.isEven ? 'user' : 'assistant',
              'content': 'msg $i-$j',
              'created_at': mts,
              'updated_at': mts,
              'included_in_context': 1,
            });
          }
        }
        await batch.commit(noResult: true);
        await rawDb.execute('ANALYZE');

        // 1. getAllSessions
        final planAllSessions = await explainPlan(
          rawDb,
          'SELECT * FROM chat_sessions ORDER BY is_pinned DESC, last_active_at DESC LIMIT 50 OFFSET 0',
        );
        expect(planAllSessions, contains('idx_chat_sessions_pinned_active'));
        expect(
          planAllSessions,
          isNot(contains('USE TEMP B-TREE FOR ORDER BY')),
        );

        // 2. getRecentAgentSessions
        final planRecentAgent = await explainPlan(
          rawDb,
          'SELECT * FROM chat_sessions WHERE session_type = ? ORDER BY last_active_at DESC LIMIT 5',
          <Object?>['agent'],
        );
        expect(planRecentAgent, contains('idx_chat_sessions_type_active'));
        expect(
          planRecentAgent,
          isNot(contains('USE TEMP B-TREE FOR ORDER BY')),
        );

        // 3. getSessionsForNote & getLatestSessionForNote
        final planNoteSessions = await explainPlan(
          rawDb,
          'SELECT * FROM chat_sessions WHERE note_id = ? ORDER BY last_active_at DESC',
          <Object?>['note-1'],
        );
        expect(planNoteSessions, contains('idx_chat_sessions_note_active'));
        expect(
          planNoteSessions,
          isNot(contains('USE TEMP B-TREE FOR ORDER BY')),
        );

        final planLatestNoteSession = await explainPlan(
          rawDb,
          'SELECT * FROM chat_sessions WHERE note_id = ? ORDER BY last_active_at DESC LIMIT 1',
          <Object?>['note-1'],
        );
        expect(
          planLatestNoteSession,
          contains('idx_chat_sessions_note_active'),
        );
        expect(
          planLatestNoteSession,
          isNot(contains('USE TEMP B-TREE FOR ORDER BY')),
        );

        // 4. getMessages
        final planMessages = await explainPlan(
          rawDb,
          'SELECT * FROM chat_messages WHERE session_id = ? ORDER BY created_at ASC',
          <Object?>['s-0'],
        );
        expect(planMessages, contains('idx_chat_messages_session_created'));
        expect(planMessages, isNot(contains('USE TEMP B-TREE FOR ORDER BY')));

        // 5. getSessionOverviews（纯规范 UTC 快速路径 + 混合时间戳路径）
        final fastOverviewSql =
            ChatSessionService.buildSessionOverviewsSqlForTest(
          2,
          includeNonCanonicalCheck: false,
        );
        expect(fastOverviewSql, isNot(contains('NOT GLOB')));
        final planFastOverviews = await explainPlan(
          rawDb,
          fastOverviewSql,
          <Object?>['s-0', 's-1'],
        );
        expect(
          planFastOverviews,
          contains('idx_chat_messages_session_created'),
        );
        expect(
          planFastOverviews,
          isNot(contains('USE TEMP B-TREE FOR ORDER BY')),
        );

        final mixedOverviewSql =
            ChatSessionService.buildSessionOverviewsSqlForTest(
          2,
          includeNonCanonicalCheck: true,
        );
        expect(mixedOverviewSql, contains('NOT GLOB'));
        final planMixedOverviews = await explainPlan(
          rawDb,
          mixedOverviewSql,
          <Object?>['s-0', 's-1'],
        );
        expect(
          planMixedOverviews,
          contains('COVERING INDEX idx_chat_messages_session_created'),
        );
        expect(
          planMixedOverviews,
          isNot(contains('USE TEMP B-TREE FOR ORDER BY')),
        );

        // 6. _cleanupEmptySessions (NOT EXISTS 覆盖索引存在性短路)
        final planCleanup = await explainPlan(
          rawDb,
          '''
          SELECT s.id, s.created_at FROM chat_sessions s
          WHERE NOT EXISTS (
            SELECT 1 FROM chat_messages m WHERE m.session_id = s.id
          )
          ''',
        );
        expect(
          planCleanup,
          contains('COVERING INDEX idx_chat_messages_session_created'),
        );
      } finally {
        await service?.close();
        if (rawDb != null && rawDb.isOpen) {
          await rawDb.close();
        }
        await deleteDatabase(dbPath);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    test(
        '纯规范 UTC 库命中快速路径，混合时间戳库回退 UTC 精确排序且 getSessionOverviews 与 getMessages 结果严格一致',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('chat_v4_utc_fast_path_');
      final utcDbPath = path.join(tempDir.path, 'pure_utc.db');
      final mixedDbPath = path.join(tempDir.path, 'mixed_ts.db');
      ChatSessionService? utcService;
      ChatSessionService? mixedService;
      Database? rawMixedDb;

      try {
        // 1. 纯规范 UTC 库：验证命中快速路径，getMessages 与 getSessionOverviews 返回精确结果
        utcService = ChatSessionService(databasePath: utcDbPath);
        final sUtc = await utcService.createSession(
          sessionType: 'agent',
          title: 'Pure UTC',
        );
        await utcService.addMessage(
          sUtc.id,
          ChatMessage(
            id: 'utc-m2',
            content: '第二条消息',
            isUser: false,
            role: 'assistant',
            timestamp: DateTime.utc(2026, 3, 1, 10, 2),
          ),
        );
        await utcService.addMessage(
          sUtc.id,
          ChatMessage(
            id: 'utc-m1',
            content: '第一条消息',
            isUser: true,
            role: 'user',
            timestamp: DateTime.utc(2026, 3, 1, 10, 1),
          ),
        );
        await utcService.addMessage(
          sUtc.id,
          ChatMessage(
            id: 'utc-m3',
            content: '第三条最新消息',
            isUser: true,
            role: 'user',
            timestamp: DateTime.utc(2026, 3, 1, 10, 3),
          ),
        );
        await utcService.close();

        utcService = ChatSessionService(databasePath: utcDbPath);
        await utcService.init();
        expect(utcService.hasOffsetlessMessageTimestampsForTest, isFalse);

        final utcMessages = await utcService.getMessages(sUtc.id);
        expect(
          utcMessages.map((m) => m.id).toList(),
          equals(<String>['utc-m1', 'utc-m2', 'utc-m3']),
        );
        final utcOverviews = await utcService.getSessionOverviews(
          <String>[sUtc.id],
        );
        expect(utcOverviews[sUtc.id]?.messageCount, equals(3));
        expect(utcOverviews[sUtc.id]?.snippet, equals('第三条最新消息'));

        // 同时间戳消息（如迁移/恢复场景）必须严格保持插入顺序（提问在前、回答在后），
        // 且 getSessionOverviews 选取末尾插入的回答作为最新摘要。
        final sSameTs = await utcService.createSession(
          sessionType: 'agent',
          title: 'Same Timestamp',
        );
        final tiedTs = DateTime.utc(2026, 3, 1, 11, 0);
        await utcService.addMessage(
          sSameTs.id,
          ChatMessage(
            id: 'tied-q',
            content: '同时间提问',
            isUser: true,
            role: 'user',
            timestamp: tiedTs,
          ),
        );
        await utcService.addMessage(
          sSameTs.id,
          ChatMessage(
            id: 'tied-a',
            content: '同时间回答',
            isUser: false,
            role: 'assistant',
            timestamp: tiedTs,
          ),
        );
        final tiedMessages = await utcService.getMessages(sSameTs.id);
        expect(
          tiedMessages.map((m) => m.id).toList(),
          equals(<String>['tied-q', 'tied-a']),
        );
        final tiedOverviews = await utcService.getSessionOverviews(
          <String>[sSameTs.id],
        );
        expect(tiedOverviews[sSameTs.id]?.messageCount, equals(2));
        expect(tiedOverviews[sSameTs.id]?.snippet, equals('同时间回答'));

        // 2. 混合时间戳库（包含无时区偏移本地 ISO 与规范 UTC 字符串）：验证回退精确排序
        mixedService = ChatSessionService(databasePath: mixedDbPath);
        await mixedService.init();
        await mixedService.close();
        mixedService = null;

        final earlyLocal = DateTime(2026, 3, 1, 12, 0);
        final lateUtc = earlyLocal.toUtc().add(const Duration(minutes: 30));
        // 构造无时区偏移串 + 规范 UTC 串，验证 getMessages 与 getSessionOverviews 严格按真实 UTC 时刻排序
        final earlyOffsetlessStr = earlyLocal.toIso8601String();
        final lateUtcStr =
            '${lateUtc.toIso8601String().split('.').first}.000000Z';

        rawMixedDb = await openDatabase(mixedDbPath);
        await rawMixedDb.insert('chat_sessions', <String, Object?>{
          'id': 's-mixed',
          'session_type': 'agent',
          'title': 'Mixed Timestamps',
          'created_at': '2026-03-01T00:00:00.000000Z',
          'last_active_at': lateUtcStr,
          'updated_at': lateUtcStr,
          'is_pinned': 0,
        });
        await rawMixedDb.insert('chat_messages', <String, Object?>{
          'id': 'm-offsetless-earlier',
          'session_id': 's-mixed',
          'role': 'user',
          'content': '较早的无偏移消息',
          'created_at': earlyOffsetlessStr,
          'updated_at': earlyOffsetlessStr,
          'included_in_context': 1,
        });
        await rawMixedDb.insert('chat_messages', <String, Object?>{
          'id': 'm-utc-later',
          'session_id': 's-mixed',
          'role': 'assistant',
          'content': '较晚的规范 UTC 消息',
          'created_at': lateUtcStr,
          'updated_at': lateUtcStr,
          'included_in_context': 1,
        });
        await rawMixedDb.close();
        rawMixedDb = null;

        mixedService = ChatSessionService(databasePath: mixedDbPath);
        await mixedService.init();
        expect(mixedService.hasOffsetlessMessageTimestampsForTest, isTrue);

        final mixedMessages = await mixedService.getMessages('s-mixed');
        expect(
          mixedMessages.map((m) => m.id).toList(),
          equals(<String>['m-offsetless-earlier', 'm-utc-later']),
        );
        final mixedOverviews = await mixedService.getSessionOverviews(
          <String>['s-mixed'],
        );
        expect(mixedOverviews['s-mixed']?.messageCount, equals(2));
        expect(mixedOverviews['s-mixed']?.snippet, equals('较晚的规范 UTC 消息'));
      } finally {
        await utcService?.close();
        await mixedService?.close();
        if (rawMixedDb != null && rawMixedDb.isOpen) {
          await rawMixedDb.close();
        }
        await deleteDatabase(utcDbPath);
        await deleteDatabase(mixedDbPath);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    test('Schema v5 存量升级、FTS5 触发器同步（含批量级联删除）与 searchSessions 单次聚合查询计划验证',
        () async {
      final tempDir =
          await Directory.systemTemp.createTemp('chat_v5_fts5_test_');
      final legacyV4Path = path.join(tempDir.path, 'legacy_v4.db');
      Database? rawDb;
      Database? verifyDb;
      ChatSessionService? service;

      try {
        // 1. 构造真实 Schema v4 存量库（含 idx_chat_messages_content，无 FTS5 表）
        rawDb = await openDatabase(
          legacyV4Path,
          version: 4,
          singleInstance: false,
          onCreate: (db, _) async {
            await db.execute('''
              CREATE TABLE chat_sessions(
                id TEXT PRIMARY KEY,
                session_type TEXT NOT NULL DEFAULT 'note',
                note_id TEXT,
                title TEXT NOT NULL DEFAULT '',
                created_at TEXT NOT NULL,
                last_active_at TEXT NOT NULL,
                updated_at TEXT,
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
                updated_at TEXT,
                included_in_context INTEGER NOT NULL DEFAULT 1,
                meta_json TEXT,
                content_format TEXT,
                delta_json TEXT,
                FOREIGN KEY (session_id) REFERENCES chat_sessions(id) ON DELETE CASCADE
              )
            ''');
            await db.execute('''
              CREATE TABLE chat_metadata(
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
              )
            ''');
            await db.execute('''
              CREATE TABLE chat_tombstones(
                entity_type TEXT NOT NULL,
                entity_id TEXT NOT NULL,
                deleted_at TEXT NOT NULL,
                session_id TEXT,
                PRIMARY KEY(entity_type, entity_id)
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
              'CREATE INDEX idx_chat_sessions_type_active ON chat_sessions(session_type, last_active_at DESC)',
            );
            await db.execute(
              'CREATE INDEX idx_chat_sessions_note_active ON chat_sessions(note_id, last_active_at DESC)',
            );

            await db.insert('chat_sessions', <String, Object?>{
              'id': 'v4-s1',
              'session_type': 'free',
              'title': '量子计算入门讨论',
              'created_at': '2026-04-01T10:00:00.000000Z',
              'last_active_at': '2026-04-01T12:00:00.000000Z',
              'updated_at': '2026-04-01T12:00:00.000000Z',
              'is_pinned': 0,
            });
            await db.insert('chat_sessions', <String, Object?>{
              'id': 'v4-s2',
              'session_type': 'free',
              'title': '普通日常对话',
              'created_at': '2026-04-02T10:00:00.000000Z',
              'last_active_at': '2026-04-02T12:00:00.000000Z',
              'updated_at': '2026-04-02T12:00:00.000000Z',
              'is_pinned': 0,
            });
            await db.insert('chat_messages', <String, Object?>{
              'id': 'v4-m1',
              'session_id': 'v4-s2',
              'role': 'user',
              'content': '最早包含 "alpha_100%" 关键字的对话消息',
              'created_at': '2026-04-02T10:05:00.000000Z',
              'updated_at': '2026-04-02T10:05:00.000000Z',
              'included_in_context': 1,
            });
            await db.insert('chat_messages', <String, Object?>{
              'id': 'v4-m2',
              'session_id': 'v4-s2',
              'role': 'assistant',
              'content': '较晚再次提到 "alpha_100%" 关键字的回复',
              'created_at': '2026-04-02T10:10:00.000000Z',
              'updated_at': '2026-04-02T10:10:00.000000Z',
              'included_in_context': 1,
            });
            await db.insert('chat_metadata', <String, Object?>{
              'key': 'chat_schema_v4_state',
              'value': jsonEncode(<String, Object>{
                'v': 4,
                'sMax': 2,
                'mMax': 2,
                'tMax': 0,
                'sTail': 'v4-s2\x1f2026-04-02T10:00:00.000000Z',
                'mTail': 'v4-m2\x1f2026-04-02T10:10:00.000000Z',
                'tTail': '',
                'sOff': 0,
                'mOff': 0,
              }),
            });
          },
        );
        await rawDb.close();
        rawDb = null;

        // 2. 打开 v4 存量库触发 v4 -> v5 升级并验证存量可检索
        service = ChatSessionService(databasePath: legacyV4Path);
        await service.init();
        expect(await service.tryFastVerifySchemaForTest(), isTrue);

        // 标题命中（>=3 字）
        final titleHits = await service.searchSessions('量子计算');
        expect(titleHits.map((r) => r.session.id), equals(<String>['v4-s1']));
        expect(titleHits.first.snippet, contains('量子计算'));

        // 消息正文命中（特殊字符 "、_、% 且提取最早匹配消息片段）
        final msgHits = await service.searchSessions('"alpha_100%"');
        expect(msgHits.map((r) => r.session.id), equals(<String>['v4-s2']));
        expect(msgHits.first.snippet, contains('最早包含'));

        // 1-2 字短词自动回退
        final shortHits = await service.searchSessions('量子');
        expect(shortHits.map((r) => r.session.id), equals(<String>['v4-s1']));

        // 3. 写入新消息、修改标题与批量删除会话后触发器同步
        await service.updateSessionTitle('v4-s1', '新标题：星际航行日志');
        expect(await service.searchSessions('量子计算'), isEmpty);
        expect(
          (await service.searchSessions('星际航行')).map((r) => r.session.id),
          equals(<String>['v4-s1']),
        );

        await service.deleteSessions(<String>['v4-s2']);
        expect(await service.searchSessions('"alpha_100%"'), isEmpty);
        await service.close();
        service = null;

        // 4. 直接校验底层 FTS5 完整性、旧索引已移除与 EXPLAIN QUERY PLAN
        verifyDb = await openDatabase(legacyV4Path);
        final indexes = await verifyDb.rawQuery(
          "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'idx_chat_messages_content'",
        );
        expect(indexes, isEmpty);

        await verifyDb.execute(
          "INSERT INTO chat_sessions_fts(chat_sessions_fts) VALUES('integrity-check')",
        );
        await verifyDb.execute(
          "INSERT INTO chat_messages_fts(chat_messages_fts) VALUES('integrity-check')",
        );

        final planRows = await verifyDb.rawQuery(
          '''
          EXPLAIN QUERY PLAN
          WITH matched_messages AS (
            SELECT m.session_id, m.content, m.created_at, m.rowid AS msg_rowid
            FROM chat_messages m
            WHERE m.rowid IN (SELECT rowid FROM chat_messages_fts WHERE chat_messages_fts MATCH ?)
              AND m.content LIKE ?
          ),
          earliest_messages AS (
            SELECT session_id, content AS matched_content
            FROM (
              SELECT session_id, content,
                ROW_NUMBER() OVER (PARTITION BY session_id ORDER BY created_at ASC, msg_rowid ASC) AS rn
              FROM matched_messages
            )
            WHERE rn = 1
          ),
          candidate_sessions AS (
            SELECT s.id FROM chat_sessions s
            WHERE s.rowid IN (SELECT rowid FROM chat_sessions_fts WHERE chat_sessions_fts MATCH ?)
              AND s.title LIKE ?
            UNION
            SELECT session_id AS id FROM earliest_messages
          )
          SELECT s.id, em.matched_content
          FROM candidate_sessions cs
          INNER JOIN chat_sessions s ON s.id = cs.id
          LEFT JOIN earliest_messages em ON em.session_id = s.id
          ORDER BY s.last_active_at DESC
          LIMIT 20
          ''',
          <Object?>['"星际航行"', '%星际航行%', '"星际航行"', '%星际航行%'],
        );
        final planDetails =
            planRows.map((r) => r['detail'].toString()).toList(growable: false);
        expect(
          planDetails.any(
            (d) =>
                d.contains('chat_messages_fts') &&
                d.contains('VIRTUAL TABLE INDEX'),
          ),
          isTrue,
          reason: '消息检索应命中 chat_messages_fts 虚拟表索引，实际计划: $planDetails',
        );
        expect(
          planDetails.any(
            (d) =>
                d.contains('chat_sessions_fts') &&
                d.contains('VIRTUAL TABLE INDEX'),
          ),
          isTrue,
          reason: '标题检索应命中 chat_sessions_fts 虚拟表索引，实际计划: $planDetails',
        );
        expect(
          planDetails.any((d) => d.contains('CORRELATED SCALAR SUBQUERY')),
          isFalse,
          reason: '不应再存在相关标量子查询，实际计划: $planDetails',
        );
      } finally {
        await service?.close();
        if (rawDb != null && rawDb.isOpen) {
          await rawDb.close();
        }
        if (verifyDb != null && verifyDb.isOpen) {
          await verifyDb.close();
        }
        await deleteDatabase(legacyV4Path);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    test('缺失聊天 FTS5 同步触发器修复时一并重建索引，确保缺失期间的标题与消息修改可被检索', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('chat_fts_trigger_repair_');
      final dbPath = path.join(tempDir.path, 'chat.db');
      ChatSessionService? service;
      ChatSessionService? reopenedService;
      Database? rawDb;

      try {
        service = ChatSessionService(
          databasePath: dbPath,
          openOwnDatabase: true,
        );
        final session = await service.createSession(
          sessionType: 'agent',
          title: '原始会话标题',
        );
        await service.addMessage(
          session.id,
          ChatMessage(
            id: 'msg-repair-1',
            isUser: true,
            content: '原始消息正文内容',
            timestamp: DateTime.utc(2026, 11, 12, 10, 0),
          ),
        );
        await service.close();
        service = null;

        // 模拟 chat_sessions_fts_au 与 chat_messages_fts_au 缺失期间发生正文与标题修改
        rawDb = await openDatabase(dbPath);
        await rawDb.execute('DROP TRIGGER chat_sessions_fts_au');
        await rawDb.execute('DROP TRIGGER chat_messages_fts_au');
        await rawDb.update(
          'chat_sessions',
          <String, Object?>{'title': '触发器缺失后更新标题星云'},
          where: 'id = ?',
          whereArgs: <Object?>[session.id],
        );
        await rawDb.update(
          'chat_messages',
          <String, Object?>{'content': '触发器缺失后更新消息极光'},
          where: 'id = ?',
          whereArgs: <Object?>['msg-repair-1'],
        );
        await rawDb.close();
        rawDb = null;

        // 重新打开服务：快速校验应发现触发器缺失并进入完整修复 + 重建索引
        reopenedService = ChatSessionService(
          databasePath: dbPath,
          openOwnDatabase: true,
        );
        final titleHits = await reopenedService.searchSessions('标题星云');
        expect(
            titleHits.map((r) => r.session.id), equals(<String>[session.id]));

        final msgHits = await reopenedService.searchSessions('消息极光');
        expect(msgHits.map((r) => r.session.id), equals(<String>[session.id]));
        expect(msgHits.first.snippet, contains('消息极光'));

        await reopenedService.close();
        reopenedService = null;

        rawDb = await openDatabase(dbPath);
        await rawDb.execute(
          "INSERT INTO chat_sessions_fts(chat_sessions_fts) VALUES('integrity-check')",
        );
        await rawDb.execute(
          "INSERT INTO chat_messages_fts(chat_messages_fts) VALUES('integrity-check')",
        );
      } finally {
        await service?.close();
        await reopenedService?.close();
        if (rawDb != null && rawDb.isOpen) {
          await rawDb.close();
        }
        await deleteDatabase(dbPath);
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });
  });
}
