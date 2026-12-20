import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/pages/webdav_sync_page.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/webdav_sync_service.dart';

import '../../test_harness.dart';

class TestWebDAVSyncService extends WebDAVSyncService {
  TestWebDAVSyncService() : super.forTesting();

  String? lastTestedUrl;
  String? lastTestedUsername;
  String? lastTestedPassword;
  int testConnectionCallCount = 0;
  WebDAVConnectionTestResult nextTestResult =
      const WebDAVConnectionTestResult.success(statusCode: 207);

  @override
  Future<WebDAVConnectionTestResult> testConnectionDetailed(
    String testUrl,
    String testUsername,
    String testPassword,
  ) async {
    testConnectionCallCount++;
    lastTestedUrl = testUrl;
    lastTestedUsername = testUsername;
    lastTestedPassword = testPassword;
    return nextTestResult;
  }

  @override
  Future<bool> testConnection(
    String testUrl,
    String testUsername,
    String testPassword,
  ) async {
    final result = await testConnectionDetailed(
      testUrl,
      testUsername,
      testPassword,
    );
    return result.isSuccess;
  }
}

void main() {
  const MethodChannel secureStorageChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const MethodChannel urlLauncherChannel =
      MethodChannel('plugins.flutter.io/url_launcher');

  final Map<String, String> secureStorage = {};
  bool launchUrlCalled = false;
  late TestWebDAVSyncService syncService;

  setUpAll(() async {
    await TestHarness.initialize();
  });

  setUp(() async {
    secureStorage.clear();
    launchUrlCalled = false;

    // Mock SharedPreferences
    SharedPreferences.setMockInitialValues({});

    // 初始化偏好存储
    final prefs = AppPreferencesService();
    prefs.resetForTesting();
    await prefs.init();
    await prefs.clear();
    await prefs.setBool('webdav_ignore_experimental_warning', true);

    // Mock FlutterSecureStorage
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      secureStorageChannel,
      (MethodCall methodCall) async {
        if (methodCall.method == 'read') {
          return secureStorage[methodCall.arguments['key']];
        }
        if (methodCall.method == 'write') {
          secureStorage[methodCall.arguments['key']] =
              methodCall.arguments['value'];
          return null;
        }
        if (methodCall.method == 'delete') {
          secureStorage.remove(methodCall.arguments['key']);
          return null;
        }
        if (methodCall.method == 'readAll') {
          return secureStorage;
        }
        return null;
      },
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      urlLauncherChannel,
      (MethodCall methodCall) async {
        if (methodCall.method == 'launch' || methodCall.method == 'launchUrl') {
          launchUrlCalled = true;
          return true;
        }
        if (methodCall.method == 'canLaunch' ||
            methodCall.method == 'canLaunchUrl') {
          return true;
        }
        return false;
      },
    );

    syncService = TestWebDAVSyncService();
  });

  Widget buildTestApp() {
    return ChangeNotifierProvider<WebDAVSyncService>.value(
      value: syncService,
      child: MaterialApp(
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('zh', ''),
        home: const WebDAVSyncPage(),
      ),
    );
  }

  testWidgets('WebDAVSyncPage renders correctly with standard fields',
      (WidgetTester tester) async {
    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();

    // 验证页面标题是否正确渲染
    expect(find.text('WebDAV 云同步'), findsOneWidget);

    // 验证下拉选择框、各个文本输入框是否正确渲染
    expect(find.byType(DropdownButtonFormField<String>), findsOneWidget);
    expect(find.text('用户名/账号'), findsOneWidget);
    expect(find.text('应用密码/Token'), findsOneWidget);
    expect(find.text('服务器地址'), findsOneWidget);

    // 验证测试连接和开启同步按钮是否正确渲染
    expect(find.text('测试连接'), findsOneWidget);
    // expect(find.text('启用云同步'), findsOneWidget);

    // 验证同步配置策略是否显示
    expect(find.text('打开或回前台时自动同步'), findsOneWidget);
    expect(find.text('修改笔记后自动后台同步'), findsOneWidget);
  });

  testWidgets('WebDAVSyncPage app password help button opens URL',
      (WidgetTester tester) async {
    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();

    final helpButtonFinder = find.text('如何获取应用密码？');
    await tester.ensureVisible(helpButtonFinder);
    await tester.pumpAndSettle();
    await tester.tap(helpButtonFinder);
    await tester.pumpAndSettle();

    expect(launchUrlCalled, isTrue);
  });

  testWidgets(
      'WebDAVSyncPage URL field normalizes missing https prefix and passes normalized URL to testConnection',
      (WidgetTester tester) async {
    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();

    final urlFinder = find.widgetWithText(TextFormField, '服务器地址');
    expect(urlFinder, findsOneWidget);

    await tester.enterText(urlFinder, 'dav.jianguoyun.com/dav/');
    await tester.enterText(
        find.widgetWithText(TextFormField, '用户名/账号'), 'testuser');
    await tester.enterText(
        find.widgetWithText(TextFormField, '应用密码/Token'), 'testpass');
    await tester.pumpAndSettle();

    final testBtn = find.text('测试连接');
    await tester.ensureVisible(testBtn);
    await tester.tap(testBtn);
    await tester.pumpAndSettle();

    expect(find.text('地址必须以 https:// 开头'), findsNothing);
    expect(syncService.lastTestedUrl, 'https://dav.jianguoyun.com/dav/');
  });

  testWidgets(
      'WebDAVSyncPage URL field rejects explicit http:// scheme with validation error',
      (WidgetTester tester) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();

    final urlFinder = find.widgetWithText(TextFormField, l10n.webdavServerUrl);
    expect(urlFinder, findsOneWidget);

    await tester.enterText(urlFinder, 'http://example.com/dav/');
    await tester.enterText(
        find.widgetWithText(TextFormField, l10n.webdavUsername), 'testuser');
    await tester.enterText(
        find.widgetWithText(TextFormField, l10n.webdavPassword), 'testpass');
    await tester.pumpAndSettle();

    final testBtn = find.text(l10n.webdavTestConnection);
    await tester.ensureVisible(testBtn);
    await tester.tap(testBtn);
    await tester.pumpAndSettle();

    expect(find.text(l10n.webdavServerUrlInvalidError), findsOneWidget);
    expect(syncService.lastTestedUrl, isNull);
  });

  testWidgets(
      'WebDAVSyncPage strips legacy http:// on init and tests with https://',
      (WidgetTester tester) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
    await syncService.saveSettings(
      enabled: false,
      provider: 'custom',
      url: 'http://example.com/dav/',
      username: 'testuser',
      password: 'testpass',
      syncOnLaunch: true,
      syncOnChange: true,
      syncOnCellular: false,
      syncNotesOnlyOnCellular: false,
    );

    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();

    final urlField = tester.widget<TextFormField>(
        find.widgetWithText(TextFormField, l10n.webdavServerUrl));
    expect(urlField.controller?.text, 'example.com/dav/');

    await tester.enterText(
        find.widgetWithText(TextFormField, l10n.webdavUsername), 'testuser');
    await tester.enterText(
        find.widgetWithText(TextFormField, l10n.webdavPassword), 'testpass');
    await tester.pumpAndSettle();

    final testBtn = find.text(l10n.webdavTestConnection);
    await tester.ensureVisible(testBtn);
    await tester.tap(testBtn);
    await tester.pumpAndSettle();

    expect(find.text(l10n.webdavServerUrlInvalidError), findsNothing);
    expect(syncService.lastTestedUrl, 'https://example.com/dav/');
  });

  testWidgets(
      'WebDAVSyncPage auto-sync switch upgrades http:// to https:// instead of persisting plaintext',
      (WidgetTester tester) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();

    final urlFinder = find.widgetWithText(TextFormField, l10n.webdavServerUrl);
    await tester.enterText(urlFinder, 'http://example.com/dav/');
    await tester.pumpAndSettle();

    final switchFinder = find.byType(Switch).first;
    await tester.ensureVisible(switchFinder);
    await tester.pumpAndSettle();
    await tester.tap(switchFinder);
    await tester.pumpAndSettle();

    expect(syncService.url.toLowerCase().startsWith('https://'), isTrue);
    expect(syncService.url.toLowerCase().startsWith('http://example'), isFalse);
  });

  testWidgets(
      'WebDAVSyncPage shows Nutstore 401 app password guidance and opens help guide on action tap',
      (WidgetTester tester) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
    await syncService.saveSettings(
      enabled: false,
      provider: 'nutstore',
      url: 'https://dav.jianguoyun.com/dav/',
      username: 'reader@example.com',
      password: 'wrong-login-password',
      syncOnLaunch: true,
      syncOnChange: true,
      syncOnCellular: false,
      syncNotesOnlyOnCellular: false,
    );
    syncService.nextTestResult = const WebDAVConnectionTestResult(
      errorType: WebDAVConnectionErrorType.authFailed,
      statusCode: 401,
    );

    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();

    final testBtn = find.text(l10n.webdavTestConnection);
    await tester.ensureVisible(testBtn);
    await tester.tap(testBtn);
    await tester.pumpAndSettle();

    expect(find.text(l10n.webdavTestErrorAuthNutstore(401)), findsOneWidget);
    final guideAction = find.text(l10n.webdavViewGuide);
    expect(guideAction, findsOneWidget);

    await tester.tap(guideAction);
    await tester.pumpAndSettle();
    expect(launchUrlCalled, isTrue);
  });

  testWidgets(
      'WebDAVSyncPage shows cloud server 500 error and retries on action tap',
      (WidgetTester tester) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
    syncService.nextTestResult = const WebDAVConnectionTestResult(
      errorType: WebDAVConnectionErrorType.serverError,
      statusCode: 500,
    );

    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextFormField, l10n.webdavServerUrl),
      'dav.example.com/dav/',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, l10n.webdavUsername),
      'testuser',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, l10n.webdavPassword),
      'testpass',
    );
    await tester.pumpAndSettle();

    final testBtn = find.text(l10n.webdavTestConnection);
    await tester.ensureVisible(testBtn);
    await tester.tap(testBtn);
    await tester.pumpAndSettle();

    expect(find.text(l10n.webdavTestErrorServer(500)), findsOneWidget);
    expect(syncService.testConnectionCallCount, 1);

    syncService.nextTestResult =
        const WebDAVConnectionTestResult.success(statusCode: 207);
    final retryAction = find.text(l10n.webdavRetry);
    expect(retryAction, findsOneWidget);
    await tester.tap(retryAction);
    await tester.pumpAndSettle();

    expect(syncService.testConnectionCallCount, 2);
    expect(find.text(l10n.webdavTestSuccess), findsOneWidget);
  });

  testWidgets('WebDAVSyncPage shows 507 insufficient storage warning',
      (WidgetTester tester) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
    syncService.nextTestResult = const WebDAVConnectionTestResult(
      errorType: WebDAVConnectionErrorType.insufficientStorage,
      statusCode: 507,
    );

    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextFormField, l10n.webdavServerUrl),
      'dav.example.com/dav/',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, l10n.webdavUsername),
      'testuser',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, l10n.webdavPassword),
      'testpass',
    );
    await tester.pumpAndSettle();

    final testBtn = find.text(l10n.webdavTestConnection);
    await tester.ensureVisible(testBtn);
    await tester.tap(testBtn);
    await tester.pumpAndSettle();

    expect(find.text(l10n.webdavTestErrorInsufficientStorage), findsOneWidget);
  });

  testWidgets(
      'WebDAVSyncPage shows network unreachable warning with retry action',
      (WidgetTester tester) async {
    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
    syncService.nextTestResult = const WebDAVConnectionTestResult(
      errorType: WebDAVConnectionErrorType.networkUnreachable,
    );

    await tester.pumpWidget(buildTestApp());
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextFormField, l10n.webdavServerUrl),
      'dav.example.com/dav/',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, l10n.webdavUsername),
      'testuser',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, l10n.webdavPassword),
      'testpass',
    );
    await tester.pumpAndSettle();

    final testBtn = find.text(l10n.webdavTestConnection);
    await tester.ensureVisible(testBtn);
    await tester.tap(testBtn);
    await tester.pumpAndSettle();

    expect(find.text(l10n.webdavTestErrorNetwork), findsOneWidget);
    expect(syncService.testConnectionCallCount, 1);

    final retryAction = find.text(l10n.webdavRetry);
    expect(retryAction, findsOneWidget);
    await tester.tap(retryAction);
    await tester.pumpAndSettle();

    expect(syncService.testConnectionCallCount, 2);
  });
}
