import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/services/chat_session_service.dart';

import '../test_harness.dart';

void main() {
  setUpAll(() async {
    await TestHarness.initialize();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('Benchmark empty sessions cleanup in ChatSessionService', () async {
    final tempDir =
        await Directory.systemTemp.createTemp('chat_cleanup_benchmark_');
    final dbPath = path.join(tempDir.path, 'chat.db');

    ChatSessionService? service;

    addTearDown(() async {
      await service?.close();
      await deleteDatabase(dbPath);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    final db = await openDatabase(
      dbPath,
      version: 2,
      onCreate: (db, version) async {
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
            included_in_context INTEGER NOT NULL DEFAULT 1
          )
        ''');
      },
    );

    // Baseline: measure sequential N+1 deletion for 500 empty sessions
    const count = 500;
    final createdTime =
        DateTime.now().subtract(const Duration(minutes: 10)).toIso8601String();

    var batch = db.batch();
    for (var i = 0; i < count; i++) {
      batch.insert('chat_sessions', {
        'id': 'baseline-session-$i',
        'session_type': 'note',
        'title': 'Baseline Session $i',
        'created_at': createdTime,
        'last_active_at': createdTime,
        'is_pinned': 0,
      });
    }
    await batch.commit(noResult: true);

    final stopwatchBaseline = Stopwatch()..start();
    for (var i = 0; i < count; i++) {
      await db.delete(
        'chat_sessions',
        where: 'id = ?',
        whereArgs: ['baseline-session-$i'],
      );
    }
    stopwatchBaseline.stop();

    // Optimized: seed 500 sessions and measure batched cleanup
    batch = db.batch();
    for (var i = 0; i < count; i++) {
      batch.insert('chat_sessions', {
        'id': 'empty-session-$i',
        'session_type': 'note',
        'title': 'Empty Session $i',
        'created_at': createdTime,
        'last_active_at': createdTime,
        'is_pinned': 0,
      });
    }
    await batch.commit(noResult: true);
    await db.close();

    service = ChatSessionService(databasePath: dbPath);

    // Warm up database connection and schema to isolate cleanup timing
    await service.init();

    final stopwatchOptimized = Stopwatch()..start();
    final sessions = await service.getAllSessions();
    stopwatchOptimized.stop();

    debugPrint('Baseline: ${stopwatchBaseline.elapsedMilliseconds} ms');
    debugPrint('Optimized: ${stopwatchOptimized.elapsedMilliseconds} ms');

    expect(sessions, isEmpty);
    expect(
      stopwatchOptimized.elapsedMilliseconds,
      lessThan(stopwatchBaseline.elapsedMilliseconds),
    );
  });

  test(
      'Benchmark _cleanupEmptySessions via getAllSessions on 20,000 messages (100 populated + 5 stale empty sessions)',
      () async {
    final tempDir =
        await Directory.systemTemp.createTemp('chat_cleanup_20k_benchmark_');
    final dbPath = path.join(tempDir.path, 'chat.db');
    ChatSessionService? service;

    addTearDown(() async {
      await service?.close();
      await deleteDatabase(dbPath);
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    service = ChatSessionService(databasePath: dbPath);
    await service.init();
    await service.close();
    service = null;

    const sessionCount = 100;
    const messagesPerSession = 200;
    final bodyPayload = 'C' * 1500;
    final staleTime = DateTime.now()
        .toUtc()
        .subtract(const Duration(minutes: 20))
        .toIso8601String();

    final db = await databaseFactory.openDatabase(dbPath);
    for (var s = 0; s < sessionCount; s++) {
      final sessionId = 'populated-session-$s';
      final sessionTime = DateTime.utc(2026, 3, 1, 0, s)
          .toIso8601String()
          .replaceFirst('.000Z', '.000000Z');
      final batch = db.batch();
      batch.insert('chat_sessions', <String, Object?>{
        'id': sessionId,
        'session_type': 'agent',
        'title': 'Populated $s',
        'created_at': sessionTime,
        'last_active_at': sessionTime,
        'updated_at': sessionTime,
        'is_pinned': 0,
      });
      for (var m = 0; m < messagesPerSession; m++) {
        final msgTime = DateTime.utc(2026, 3, 1, 0, s, 0, m)
            .toIso8601String()
            .replaceFirst('Z', '000Z');
        batch.insert('chat_messages', <String, Object?>{
          'id': 'populated-msg-$s-$m',
          'session_id': sessionId,
          'role': m.isEven ? 'user' : 'assistant',
          'content': 'msg-$s-$m-$bodyPayload',
          'created_at': msgTime,
          'updated_at': msgTime,
          'included_in_context': 1,
        });
      }
      await batch.commit(noResult: true);
    }

    final emptyBatch = db.batch();
    for (var i = 0; i < 5; i++) {
      emptyBatch.insert('chat_sessions', <String, Object?>{
        'id': 'stale-empty-$i',
        'session_type': 'note',
        'title': 'Stale Empty $i',
        'created_at': staleTime,
        'last_active_at': staleTime,
        'updated_at': staleTime,
        'is_pinned': 0,
      });
    }
    await emptyBatch.commit(noResult: true);
    await db.close();

    service = ChatSessionService(databasePath: dbPath);
    await service.init();

    final stopwatch = Stopwatch()..start();
    final sessions = await service.getAllSessions(limit: 50);
    stopwatch.stop();

    debugPrint(
      'getAllSessions(50) + NOT EXISTS cleanup on 20,000 messages (FFI): ${stopwatch.elapsedMicroseconds / 1000.0} ms',
    );

    expect(sessions, hasLength(50));
    expect(
      sessions.any((s) => s.id.startsWith('stale-empty-')),
      isFalse,
    );
    expect(stopwatch.elapsedMilliseconds, lessThan(500));
  });
}
