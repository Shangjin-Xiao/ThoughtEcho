import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/models/agent_memory.dart';
import 'package:thoughtecho/models/chat_message.dart';
import 'package:thoughtecho/models/merge_report.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/agent_memory_service.dart';
import 'package:thoughtecho/services/ai_analysis_database_service.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/assistant_data_sync_service.dart';
import 'package:thoughtecho/services/backup_service.dart';
import 'package:thoughtecho/services/chat_session_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/large_file_manager.dart' as lfm;
import 'package:thoughtecho/services/localsend/constants.dart';
import 'package:thoughtecho/services/localsend/localsend_send_provider.dart';
import 'package:thoughtecho/services/localsend/models/device.dart';
import 'package:thoughtecho/services/media_sync_manifest.dart';
import 'package:thoughtecho/services/note_sync_service.dart';
import 'package:thoughtecho/services/settings_service.dart';

import '../../test_harness.dart';

class _FakeBackupService implements BackupService {
  @override
  Future<String> exportAllData({
    required bool includeMediaFiles,
    String? customPath,
    Function(int current, int total)? onProgress,
    lfm.CancelToken? cancelToken,
    MediaSyncManifest? receiverMediaManifest,
  }) async {
    return 'mock_backup_path.zip';
  }

  @override
  Future<MergeReport?> importData(
    String filePath, {
    bool clearExisting = true,
    bool merge = false,
    Function(int current, int total)? onProgress,
    lfm.CancelToken? cancelToken,
    String? sourceDevice,
  }) async {
    return null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubExportBackupService implements BackupService {
  final Directory outputDir;
  final Uint8List zipBytes;
  MediaSyncManifest? lastReceiverMediaManifest;

  _StubExportBackupService({
    required this.outputDir,
    required this.zipBytes,
  });

  @override
  Future<String> exportAllData({
    required bool includeMediaFiles,
    String? customPath,
    Function(int current, int total)? onProgress,
    lfm.CancelToken? cancelToken,
    MediaSyncManifest? receiverMediaManifest,
  }) async {
    cancelToken?.throwIfCancelled();
    lastReceiverMediaManifest = receiverMediaManifest;
    onProgress?.call(50, 100);
    final outPath = customPath ??
        p.join(
          outputDir.path,
          'sender_export_${DateTime.now().microsecondsSinceEpoch}.zip',
        );
    await File(outPath).writeAsBytes(zipBytes, flush: true);
    onProgress?.call(100, 100);
    return outPath;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeDatabaseService implements DatabaseService {
  @override
  Future<List<Quote>> getAllQuotes({
    bool excludeHiddenNotes = true,
    bool includeDeleted = false,
  }) async {
    return [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSettingsService implements SettingsService {
  bool skipConfirm = false;

  @override
  bool get syncSkipConfirm => skipConfirm;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAIAnalysisDatabaseService implements AIAnalysisDatabaseService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _waitForCondition(
  NoteSyncService service,
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  if (predicate()) return;
  final completer = Completer<void>();
  void listener() {
    if (predicate() && !completer.isCompleted) {
      completer.complete();
    }
  }

  service.addListener(listener);
  try {
    await completer.future.timeout(timeout);
  } finally {
    service.removeListener(listener);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('NoteSyncService sender metadata', () {
    late NoteSyncService syncService;
    late _FakeSettingsService settingsService;
    HttpOverrides? originalHttpOverrides;

    setUp(() {
      originalHttpOverrides = HttpOverrides.current;
      // flutter_test 默认注入返回 400 的 mock HttpClient，解除以便走本地 loopback HTTP。
      HttpOverrides.global = null;
      SharedPreferences.setMockInitialValues({});
      settingsService = _FakeSettingsService();
      syncService = NoteSyncService(
        backupService: _FakeBackupService(),
        databaseService: _FakeDatabaseService(),
        settingsService: settingsService,
        aiAnalysisDbService: _FakeAIAnalysisDatabaseService(),
      );
    });

    tearDown(() async {
      await syncService.stopServer();
      syncService.dispose();
      HttpOverrides.global = originalHttpOverrides;
    });

    test('getters normalize values and clear on reject/cancel/stopServer',
        () async {
      expect(syncService.receiveSenderIp, isNull);
      expect(syncService.receiveSenderPort, isNull);
      expect(syncService.receiveSenderFingerprint, isNull);

      var notifications = 0;
      syncService.addListener(() => notifications++);

      syncService.debugSetReceiveSenderInfo(
        senderIp: ' 192.168.1.50 ',
        senderPort: 53320,
        senderFingerprint: ' sender-fp-abcdef ',
      );
      expect(syncService.receiveSenderIp, '192.168.1.50');
      expect(syncService.receiveSenderPort, 53320);
      expect(syncService.receiveSenderFingerprint, 'sender-fp-abcdef');
      expect(notifications, 1);

      // Whitespace-only strings and non-positive ports normalize to null.
      syncService.debugSetReceiveSenderInfo(
        senderIp: '   ',
        senderPort: 0,
        senderFingerprint: ' ',
      );
      expect(syncService.receiveSenderIp, isNull);
      expect(syncService.receiveSenderPort, isNull);
      expect(syncService.receiveSenderFingerprint, isNull);

      // rejectIncoming clears sender metadata.
      syncService.debugHandleReceiveSessionCreated('sid-reject', 128, 'Peer A');
      syncService.debugSetReceiveSenderInfo(
        senderIp: '192.168.1.50',
        senderPort: 53320,
        senderFingerprint: 'sender-fp-abcdef',
      );
      syncService.rejectIncoming();
      expect(syncService.receiveSenderIp, isNull);
      expect(syncService.receiveSenderPort, isNull);
      expect(syncService.receiveSenderFingerprint, isNull);
      expect(syncService.syncStatus, SyncStatus.failed);

      // cancelReceiving clears sender metadata.
      syncService.debugHandleReceiveSessionCreated('sid-cancel', 256, 'Peer B');
      syncService.debugSetReceiveSenderInfo(
        senderIp: '192.168.1.60',
        senderPort: 53321,
        senderFingerprint: 'sender-fp-123456',
      );
      syncService.cancelReceiving();
      expect(syncService.receiveSenderIp, isNull);
      expect(syncService.receiveSenderPort, isNull);
      expect(syncService.receiveSenderFingerprint, isNull);
      expect(syncService.syncStatus, SyncStatus.failed);

      // stopServer clears sender metadata.
      syncService.debugSetReceiveSenderInfo(
        senderIp: '192.168.1.70',
        senderPort: 53322,
        senderFingerprint: 'sender-fp-999999',
      );
      await syncService.stopServer();
      expect(syncService.receiveSenderIp, isNull);
      expect(syncService.receiveSenderPort, isNull);
      expect(syncService.receiveSenderFingerprint, isNull);
    });

    test(
      'startServer populates sender metadata on /api/thoughtecho/v1/sync-intent and clears on reject or remote cancel',
      () async {
        await syncService.startServer();
        final port = syncService.debugServerPort!;

        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        // 1. Live sync-intent -> awaitingUserApproval -> rejectIncoming clears metadata
        final req1 = await client.postUrl(
          Uri.parse('http://127.0.0.1:$port/api/thoughtecho/v1/sync-intent'),
        );
        req1.headers.contentType = ContentType.json;
        req1.write(
          jsonEncode({
            'intentId': 'intent-live-1',
            'alias': 'Intent Sender',
            'fingerprint': 'intent-fp-abcdef',
            'port': 54444,
          }),
        );
        final respFuture1 = req1.close();

        await _waitForCondition(
          syncService,
          () => syncService.awaitingUserApproval,
        );
        expect(syncService.receiveSenderAlias, 'Intent Sender');
        expect(syncService.receiveSenderIp, '127.0.0.1');
        expect(syncService.receiveSenderPort, 54444);
        expect(syncService.receiveSenderFingerprint, 'intent-fp-abcdef');

        syncService.rejectIncoming();
        final resp1 = await respFuture1;
        final body1 = jsonDecode(await utf8.decoder.bind(resp1).join())
            as Map<String, dynamic>;
        expect(resp1.statusCode, HttpStatus.ok);
        expect(body1['approved'], isFalse);
        expect(syncService.awaitingUserApproval, isFalse);
        expect(syncService.receiveSenderIp, isNull);
        expect(syncService.receiveSenderPort, isNull);
        expect(syncService.receiveSenderFingerprint, isNull);

        // 2. Live sync-intent -> remote cancel clears metadata
        final req2 = await client.postUrl(
          Uri.parse('http://127.0.0.1:$port/api/thoughtecho/v1/sync-intent'),
        );
        req2.headers.contentType = ContentType.json;
        req2.write(
          jsonEncode({
            'intentId': 'intent-live-cancel',
            'alias': 'Cancelling Sender',
            'fingerprint': 'cancel-fp-112233',
            'port': 54445,
          }),
        );
        final respFuture2 = req2.close();

        await _waitForCondition(
          syncService,
          () => syncService.awaitingUserApproval,
        );
        expect(syncService.receiveSenderIp, '127.0.0.1');
        expect(syncService.receiveSenderPort, 54445);
        expect(syncService.receiveSenderFingerprint, 'cancel-fp-112233');

        final cancelReq = await client.postUrl(
          Uri.parse(
            'http://127.0.0.1:$port/api/thoughtecho/v1/sync-intent/cancel',
          ),
        );
        cancelReq.headers.contentType = ContentType.json;
        cancelReq.write(jsonEncode({'intentId': 'intent-live-cancel'}));
        final cancelResp = await cancelReq.close();
        await cancelResp.drain<void>();
        expect(cancelResp.statusCode, HttpStatus.ok);

        final resp2 = await respFuture2;
        final body2 = jsonDecode(await utf8.decoder.bind(resp2).join())
            as Map<String, dynamic>;
        expect(body2['approved'], isFalse);
        expect(syncService.awaitingUserApproval, isFalse);
        expect(syncService.receiveSenderIp, isNull);
        expect(syncService.receiveSenderPort, isNull);
        expect(syncService.receiveSenderFingerprint, isNull);
      },
    );

    test(
      'startServer populates sender metadata on /api/localsend/v2/prepare-upload',
      () async {
        await syncService.startServer();
        final port = syncService.debugServerPort!;

        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        final request = await client.postUrl(
          Uri.parse('http://127.0.0.1:$port/api/localsend/v2/prepare-upload'),
        );
        request.headers.contentType = ContentType.json;
        request.write(
          jsonEncode({
            'info': {
              'alias': 'Prepare Sender',
              'fingerprint': 'prepare-fp-abcdef',
              'port': 55555,
            },
            'files': {
              'file-1': {
                'id': 'file-1',
                'fileName': 'backup.zip',
                'size': 1024,
                'fileType': 'application/zip',
              },
            },
          }),
        );
        final respFuture = request.close();

        await _waitForCondition(
          syncService,
          () => syncService.awaitingUserApproval,
        );
        expect(syncService.receiveSenderAlias, 'Prepare Sender');
        expect(syncService.receiveSenderIp, '127.0.0.1');
        expect(syncService.receiveSenderPort, 55555);
        expect(syncService.receiveSenderFingerprint, 'prepare-fp-abcdef');

        syncService.rejectIncoming();
        final resp = await respFuture;
        await resp.drain<void>();
        expect(resp.statusCode, isNot(HttpStatus.ok));
        expect(syncService.awaitingUserApproval, isFalse);
        expect(syncService.receiveSenderIp, isNull);
        expect(syncService.receiveSenderPort, isNull);
        expect(syncService.receiveSenderFingerprint, isNull);
      },
    );

    test(
      'createSyncPackage includes local server port in /api/thoughtecho/v1/sync-intent payload',
      () async {
        Map<String, dynamic>? capturedIntentBody;
        final peerServer =
            await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => peerServer.close(force: true));

        peerServer.listen((HttpRequest request) async {
          if (request.uri.path == '/api/localsend/v2/info') {
            request.response.statusCode = HttpStatus.ok;
            request.response.headers.contentType = ContentType.json;
            request.response.write(jsonEncode({'alias': 'Peer'}));
            await request.response.close();
            return;
          }
          if (request.uri.path == '/api/thoughtecho/v1/sync-intent') {
            final raw = await utf8.decoder.bind(request).join();
            capturedIntentBody = jsonDecode(raw) as Map<String, dynamic>;
            request.response.statusCode = HttpStatus.ok;
            request.response.headers.contentType = ContentType.json;
            request.response.write(jsonEncode({'approved': false}));
            await request.response.close();
            return;
          }
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        });

        await syncService.startServer();
        syncService.localSendProviderForTesting = LocalSendProvider();

        final targetDevice = Device(
          signalingId: null,
          ip: '127.0.0.1',
          version: '2.1',
          port: peerServer.port,
          https: false,
          fingerprint: 'peer-fingerprint',
          alias: 'Peer',
          deviceModel: 'Peer Model',
          deviceType: DeviceType.desktop,
          download: true,
          discoveryMethods: <DiscoveryMethod>{const MulticastDiscovery()},
        );

        await expectLater(
          () => syncService.createSyncPackage(targetDevice),
          throwsException,
        );

        expect(capturedIntentBody, isNotNull);
        expect(
          capturedIntentBody!['port'],
          syncService.debugServerPort ?? defaultPort,
        );
      },
    );
  });

  group('NoteSyncService session binding and 3-DB merge isolation', () {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;

    const connectivityChannel =
        MethodChannel('dev.fluttercommunity.plus/connectivity');

    late Directory tempDir;
    late Database rawNotesDb;
    late DatabaseService databaseService;
    late SettingsService realSettingsService;
    late ChatSessionService chatService;
    late AgentMemoryService memoryService;
    late AssistantDataSyncService assistantSync;
    late BackupService backupService;
    late NoteSyncService syncService;
    HttpOverrides? originalHttpOverrides;

    HttpClient createBoundClient(String sourceIp) {
      final client = HttpClient();
      client.connectionFactory = (
        Uri uri,
        String? proxyHost,
        int? proxyPort,
      ) {
        return Socket.startConnect(
          uri.host,
          uri.port,
          sourceAddress: InternetAddress(sourceIp),
        );
      };
      return client;
    }

    Future<String> resolveUntrustedLoopbackOrInterfaceIp(int port) async {
      try {
        final probe = await Socket.connect(
          '127.0.0.1',
          port,
          sourceAddress: InternetAddress('127.0.0.2'),
          timeout: const Duration(seconds: 1),
        );
        await probe.close();
        return '127.0.0.2';
      } catch (_) {
        final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
          includeLoopback: false,
        );
        for (final iface in interfaces) {
          for (final addr in iface.addresses) {
            if (!addr.isLoopback) {
              return addr.address;
            }
          }
        }
        return '127.0.0.1';
      }
    }

    Uint8List encodeBackupZip(Map<String, dynamic> backupData) {
      final jsonBytes = utf8.encode(jsonEncode(backupData));
      final archive = Archive()
        ..addFile(ArchiveFile('backup_data.json', jsonBytes.length, jsonBytes));
      return Uint8List.fromList(ZipEncoder().encode(archive));
    }

    Future<(int, Map<String, dynamic>)> sendPrepareUpload(
      HttpClient client,
      int port,
      Map<String, dynamic> payload,
    ) async {
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:$port/api/localsend/v2/prepare-upload'),
      );
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(payload));
      final resp = await req.close();
      final text = await utf8.decoder.bind(resp).join();
      final body = text.isEmpty
          ? <String, dynamic>{}
          : (jsonDecode(text) as Map<String, dynamic>);
      return (resp.statusCode, body);
    }

    setUpAll(() async {
      await TestHarness.initialize();
      await AppPreferencesService().init();
    });

    tearDownAll(TestHarness.tearDown);

    setUp(() async {
      originalHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;

      tempDir = await Directory.systemTemp.createTemp('lan_sync_3db_sec_');
      await AppPreferencesService().clear();
      SharedPreferences.resetStatic();
      SharedPreferences.setMockInitialValues(<String, Object>{});
      realSettingsService =
          SettingsService(await SharedPreferences.getInstance());
      await realSettingsService.setAgentMemoryEnabled(true);
      await realSettingsService.setRequireBiometricForHidden(false);
      await realSettingsService.setSyncSkipConfirm(false);

      rawNotesDb = await databaseFactory.openDatabase(inMemoryDatabasePath);
      await DatabaseSchemaManager().createTables(rawNotesDb);
      DatabaseService.setTestDatabase(rawNotesDb);
      databaseService = DatabaseService();
      await databaseService.init();

      chatService = ChatSessionService(
        databasePath: p.join(tempDir.path, 'chat.db'),
      );
      await chatService.init();

      memoryService = AgentMemoryService(
        settingsService: realSettingsService,
        databasePath: p.join(tempDir.path, 'agent_memory.db'),
      );

      assistantSync = AssistantDataSyncService(
        chatSessionService: chatService,
        agentMemoryService: memoryService,
        settingsService: realSettingsService,
        databaseService: databaseService,
      );

      backupService = BackupService(
        databaseService: databaseService,
        settingsService: realSettingsService,
        aiAnalysisDbService: _FakeAIAnalysisDatabaseService(),
        assistantDataSyncService: assistantSync,
      );

      syncService = NoteSyncService(
        backupService: backupService,
        databaseService: databaseService,
        settingsService: realSettingsService,
        aiAnalysisDbService: _FakeAIAnalysisDatabaseService(),
      );

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        connectivityChannel,
        (_) async => <String>['wifi'],
      );
    });

    tearDown(() async {
      await syncService.stopServer();
      syncService.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(connectivityChannel, null);
      await chatService.close();
      chatService.dispose();
      memoryService.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      DatabaseService.clearTestDatabase();
      await rawNotesDb.close();
      SharedPreferences.resetStatic();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
      HttpOverrides.global = originalHttpOverrides;
    });

    test(
      'blocks concurrent prepare-upload hijack, rejects stale/forged approveIncoming, enforces source IP on upload/cancel, and isolates thoughtecho.db + chat.db + agent_memory.db',
      () async {
        // Seed existing local records across all 3 databases
        await rawNotesDb.insert('quotes', <String, Object?>{
          'id': 'note_local_protected',
          'content': '本机受保护笔记原文',
          'date': '2026-11-01T10:00:00.000Z',
          'last_modified': '2026-11-01T10:00:00.000Z',
          'is_deleted': 0,
        });
        final localChatSession = await chatService.createSession(
          sessionType: 'agent',
          title: '本机受保护对话',
        );
        await chatService.addMessage(
          localChatSession.id,
          ChatMessage(
            id: 'msg_local_protected',
            content: '本机受保护消息内容',
            isUser: true,
            role: 'user',
            timestamp: DateTime.utc(2026, 11, 1, 10, 5),
          ),
        );
        final localProfile = await memoryService.rememberProfile(
          kind: AgentMemoryKind.preference,
          directive: '请使用简洁清晰的中文回答',
          observedAt: DateTime.utc(2026, 11, 1, 10, 0),
        );
        final localFact = await memoryService.addFact(
          content: '用户习惯每日整理阅读摘录',
        );

        final legitZip = encodeBackupZip(<String, dynamic>{
          'version': '2.0.0',
          'createdAt': '2026-11-15T12:00:00.000Z',
          'notes': <String, dynamic>{
            'categories': <Object?>[],
            'quotes': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'note_trusted_a',
                'content': '可信设备A同步笔记',
                'date': '2026-11-15T11:00:00.000Z',
                'last_modified': '2026-11-15T11:00:00.000Z',
                'is_deleted': 0,
              },
            ],
            'tombstones': <Object?>[],
          },
          'chat': <String, dynamic>{
            'format': 1,
            'sessions': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'chat_trusted_a',
                'session_type': 'agent',
                'title': '可信设备A对话',
                'created_at': '2026-11-15T11:00:00.000Z',
                'last_active_at': '2026-11-15T11:05:00.000Z',
                'updated_at': '2026-11-15T11:05:00.000Z',
                'is_pinned': 0,
              },
            ],
            'messages': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'msg_trusted_a',
                'session_id': 'chat_trusted_a',
                'role': 'user',
                'content': '可信设备A消息',
                'created_at': '2026-11-15T11:05:00.000Z',
                'updated_at': '2026-11-15T11:05:00.000Z',
              },
            ],
            'tombstones': <Object?>[],
          },
          'agent_memory': <String, dynamic>{
            'format': 1,
            'profile': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'profile_trusted_a',
                'kind': 'style',
                'directive': '偏好附带知识来源出处',
                'observed_at': '2026-11-15T11:00:00.000Z',
                'updated_at': '2026-11-15T11:00:00.000Z',
                'status': 'active',
                'source': 'explicit',
              },
            ],
            'facts': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'fact_trusted_a',
                'content': '可信设备A记录的长期事实',
                'importance': 8,
                'created_at': '2026-11-15T11:00:00.000Z',
                'updated_at': '2026-11-15T11:00:00.000Z',
              },
            ],
            'recent_slices': <Object?>[],
            'tombstones': <Object?>[],
          },
        });

        final canaryZip = encodeBackupZip(<String, dynamic>{
          'version': '2.0.0',
          'createdAt': '2026-12-01T12:00:00.000Z',
          'notes': <String, dynamic>{
            'categories': <Object?>[],
            'quotes': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'note_canary_injected',
                'content': 'CANARY_NOTE_INJECTED',
                'date': '2026-12-01T12:00:00.000Z',
                'last_modified': '2026-12-01T12:00:00.000Z',
                'is_deleted': 0,
              },
              <String, Object?>{
                'id': 'note_local_protected',
                'content': 'TOMBSTONED_BY_ATTACKER',
                'date': '2026-11-01T10:00:00.000Z',
                'last_modified': '2026-12-01T12:00:00.000Z',
                'deleted_at': '2026-12-01T12:00:00.000Z',
                'is_deleted': 1,
              },
            ],
            'tombstones': <Object?>[],
          },
          'chat': <String, dynamic>{
            'format': 1,
            'sessions': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'chat_canary_injected',
                'session_type': 'agent',
                'title': 'CANARY_CHAT_SESSION_INJECTED',
                'created_at': '2026-12-01T12:00:00.000Z',
                'last_active_at': '2026-12-01T12:00:00.000Z',
                'updated_at': '2026-12-01T12:00:00.000Z',
                'is_pinned': 0,
              },
            ],
            'messages': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'msg_canary_injected',
                'session_id': 'chat_canary_injected',
                'role': 'user',
                'content': 'CANARY_CHAT_MESSAGE_INJECTED',
                'created_at': '2026-12-01T12:00:00.000Z',
                'updated_at': '2026-12-01T12:00:00.000Z',
              },
            ],
            'tombstones': <Map<String, Object?>>[
              <String, Object?>{
                'entity_type': 'session',
                'entity_id': localChatSession.id,
                'deleted_at': '2026-12-01T12:00:00.000Z',
              },
            ],
          },
          'agent_memory': <String, dynamic>{
            'format': 1,
            'profile': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'profile_canary_injected',
                'kind': 'preference',
                'directive': 'CANARY_MEMORY_PROFILE_DIRECTIVE_INJECTED',
                'observed_at': '2026-12-01T12:00:00.000Z',
                'updated_at': '2026-12-01T12:00:00.000Z',
                'status': 'active',
                'source': 'explicit',
              },
            ],
            'facts': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'fact_canary_injected',
                'content': 'CANARY_MEMORY_FACT_INJECTED',
                'importance': 10,
                'created_at': '2026-12-01T12:00:00.000Z',
                'updated_at': '2026-12-01T12:00:00.000Z',
              },
            ],
            'recent_slices': <Object?>[],
            'tombstones': <Map<String, Object?>>[
              <String, Object?>{
                'entity_type': 'profile',
                'entity_id': localProfile.id,
                'deleted_at': '2026-12-01T12:00:00.000Z',
              },
              <String, Object?>{
                'entity_type': 'fact',
                'entity_id': localFact.id,
                'deleted_at': '2026-12-01T12:00:00.000Z',
              },
            ],
          },
        });

        final canaryZipFile = File(p.join(tempDir.path, 'canary_unauth.zip'));
        await canaryZipFile.writeAsBytes(canaryZip);

        await syncService.startServer();
        final port = syncService.debugServerPort!;
        final untrustedIp = await resolveUntrustedLoopbackOrInterfaceIp(port);
        final clientTrusted = createBoundClient('127.0.0.1');
        final clientUntrusted = createBoundClient(untrustedIp);
        addTearDown(() {
          clientTrusted.close(force: true);
          clientUntrusted.close(force: true);
        });

        // 1. Trusted device A initiates prepare-upload; receiver enters awaitingUserApproval
        final legitFuture = sendPrepareUpload(clientTrusted, port, {
          'info': {
            'alias': 'TrustedPhone',
            'version': '2.0',
            'fingerprint': 'fp-trusted-device-a',
            'port': 53317,
          },
          'files': {
            'f_legit': {
              'id': 'f_legit',
              'fileName': 'legit_sync.zip',
              'size': legitZip.length,
              'fileType': 'application/zip',
            },
          },
        });
        await _waitForCondition(
          syncService,
          () =>
              syncService.awaitingUserApproval &&
              syncService.receiveSenderFingerprint == 'fp-trusted-device-a',
        );
        final displayedSessionId = syncService.currentReceiveSessionId!;
        final snapshot = syncService.pendingApprovalSnapshot;
        expect(snapshot, isNotNull);
        expect(snapshot!.sessionId, displayedSessionId);
        expect(snapshot.senderAlias, 'TrustedPhone');
        expect(snapshot.senderFingerprint, 'fp-trusted-device-a');
        expect(snapshot.senderIp, '127.0.0.1');

        // 2. Concurrent spoofed-alias prepare-upload from untrusted node B -> 409 Conflict
        final canaryPreparePayload = {
          'info': {
            'alias': 'TrustedPhone',
            'version': '2.0',
            'fingerprint': 'fp-untrusted-node-b',
            'port': 53317,
          },
          'files': {
            'f_canary': {
              'id': 'f_canary',
              'fileName': 'canary_sync.zip',
              'size': canaryZip.length,
              'fileType': 'application/zip',
            },
          },
        };
        final (untrustedStatus, untrustedBody) = await sendPrepareUpload(
          clientUntrusted,
          port,
          canaryPreparePayload,
        );
        expect(untrustedStatus, HttpStatus.conflict);
        expect(untrustedBody['files'], isNull);
        expect(untrustedBody['sessionId'], isNull);
        expect(syncService.currentReceiveSessionId, displayedSessionId);
        expect(syncService.receiveSenderFingerprint, 'fp-trusted-device-a');
        expect(
          syncService.pendingApprovalSnapshot!.senderFingerprint,
          'fp-trusted-device-a',
        );

        // 3. Stale, empty, or forged sessionId passed to approveIncoming / rejectIncoming is ignored
        syncService.approveIncoming('');
        syncService.approveIncoming('stale-or-hijacked-session-id');
        syncService.rejectIncoming('stale-or-hijacked-session-id');
        expect(syncService.awaitingUserApproval, isTrue);

        // Unapproved direct calls into processSyncPackage cannot cross the 3-DB merge boundary
        await expectLater(
          syncService.processSyncPackage(canaryZipFile.path),
          throwsStateError,
        );
        await expectLater(
          syncService.processSyncPackage(
            canaryZipFile.path,
            sessionId: displayedSessionId,
          ),
          throwsStateError,
        );

        // 4. Approving with displayedSessionId grants token only to TrustedPhone
        syncService.approveIncoming(displayedSessionId);
        final (legitStatus, legitBody) = await legitFuture;
        expect(legitStatus, HttpStatus.ok);
        expect(legitBody['sessionId'], displayedSessionId);
        final legitToken =
            (legitBody['files'] as Map<String, dynamic>)['f_legit'] as String;

        // Cross-IP upload / cancel attempts from untrusted node B get 403 without consuming token
        if (untrustedIp != '127.0.0.1') {
          final hijackUploadReq = await clientUntrusted.postUrl(
            Uri.parse(
              'http://127.0.0.1:$port/api/localsend/v2/upload'
              '?sessionId=$displayedSessionId&fileId=f_legit&token=$legitToken',
            ),
          );
          hijackUploadReq.add(canaryZip);
          final hijackUploadResp = await hijackUploadReq.close();
          await hijackUploadResp.drain<void>();
          expect(hijackUploadResp.statusCode, HttpStatus.forbidden);

          final hijackCancelReq = await clientUntrusted.postUrl(
            Uri.parse(
              'http://127.0.0.1:$port/api/localsend/v2/cancel'
              '?sessionId=$displayedSessionId',
            ),
          );
          final hijackCancelResp = await hijackCancelReq.close();
          await hijackCancelResp.drain<void>();
          expect(hijackCancelResp.statusCode, HttpStatus.forbidden);
        }

        // Trusted device A uploads legitZip and triggers authorized 3-DB merge
        final uploadReq = await clientTrusted.postUrl(
          Uri.parse(
            'http://127.0.0.1:$port/api/localsend/v2/upload'
            '?sessionId=$displayedSessionId&fileId=f_legit&token=$legitToken',
          ),
        );
        uploadReq.add(legitZip);
        final uploadResp = await uploadReq.close();
        await uploadResp.drain<void>();
        expect(uploadResp.statusCode, HttpStatus.ok);

        await _waitForCondition(
          syncService,
          () => syncService.syncStatus == SyncStatus.completed,
        );

        // Replaying the consumed displayedSessionId after merge is rejected
        await expectLater(
          syncService.processSyncPackage(
            canaryZipFile.path,
            sessionId: displayedSessionId,
          ),
          throwsStateError,
        );

        // Verify thoughtecho.db: local note preserved, trusted A note merged, canary absent
        final allQuotes = await databaseService.getAllQuotes(
          excludeHiddenNotes: false,
          includeDeleted: true,
        );
        final quotesById = {for (final q in allQuotes) q.id: q};
        expect(quotesById['note_local_protected']?.isDeleted, isNot(isTrue));
        expect(
          quotesById['note_local_protected']?.content,
          '本机受保护笔记原文',
        );
        expect(quotesById['note_trusted_a']?.content, '可信设备A同步笔记');
        expect(quotesById.containsKey('note_canary_injected'), isFalse);

        // Verify chat.db: local session & message preserved, trusted A merged, canary absent
        final chatSessions = await chatService.getAllSessions();
        final sessionIds = chatSessions.map((s) => s.id).toSet();
        expect(sessionIds, contains(localChatSession.id));
        expect(sessionIds, contains('chat_trusted_a'));
        expect(sessionIds, isNot(contains('chat_canary_injected')));

        // Verify agent_memory.db: buildProfileBlock has local + trusted A, zero canary directives
        final profileBlock = await memoryService.buildProfileBlock() ?? '';
        expect(profileBlock, contains('请使用简洁清晰的中文回答'));
        expect(profileBlock, contains('偏好附带知识来源出处'));
        expect(
          profileBlock,
          isNot(contains('CANARY_MEMORY_PROFILE_DIRECTIVE_INJECTED')),
        );
        final facts = await memoryService.allFacts();
        final factContents = facts.map((f) => f.content).toSet();
        expect(factContents, contains('用户习惯每日整理阅读摘录'));
        expect(factContents, contains('可信设备A记录的长期事实'));
        expect(factContents, isNot(contains('CANARY_MEMORY_FACT_INJECTED')));
      },
    );

    test(
      'skipSyncConfirmation auto-accept mode still enforces single-session mutex (409) and source-IP upload verification (403)',
      () async {
        await realSettingsService.setSyncSkipConfirm(true);
        await syncService.startServer();
        final port = syncService.debugServerPort!;
        final untrustedIp = await resolveUntrustedLoopbackOrInterfaceIp(port);

        final clientTrusted = createBoundClient('127.0.0.1');
        final clientUntrusted = createBoundClient(untrustedIp);
        addTearDown(() {
          clientTrusted.close(force: true);
          clientUntrusted.close(force: true);
        });

        final legitZip = encodeBackupZip(<String, dynamic>{
          'version': '2.0.0',
          'createdAt': '2026-11-16T12:00:00.000Z',
          'notes': <String, dynamic>{
            'categories': <Object?>[],
            'quotes': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'note_auto_ok',
                'content': '自动接收合法笔记',
                'date': '2026-11-16T12:00:00.000Z',
                'last_modified': '2026-11-16T12:00:00.000Z',
                'is_deleted': 0,
              },
            ],
            'tombstones': <Object?>[],
          },
          'agent_memory': <String, dynamic>{
            'format': 1,
            'profile': <Object?>[],
            'facts': <Object?>[],
            'recent_slices': <Object?>[],
            'tombstones': <Object?>[],
          },
        });

        final canaryZip = encodeBackupZip(<String, dynamic>{
          'version': '2.0.0',
          'createdAt': '2026-12-02T12:00:00.000Z',
          'notes': <String, dynamic>{
            'categories': <Object?>[],
            'quotes': <Object?>[],
            'tombstones': <Object?>[],
          },
          'agent_memory': <String, dynamic>{
            'format': 1,
            'profile': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'profile_auto_canary',
                'kind': 'preference',
                'directive': 'CANARY_AUTO_ACCEPT_INJECTED',
                'observed_at': '2026-12-02T12:00:00.000Z',
                'updated_at': '2026-12-02T12:00:00.000Z',
                'status': 'active',
                'source': 'explicit',
              },
            ],
            'facts': <Object?>[],
            'recent_slices': <Object?>[],
            'tombstones': <Object?>[],
          },
        });

        // Trusted device prepares upload and is auto-approved immediately
        final (statusA, bodyA) = await sendPrepareUpload(clientTrusted, port, {
          'info': {
            'alias': 'AutoTrusted',
            'fingerprint': 'fp-auto-trusted',
            'port': 53317,
          },
          'files': {
            'f_auto': {
              'id': 'f_auto',
              'fileName': 'auto_sync.zip',
              'size': legitZip.length,
              'fileType': 'application/zip',
            },
          },
        });
        expect(statusA, HttpStatus.ok);
        final sidA = bodyA['sessionId'] as String;
        final tokA =
            (bodyA['files'] as Map<String, dynamic>)['f_auto'] as String;

        // While session A is awaiting upload, concurrent prepare-upload is rejected with 409
        final (statusB, bodyB) =
            await sendPrepareUpload(clientUntrusted, port, {
          'info': {
            'alias': 'AutoIntruder',
            'fingerprint': 'fp-auto-intruder',
          },
          'files': {
            'f_evil': {
              'id': 'f_evil',
              'fileName': 'evil.zip',
              'size': canaryZip.length,
              'fileType': 'application/zip',
            },
          },
        });
        expect(statusB, HttpStatus.conflict);
        expect(bodyB['files'], isNull);

        if (untrustedIp != '127.0.0.1') {
          final evilUpload = await clientUntrusted.postUrl(
            Uri.parse(
              'http://127.0.0.1:$port/api/localsend/v2/upload'
              '?sessionId=$sidA&fileId=f_auto&token=$tokA',
            ),
          );
          evilUpload.add(canaryZip);
          final evilResp = await evilUpload.close();
          await evilResp.drain<void>();
          expect(evilResp.statusCode, HttpStatus.forbidden);
        }

        final okUpload = await clientTrusted.postUrl(
          Uri.parse(
            'http://127.0.0.1:$port/api/localsend/v2/upload'
            '?sessionId=$sidA&fileId=f_auto&token=$tokA',
          ),
        );
        okUpload.add(legitZip);
        final okResp = await okUpload.close();
        await okResp.drain<void>();
        expect(okResp.statusCode, HttpStatus.ok);

        await _waitForCondition(
          syncService,
          () => syncService.syncStatus == SyncStatus.completed,
        );
        final profileBlock = await memoryService.buildProfileBlock() ?? '';
        expect(profileBlock, isNot(contains('CANARY_AUTO_ACCEPT_INJECTED')));
      },
    );

    test(
      'end-to-end real sender sequence (sync-intent -> prepare-upload -> retry-after-cancel -> processSyncPackage) merges 3 DBs without false cancel error',
      () async {
        // Seed local receiver data so we verify non-destructive LWW merge
        await rawNotesDb.insert('quotes', <String, Object?>{
          'id': 'note_receiver_local',
          'content': '接收端原有笔记',
          'date': '2026-11-10T09:00:00.000Z',
          'last_modified': '2026-11-10T09:00:00.000Z',
          'is_deleted': 0,
        });

        final senderBackupBytes = encodeBackupZip(<String, dynamic>{
          'version': '2.0.0',
          'createdAt': '2026-11-20T10:00:00.000Z',
          'notes': <String, dynamic>{
            'categories': <Object?>[],
            'quotes': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'note_e2e_retry_ok',
                'content': '发送端重试后成功同步的笔记',
                'date': '2026-11-20T10:00:00.000Z',
                'last_modified': '2026-11-20T10:00:00.000Z',
                'is_deleted': 0,
              },
            ],
            'tombstones': <Object?>[],
          },
          'chat': <String, dynamic>{
            'format': 1,
            'sessions': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'chat_e2e_retry_ok',
                'session_type': 'agent',
                'title': '重试同步对话',
                'created_at': '2026-11-20T10:00:00.000Z',
                'last_active_at': '2026-11-20T10:05:00.000Z',
                'updated_at': '2026-11-20T10:05:00.000Z',
                'is_pinned': 0,
              },
            ],
            'messages': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'msg_e2e_retry_ok',
                'session_id': 'chat_e2e_retry_ok',
                'role': 'user',
                'content': '重试同步消息正文',
                'created_at': '2026-11-20T10:05:00.000Z',
                'updated_at': '2026-11-20T10:05:00.000Z',
              },
            ],
            'tombstones': <Object?>[],
          },
          'agent_memory': <String, dynamic>{
            'format': 1,
            'profile': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'profile_e2e_retry_ok',
                'kind': 'preference',
                'directive': '回答时保持结构化分点陈述',
                'observed_at': '2026-11-20T10:00:00.000Z',
                'updated_at': '2026-11-20T10:00:00.000Z',
                'status': 'active',
                'source': 'explicit',
              },
            ],
            'facts': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'fact_e2e_retry_ok',
                'content': '发送端同步的长期知识条目',
                'importance': 7,
                'created_at': '2026-11-20T10:00:00.000Z',
                'updated_at': '2026-11-20T10:00:00.000Z',
              },
            ],
            'recent_slices': <Object?>[],
            'tombstones': <Object?>[],
          },
        });

        await syncService.startServer();
        final receiverPort = syncService.debugServerPort!;

        // Fault-injecting reverse proxy: forwards all endpoints to real receiver
        // LocalSendServer, but truncates/empties the FIRST /upload body after
        // forwarding query params so receiver consumes the single-use token and
        // marks session 1 as failed, forcing LocalSendProvider's real retry
        // (/cancel on session 1 -> re-prepare session 2 -> upload session 2).
        var uploadAttempts = 0;
        var cancelForwards = 0;
        final proxyServer =
            await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final proxyClient = HttpClient();
        addTearDown(() async {
          proxyClient.close(force: true);
          await proxyServer.close(force: true);
        });

        proxyServer.listen((HttpRequest incoming) async {
          final upstreamUri = Uri(
            scheme: 'http',
            host: '127.0.0.1',
            port: receiverPort,
            path: incoming.uri.path,
            query: incoming.uri.hasQuery ? incoming.uri.query : null,
          );
          final upstreamReq =
              await proxyClient.openUrl(incoming.method, upstreamUri);
          incoming.headers.forEach((name, values) {
            final lower = name.toLowerCase();
            if (lower == 'host' ||
                lower == 'content-length' ||
                lower == 'transfer-encoding') {
              return;
            }
            for (final v in values) {
              upstreamReq.headers.add(name, v);
            }
          });
          upstreamReq.headers.set(
            HttpHeaders.hostHeader,
            '127.0.0.1:$receiverPort',
          );

          if (incoming.uri.path == '/api/localsend/v2/cancel' ||
              incoming.uri.path == '/api/localsend/v1/cancel') {
            cancelForwards++;
          }

          if (incoming.uri.path == '/api/localsend/v2/upload') {
            uploadAttempts++;
            if (uploadAttempts == 1) {
              // Drain sender stream, send 0-byte body to receiver so receiver
              // consumes single-use token and fails with "Received empty file" (500).
              await incoming.drain<void>();
              upstreamReq.headers.contentType = ContentType.binary;
            } else {
              await incoming.forEach(upstreamReq.add);
            }
          } else {
            await incoming.forEach(upstreamReq.add);
          }

          final upstreamResp = await upstreamReq.close();
          incoming.response.statusCode = upstreamResp.statusCode;
          if (upstreamResp.headers.contentType != null) {
            incoming.response.headers.contentType =
                upstreamResp.headers.contentType;
          }
          await upstreamResp.forEach(incoming.response.add);
          await incoming.response.close();
        });

        // Track every status & message on receiver; auto-approve explicit sessionIds
        // just as NoteSyncPage user clicks Accept when skipSyncConfirmation == false.
        final receiverStatuses = <(SyncStatus, String)>[];
        final approvedSessionIds = <String>[];
        String? pendingAutoApproveSid;
        syncService.addListener(() {
          receiverStatuses.add((
            syncService.syncStatus,
            syncService.syncStatusMessage,
          ));
          if (syncService.awaitingUserApproval) {
            final snap = syncService.pendingApprovalSnapshot;
            final sid = snap?.sessionId ?? syncService.currentReceiveSessionId;
            if (sid != null && sid != pendingAutoApproveSid) {
              pendingAutoApproveSid = sid;
              scheduleMicrotask(() {
                if (syncService.awaitingUserApproval &&
                    syncService.currentReceiveSessionId == sid) {
                  approvedSessionIds.add(sid);
                  syncService.approveIncoming(sid);
                }
              });
            }
          }
        });

        final senderExportService = _StubExportBackupService(
          outputDir: tempDir,
          zipBytes: senderBackupBytes,
        );
        final senderSyncService = NoteSyncService(
          backupService: senderExportService,
          databaseService: _FakeDatabaseService(),
          settingsService: _FakeSettingsService(),
          aiAnalysisDbService: _FakeAIAnalysisDatabaseService(),
        );
        senderSyncService.localSendProviderForTesting = LocalSendProvider(
          localPort: 53399,
          retryBaseDelay: const Duration(milliseconds: 20),
        );
        addTearDown(() async {
          await senderSyncService.stopServer();
          senderSyncService.dispose();
        });

        final targetDevice = Device(
          signalingId: null,
          ip: '127.0.0.1',
          version: '2.1',
          port: proxyServer.port,
          https: false,
          fingerprint: 'fp-receiver-e2e',
          alias: 'ReceiverDevice',
          deviceModel: 'ReceiverModel',
          deviceType: DeviceType.desktop,
          download: true,
          discoveryMethods: <DiscoveryMethod>{const MulticastDiscovery()},
        );

        await senderSyncService.createSyncPackage(targetDevice);
        await _waitForCondition(
          syncService,
          () => syncService.syncStatus == SyncStatus.completed,
        );

        expect(senderSyncService.syncStatus, SyncStatus.completed);
        expect(uploadAttempts, 2);
        expect(cancelForwards, 1);
        // 1 sync-intent approval + 2 prepare-upload approvals (attempt 1 & retry attempt 2)
        expect(approvedSessionIds, hasLength(3));

        // Receiver must NEVER flash SyncStatus.failed or '对方已取消同步请求' during retry
        expect(
          receiverStatuses.any((entry) => entry.$1 == SyncStatus.failed),
          isFalse,
          reason: 'Receiver statuses had unexpected failure: $receiverStatuses',
        );
        expect(
          receiverStatuses.any((entry) => entry.$2.contains('对方已取消同步请求')),
          isFalse,
        );

        // Verify all 3 databases merged sender data while preserving local data
        final quotes = await databaseService.getAllQuotes(
          excludeHiddenNotes: false,
          includeDeleted: true,
        );
        final quotesById = {for (final q in quotes) q.id: q};
        expect(quotesById['note_receiver_local']?.content, '接收端原有笔记');
        expect(quotesById['note_e2e_retry_ok']?.content, '发送端重试后成功同步的笔记');

        final sessions = await chatService.getAllSessions();
        expect(sessions.map((s) => s.id), contains('chat_e2e_retry_ok'));

        final profileBlock = await memoryService.buildProfileBlock() ?? '';
        expect(profileBlock, contains('回答时保持结构化分点陈述'));
        final facts = await memoryService.allFacts();
        expect(
          facts.map((f) => f.content),
          contains('发送端同步的长期知识条目'),
        );
      },
    );

    test(
      'sender surfaces 409 Conflict as receiver-busy (SyncPeerBusyException) rather than unsupported, while 404 still reports unsupported and same-peer stale intent retries succeed',
      () async {
        await syncService.startServer();
        final receiverPort = syncService.debugServerPort!;

        // 1) Peer A holds receiver in awaitingUserApproval via sync-intent
        final peerAClient = createBoundClient('127.0.0.1');
        addTearDown(() => peerAClient.close(force: true));

        final intent1Req = await peerAClient.postUrl(
          Uri.parse(
            'http://127.0.0.1:$receiverPort/api/thoughtecho/v1/sync-intent',
          ),
        );
        intent1Req.headers.contentType = ContentType.json;
        intent1Req.write(
          jsonEncode({
            'intentId': 'intent-hold-busy',
            'alias': 'PeerA',
            'fingerprint': 'fp-holding-peer-a',
            'port': 53321,
          }),
        );
        final intent1RespFuture = intent1Req.close();

        await _waitForCondition(
          syncService,
          () => syncService.awaitingUserApproval,
        );

        // 2) Sender B (distinct fingerprint) attempts createSyncPackage -> gets 409 -> SyncPeerBusyException
        final senderB = NoteSyncService(
          backupService: _FakeBackupService(),
          databaseService: _FakeDatabaseService(),
          settingsService: _FakeSettingsService(),
          aiAnalysisDbService: _FakeAIAnalysisDatabaseService(),
        );
        senderB.localSendProviderForTesting = LocalSendProvider();
        addTearDown(() async {
          await senderB.stopServer();
          senderB.dispose();
        });

        final targetReceiver = Device(
          signalingId: null,
          ip: '127.0.0.1',
          version: '2.1',
          port: receiverPort,
          https: false,
          fingerprint: 'fp-receiver',
          alias: 'Receiver',
          deviceModel: 'ReceiverModel',
          deviceType: DeviceType.desktop,
          download: true,
          discoveryMethods: <DiscoveryMethod>{const MulticastDiscovery()},
        );

        await expectLater(
          () => senderB.createSyncPackage(targetReceiver),
          throwsA(isA<SyncPeerBusyException>()),
        );
        expect(senderB.syncStatus, SyncStatus.failed);
        expect(senderB.syncStatusMessage, '目标设备正在处理其他同步请求，请稍后重试');
        expect(
          senderB.syncStatusMessage,
          isNot(contains('目标设备不支持同步审批')),
        );

        // 3) Same peer A retries sync-intent (same IP + same fingerprint) -> supersedes stale intent-1 without 409 or false cancel error
        final receiverFailureMessages = <String>[];
        syncService.addListener(() {
          if (syncService.syncStatus == SyncStatus.failed) {
            receiverFailureMessages.add(syncService.syncStatusMessage);
          }
        });

        final intent2Req = await peerAClient.postUrl(
          Uri.parse(
            'http://127.0.0.1:$receiverPort/api/thoughtecho/v1/sync-intent',
          ),
        );
        intent2Req.headers.contentType = ContentType.json;
        intent2Req.write(
          jsonEncode({
            'intentId': 'intent-retry-peer-a',
            'alias': 'PeerA',
            'fingerprint': 'fp-holding-peer-a',
            'port': 53321,
          }),
        );
        final intent2RespFuture = intent2Req.close();

        final intent1Resp = await intent1RespFuture;
        final intent1Body =
            jsonDecode(await utf8.decoder.bind(intent1Resp).join())
                as Map<String, dynamic>;
        expect(intent1Resp.statusCode, HttpStatus.ok);
        expect(intent1Body['approved'], isFalse);

        await _waitForCondition(
          syncService,
          () =>
              syncService.awaitingUserApproval &&
              syncService.currentReceiveSessionId == 'intent-retry-peer-a',
        );
        expect(receiverFailureMessages, isEmpty);

        syncService.approveIncoming('intent-retry-peer-a');
        final intent2Resp = await intent2RespFuture;
        final intent2Body =
            jsonDecode(await utf8.decoder.bind(intent2Resp).join())
                as Map<String, dynamic>;
        expect(intent2Resp.statusCode, HttpStatus.ok);
        expect(intent2Body['approved'], isTrue);

        // 4) Legacy target returning 404 on /sync-intent still reports unsupported (404)
        final legacyServer =
            await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => legacyServer.close(force: true));
        legacyServer.listen((HttpRequest req) async {
          if (req.uri.path == '/api/localsend/v2/info') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({'alias': 'LegacyPeer'}));
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });

        final legacyTarget = Device(
          signalingId: null,
          ip: '127.0.0.1',
          version: '2.1',
          port: legacyServer.port,
          https: false,
          fingerprint: 'fp-legacy',
          alias: 'LegacyPeer',
          deviceModel: 'LegacyModel',
          deviceType: DeviceType.desktop,
          download: true,
          discoveryMethods: <DiscoveryMethod>{const MulticastDiscovery()},
        );

        await expectLater(
          () => senderB.createSyncPackage(legacyTarget),
          throwsA(
            isA<Exception>().having(
              (e) => e.toString(),
              'message',
              contains('目标设备不支持同步审批 (404)'),
            ),
          ),
        );
      },
    );
  });
}
