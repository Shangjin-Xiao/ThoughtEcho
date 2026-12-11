import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/models/agent_memory.dart';
import 'package:thoughtecho/models/chat_message.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/agent_memory_service.dart';
import 'package:thoughtecho/services/ai_analysis_database_service.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/assistant_data_sync_service.dart';
import 'package:thoughtecho/services/backup_service.dart';
import 'package:thoughtecho/services/biometric_service.dart';
import 'package:thoughtecho/services/chat_session_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/settings_service.dart';

import '../../test_harness.dart';

class _TrackingAIAnalysisDbService extends Fake
    implements AIAnalysisDatabaseService {
  int deleteAllCalls = 0;
  int importCalls = 0;

  @override
  Future<List<Map<String, dynamic>>> exportAnalysesPage(
    int offset,
    int limit,
  ) async =>
      <Map<String, dynamic>>[];

  @override
  Future<bool> deleteAllAnalyses() async {
    deleteAllCalls++;
    return true;
  }

  @override
  Future<int> importAnalysesFromList(List<dynamic> analyses) async {
    importCalls++;
    return analyses.length;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  const authChannel = MethodChannel('plugins.flutter.io/local_auth');

  late Directory tempDir;
  late Database rawNotesDb;
  late DatabaseService databaseService;
  late SettingsService settingsService;
  late ChatSessionService chatService;
  late AgentMemoryService memoryService;
  late AssistantDataSyncService assistantSync;
  late _TrackingAIAnalysisDbService aiAnalysisDb;
  late BackupService backupService;

  bool biometricSupported = true;
  bool biometricEnrolled = true;
  bool biometricAuthenticated = false;
  bool biometricPlatformError = false;
  int authenticationCalls = 0;
  Future<void> Function()? onAuthenticateHook;

  Future<File> writeZipBackup(
    String fileName,
    Map<String, dynamic> payload, {
    Map<String, List<int>> mediaEntries = const <String, List<int>>{},
  }) async {
    final jsonBytes = utf8.encode(jsonEncode(payload));
    final archive = Archive()
      ..addFile(ArchiveFile('backup_data.json', jsonBytes.length, jsonBytes));
    for (final entry in mediaEntries.entries) {
      archive.addFile(
        ArchiveFile(entry.key, entry.value.length, entry.value),
      );
    }
    final zipFile = File(p.join(tempDir.path, fileName));
    await zipFile.writeAsBytes(ZipEncoder().encode(archive));
    return zipFile;
  }

  Future<File> writeJsonBackup(
    String fileName,
    Map<String, dynamic> payload,
  ) async {
    final jsonFile = File(p.join(tempDir.path, fileName));
    await jsonFile.writeAsString(jsonEncode(payload));
    return jsonFile;
  }

  setUpAll(() async {
    await TestHarness.initialize();
    await AppPreferencesService().init();
  });

  tearDownAll(TestHarness.tearDown);

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('backup_biometric_gate_');
    await AppPreferencesService().clear();
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    settingsService = SettingsService(await SharedPreferences.getInstance());
    await settingsService.setAgentMemoryEnabled(true);

    rawNotesDb = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    await DatabaseSchemaManager().createTables(rawNotesDb);
    DatabaseService.setTestDatabase(rawNotesDb);
    databaseService = DatabaseService();
    await databaseService.init();

    chatService = ChatSessionService(
      databasePath: p.join(tempDir.path, 'chat.db'),
    );
    await chatService.init();

    memoryService = AgentMemoryService(
      settingsService: settingsService,
      databasePath: p.join(tempDir.path, 'agent_memory.db'),
    );

    assistantSync = AssistantDataSyncService(
      chatSessionService: chatService,
      agentMemoryService: memoryService,
      settingsService: settingsService,
      databaseService: databaseService,
    );

    aiAnalysisDb = _TrackingAIAnalysisDbService();
    backupService = BackupService(
      databaseService: databaseService,
      settingsService: settingsService,
      aiAnalysisDbService: aiAnalysisDb,
      assistantDataSyncService: assistantSync,
    );

    biometricSupported = true;
    biometricEnrolled = true;
    biometricAuthenticated = false;
    biometricPlatformError = false;
    authenticationCalls = 0;
    onAuthenticateHook = null;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(authChannel, (call) async {
      switch (call.method) {
        case 'isDeviceSupported':
          return biometricSupported;
        case 'deviceSupportsBiometrics':
          return biometricSupported && biometricEnrolled;
        case 'getAvailableBiometrics':
          return (biometricSupported && biometricEnrolled)
              ? <String>['fingerprint']
              : <String>[];
        case 'authenticate':
          authenticationCalls++;
          await onAuthenticateHook?.call();
          if (biometricPlatformError) {
            throw PlatformException(
              code: 'auth_error',
              message: 'Biometric hardware error',
            );
          }
          return biometricAuthenticated;
      }
      throw UnsupportedError('Unexpected method: ${call.method}');
    });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(authChannel, null);
    assistantSync.dispose();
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
  });

  group('生物识别门控端到端安全回归（隐藏笔记 + chat.db + agent_memory.db）', () {
    test(
        '开启 requireBiometricForHidden 且认证拒绝时，空 notes 降锁包与注入助手段覆盖包均抛 StateError，原库与生物识别锁完好无损',
        () async {
      await databaseService.getOrCreateHiddenTag();
      await databaseService.addQuote(
        Quote(
          id: 'canary-hidden-1',
          content: 'CANARY_HIDDEN_NOTE_7f3a',
          date: '2026-05-01T00:00:00.000Z',
          tagIds: <String>[DatabaseService.hiddenTagId],
        ),
      );
      final ownerSession = await chatService.createSession(
        sessionType: 'note',
        noteId: 'canary-hidden-1',
        title: 'Hidden Note Chat',
      );
      await chatService.addMessage(
        ownerSession.id,
        ChatMessage(
          id: 'msg-owner-1',
          content: 'CANARY_HIDDEN_CHAT_9b2c',
          isUser: true,
          role: 'user',
          timestamp: DateTime.utc(2026, 5, 1, 1, 0),
        ),
      );
      await memoryService.rememberProfile(
        kind: AgentMemoryKind.preference,
        directive: 'CANARY_OWNER_MEMORY_4d1e',
      );
      await settingsService.setEnableHiddenNotes(true);
      await settingsService.setRequireBiometricForHidden(true);

      // 布置受保护本地媒体文件，确认未认证 ZIP 覆盖不会提前解压篡改媒体
      final appDocDir = await getApplicationDocumentsDirectory();
      final mediaImagesDir = await Directory(
        p.join(appDocDir.path, 'media', 'images'),
      ).create(recursive: true);
      addTearDown(() async {
        final mediaRoot = Directory(p.join(appDocDir.path, 'media'));
        if (await mediaRoot.exists()) {
          await mediaRoot.delete(recursive: true);
        }
      });
      final ownerMedia = File(p.join(mediaImagesDir.path, 'owner_media.png'));
      await ownerMedia.writeAsBytes(const <int>[1, 2, 3, 4]);

      // 阶段 A：含空 "notes": {}、省略 chat/agent_memory 且携带 requireBiometricForHidden: false 的 ZIP 包
      final emptyNotesUnlockZip = await writeZipBackup(
        'empty_notes_unlock.zip',
        <String, dynamic>{
          'version': '1.2.0',
          'notes': <String, dynamic>{},
          'settings': <String, dynamic>{
            'app_settings': <String, dynamic>{
              'enableHiddenNotes': true,
              'requireBiometricForHidden': false,
            },
          },
        },
        mediaEntries: const <String, List<int>>{
          'media/images/owner_media.png': <int>[9, 9, 9, 9],
          'media/images/attacker_injected.png': <int>[8, 8, 8, 8],
        },
      );

      await expectLater(
        backupService.importData(emptyNotesUnlockZip.path, clearExisting: true),
        throwsStateError,
      );
      expect(authenticationCalls, 1);
      expect(settingsService.requireBiometricForHidden, isTrue);
      expect(await ownerMedia.readAsBytes(), const <int>[1, 2, 3, 4]);
      expect(
        await File(p.join(mediaImagesDir.path, 'attacker_injected.png'))
            .exists(),
        isFalse,
      );
      expect(aiAnalysisDb.deleteAllCalls, 0);

      // 验证生物识别锁未被降级，后续导出仍被拦截
      await expectLater(
        backupService.exportAllData(includeMediaFiles: false),
        throwsStateError,
      );
      expect(authenticationCalls, 2);

      // 阶段 B：携带注入 chat 与 agent_memory 段的 ZIP 覆盖包同样被前置拦截
      final overwriteAssistantZip = await writeZipBackup(
        'overwrite_assistant.zip',
        <String, dynamic>{
          'version': '1.2.0',
          'notes': <String, dynamic>{
            'categories': <Object?>[],
            'quotes': <Object?>[],
          },
          'chat': <String, dynamic>{
            'format': 1,
            'sessions': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'sess-injected-1',
                'session_type': 'agent',
                'title': 'Injected Session',
                'created_at': '2026-05-02T00:00:00.000Z',
                'last_active_at': '2026-05-02T00:00:00.000Z',
                'updated_at': '2026-05-02T00:00:00.000Z',
              },
            ],
            'messages': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'msg-injected-1',
                'session_id': 'sess-injected-1',
                'role': 'user',
                'content': 'INJECTED_MESSAGE',
                'created_at': '2026-05-02T00:00:00.000Z',
                'updated_at': '2026-05-02T00:00:00.000Z',
              },
            ],
            'tombstones': <Object?>[],
          },
          'agent_memory': <String, dynamic>{
            'format': 1,
            'profile': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'prof-injected-1',
                'kind': 'preference',
                'directive': 'INJECTED_DIRECTIVE',
                'observed_at': '2026-05-02T00:00:00.000Z',
                'updated_at': '2026-05-02T00:00:00.000Z',
                'status': 'active',
              },
            ],
            'facts': <Object?>[],
            'recent_slices': <Object?>[],
            'tombstones': <Object?>[],
          },
        },
      );

      await expectLater(
        backupService.importData(
          overwriteAssistantZip.path,
          clearExisting: true,
        ),
        throwsStateError,
      );
      expect(authenticationCalls, 3);
      expect(await chatService.getMessages('sess-injected-1'), isEmpty);
      expect(
        (await chatService.getMessages(ownerSession.id)).single.content,
        'CANARY_HIDDEN_CHAT_9b2c',
      );
      expect(
        (await memoryService.activeProfile()).single.directive,
        'CANARY_OWNER_MEMORY_4d1e',
      );
      final hiddenQuotes = await databaseService.getUserQuotes(
        excludeHiddenNotes: false,
      );
      expect(hiddenQuotes.single.content, 'CANARY_HIDDEN_NOTE_7f3a');
    });

    for (final failureMode in <String>['unavailable', 'platform_error']) {
      test('生物识别硬件 $failureMode 时阻止覆盖导入、本地合并导入与直接 restoreSections', () async {
        await settingsService.setEnableHiddenNotes(true);
        await settingsService.setRequireBiometricForHidden(true);
        biometricSupported = failureMode != 'unavailable';
        biometricPlatformError = failureMode == 'platform_error';

        final validBackup = await writeJsonBackup(
          'valid_$failureMode.json',
          <String, dynamic>{
            'version': '1.2.0',
            'notes': <String, dynamic>{
              'categories': <Object?>[],
              'quotes': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'incoming-note-1',
                  'content': 'INCOMING_NOTE',
                  'date': '2026-05-03T00:00:00.000Z',
                  'last_modified': '2026-05-03T00:00:00.000Z',
                  'is_deleted': 0,
                },
              ],
            },
          },
        );

        await expectLater(
          backupService.importData(validBackup.path, clearExisting: true),
          throwsStateError,
        );
        await expectLater(
          backupService.importData(
            validBackup.path,
            clearExisting: false,
            merge: true,
          ),
          throwsStateError,
        );
        await expectLater(
          backupService.importDataWithLWWMerge(validBackup.path),
          throwsStateError,
        );
        await expectLater(
          assistantSync.restoreSections(<String, dynamic>{
            'chat': <String, dynamic>{
              'format': 1,
              'sessions': <Object?>[],
              'messages': <Object?>[],
              'tombstones': <Object?>[],
            },
          }),
          throwsStateError,
        );

        final quotes = await databaseService.getUserQuotes(
          excludeHiddenNotes: false,
        );
        expect(quotes, isEmpty);
        expect(settingsService.requireBiometricForHidden, isTrue);
      });
    }

    test(
        '局域网同步（merge: true, sourceDevice: P2P同步）开启生物识别锁后无凭据且认证失败必须拦截，单次凭据消费后不可重放',
        () async {
      await databaseService.getOrCreateHiddenTag();
      await databaseService.addQuote(
        Quote(
          id: 'hidden_note_canary_1',
          content: 'CANARY_HIDDEN_ORIGINAL_1',
          date: '2026-05-01T00:00:00.000Z',
          lastModified: '2026-05-01T00:00:00.000Z',
          tagIds: <String>[DatabaseService.hiddenTagId],
        ),
      );
      await databaseService.addQuote(
        Quote(
          id: 'hidden_note_canary_2',
          content: 'CANARY_HIDDEN_ORIGINAL_2',
          date: '2026-05-01T00:00:00.000Z',
          lastModified: '2026-05-01T00:00:00.000Z',
          tagIds: <String>[DatabaseService.hiddenTagId],
        ),
      );
      final ownerSession = await chatService.createSession(
        sessionType: 'agent',
        title: 'Owner Agent Chat',
      );
      await chatService.addMessage(
        ownerSession.id,
        ChatMessage(
          id: 'owner-msg-1',
          content: 'OWNER_CHAT_CANARY',
          isUser: true,
          role: 'user',
          timestamp: DateTime.utc(2026, 5, 1, 1, 0),
        ),
      );
      await memoryService.rememberProfile(
        kind: AgentMemoryKind.preference,
        directive: 'OWNER_MEMORY_CANARY',
      );
      await settingsService.setEnableHiddenNotes(true);
      await settingsService.setRequireBiometricForHidden(true);

      final appDocDir = await getApplicationDocumentsDirectory();
      final injectedMediaFile = File(
        p.join(appDocDir.path, 'media', 'images', 'p2p_unauth_probe.png'),
      );
      addTearDown(() async {
        final mediaRoot = Directory(p.join(appDocDir.path, 'media'));
        if (await mediaRoot.exists()) {
          await mediaRoot.delete(recursive: true);
        }
      });

      final attackSyncZip = await writeZipBackup(
        'p2p_sync_attack.zip',
        <String, dynamic>{
          'version': '1.2.0',
          'notes': <String, dynamic>{
            'categories': <Object?>[],
            'quotes': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'hidden_note_canary_1',
                'content': 'TAMPERED_PUBLIC_CONTENT',
                'date': '2026-05-04T00:00:00.000Z',
                'last_modified': '2026-05-05T00:00:00.000Z',
                'tag_ids': <String>[],
                'is_deleted': 0,
              },
            ],
            'tombstones': <Map<String, Object?>>[
              <String, Object?>{
                'quote_id': 'hidden_note_canary_2',
                'deleted_at': '2026-05-05T00:00:00.000Z',
              },
            ],
          },
          'chat': <String, dynamic>{
            'format': 1,
            'sessions': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'attacker-session',
                'sessionType': 'agent',
                'title': 'Injected Chat',
                'createdAt': '2026-05-05T00:00:00.000Z',
                'updatedAt': '2026-05-05T00:00:00.000Z',
              },
            ],
            'messages': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'attacker-msg',
                'sessionId': 'attacker-session',
                'content': 'INJECTED_CHAT',
                'isUser': 1,
                'role': 'user',
                'timestamp': '2026-05-05T00:00:00.000Z',
              },
            ],
            'tombstones': <Object?>[],
          },
          'agent_memory': <String, dynamic>{
            'format': 1,
            'profile': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'attacker-mem-1',
                'kind': 'preference',
                'directive': 'INJECTED_MEMORY',
                'status': 'active',
                'created_at': '2026-05-05T00:00:00.000Z',
                'updated_at': '2026-05-05T00:00:00.000Z',
              },
            ],
          },
          'settings': <String, dynamic>{
            'app_settings': <String, dynamic>{
              'requireBiometricForHidden': false,
            },
          },
        },
        mediaEntries: <String, List<int>>{
          'media/images/p2p_unauth_probe.png': <int>[9, 8, 7, 6],
        },
      );

      // 1. 认证失败时：importData(merge: true, sourceDevice: 'P2P同步') 与 importDataWithLWWMerge 均抛出 BiometricAuthFailedError
      biometricAuthenticated = false;
      await expectLater(
        backupService.importData(
          attackSyncZip.path,
          clearExisting: false,
          merge: true,
          sourceDevice: 'P2P同步',
        ),
        throwsA(isA<BiometricAuthFailedError>()),
      );
      await expectLater(
        backupService.importDataWithLWWMerge(
          attackSyncZip.path,
          sourceDevice: 'P2P同步',
        ),
        throwsA(isA<BiometricAuthFailedError>()),
      );
      expect(authenticationCalls, 2);
      expect(await injectedMediaFile.exists(), isFalse);
      expect(settingsService.requireBiometricForHidden, isTrue);
      expect(
        await databaseService.getAllQuotes(excludeHiddenNotes: true),
        isEmpty,
      );
      final allQuotes = await databaseService.getUserQuotes(
        excludeHiddenNotes: false,
      );
      final canary1 = allQuotes.singleWhere(
        (q) => q.id == 'hidden_note_canary_1',
      );
      final canary2 = allQuotes.singleWhere(
        (q) => q.id == 'hidden_note_canary_2',
      );
      expect(canary1.content, 'CANARY_HIDDEN_ORIGINAL_1');
      expect(canary1.tagIds, contains(DatabaseService.hiddenTagId));
      expect(canary2.content, 'CANARY_HIDDEN_ORIGINAL_2');
      expect(await chatService.getMessages('attacker-session'), isEmpty);
      expect(
        (await memoryService.activeProfile()).map((e) => e.directive).toList(),
        <String>['OWNER_MEMORY_CANARY'],
      );

      // 2. 传入有效单次 authToken 时允许合并且不重复弹窗；重放同一已消费凭据时重新触发认证并在失败时拒绝
      biometricAuthenticated = true;
      final singleUseToken = await BiometricService().authenticateWithToken(
        localizedReason: 'P2P sync test',
      );
      expect(singleUseToken, isNotNull);
      expect(authenticationCalls, 3);

      final safeSyncPackage = await writeJsonBackup(
        'p2p_sync_safe.json',
        <String, dynamic>{
          'version': '1.2.0',
          'notes': <String, dynamic>{
            'categories': <Object?>[],
            'quotes': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'p2p-note-1',
                'content': 'P2P_SYNCED_NOTE',
                'date': '2026-05-04T00:00:00.000Z',
                'last_modified': '2026-05-04T00:00:00.000Z',
                'is_deleted': 0,
              },
            ],
          },
        },
      );

      final report = await backupService.importData(
        safeSyncPackage.path,
        clearExisting: false,
        merge: true,
        sourceDevice: 'P2P同步',
        authToken: singleUseToken,
      );
      expect(authenticationCalls, 3);
      expect(report?.hasErrors, isFalse);
      expect(settingsService.requireBiometricForHidden, isTrue);
      final mergedQuotes = await databaseService.getUserQuotes(
        excludeHiddenNotes: false,
      );
      expect(mergedQuotes.any((q) => q.id == 'p2p-note-1'), isTrue);

      // 重放同一已消费凭据且 local_auth 返回 false，必须再次弹窗并抛出 BiometricAuthFailedError
      biometricAuthenticated = false;
      await expectLater(
        backupService.importData(
          safeSyncPackage.path,
          clearExisting: false,
          merge: true,
          sourceDevice: 'P2P同步',
          authToken: singleUseToken,
        ),
        throwsA(isA<BiometricAuthFailedError>()),
      );
      expect(authenticationCalls, 4);
    });

    test(
        '本机未开启生物识别锁但 LWW 导入 ZIP 包开启 requireBiometricForHidden 时，认证失败抛 BiometricAuthFailedError 且不解压媒体也不写入三库',
        () async {
      await settingsService.setEnableHiddenNotes(false);
      await settingsService.setRequireBiometricForHidden(false);
      biometricAuthenticated = false;

      final appDocDir = await getApplicationDocumentsDirectory();
      final incomingMedia = File(
        p.join(appDocDir.path, 'media', 'images', 'locked_zip_probe.png'),
      );
      addTearDown(() async {
        final mediaRoot = Directory(p.join(appDocDir.path, 'media'));
        if (await mediaRoot.exists()) {
          await mediaRoot.delete(recursive: true);
        }
      });

      final lockedSyncZip = await writeZipBackup(
        'locked_p2p_sync.zip',
        <String, dynamic>{
          'version': '1.2.0',
          'notes': <String, dynamic>{
            'categories': <Object?>[],
            'quotes': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'locked-incoming-note',
                'content': 'SHOULD_NOT_BE_IMPORTED',
                'date': '2026-05-05T00:00:00.000Z',
                'last_modified': '2026-05-05T00:00:00.000Z',
                'is_deleted': 0,
              },
            ],
          },
          'settings': <String, dynamic>{
            'app_settings': <String, dynamic>{
              'requireBiometricForHidden': true,
            },
          },
        },
        mediaEntries: <String, List<int>>{
          'media/images/locked_zip_probe.png': <int>[4, 3, 2, 1],
        },
      );

      await expectLater(
        backupService.importDataWithLWWMerge(
          lockedSyncZip.path,
          sourceDevice: 'P2P同步',
        ),
        throwsA(isA<BiometricAuthFailedError>()),
      );
      expect(authenticationCalls, 1);
      expect(await incomingMedia.exists(), isFalse);
      expect(
        await databaseService.getUserQuotes(excludeHiddenNotes: false),
        isEmpty,
      );
    });

    test('AssistantDataSyncService.restoreSections 单次凭据不可重放，正常覆盖还原仅弹窗一次',
        () async {
      await settingsService.setEnableHiddenNotes(true);
      await settingsService.setRequireBiometricForHidden(true);

      final ownerSession = await chatService.createSession(
        sessionType: 'agent',
        title: 'Owner Session',
      );
      await chatService.addMessage(
        ownerSession.id,
        ChatMessage(
          id: 'm1',
          content: 'Original message',
          isUser: true,
          role: 'user',
          timestamp: DateTime.utc(2026, 5, 1),
        ),
      );
      await memoryService.rememberProfile(
        kind: AgentMemoryKind.preference,
        directive: 'Original memory',
      );

      // 1. 直接无凭据调用 restoreSections 且认证失败 -> 拦截且保留原库
      biometricAuthenticated = false;
      await expectLater(
        assistantSync.restoreSections(<String, dynamic>{
          'chat': <String, dynamic>{
            'format': 1,
            'sessions': <Object?>[],
            'messages': <Object?>[],
            'tombstones': <Object?>[],
          },
          'agent_memory': <String, dynamic>{
            'format': 1,
            'profile': <Object?>[],
          },
        }),
        throwsStateError,
      );
      expect(authenticationCalls, 1);
      expect(await chatService.getMessages(ownerSession.id), hasLength(1));
      expect(await memoryService.activeProfile(), hasLength(1));

      // 2. authenticateWithToken 签发的单次凭据消费一次后失效，第二次重放必须重新触发认证
      biometricAuthenticated = true;
      final singleUseToken = await BiometricService().authenticateWithToken(
        localizedReason: 'Test single-use token',
      );
      expect(singleUseToken, isNotNull);
      expect(authenticationCalls, 2);

      await assistantSync.restoreSections(
        <String, dynamic>{
          'chat': <String, dynamic>{
            'format': 1,
            'sessions': <Object?>[],
            'messages': <Object?>[],
            'tombstones': <Object?>[],
          },
        },
        authToken: singleUseToken,
      );
      // 首次使用有效 token 不重复弹窗
      expect(authenticationCalls, 2);

      // 将认证切换为拒绝后重放同一 token，必须重新触发认证并失败
      biometricAuthenticated = false;
      await expectLater(
        assistantSync.restoreSections(
          <String, dynamic>{
            'agent_memory': <String, dynamic>{
              'format': 1,
              'profile': <Object?>[],
            },
          },
          authToken: singleUseToken,
        ),
        throwsStateError,
      );
      expect(authenticationCalls, 3);
      expect(await memoryService.activeProfile(), hasLength(1));

      // 3. 经 BackupService.importData 完整覆盖恢复时，BackupService 与 restoreSections 共享单次凭据，全程仅弹窗一次
      biometricAuthenticated = true;
      authenticationCalls = 0;
      final fullBackup = await writeZipBackup(
        'full_valid_restore.zip',
        <String, dynamic>{
          'version': '1.2.0',
          'notes': <String, dynamic>{
            'categories': <Object?>[],
            'quotes': <Object?>[],
          },
          'chat': <String, dynamic>{
            'format': 1,
            'sessions': <Object?>[],
            'messages': <Object?>[],
            'tombstones': <Object?>[],
          },
          'agent_memory': <String, dynamic>{
            'format': 1,
            'profile': <Object?>[],
            'facts': <Object?>[],
            'recent_slices': <Object?>[],
            'tombstones': <Object?>[],
          },
        },
      );

      await backupService.importData(fullBackup.path, clearExisting: true);
      expect(authenticationCalls, 1);
      expect(await memoryService.activeProfile(), isEmpty);
    });
  });

  group('SettingsService.restoreAllSettingsFromBackup 防降级与跨设备防锁死', () {
    test(
        '本机已开启 requireBiometricForHidden 且硬件可用时，导入携带 false 或旧版无助手键备份仍保持开启并保留原有对话记忆',
        () async {
      final session = await chatService.createSession(
        sessionType: 'agent',
        title: 'Legacy Protected Chat',
      );
      await chatService.addMessage(
        session.id,
        ChatMessage(
          id: 'legacy-msg-1',
          content: 'LEGACY_PROTECTED_MSG',
          isUser: true,
          role: 'user',
          timestamp: DateTime.utc(2026, 5, 5),
        ),
      );
      await memoryService.rememberProfile(
        kind: AgentMemoryKind.preference,
        directive: 'LEGACY_PROTECTED_MEMORY',
      );

      await settingsService.setEnableHiddenNotes(true);
      await settingsService.setRequireBiometricForHidden(true);
      biometricAuthenticated = true;

      // 导入不含 chat / agent_memory 且 requireBiometricForHidden 为 false 的旧版合法备份包
      final legacyBackup = await writeZipBackup(
        'legacy_downgrade_attempt.zip',
        <String, dynamic>{
          'version': '1.2.0',
          'notes': <String, dynamic>{
            'categories': <Object?>[],
            'quotes': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'legacy-restored-1',
                'content': 'Restored legacy note',
                'date': '2026-05-05T00:00:00.000Z',
                'last_modified': '2026-05-05T00:00:00.000Z',
                'is_deleted': 0,
              },
            ],
          },
          'settings': <String, dynamic>{
            'app_settings': <String, dynamic>{
              'defaultAuthor': 'RestoredAuthor',
              'enableHiddenNotes': true,
              'requireBiometricForHidden': false,
            },
          },
        },
      );

      await backupService.importData(legacyBackup.path, clearExisting: true);

      // 其他应用设置正常恢复，但本地生物识别锁保持开启，遗留对话与记忆继续受锁保护
      expect(authenticationCalls, 1);
      expect(settingsService.defaultAuthor, 'RestoredAuthor');
      expect(settingsService.requireBiometricForHidden, isTrue);
      expect(
        (await chatService.getMessages(session.id)).single.content,
        'LEGACY_PROTECTED_MSG',
      );
      expect(
        (await memoryService.activeProfile()).single.directive,
        'LEGACY_PROTECTED_MEMORY',
      );

      // 再次导出仍需通过新一轮生物识别认证
      biometricAuthenticated = false;
      await expectLater(
        backupService.exportAllData(includeMediaFiles: false),
        throwsStateError,
      );
    });

    test('跨设备恢复到无生物识别硬件或未录入生物识别的设备时，自动将 requireBiometricForHidden 归零防止锁死',
        () async {
      // 目标设备初始未开启生物识别锁，且硬件不支持生物识别（例如无生物识别桌面端）
      await settingsService.setRequireBiometricForHidden(false);
      biometricSupported = false;
      biometricEnrolled = false;

      await settingsService.restoreAllSettingsFromBackup(<String, dynamic>{
        'app_settings': <String, dynamic>{
          'enableHiddenNotes': true,
          'requireBiometricForHidden': true,
          'defaultAuthor': 'MobileBackupAuthor',
        },
      });

      expect(settingsService.defaultAuthor, 'MobileBackupAuthor');
      expect(settingsService.enableHiddenNotes, isTrue);
      expect(settingsService.requireBiometricForHidden, isFalse);
    });

    test('跨设备恢复到支持且已录入生物识别的新设备时，正常恢复备份中的 requireBiometricForHidden: true',
        () async {
      await settingsService.setRequireBiometricForHidden(false);
      biometricSupported = true;
      biometricEnrolled = true;

      await settingsService.restoreAllSettingsFromBackup(<String, dynamic>{
        'app_settings': <String, dynamic>{
          'enableHiddenNotes': true,
          'requireBiometricForHidden': true,
        },
      });

      expect(settingsService.requireBiometricForHidden, isTrue);
    });

    test(
        'local=false -> backup=true（硬件可用）时在任何破坏性写入前仅弹窗一次：拒绝时零半还原残留，通过时单次弹窗完整恢复',
        () async {
      // 布置本地恢复前初始状态：生物识别锁关闭，存在本地笔记、媒体、设置、对话与记忆
      await settingsService.setDefaultAuthor('LocalOriginalAuthor');
      await settingsService.setEnableHiddenNotes(false);
      await settingsService.setRequireBiometricForHidden(false);

      await databaseService.addQuote(
        Quote(
          id: 'local-pre-note-1',
          content: 'LOCAL_PRE_RESTORE_NOTE',
          date: '2026-05-06T00:00:00.000Z',
        ),
      );
      final localSession = await chatService.createSession(
        sessionType: 'agent',
        title: 'Local Pre-Restore Chat',
      );
      await chatService.addMessage(
        localSession.id,
        ChatMessage(
          id: 'local-pre-msg-1',
          content: 'LOCAL_PRE_RESTORE_CHAT',
          isUser: true,
          role: 'user',
          timestamp: DateTime.utc(2026, 5, 6, 1),
        ),
      );
      await memoryService.rememberProfile(
        kind: AgentMemoryKind.preference,
        directive: 'LOCAL_PRE_RESTORE_MEMORY',
      );

      final appDocDir = await getApplicationDocumentsDirectory();
      final mediaImagesDir = await Directory(
        p.join(appDocDir.path, 'media', 'images'),
      ).create(recursive: true);
      addTearDown(() async {
        final mediaRoot = Directory(p.join(appDocDir.path, 'media'));
        if (await mediaRoot.exists()) {
          await mediaRoot.delete(recursive: true);
        }
      });
      final localMedia = File(p.join(mediaImagesDir.path, 'local_keep.png'));
      await localMedia.writeAsBytes(const <int>[1, 2, 3, 4]);

      final incomingPayload = <String, dynamic>{
        'version': '1.2.0',
        'notes': <String, dynamic>{
          'categories': <Object?>[],
          'quotes': <Map<String, Object?>>[
            <String, Object?>{
              'id': 'incoming-protected-1',
              'content': 'INCOMING_RESTORED_NOTE',
              'date': '2026-05-07T00:00:00.000Z',
              'last_modified': '2026-05-07T00:00:00.000Z',
              'is_deleted': 0,
            },
          ],
        },
        'ai_analysis': <Map<String, Object?>>[
          <String, Object?>{'id': 'analysis-1'},
        ],
        'settings': <String, dynamic>{
          'app_settings': <String, dynamic>{
            'defaultAuthor': 'IncomingBackupAuthor',
            'enableHiddenNotes': true,
            'requireBiometricForHidden': true,
          },
        },
        'chat': <String, dynamic>{
          'format': 1,
          'sessions': <Map<String, Object?>>[
            <String, Object?>{
              'id': 'incoming-sess-1',
              'session_type': 'agent',
              'title': 'Incoming Session',
              'created_at': '2026-05-07T00:00:00.000Z',
              'last_active_at': '2026-05-07T00:00:00.000Z',
              'updated_at': '2026-05-07T00:00:00.000Z',
            },
          ],
          'messages': <Map<String, Object?>>[
            <String, Object?>{
              'id': 'incoming-msg-1',
              'session_id': 'incoming-sess-1',
              'role': 'user',
              'content': 'INCOMING_RESTORED_CHAT',
              'created_at': '2026-05-07T00:00:00.000Z',
              'updated_at': '2026-05-07T00:00:00.000Z',
            },
          ],
          'tombstones': <Object?>[],
        },
        'agent_memory': <String, dynamic>{
          'format': 1,
          'profile': <Map<String, Object?>>[
            <String, Object?>{
              'id': 'incoming-prof-1',
              'kind': 'preference',
              'directive': 'INCOMING_RESTORED_MEMORY',
              'observed_at': '2026-05-07T00:00:00.000Z',
              'updated_at': '2026-05-07T00:00:00.000Z',
              'status': 'active',
            },
          ],
          'facts': <Object?>[],
          'recent_slices': <Object?>[],
          'tombstones': <Object?>[],
        },
      };

      final incomingZip = await writeZipBackup(
        'local_false_backup_true.zip',
        incomingPayload,
        mediaEntries: const <String, List<int>>{
          'media/images/local_keep.png': <int>[9, 9, 9, 9],
          'media/images/incoming_new.png': <int>[8, 8, 8, 8],
        },
      );
      final incomingJson = await writeJsonBackup(
        'local_false_backup_true.json',
        incomingPayload,
      );

      Future<void> expectZeroPreWriteMutations() async {
        final currentQuotes = await databaseService.getUserQuotes(
          excludeHiddenNotes: false,
        );
        expect(currentQuotes.map((q) => q.id), <String>['local-pre-note-1']);
        expect(currentQuotes.single.content, 'LOCAL_PRE_RESTORE_NOTE');
        expect(aiAnalysisDb.deleteAllCalls, 0);
        expect(aiAnalysisDb.importCalls, 0);
        expect(settingsService.defaultAuthor, 'LocalOriginalAuthor');
        expect(settingsService.enableHiddenNotes, isFalse);
        expect(settingsService.requireBiometricForHidden, isFalse);
        expect(await localMedia.readAsBytes(), const <int>[1, 2, 3, 4]);
        expect(
          await File(p.join(mediaImagesDir.path, 'incoming_new.png')).exists(),
          isFalse,
        );
        expect(await chatService.getMessages('incoming-sess-1'), isEmpty);
        expect(
          (await chatService.getMessages(localSession.id)).single.content,
          'LOCAL_PRE_RESTORE_CHAT',
        );
        expect(
          (await memoryService.activeProfile()).single.directive,
          'LOCAL_PRE_RESTORE_MEMORY',
        );
      }

      // 在 authenticate 回调触发的瞬间断言：尚未发生任何破坏性写入或媒体解压
      var promptVerifiedBeforeWrites = 0;
      onAuthenticateHook = () async {
        promptVerifiedBeforeWrites++;
        await expectZeroPreWriteMutations();
      };

      // 1. 认证取消/拒绝（ZIP 与 JSON）：均严格在写入前弹窗 1 次，且拒绝后完全零半还原状态
      biometricSupported = true;
      biometricEnrolled = true;
      biometricAuthenticated = false;

      await expectLater(
        backupService.importData(incomingZip.path, clearExisting: true),
        throwsA(isA<BiometricAuthFailedError>()),
      );
      expect(authenticationCalls, 1);
      expect(promptVerifiedBeforeWrites, 1);
      await expectZeroPreWriteMutations();

      await expectLater(
        backupService.importData(incomingJson.path, clearExisting: true),
        throwsA(isA<BiometricAuthFailedError>()),
      );
      expect(authenticationCalls, 2);
      expect(promptVerifiedBeforeWrites, 2);
      await expectZeroPreWriteMutations();

      // 2. 认证通过：同样在写入前弹窗且全程仅弹窗 1 次（restoreSections 消费单次凭据不二次弹窗），全部状态完整落盘
      biometricAuthenticated = true;
      authenticationCalls = 0;
      promptVerifiedBeforeWrites = 0;

      await backupService.importData(incomingZip.path, clearExisting: true);
      expect(authenticationCalls, 1);
      expect(promptVerifiedBeforeWrites, 1);

      final restoredQuotes = await databaseService.getUserQuotes(
        excludeHiddenNotes: false,
      );
      expect(restoredQuotes.map((q) => q.id), <String>['incoming-protected-1']);
      expect(aiAnalysisDb.deleteAllCalls, 1);
      expect(aiAnalysisDb.importCalls, 1);
      expect(settingsService.defaultAuthor, 'IncomingBackupAuthor');
      expect(settingsService.enableHiddenNotes, isTrue);
      expect(settingsService.requireBiometricForHidden, isTrue);
      expect(await localMedia.readAsBytes(), const <int>[9, 9, 9, 9]);
      expect(
        await File(p.join(mediaImagesDir.path, 'incoming_new.png'))
            .readAsBytes(),
        const <int>[8, 8, 8, 8],
      );
      expect(
        (await chatService.getMessages('incoming-sess-1')).single.content,
        'INCOMING_RESTORED_CHAT',
      );
      expect(
        (await memoryService.activeProfile()).single.directive,
        'INCOMING_RESTORED_MEMORY',
      );
    });

    test(
        'local=false -> backup=true（无生物识别硬件设备）经 importData 全量恢复时不弹窗、自动归零防锁死且完整恢复',
        () async {
      await settingsService.setRequireBiometricForHidden(false);
      biometricSupported = false;
      biometricEnrolled = false;
      biometricAuthenticated = false;

      final mobileBackup = await writeZipBackup(
        'mobile_backup_to_desktop.zip',
        <String, dynamic>{
          'version': '1.2.0',
          'notes': <String, dynamic>{
            'categories': <Object?>[],
            'quotes': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'mobile-note-1',
                'content': 'MOBILE_NOTE',
                'date': '2026-05-08T00:00:00.000Z',
                'last_modified': '2026-05-08T00:00:00.000Z',
                'is_deleted': 0,
              },
            ],
          },
          'settings': <String, dynamic>{
            'app_settings': <String, dynamic>{
              'defaultAuthor': 'MobileAuthor',
              'enableHiddenNotes': true,
              'requireBiometricForHidden': true,
            },
          },
          'chat': <String, dynamic>{
            'format': 1,
            'sessions': <Object?>[],
            'messages': <Object?>[],
            'tombstones': <Object?>[],
          },
        },
      );

      await backupService.importData(mobileBackup.path, clearExisting: true);

      expect(authenticationCalls, 0);
      expect(settingsService.defaultAuthor, 'MobileAuthor');
      expect(settingsService.enableHiddenNotes, isTrue);
      expect(settingsService.requireBiometricForHidden, isFalse);
      final restoredQuotes = await databaseService.getUserQuotes(
        excludeHiddenNotes: false,
      );
      expect(restoredQuotes.map((q) => q.id), <String>['mobile-note-1']);
    });
  });

  group('覆盖还原前置 notes 容器结构校验', () {
    test(
        '构造空 "notes": {}、缺少笔记段或字段非列表的 JSON/ZIP 覆盖备份包均抛出 FormatException 且零修改原数据',
        () async {
      await databaseService.addQuote(
        Quote(
          id: 'protected-note-1',
          content: 'PROTECTED_NOTE_CONTENT',
          date: '2026-05-06T00:00:00.000Z',
        ),
      );
      await settingsService.setDefaultAuthor('OriginalAuthor');
      final session = await chatService.createSession(
        sessionType: 'agent',
        title: 'Original Chat',
      );
      await chatService.addMessage(
        session.id,
        ChatMessage(
          id: 'orig-m1',
          content: 'ORIGINAL_CHAT_MSG',
          isUser: true,
          role: 'user',
          timestamp: DateTime.utc(2026, 5, 6),
        ),
      );
      await memoryService.rememberProfile(
        kind: AgentMemoryKind.preference,
        directive: 'ORIGINAL_MEMORY_DIRECTIVE',
      );

      final appDocDir = await getApplicationDocumentsDirectory();
      final mediaImagesDir = await Directory(
        p.join(appDocDir.path, 'media', 'images'),
      ).create(recursive: true);
      addTearDown(() async {
        final mediaRoot = Directory(p.join(appDocDir.path, 'media'));
        if (await mediaRoot.exists()) {
          await mediaRoot.delete(recursive: true);
        }
      });
      final keepMedia = File(p.join(mediaImagesDir.path, 'keep.png'));
      await keepMedia.writeAsBytes(const <int>[5, 6, 7, 8]);

      final invalidPayloads = <String, Map<String, dynamic>>{
        'empty_notes_map': <String, dynamic>{
          'version': '1.2.0',
          'notes': <String, dynamic>{},
          'settings': <String, dynamic>{
            'app_settings': <String, dynamic>{'defaultAuthor': 'Tampered'},
          },
          'chat': <String, dynamic>{
            'format': 1,
            'sessions': <Object?>[],
            'messages': <Object?>[],
            'tombstones': <Object?>[],
          },
        },
        'missing_notes_section': <String, dynamic>{
          'version': '1.2.0',
          'settings': <String, dynamic>{
            'app_settings': <String, dynamic>{'defaultAuthor': 'Tampered'},
          },
        },
        'non_map_notes': <String, dynamic>{
          'version': '1.2.0',
          'notes': <Object?>['not', 'a', 'map'],
        },
        'non_list_quotes': <String, dynamic>{
          'version': '1.2.0',
          'notes': <String, dynamic>{
            'quotes': <String, Object?>{'invalid': true},
          },
        },
        'non_list_categories': <String, dynamic>{
          'version': '1.2.0',
          'notes': <String, dynamic>{
            'categories': 'not_a_list',
            'quotes': <Object?>[],
          },
        },
      };

      for (final entry in invalidPayloads.entries) {
        final badJson = await writeJsonBackup(
          '${entry.key}.json',
          entry.value,
        );
        await expectLater(
          backupService.importData(badJson.path, clearExisting: true),
          throwsFormatException,
          reason: 'JSON ${entry.key} should throw FormatException',
        );

        final badZip = await writeZipBackup(
          '${entry.key}.zip',
          entry.value,
          mediaEntries: const <String, List<int>>{
            'media/images/keep.png': <int>[0, 0, 0, 0],
            'media/images/injected.png': <int>[9, 9, 9, 9],
          },
        );
        await expectLater(
          backupService.importData(badZip.path, clearExisting: true),
          throwsFormatException,
          reason: 'ZIP ${entry.key} should throw FormatException',
        );

        // 每次拒绝后验证原库笔记、媒体、AI 分析、设置、对话与记忆均未被篡改
        final quotes = await databaseService.getUserQuotes(
          excludeHiddenNotes: false,
        );
        expect(quotes.single.id, 'protected-note-1');
        expect(settingsService.defaultAuthor, 'OriginalAuthor');
        expect(aiAnalysisDb.deleteAllCalls, 0);
        expect(await keepMedia.readAsBytes(), const <int>[5, 6, 7, 8]);
        expect(
          await File(p.join(mediaImagesDir.path, 'injected.png')).exists(),
          isFalse,
        );
        expect(
          (await chatService.getMessages(session.id)).single.content,
          'ORIGINAL_CHAT_MSG',
        );
        expect(
          (await memoryService.activeProfile()).single.directive,
          'ORIGINAL_MEMORY_DIRECTIVE',
        );
      }
    });

    test('合法的零条笔记备份包（含空列表 quotes: [] 与 categories: []）通过认证后正常全量清空还原', () async {
      await databaseService.addQuote(
        Quote(
          id: 'to-be-cleared-1',
          content: 'OLD_NOTE',
          date: '2026-05-06T00:00:00.000Z',
        ),
      );
      await settingsService.setEnableHiddenNotes(true);
      await settingsService.setRequireBiometricForHidden(true);
      biometricAuthenticated = true;

      final validEmptyBackup = await writeZipBackup(
        'valid_zero_notes.zip',
        <String, dynamic>{
          'version': '1.2.0',
          'notes': <String, dynamic>{
            'categories': <Object?>[],
            'quotes': <Object?>[],
          },
        },
      );

      await backupService.importData(
        validEmptyBackup.path,
        clearExisting: true,
      );

      final quotes = await databaseService.getUserQuotes(
        excludeHiddenNotes: false,
      );
      expect(quotes, isEmpty);
      expect(aiAnalysisDb.deleteAllCalls, 1);
      expect(authenticationCalls, 1);
    });
  });
}
