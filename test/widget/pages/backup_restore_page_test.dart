import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/mockito.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/merge_report.dart';
import 'package:thoughtecho/pages/backup_restore_page.dart';
import 'package:thoughtecho/services/backup_service.dart';
import 'package:thoughtecho/services/biometric_service.dart';
import 'package:thoughtecho/services/large_file_manager.dart';
import 'package:thoughtecho/services/media_sync_manifest.dart';
import 'package:thoughtecho/utils/stream_file_selector.dart';

class _MockBackupService extends Mock implements BackupService {
  Object? nextExportError;
  Object? nextImportError;

  @override
  List<String> get lastExportDeltaConversionFailures => [];

  @override
  Future<String> exportAllData({
    required bool includeMediaFiles,
    MediaSyncManifest? receiverMediaManifest,
    String? customPath,
    Function(int current, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final error = nextExportError;
    if (error != null) {
      throw error;
    }
    return '/tmp/test_backup.zip';
  }

  @override
  Future<bool> validateBackupFile(String filePath) async => true;

  @override
  Future<MergeReport?> importData(
    String filePath, {
    bool clearExisting = true,
    bool merge = false,
    Function(int current, int total)? onProgress,
    CancelToken? cancelToken,
    String? sourceDevice,
    BiometricAuthToken? authToken,
  }) async {
    final error = nextImportError;
    if (error != null) {
      throw error;
    }
    return null;
  }
}

Future<void> _pumpRealIoSteps(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
  }
  // _isLoading 为 true 时页面存在无界动画 CircularProgressIndicator，因此使用定长 pump
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('BackupRestorePage renders backup section and expandable scope', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final mockBackupService = _MockBackupService();

    await tester.pumpWidget(
      MultiProvider(
        providers: [Provider<BackupService>.value(value: mockBackupService)],
        child: const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: Locale('zh'),
          home: BackupRestorePage(),
        ),
      ),
    );

    await tester.pumpAndSettle();

    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));

    expect(find.text(l10n.dataBackup), findsOneWidget);
    expect(find.text(l10n.createBackup), findsOneWidget);
    expect(find.text(l10n.backupScopeTitle), findsOneWidget);
    expect(find.text(l10n.backupScopeSubtitle), findsOneWidget);

    // Scope details start collapsed.
    expect(find.text(l10n.backupScopeIncludedHeader), findsNothing);
    expect(find.text(l10n.backupScopeExcludedHeader), findsNothing);

    // Expand scope card to verify included/excluded items.
    await tester.tap(find.text(l10n.backupScopeTitle));
    await tester.pumpAndSettle();

    expect(find.text(l10n.backupScopeIncludedHeader), findsOneWidget);
    expect(find.text(l10n.backupScopeIncludedNotes), findsOneWidget);
    expect(find.text(l10n.backupScopeIncludedMedia), findsOneWidget);
    expect(find.text(l10n.backupScopeIncludedSettings), findsOneWidget);
    expect(find.text(l10n.backupScopeIncludedAiAnalyses), findsOneWidget);
    expect(find.text(l10n.backupScopeIncludedChatsAndMemory), findsOneWidget);

    expect(find.text(l10n.backupScopeExcludedHeader), findsOneWidget);
    expect(find.text(l10n.backupScopeExcludedCredentials), findsOneWidget);
    expect(find.text(l10n.backupScopeExcludedDrafts), findsOneWidget);
    expect(find.text(l10n.backupScopeExcludedInsightsAndLogs), findsOneWidget);
    expect(find.text(l10n.backupScopeRestoreModeNote), findsOneWidget);
  });

  testWidgets(
      'BackupRestorePage displays friendly biometricAuthFailed message on biometric StateError during restore',
      (tester) async {
    tester.view.physicalSize = const Size(1000, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final tempDir =
        await tester.runAsync(() => Directory.systemTemp.createTemp('br_ui_'));
    final dummyBackup = File('${tempDir!.path}/sample_backup.zip');
    await tester.runAsync(() => dummyBackup.writeAsBytes(const <int>[1, 2, 3]));
    addTearDown(() async {
      StreamFileSelector.debugPlatformOverride = null;
      StreamFileSelector.debugOpenDesktopFile = null;
      await tester.runAsync(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
    });

    StreamFileSelector.debugPlatformOverride = TargetPlatform.linux;
    StreamFileSelector.debugOpenDesktopFile = ({
      required List<XTypeGroup> acceptedTypeGroups,
    }) async {
      return XFile(dummyBackup.path);
    };

    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
    final mockBackupService = _MockBackupService()
      ..nextImportError = BiometricAuthFailedError(l10n.biometricAuthFailed);

    await tester.pumpWidget(
      MultiProvider(
        providers: [Provider<BackupService>.value(value: mockBackupService)],
        child: const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: Locale('zh'),
          home: BackupRestorePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final restoreBtn = find.text(l10n.selectBackupFileToRestore);
    await tester.ensureVisible(restoreBtn);
    await tester.tap(restoreBtn);
    await _pumpRealIoSteps(tester);

    // 选择导入模式对话框 -> 继续（覆盖导入）
    await tester.tap(find.text(l10n.continueAction));
    await tester.pump(const Duration(milliseconds: 300));

    // 确认还原对话框 -> 确认还原
    await tester.tap(find.text(l10n.confirmRestoreBtn));
    await tester.pumpAndSettle();

    // 展示友好的身份验证失败提示，不含未格式化的 Bad state 前缀
    expect(find.text(l10n.biometricAuthFailed), findsOneWidget);
    expect(find.textContaining('Bad state'), findsNothing);

    // 关闭错误弹窗，再测合并导入下的普通 StateError(l10n.biometricAuthFailed)
    await tester.tap(find.text(l10n.confirm));
    await tester.pumpAndSettle();

    mockBackupService.nextImportError = StateError(l10n.biometricAuthFailed);
    await tester.tap(restoreBtn);
    await _pumpRealIoSteps(tester);

    await tester.tap(find.text(l10n.mergeImport));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text(l10n.continueAction));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text(l10n.startMerge));
    await tester.pumpAndSettle();

    expect(find.text(l10n.biometricAuthFailed), findsOneWidget);
    expect(find.textContaining('Bad state'), findsNothing);

    // 关闭错误弹窗，再测结构损坏 FormatException 显示友好损坏提示
    await tester.tap(find.text(l10n.confirm));
    await tester.pumpAndSettle();

    mockBackupService.nextImportError = const FormatException(
      'Backup payload must contain a valid notes container.',
    );
    await tester.tap(restoreBtn);
    await _pumpRealIoSteps(tester);
    await tester.tap(find.text(l10n.continueAction));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text(l10n.confirmRestoreBtn));
    await tester.pumpAndSettle();

    expect(find.text(l10n.restoreFailedCorrupt), findsOneWidget);
  });

  testWidgets(
      'BackupRestorePage displays friendly biometricAuthFailed message on biometric StateError during backup',
      (tester) async {
    tester.view.physicalSize = const Size(1000, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(() {
      BackupRestorePage.debugGetSaveLocation = null;
    });

    BackupRestorePage.debugGetSaveLocation = ({
      String? suggestedName,
      List<XTypeGroup>? acceptedTypeGroups,
    }) async {
      return const FileSaveLocation('/tmp/out_backup.zip');
    };

    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
    final mockBackupService = _MockBackupService()
      ..nextExportError = StateError(l10n.biometricAuthFailed);

    await tester.pumpWidget(
      MultiProvider(
        providers: [Provider<BackupService>.value(value: mockBackupService)],
        child: const MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: Locale('zh'),
          home: BackupRestorePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text(l10n.createBackup));
    await tester.pumpAndSettle();

    expect(find.text(l10n.backupFailedText), findsOneWidget);
    expect(find.text(l10n.biometricAuthFailed), findsOneWidget);
    expect(find.textContaining('Bad state'), findsNothing);
  });
}
