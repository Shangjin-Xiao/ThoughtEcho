import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/services/ai_analysis_database_service.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/backup_service.dart';
import 'package:thoughtecho/services/biometric_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/localsend/localsend_server.dart';
import 'package:thoughtecho/services/note_sync_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/streaming_backup_processor.dart';
import 'package:thoughtecho/services/sync_change_log_service.dart';

import '../../test_harness.dart';

class _DirectHttpOverrides extends HttpOverrides {}

class _TempPathProvider extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _TempPathProvider(this._dir);
  final Directory _dir;

  @override
  Future<String?> getApplicationDocumentsPath() async => _dir.path;

  @override
  Future<String?> getApplicationSupportPath() async => _dir.path;

  @override
  Future<String?> getTemporaryPath() async => _dir.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late Database db;
  late SettingsService settingsService;
  late AIAnalysisDatabaseService aiAnalysisDb;
  late BackupService backupService;

  setUp(() async {
    await TestHarness.initialize();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await AppPreferencesService().init();
    await AppPreferencesService().clear();

    tempDir = await Directory.systemTemp.createTemp('localsend_inc_test_');
    PathProviderPlatform.instance = _TempPathProvider(tempDir);

    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    settingsService = SettingsService(await SharedPreferences.getInstance());

    db = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    await DatabaseSchemaManager().createTables(db);
    DatabaseService.setTestDatabase(db);
    final dbService = DatabaseService();
    await dbService.init();

    aiAnalysisDb = AIAnalysisDatabaseService();
    backupService = BackupService(
      databaseService: dbService,
      aiAnalysisDbService: aiAnalysisDb,
      settingsService: settingsService,
    );
  });

  tearDown(() async {
    DatabaseService.clearTestDatabase();
    await db.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('Stage D LocalSend 水位协商、多分片基线传输与单次生物识别闸门测试', () {
    test('negotiateCommonWatermarks 正确处理首次配对、正常增量协商与换机/清库回退', () {
      // 1) 首次配对无历史水位 -> 返回 null 触发基线同步
      expect(
        NoteSyncService.negotiateCommonWatermarks(
          localSavedForPeer: null,
          peerReported: const ThreeDomainWatermarks(notesSeq: 5, chatSeq: 2),
        ),
        isNull,
      );

      // 2) 正常协商取双方各域最小值
      const localSaved =
          ThreeDomainWatermarks(notesSeq: 10, chatSeq: 6, memorySeq: 3);
      const peerReported =
          ThreeDomainWatermarks(notesSeq: 12, chatSeq: 4, memorySeq: 5);
      final common = NoteSyncService.negotiateCommonWatermarks(
        localSavedForPeer: localSaved,
        peerReported: peerReported,
      );
      expect(common, isNotNull);
      expect(common!.notesSeq, 10);
      expect(common.chatSeq, 4);
      expect(common.memorySeq, 3);

      // 3) 对端清空或重装导致全部水位归零而本机曾同步过 -> 回退基线同步
      final resetFallback = NoteSyncService.negotiateCommonWatermarks(
        localSavedForPeer: localSaved,
        peerReported: const ThreeDomainWatermarks(),
      );
      expect(resetFallback, isNull);
    });

    test('/sync-intent 握手响应携带 supportsShardedSync 与 peerWatermarks', () async {
      final server = LocalSendServer();
      await server.start(
        port: 0,
        bindAddress: InternetAddress.loopbackIPv4,
        onApprovalNeeded: (_, __, ___) async => true,
        onSyncWatermarksRequested: (_) async =>
            const ThreeDomainWatermarks(notesSeq: 42, chatSeq: 7, memorySeq: 3)
                .toJson(),
      );
      addTearDown(server.stop);

      final body = await HttpOverrides.runWithHttpOverrides(() async {
        final client = HttpClient();
        try {
          final req = await client.postUrl(
            Uri.parse(
              'http://127.0.0.1:${server.port}/api/thoughtecho/v1/sync-intent',
            ),
          );
          req.headers.contentType = ContentType.json;
          req.write(
            jsonEncode({
              'fingerprint': 'sender-fp-001',
              'alias': 'SenderDevice',
              'includeMedia': false,
            }),
          );
          final resp = await req.close();
          expect(resp.statusCode, 200);
          return jsonDecode(await resp.transform(utf8.decoder).join())
              as Map<String, dynamic>;
        } finally {
          client.close();
        }
      }, _DirectHttpOverrides());
      expect(body['approved'], isTrue);
      expect(body['supportsShardedSync'], isTrue);
      final peerWm = ThreeDomainWatermarks.fromJson(
        body['peerWatermarks'] as Map<String, dynamic>,
      );
      expect(peerWm.notesSeq, 42);
      expect(peerWm.chatSeq, 7);
      expect(peerWm.memorySeq, 3);
    });

    test('多条目分片基线 ZIP（总未压缩 > 32 MiB）单次生物识别令牌即可完成全部 LWW 合入', () async {
      // 模拟 local_auth 通道通过生物识别，签发真实的单次 BiometricAuthToken
      const localAuthChannel = MethodChannel('plugins.flutter.io/local_auth');
      var authCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(localAuthChannel, (call) async {
        if (call.method == 'authenticate') {
          authCalls++;
          return true;
        }
        if (call.method == 'isDeviceSupported' ||
            call.method == 'canCheckBiometrics') {
          return true;
        }
        if (call.method == 'getAvailableBiometrics') {
          return <String>['fingerprint'];
        }
        return false;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(localAuthChannel, null);
      });

      final archive = Archive();
      final shardEntries = <Map<String, dynamic>>[];
      final largePad = 'B' * 700 * 1024; // 700 KiB 单条，5 片 * 10 条 = ~35 MiB
      var totalUncompressed = 0;

      for (var s = 0; s < 5; s++) {
        final quotes = <Map<String, dynamic>>[];
        for (var i = 0; i < 10; i++) {
          quotes.add({
            'id': 'ls-s$s-q$i',
            'content': 'LocalSend Shard $s Note $i $largePad',
            'date': '2026-01-01T00:00:00Z',
            'last_modified': '2026-01-02T00:00:00Z',
            'is_deleted': 0,
          });
        }
        final shardPayload = <String, dynamic>{
          'categories': <Map<String, dynamic>>[],
          'quotes': quotes,
        };
        final jsonBytes = utf8.encode(jsonEncode(shardPayload));
        totalUncompressed += jsonBytes.length;
        final entryName = 'backup_shard_$s.json';
        archive.addFile(ArchiveFile(entryName, jsonBytes.length, jsonBytes));
        shardEntries.add({'domain': 'notes', 'entry': entryName});
      }
      expect(totalUncompressed, greaterThan(32 * 1024 * 1024));

      final manifestBytes = utf8.encode(
        jsonEncode({
          'format_version': 2,
          'mode': 'sharded_baseline',
          'shards': shardEntries,
        }),
      );
      archive.addFile(
        ArchiveFile(
            'backup_manifest.json', manifestBytes.length, manifestBytes),
      );

      final zipPath = p.join(tempDir.path, 'sharded_baseline.zip');
      await File(zipPath)
          .writeAsBytes(ZipEncoder().encode(archive), flush: true);

      // 验证 StreamingBackupProcessor 识别多条目分片包
      expect(await StreamingBackupProcessor.isShardedZip(zipPath), isTrue);

      // 签发单次生物识别令牌，验证多条目分片导入仅消费 1 次即可合入全部 50 条笔记
      await settingsService.setRequireBiometricForHidden(true);
      final token = await BiometricService().authenticateWithToken(
        localizedReason: '测试单次生物识别令牌',
      );
      expect(token, isNotNull);
      expect(authCalls, 1);

      final report = await backupService.importData(
        zipPath,
        clearExisting: false,
        merge: true,
        authToken: token,
      );

      expect(report, isNotNull);
      expect(report!.insertedQuotes, 50);
      // 确认仅触发了 1 次生物识别，且令牌已被消费（再次 consume 返回 false）
      expect(authCalls, 1);
      expect(token!.consume(), isFalse);

      final countRows = await db.rawQuery('SELECT COUNT(*) AS c FROM quotes');
      expect((countRows.first['c'] as num).toInt(), 50);
    });

    test('exportIncrementalOrShardedSyncPackage 仅导出水位之后的增量笔记并可无损 LWW 导入',
        () async {
      await db.insert('quotes', {
        'id': 'q-old',
        'content': 'Old untouched note',
        'date': '2026-01-01T00:00:00Z',
        'last_modified': '2026-01-01T00:00:00Z',
        'is_deleted': 0,
      });
      final wmBefore = await backupService.readCurrentThreeDomainWatermarks();
      expect(wmBefore.notesSeq, greaterThan(0));

      // 仅新增 1 条增量笔记
      await db.insert('quotes', {
        'id': 'q-delta-only',
        'content': 'Fresh incremental note',
        'date': '2026-01-05T00:00:00Z',
        'last_modified': '2026-01-05T00:00:00Z',
        'is_deleted': 0,
      });

      final exported =
          await backupService.exportIncrementalOrShardedSyncPackage(
        includeMediaFiles: false,
        sinceWatermarks: wmBefore,
        supportsShardedSync: true,
      );
      expect(exported.isDelta, isTrue);
      expect(exported.watermarks.notesSeq, greaterThan(wmBefore.notesSeq));

      // 验证增量包内只包含 q-delta-only，不包含未变更的 q-old
      final archive = ZipDecoder().decodeBytes(
        await File(exported.filePath).readAsBytes(),
      );
      final jsonFiles = archive.files
          .where(
            (f) =>
                f.name == 'backup_data.json' ||
                f.name.startsWith('backup_shard_'),
          )
          .toList();
      expect(jsonFiles, isNotEmpty);
      final exportedIds = <String>[];
      for (final f in jsonFiles) {
        final decoded = jsonDecode(utf8.decode(f.content as List<int>))
            as Map<String, dynamic>;
        final data = decoded['notes'] is Map<String, dynamic>
            ? decoded['notes'] as Map<String, dynamic>
            : decoded;
        for (final q in (data['quotes'] as List? ?? const [])) {
          exportedIds.add((q as Map)['id'] as String);
        }
      }
      expect(exportedIds, equals(['q-delta-only']));
    });
  });
}
