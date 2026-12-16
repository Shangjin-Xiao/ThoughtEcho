import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:thoughtecho/models/quote_model.dart';
import 'package:thoughtecho/services/ai_analysis_database_service.dart';
import 'package:thoughtecho/services/backup_service.dart';
import 'package:thoughtecho/services/database_backup_service.dart';
import 'package:thoughtecho/services/database_schema_manager.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/unified_log_service.dart';
import 'package:thoughtecho/utils/app_logger.dart';

class _RecordingLogService extends Fake implements UnifiedLogService {
  final List<String> warnings = <String>[];

  @override
  void debug(
    String message, {
    String? source,
    Object? error,
    StackTrace? stackTrace,
  }) {}

  @override
  void info(
    String message, {
    String? source,
    Object? error,
    StackTrace? stackTrace,
  }) {}

  @override
  void warning(
    String message, {
    String? source,
    Object? error,
    StackTrace? stackTrace,
  }) {
    warnings.add(message);
  }

  @override
  void error(
    String message, {
    String? source,
    Object? error,
    StackTrace? stackTrace,
  }) {}

  @override
  void log(
    UnifiedLogLevel level,
    String message, {
    String? source,
    Object? error,
    StackTrace? stackTrace,
  }) {
    if (level == UnifiedLogLevel.warning) {
      warnings.add(message);
    }
  }
}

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

class _FakeExportDb extends Fake implements DatabaseService {
  _FakeExportDb(this.quotes);
  final List<Quote> quotes;
  bool? lastIncludeExtAttributes;

  @override
  Future<List<Map<String, dynamic>>> getAllTagMaps() async => [];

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
  }) async {
    lastIncludeExtAttributes = includeExtAttributes;
    return offset == 0 ? quotes : const <Quote>[];
  }

  @override
  Future<List<Map<String, dynamic>>> getTombstonesForBackup() async => [];
}

class _FakeExportSettings extends Fake implements SettingsService {
  @override
  bool get requireBiometricForHidden => false;

  @override
  String? get localeCode => 'zh';

  @override
  String getOrCreateDeviceId() => 'test-device-v22';

  @override
  int get trashRetentionDays => 30;

  @override
  String get trashRetentionLastModified => '2026-12-01T00:00:00.000Z';

  @override
  Map<String, dynamic> getAllSettingsForBackup() => {};
}

class _FakeExportAnalyses extends Fake implements AIAnalysisDatabaseService {
  @override
  Future<List<Map<String, dynamic>>> exportAnalysesPage(
    int offset,
    int limit,
  ) async =>
      [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database db;
  late DatabaseBackupService backupService;
  late Directory tempDir;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('te_ext_attr_test_');
    PathProviderPlatform.instance = _TempPathProvider(tempDir);
    db = await databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    await DatabaseSchemaManager().createTables(db);
    backupService = DatabaseBackupService();
  });

  tearDown(() async {
    await db.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('跨版本备份与 LWW 合并无损保留 ext_attributes 测试', () {
    test('高版本含未知字段备份导入 -> 本地编辑正文 -> 触发 LWW 合并 -> 再次导出 100% 无损保留', () async {
      // 1. 高版本（v25）设备导出的备份，包含当前版本未建模的未知扩展字段
      final highVersionBackup = <String, dynamic>{
        'version': '2.0',
        'schema_version': 25,
        'notes': {
          'categories': <Map<String, dynamic>>[],
          'quotes': [
            {
              'id': 'quote-cross-ver-1',
              'content': '高版本手机写入的初始正文',
              'date': '2026-12-01T08:00:00.000Z',
              'last_modified': '2026-12-01T08:00:00.000Z',
              'reading_progress': 0.65,
              'emotion_vector': [0.2, 0.8],
              'future_meta': {'source_app': 'v25', 'pinned_rank': 1},
            },
          ],
        },
      };

      // 2. 低版本（v22）通过 LWW 合并导入
      final mergeReport1 = await backupService.importDataWithLWWMerge(
        db,
        highVersionBackup,
      );
      expect(mergeReport1.hasErrors, isFalse);
      expect(mergeReport1.insertedQuotes, equals(1));

      // 验证未知字段已无损收容入 quotes.ext_attributes
      final importedRows = await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['quote-cross-ver-1'],
      );
      expect(importedRows, hasLength(1));
      final loadedQuote = Quote.fromJson(
        Map<String, dynamic>.from(importedRows.first),
      );
      expect(loadedQuote.extAttributes?['reading_progress'], equals(0.65));
      expect(loadedQuote.extAttributes?['emotion_vector'], equals([0.2, 0.8]));
      expect(
        loadedQuote.extAttributes?['future_meta'],
        equals({'source_app': 'v25', 'pinned_rank': 1}),
      );

      // 3. 低版本用户在平板端离线修改正文并保存回库（模拟 updateQuote -> toDatabaseMap）
      final locallyEdited = loadedQuote.copyWith(
        content: '低版本平板修改后的正文',
        lastModified: '2026-12-01T09:00:00.000Z',
      );
      await db.update(
        'quotes',
        locallyEdited.toDatabaseMap(),
        where: 'id = ?',
        whereArgs: [locallyEdited.id],
      );

      // 4. 再模拟另一台旧端（不含未知字段）以更新时间戳触发 LWW 覆写更新正文
      final olderPeerUpdate = <String, dynamic>{
        'categories': <Map<String, dynamic>>[],
        'quotes': [
          {
            'id': 'quote-cross-ver-1',
            'content': '另一台旧端再次编辑的正文',
            'date': '2026-12-01T08:00:00.000Z',
            'last_modified': '2026-12-01T10:00:00.000Z',
          },
        ],
      };
      final mergeReport2 = await backupService.importDataWithLWWMerge(
        db,
        olderPeerUpdate,
      );
      expect(mergeReport2.updatedQuotes, equals(1));

      // 5. 从库中读回并通过 BackupService 再次导出，验证未知字段 100% 保留且包含 schema_version
      final finalRow = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['quote-cross-ver-1'],
      ))
          .first;
      final finalQuote = Quote.fromJson(Map<String, dynamic>.from(finalRow));
      expect(finalQuote.content, equals('另一台旧端再次编辑的正文'));
      expect(finalQuote.extAttributes?['reading_progress'], equals(0.65));
      expect(finalQuote.extAttributes?['emotion_vector'], equals([0.2, 0.8]));
      expect(
        finalQuote.extAttributes?['future_meta'],
        equals({'source_app': 'v25', 'pinned_rank': 1}),
      );

      final fakeExportDb = _FakeExportDb([finalQuote]);
      final exportService = BackupService(
        databaseService: fakeExportDb,
        settingsService: _FakeExportSettings(),
        aiAnalysisDbService: _FakeExportAnalyses(),
      );
      final exportedPath = await exportService.exportAllData(
        includeMediaFiles: false,
      );
      expect(fakeExportDb.lastIncludeExtAttributes, isTrue);
      final exportedJson = jsonDecode(
        await File(exportedPath).readAsString(),
      ) as Map<String, dynamic>;

      expect(
        exportedJson['schema_version'],
        equals(DatabaseSchemaManager.schemaVersion),
      );
      final exportedQuote = (exportedJson['notes']['quotes'] as List).single
          as Map<String, dynamic>;
      expect(exportedQuote['content'], equals('另一台旧端再次编辑的正文'));
      expect(exportedQuote['reading_progress'], equals(0.65));
      expect(exportedQuote['emotion_vector'], equals([0.2, 0.8]));
      expect(
        exportedQuote['future_meta'],
        equals({'source_app': 'v25', 'pinned_rank': 1}),
      );
      expect(exportedQuote.containsKey('ext_attributes'), isFalse);

      // 6. 验证 WebDAV 行展开工具同样将 ext_attributes 透传到顶层
      final webdavRow = Map<String, dynamic>.from(finalRow);
      Quote.unpackExtAttributesIntoMap(webdavRow);
      expect(webdavRow['reading_progress'], equals(0.65));
      expect(webdavRow.containsKey('ext_attributes'), isFalse);
    });

    test(
      '覆盖导入 importDataFromMap 同样无损收容未知扩展字段并兼容无 schema_version 的旧备份',
      () async {
        final legacyPayloadWithoutSchemaVersion = <String, dynamic>{
          'categories': <Map<String, dynamic>>[],
          'quotes': [
            {
              'id': 'quote-clear-import-1',
              'content': '覆盖导入正文',
              'date': '2026-12-01T08:00:00.000Z',
              'future_badge': 'star',
            },
          ],
        };

        expect(
          DatabaseBackupService.extractPayloadSchemaVersion(
            legacyPayloadWithoutSchemaVersion,
          ),
          isNull,
        );

        final stats = await backupService.importDataFromMap(
          db,
          legacyPayloadWithoutSchemaVersion,
          clearExisting: true,
        );
        expect(stats.skippedEmptyQuotes, equals(0));

        final row = (await db.query(
          'quotes',
          where: 'id = ?',
          whereArgs: ['quote-clear-import-1'],
        ))
            .first;
        final restored = Quote.fromJson(Map<String, dynamic>.from(row));
        expect(restored.extAttributes, equals({'future_badge': 'star'}));
      },
    );

    test('extractPayloadSchemaVersion 兼容顶层与 metadata 版本标记', () {
      expect(
        DatabaseBackupService.extractPayloadSchemaVersion({
          'schema_version': 22,
        }),
        equals(22),
      );
      expect(
        DatabaseBackupService.extractPayloadSchemaVersion({
          'metadata': {'schema_version': 24},
        }),
        equals(24),
      );
      expect(
        DatabaseBackupService.extractPayloadSchemaVersion({
          'metadata': {'version': 21},
        }),
        equals(21),
      );
      expect(
        DatabaseBackupService.extractPayloadSchemaVersion({'notes': {}}),
        isNull,
      );
    });

    test(
      '真实 SQLite 经 DatabaseService.getUserQuotes 与 BackupService 导出保留扩展属性',
      () async {
        final realDbService = DatabaseService();
        DatabaseService.setTestDatabase(db);
        addTearDown(DatabaseService.clearTestDatabase);
        await realDbService.init();

        await realDbService.addQuote(
          Quote(
            id: 'quote-real-export-1',
            content: '真实数据库流式导出正文',
            date: '2026-12-01T08:00:00.000Z',
            extAttributes: const {
              'reading_progress': 0.85,
              'future_nested': {'tier': 'pro'},
            },
          ),
        );

        final defaultListedQuotes = await realDbService.getUserQuotes(
          excludeHiddenNotes: false,
          includeDeleted: true,
        );
        expect(defaultListedQuotes, hasLength(1));
        expect(defaultListedQuotes.first.extAttributes, isNull);

        final listedQuotes = await realDbService.getUserQuotes(
          excludeHiddenNotes: false,
          includeDeleted: true,
          includeExtAttributes: true,
        );
        expect(listedQuotes, hasLength(1));
        expect(
          listedQuotes.first.extAttributes,
          equals({
            'reading_progress': 0.85,
            'future_nested': {'tier': 'pro'},
          }),
        );

        final exportService = BackupService(
          databaseService: realDbService,
          settingsService: _FakeExportSettings(),
          aiAnalysisDbService: _FakeExportAnalyses(),
        );
        final exportedPath = await exportService.exportAllData(
          includeMediaFiles: false,
        );
        final exportedJson = jsonDecode(
          await File(exportedPath).readAsString(),
        ) as Map<String, dynamic>;
        final exportedQuote = (exportedJson['notes']['quotes'] as List).single
            as Map<String, dynamic>;

        expect(exportedQuote['id'], equals('quote-real-export-1'));
        expect(exportedQuote['reading_progress'], equals(0.85));
        expect(exportedQuote['future_nested'], equals({'tier': 'pro'}));
        expect(exportedQuote.containsKey('ext_attributes'), isFalse);

        // 将真实导出的备份包作为远端载荷，经 LWW 合并到包含本地其它扩展属性的另一真实 SQLite 库
        final peerDb = await openDatabase(
          inMemoryDatabasePath,
          version: DatabaseSchemaManager.schemaVersion,
          singleInstance: false,
        );
        addTearDown(() async => peerDb.close());
        await DatabaseSchemaManager().createTables(peerDb);

        await peerDb.insert('quotes', {
          'id': 'quote-real-export-1',
          'content': '旧端本地内容',
          'date': '2026-12-01T08:00:00.000Z',
          'last_modified': '2026-12-01T08:00:00.000Z',
          'ext_attributes': jsonEncode({'local_only_flag': 'keep-me'}),
        });

        // 确保远端 last_modified 更新，触发 LWW 覆盖更新并合并 ext_attributes
        exportedQuote['content'] = '远端更新后的正文';
        exportedQuote['last_modified'] = '2026-12-02T10:00:00.000Z';

        await backupService.importDataWithLWWMerge(peerDb, exportedJson);

        final peerDbService = DatabaseService();
        DatabaseService.setTestDatabase(peerDb);
        await peerDbService.init();

        final mergedList = await peerDbService.getUserQuotes(
          excludeHiddenNotes: false,
          includeDeleted: true,
          includeExtAttributes: true,
        );
        expect(mergedList, hasLength(1));
        expect(mergedList.first.content, equals('远端更新后的正文'));
        expect(
          mergedList.first.extAttributes,
          equals({
            'local_only_flag': 'keep-me',
            'reading_progress': 0.85,
            'future_nested': {'tier': 'pro'},
          }),
        );

        // 再次经真实 DatabaseService.updateQuote 修改正文并经 BackupService 导出验证完整往返
        final updateResult = await peerDbService.updateQuote(
          mergedList.first.copyWith(content: '合并后再次编辑正文'),
        );
        expect(updateResult, equals(QuoteUpdateResult.updated));

        final peerExportService = BackupService(
          databaseService: peerDbService,
          settingsService: _FakeExportSettings(),
          aiAnalysisDbService: _FakeExportAnalyses(),
        );
        final roundTripPath = await peerExportService.exportAllData(
          includeMediaFiles: false,
        );
        final roundTripJson = jsonDecode(
          await File(roundTripPath).readAsString(),
        ) as Map<String, dynamic>;
        final roundTripQuote = (roundTripJson['notes']['quotes'] as List).single
            as Map<String, dynamic>;

        expect(roundTripQuote['content'], equals('合并后再次编辑正文'));
        expect(roundTripQuote['local_only_flag'], equals('keep-me'));
        expect(roundTripQuote['reading_progress'], equals(0.85));
        expect(roundTripQuote['future_nested'], equals({'tier': 'pro'}));
        expect(roundTripQuote.containsKey('ext_attributes'), isFalse);
      },
    );
  });

  group('ext_attributes 64KB 超限回退与导入默认值晋升边界测试', () {
    test('LWW 合并后 ext_attributes 超 64KB 时优先保留本地既有合法扩展属性而非写回 NULL', () async {
      final localBlob = 'L' * 40000;
      final remoteBlob = 'R' * 40000;

      await db.insert('quotes', {
        'id': 'q-lww-overflow-local',
        'content': '本地版本',
        'date': '2026-12-01T08:00:00.000Z',
        'last_modified': '2026-12-01T08:00:00.000Z',
        'ext_attributes': jsonEncode({'local_blob': localBlob}),
      });

      final remoteBackup = {
        'schema_version': 99,
        'categories': <Map<String, dynamic>>[],
        'quotes': [
          {
            'id': 'q-lww-overflow-local',
            'content': '远端更新版本',
            'date': '2026-12-01T08:00:00.000Z',
            'last_modified': '2026-12-02T10:00:00.000Z',
            'remote_blob': remoteBlob,
          },
        ],
      };

      final report = await backupService.importDataWithLWWMerge(
        db,
        remoteBackup,
      );
      expect(report.updatedQuotes, equals(1));

      final rows = await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-lww-overflow-local'],
      );
      expect(rows, hasLength(1));
      expect(rows.first['content'], equals('远端更新版本'));
      expect(rows.first['ext_attributes'], isNotNull);

      final parsedExt = Quote.parseExtAttributesColumn(
        rows.first['ext_attributes'],
      );
      expect(parsedExt, equals({'local_blob': localBlob}));
    });

    test(
      '本地无 ext_attributes 且远端 payloadExt 与未知字段合并超 64KB 时回退保留远端 payloadExt',
      () async {
        final payloadBlob = 'P' * 40000;
        final extraUnknownBlob = 'E' * 40000;

        await db.insert('quotes', {
          'id': 'q-lww-overflow-remote',
          'content': '本地版本',
          'date': '2026-12-01T08:00:00.000Z',
          'last_modified': '2026-12-01T08:00:00.000Z',
          'ext_attributes': null,
        });

        final remoteBackup = {
          'schema_version': 99,
          'categories': <Map<String, dynamic>>[],
          'quotes': [
            {
              'id': 'q-lww-overflow-remote',
              'content': '远端更新版本',
              'date': '2026-12-01T08:00:00.000Z',
              'last_modified': '2026-12-02T10:00:00.000Z',
              'ext_attributes': jsonEncode({'payload_blob': payloadBlob}),
              'extra_unknown_blob': extraUnknownBlob,
            },
          ],
        };

        final report = await backupService.importDataWithLWWMerge(
          db,
          remoteBackup,
        );
        expect(report.updatedQuotes, equals(1));

        final rows = await db.query(
          'quotes',
          where: 'id = ?',
          whereArgs: ['q-lww-overflow-remote'],
        );
        expect(rows, hasLength(1));
        expect(rows.first['ext_attributes'], isNotNull);

        final parsedExt = Quote.parseExtAttributesColumn(
          rows.first['ext_attributes'],
        );
        expect(parsedExt, equals({'payload_blob': payloadBlob}));
      },
    );

    test('LWW 合并导入时顶层携带默认值且 ext_attributes 含真实值时正确晋升', () async {
      final backupData = {
        'schema_version': 22,
        'categories': [
          {
            'id': 'cat-promoted',
            'name': '晋升分类',
            'is_default': 0,
            'last_modified': '2026-12-01T09:00:00.000Z',
          },
        ],
        'quotes': [
          {
            'id': 'q-promote-lww-defaults',
            'content': 'LWW 晋升默认值测试',
            'date': '2026-12-01T09:00:00.000Z',
            'last_modified': '2026-12-01T09:00:00.000Z',
            'category_id': '',
            'favorite_count': 0,
            'is_deleted': false,
            'ext_attributes': jsonEncode({
              'category_id': 'cat-promoted',
              'favorite_count': 15,
              'is_deleted': 1,
              'future_flag': 'keep-me',
            }),
          },
        ],
      };

      final report = await backupService.importDataWithLWWMerge(db, backupData);
      expect(report.insertedQuotes, equals(1));

      final rows = await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-promote-lww-defaults'],
      );
      expect(rows, hasLength(1));
      expect(rows.first['category_id'], equals('cat-promoted'));
      expect(rows.first['favorite_count'], equals(15));
      expect(rows.first['is_deleted'], equals(1));
      expect(rows.first['deleted_at'], isNotNull);
      expect(
        Quote.parseExtAttributesColumn(rows.first['ext_attributes']),
        equals({'future_flag': 'keep-me'}),
      );
    });

    test('全量导入时顶层默认值被 ext_attributes 真实值晋升，且非默认值不会被覆盖', () async {
      final backupData = {
        'schema_version': 22,
        'categories': [
          {'id': 'cat-from-ext', 'name': '扩展分类', 'is_default': 0},
          {'id': 'cat-real', 'name': '真实分类', 'is_default': 0},
        ],
        'quotes': [
          {
            'id': 'q-promote-defaults',
            'content': '顶层默认值应被晋升',
            'date': '2026-12-01T10:00:00.000Z',
            'category_id': '',
            'favorite_count': '0',
            'is_deleted': 0,
            'ext_attributes': jsonEncode({
              'category_id': 'cat-from-ext',
              'favorite_count': 9,
              'is_deleted': true,
              'future_note_meta': 'stay',
            }),
          },
          {
            'id': 'q-keep-non-defaults',
            'content': '顶层非默认值不应被覆盖',
            'date': '2026-12-01T10:00:00.000Z',
            'category_id': 'cat-real',
            'favorite_count': 4,
            'is_deleted': 0,
            'ext_attributes': jsonEncode({
              'category_id': 'cat-from-ext',
              'favorite_count': 99,
              'future_keep': 42,
            }),
          },
          {
            'id': 'q-ignore-invalid-ext-value',
            'content': '非法扩展值不应覆盖顶层默认值',
            'date': '2026-12-01T10:00:00.000Z',
            'category_id': '',
            'favorite_count': 0,
            'is_deleted': 0,
            'ext_attributes': jsonEncode({'favorite_count': 'not-an-int'}),
          },
        ],
      };

      final stats = await backupService.importDataFromMap(db, backupData);
      expect(stats.sanitizedFields, equals(1));

      final promotedRow = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-promote-defaults'],
      ))
          .single;
      expect(promotedRow['category_id'], equals('cat-from-ext'));
      expect(promotedRow['favorite_count'], equals(9));
      expect(promotedRow['is_deleted'], equals(1));
      expect(
        Quote.parseExtAttributesColumn(promotedRow['ext_attributes']),
        equals({'future_note_meta': 'stay'}),
      );

      final nonDefaultRow = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-keep-non-defaults'],
      ))
          .single;
      expect(nonDefaultRow['category_id'], equals('cat-real'));
      expect(nonDefaultRow['favorite_count'], equals(4));
      expect(
        Quote.parseExtAttributesColumn(nonDefaultRow['ext_attributes']),
        equals({'future_keep': 42}),
      );

      final invalidExtRow = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-ignore-invalid-ext-value'],
      ))
          .single;
      expect(invalidExtRow['favorite_count'], equals(0));
      expect(invalidExtRow['ext_attributes'], isNull);
    });

    test('LWW 合并与全量导入对晋升失败字段均计入 sanitizedFields 并拦截非法时间字段', () async {
      final lwwBackup = {
        'schema_version': 22,
        'categories': <Map<String, dynamic>>[],
        'quotes': [
          {
            'id': 'q-lww-invalid-promoted',
            'content': '晋升失败应计入清洗统计',
            'date': '2026-12-01T09:00:00.000Z',
            'last_modified': '2026-12-01T09:00:00.000Z',
            'favorite_count': 0,
            'is_deleted': 1,
            'deleted_at': null,
            'ext_attributes': jsonEncode({
              'favorite_count': 'bad-int',
              'deleted_at': 12345,
            }),
          },
        ],
      };

      final report = await backupService.importDataWithLWWMerge(db, lwwBackup);
      expect(report.insertedQuotes, equals(1));
      expect(report.sanitizedFields, equals(2));

      final lwwRow = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-lww-invalid-promoted'],
      ))
          .single;
      expect(lwwRow['favorite_count'], equals(0));
      expect(Quote.isValidDate(lwwRow['deleted_at'] as String), isTrue);
      expect(lwwRow['deleted_at'], isNot(equals('12345')));
      expect(lwwRow['ext_attributes'], isNull);

      final fullImportData = {
        'schema_version': 22,
        'categories': <Map<String, dynamic>>[],
        'quotes': [
          {
            'id': 'q-full-invalid-promoted',
            'content': '全量导入晋升校验',
            'date': '2026-12-01T09:00:00.000Z',
            'is_deleted': 1,
            'deleted_at': null,
            'ext_attributes': jsonEncode({
              'deleted_at': 'not-a-valid-timestamp',
              'sentiment': 'unsupported-mood',
            }),
          },
        ],
      };

      final stats = await backupService.importDataFromMap(db, fullImportData);
      expect(stats.sanitizedFields, equals(2));

      final fullRow = (await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-full-invalid-promoted'],
      ))
          .single;
      expect(Quote.isValidDate(fullRow['deleted_at'] as String), isTrue);
      expect(fullRow['sentiment'], isNull);
    });

    test('coercePromotedQuoteColumnValue 校验时间列合法性与 is_deleted 数值边界', () {
      expect(
        DatabaseSchemaDefinitions.coercePromotedQuoteColumnValue(
          'deleted_at',
          true,
        ),
        isNull,
      );
      expect(
        DatabaseSchemaDefinitions.coercePromotedQuoteColumnValue(
          'last_modified',
          123456,
        ),
        isNull,
      );
      expect(
        DatabaseSchemaDefinitions.coercePromotedQuoteColumnValue(
          'date',
          'not-a-date',
        ),
        isNull,
      );
      expect(
        DatabaseSchemaDefinitions.coercePromotedQuoteColumnValue(
          'deleted_at',
          ' 2026-12-01T10:00:00.000Z ',
        ),
        equals('2026-12-01T10:00:00.000Z'),
      );

      expect(
        DatabaseSchemaDefinitions.coercePromotedQuoteColumnValue(
          'is_deleted',
          0.5,
        ),
        equals(1),
      );
      expect(
        DatabaseSchemaDefinitions.coercePromotedQuoteColumnValue(
          'is_deleted',
          -0.5,
        ),
        equals(1),
      );
      expect(
        DatabaseSchemaDefinitions.coercePromotedQuoteColumnValue(
          'is_deleted',
          0.0,
        ),
        equals(0),
      );
      expect(
        DatabaseSchemaDefinitions.coercePromotedQuoteColumnValue(
          'is_deleted',
          double.nan,
        ),
        isNull,
      );
      expect(
        DatabaseSchemaDefinitions.coercePromotedQuoteColumnValue(
          'is_deleted',
          double.infinity,
        ),
        isNull,
      );
      expect(
        DatabaseSchemaDefinitions.coercePromotedQuoteColumnValue(
          'favorite_count',
          double.nan,
        ),
        isNull,
      );
    });

    test('LWW 合并后所有 64KB 回退候选均超限时记录丢弃警告并写回 NULL', () async {
      final logService = _RecordingLogService();
      AppLogger.serviceForTesting = logService;
      addTearDown(AppLogger.initialize);

      final hugeLocal = 'L' * 70000;
      final hugePayload = 'P' * 70000;
      final hugeUnknown = 'U' * 70000;

      await db.insert('quotes', {
        'id': 'q-lww-all-overflow',
        'content': '本地版本',
        'date': '2026-12-01T08:00:00.000Z',
        'last_modified': '2026-12-01T08:00:00.000Z',
        'ext_attributes': jsonEncode({'huge_local': hugeLocal}),
      });

      final remoteBackup = {
        'schema_version': 99,
        'categories': <Map<String, dynamic>>[],
        'quotes': [
          {
            'id': 'q-lww-all-overflow',
            'content': '远端更新版本',
            'date': '2026-12-01T08:00:00.000Z',
            'last_modified': '2026-12-02T10:00:00.000Z',
            'ext_attributes': jsonEncode({'huge_payload': hugePayload}),
            'huge_unknown': hugeUnknown,
          },
        ],
      };

      final report = await backupService.importDataWithLWWMerge(
        db,
        remoteBackup,
      );
      expect(report.updatedQuotes, equals(1));

      final rows = await db.query(
        'quotes',
        where: 'id = ?',
        whereArgs: ['q-lww-all-overflow'],
      );
      expect(rows, hasLength(1));
      expect(rows.first['ext_attributes'], isNull);
      expect(
        logService.warnings.any((msg) => msg.contains('没有可保留的合法扩展属性，已丢弃')),
        isTrue,
      );
    });

    test('晋升失败的扩展字段日志使用脱敏占位符，不泄漏隐私或正文原值', () async {
      final logService = _RecordingLogService();
      AppLogger.serviceForTesting = logService;
      addTearDown(AppLogger.initialize);

      const secretContent = 'SECRET_CONTENT_LIST_SHOULD_NOT_LEAK';
      const secretAiAnalysis = 'SECRET_AI_ANALYSIS_MAP_SHOULD_NOT_LEAK';
      const secretLocation = 'SECRET_LOCATION_LIST_SHOULD_NOT_LEAK';

      final fullImportData = {
        'schema_version': 22,
        'categories': <Map<String, dynamic>>[],
        'quotes': [
          {
            'id': 'q-full-redact-promoted',
            'content': null,
            'delta_content': jsonEncode([
              {'insert': '从 delta 恢复的正文\n'},
            ]),
            'date': '2026-12-01T09:00:00.000Z',
            'ext_attributes': jsonEncode({
              'content': [secretContent],
              'ai_analysis': {'summary': secretAiAnalysis},
            }),
          },
        ],
      };

      final stats = await backupService.importDataFromMap(db, fullImportData);
      expect(stats.sanitizedFields, equals(2));

      final lwwBackup = {
        'schema_version': 22,
        'categories': <Map<String, dynamic>>[],
        'quotes': [
          {
            'id': 'q-lww-redact-promoted',
            'content': '正常正文',
            'date': '2026-12-01T09:00:00.000Z',
            'last_modified': '2026-12-02T09:00:00.000Z',
            'location': null,
            'ext_attributes': jsonEncode({
              'location': [secretLocation],
            }),
          },
        ],
      };

      final report = await backupService.importDataWithLWWMerge(db, lwwBackup);
      expect(report.sanitizedFields, equals(1));

      final combinedWarnings = logService.warnings.join('\n');
      expect(combinedWarnings, contains('content=[已隐藏]'));
      expect(combinedWarnings, contains('ai_analysis=[已隐藏]'));
      expect(combinedWarnings, contains('location=[已隐藏]'));
      expect(combinedWarnings, isNot(contains(secretContent)));
      expect(combinedWarnings, isNot(contains(secretAiAnalysis)));
      expect(combinedWarnings, isNot(contains(secretLocation)));
    });
  });
}
