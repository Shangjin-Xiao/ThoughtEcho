import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/pages/preferences_detail_page.dart';
import 'package:thoughtecho/services/clipboard_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/theme/app_theme.dart';
import 'package:thoughtecho/theme/theme_style.dart';

class _ControllableSettingsService extends ChangeNotifier
    implements SettingsService {
  bool _homeMemoryCardEnabled = true;
  bool _homeDailyQuoteCardEnabled = true;
  bool _showFavoriteButton = true;
  bool _showExactTime = false;
  bool _showNoteEditTime = false;
  bool _prioritizeBoldContentInCollapse = false;
  bool _useLocalQuotesOnly = false;
  String _offlineQuoteSource = 'tagOnly';
  bool _autoAttachLocation = false;
  bool _autoAttachWeather = false;
  bool _excerptIntentEnabled = true;
  bool _skipNonFullscreenEditor = false;
  String _exportFormat = 'card';
  String? _defaultAuthor;
  String? _defaultSource;
  List<String> _defaultTagIds = const [];
  bool _todayThoughtsUseAI = true;
  bool _reportInsightsUseAI = false;
  bool _aiCardGenerationEnabled = true;
  bool _requireBiometricForHidden = false;

  /// Simulates unrelated SettingsService notifications (e.g. AI provider,
  /// Hitokoto type, theme, sync toggle).
  void notifyUnrelatedChange() {
    notifyListeners();
  }

  @override
  bool get homeMemoryCardEnabled => _homeMemoryCardEnabled;

  @override
  Future<bool> setHomeMemoryCardEnabled(bool enabled) async {
    if (!enabled && !_homeDailyQuoteCardEnabled) return false;
    _homeMemoryCardEnabled = enabled;
    notifyListeners();
    return true;
  }

  @override
  bool get homeDailyQuoteCardEnabled => _homeDailyQuoteCardEnabled;

  @override
  Future<bool> setHomeDailyQuoteCardEnabled(bool enabled) async {
    if (!enabled && !_homeMemoryCardEnabled) return false;
    _homeDailyQuoteCardEnabled = enabled;
    notifyListeners();
    return true;
  }

  @override
  bool get showFavoriteButton => _showFavoriteButton;

  @override
  Future<void> setShowFavoriteButton(bool enabled) async {
    _showFavoriteButton = enabled;
    notifyListeners();
  }

  @override
  bool get showExactTime => _showExactTime;

  @override
  Future<void> setShowExactTime(bool enabled) async {
    _showExactTime = enabled;
    notifyListeners();
  }

  @override
  bool get showNoteEditTime => _showNoteEditTime;

  @override
  Future<void> setShowNoteEditTime(bool enabled) async {
    _showNoteEditTime = enabled;
    notifyListeners();
  }

  @override
  bool get prioritizeBoldContentInCollapse => _prioritizeBoldContentInCollapse;

  @override
  Future<void> setPrioritizeBoldContentInCollapse(bool enabled) async {
    _prioritizeBoldContentInCollapse = enabled;
    notifyListeners();
  }

  @override
  bool get useLocalQuotesOnly => _useLocalQuotesOnly;

  @override
  Future<void> setUseLocalQuotesOnly(bool enabled) async {
    _useLocalQuotesOnly = enabled;
    notifyListeners();
  }

  @override
  String get offlineQuoteSource => _offlineQuoteSource;

  @override
  Future<void> setOfflineQuoteSource(String source) async {
    _offlineQuoteSource = source;
    notifyListeners();
  }

  @override
  bool get autoAttachLocation => _autoAttachLocation;

  @override
  Future<void> setAutoAttachLocation(bool enabled) async {
    _autoAttachLocation = enabled;
    notifyListeners();
  }

  @override
  bool get autoAttachWeather => _autoAttachWeather;

  @override
  Future<void> setAutoAttachWeather(bool enabled) async {
    _autoAttachWeather = enabled;
    notifyListeners();
  }

  @override
  bool get excerptIntentEnabled => _excerptIntentEnabled;

  @override
  Future<void> setExcerptIntentEnabled(bool enabled) async {
    _excerptIntentEnabled = enabled;
    notifyListeners();
  }

  @override
  bool get skipNonFullscreenEditor => _skipNonFullscreenEditor;

  @override
  Future<void> setSkipNonFullscreenEditor(bool enabled) async {
    _skipNonFullscreenEditor = enabled;
    notifyListeners();
  }

  @override
  String get exportFormat => _exportFormat;

  @override
  Future<void> setExportFormat(String format) async {
    _exportFormat = format;
    notifyListeners();
  }

  @override
  String? get defaultAuthor => _defaultAuthor;

  @override
  Future<void> setDefaultAuthor(String? author) async {
    _defaultAuthor = author;
    notifyListeners();
  }

  @override
  String? get defaultSource => _defaultSource;

  @override
  Future<void> setDefaultSource(String? source) async {
    _defaultSource = source;
    notifyListeners();
  }

  @override
  List<String> get defaultTagIds => _defaultTagIds;

  @override
  Future<void> setDefaultTagIds(List<String> tagIds) async {
    _defaultTagIds = List<String>.unmodifiable(tagIds);
    notifyListeners();
  }

  @override
  bool get todayThoughtsUseAI => _todayThoughtsUseAI;

  @override
  Future<void> setTodayThoughtsUseAI(bool enabled) async {
    _todayThoughtsUseAI = enabled;
    notifyListeners();
  }

  @override
  bool get reportInsightsUseAI => _reportInsightsUseAI;

  @override
  Future<void> setReportInsightsUseAI(bool enabled) async {
    _reportInsightsUseAI = enabled;
    notifyListeners();
  }

  @override
  bool get aiCardGenerationEnabled => _aiCardGenerationEnabled;

  @override
  Future<void> setAICardGenerationEnabled(bool enabled) async {
    _aiCardGenerationEnabled = enabled;
    notifyListeners();
  }

  @override
  bool get requireBiometricForHidden => _requireBiometricForHidden;

  @override
  Future<void> setRequireBiometricForHidden(bool enabled) async {
    _requireBiometricForHidden = enabled;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ControllableClipboardService extends ChangeNotifier
    implements ClipboardService {
  bool _enableClipboardMonitoring = false;

  @override
  bool get enableClipboardMonitoring => _enableClipboardMonitoring;

  @override
  void setEnableClipboardMonitoring(bool value) {
    _enableClipboardMonitoring = value;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const localAuthChannel = MethodChannel('plugins.flutter.io/local_auth');

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(localAuthChannel, (methodCall) async {
      switch (methodCall.method) {
        case 'isDeviceSupported':
        case 'deviceSupportsBiometrics':
        case 'canCheckBiometrics':
          return false;
        case 'getAvailableBiometrics':
          return <String>[];
      }
      return null;
    });
  });

  tearDown(() {
    PreferencesDetailPage.debugOnBuild = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(localAuthChannel, null);
  });

  Future<
      ({
        _ControllableSettingsService settingsService,
        _ControllableClipboardService clipboardService,
        AppLocalizations l10n,
        Map<String, int> buildCounts,
      })> mountPreferencesDetailPage(
    WidgetTester tester, {
    required Size viewportSize,
    bool settle = true,
  }) async {
    tester.view.physicalSize = viewportSize;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final settingsService = _ControllableSettingsService();
    final clipboardService = _ControllableClipboardService();
    addTearDown(settingsService.dispose);
    addTearDown(clipboardService.dispose);

    final buildCounts = <String, int>{};
    PreferencesDetailPage.debugOnBuild = (target) {
      buildCounts[target] = (buildCounts[target] ?? 0) + 1;
    };

    final appTheme = AppTheme();
    await appTheme.setThemeStyle(ThemeStyle.defaultStyle);
    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<SettingsService>.value(value: settingsService),
          ChangeNotifierProvider<ClipboardService>.value(
            value: clipboardService,
          ),
        ],
        child: MaterialApp(
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          theme: appTheme.createLightThemeData(),
          home: const PreferencesDetailPage(excerptIntentSupported: true),
        ),
      ),
    );
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
    }

    return (
      settingsService: settingsService,
      clipboardService: clipboardService,
      l10n: l10n,
      buildCounts: buildCounts,
    );
  }

  testWidgets(
    '10 次无关 SettingsService 通知下页面根部及全部子项重建次数均为 0',
    (tester) async {
      final env = await mountPreferencesDetailPage(
        tester,
        viewportSize: const Size(800, 3200),
      );

      env.buildCounts.clear();

      for (var i = 0; i < 10; i++) {
        env.settingsService.notifyUnrelatedChange();
        await tester.pump();
      }

      expect(env.buildCounts, isEmpty);
    },
  );

  testWidgets(
    '切换 ClipboardService.enableClipboardMonitoring 仅重建剪贴板开关子树',
    (tester) async {
      final env = await mountPreferencesDetailPage(
        tester,
        viewportSize: const Size(800, 3200),
      );

      env.buildCounts.clear();
      env.clipboardService.setEnableClipboardMonitoring(true);
      await tester.pump();

      expect(env.buildCounts, equals(<String, int>{'clipboard_monitoring': 1}));
    },
  );

  testWidgets(
    '单项 SettingsService 变更仅重建对应最小子树，根部与兄弟项重建次数为 0',
    (tester) async {
      final env = await mountPreferencesDetailPage(
        tester,
        viewportSize: const Size(800, 3200),
      );

      // 1. 常用偏好布尔开关
      env.buildCounts.clear();
      await env.settingsService.setShowFavoriteButton(false);
      await tester.pump();
      expect(env.buildCounts, equals(<String, int>{'show_favorite_button': 1}));

      // 2. 离线语录：仅切换 offlineQuoteSource，不重建 use_local_quotes_only
      env.buildCounts.clear();
      await env.settingsService.setOfflineQuoteSource('allNotes');
      await tester.pump();
      expect(env.buildCounts, equals(<String, int>{'offline_quote_source': 1}));

      // 3. 离线语录：仅切换 useLocalQuotesOnly，不重建 offline_quote_source
      env.buildCounts.clear();
      await env.settingsService.setUseLocalQuotesOnly(true);
      await tester.pump();
      expect(
        env.buildCounts,
        equals(<String, int>{'use_local_quotes_only': 1}),
      );

      // 4. 默认标签列表长度变化
      env.buildCounts.clear();
      await env.settingsService.setDefaultTagIds(const ['tag-1', 'tag-2']);
      await tester.pump();
      expect(env.buildCounts, equals(<String, int>{'default_tags': 1}));
      expect(find.text(env.l10n.defaultTagsCount(2)), findsOneWidget);

      // 5. 默认作者文本
      env.buildCounts.clear();
      await env.settingsService.setDefaultAuthor('示例作者');
      await tester.pump();
      expect(env.buildCounts, equals(<String, int>{'default_author': 1}));
      expect(find.text('示例作者'), findsOneWidget);

      // 6. 首页卡片单项开关
      env.buildCounts.clear();
      await env.settingsService.setHomeMemoryCardEnabled(false);
      await tester.pump();
      expect(env.buildCounts, equals(<String, int>{'home_memory_card': 1}));

      // 7. 导出格式下拉项
      env.buildCounts.clear();
      await env.settingsService.setExportFormat('pdf');
      await tester.pump();
      expect(env.buildCounts, equals(<String, int>{'export_format': 1}));

      // 8. AI 快捷开关
      env.buildCounts.clear();
      await env.settingsService.setTodayThoughtsUseAI(false);
      await tester.pump();
      expect(
        env.buildCounts,
        equals(<String, int>{'today_thoughts_use_ai': 1}),
      );
    },
  );

  testWidgets(
    '异步生物识别可用性检测完成后仅更新隐私安全开关子树，不触发根部重建',
    (tester) async {
      final biometricCompleter = Completer<bool>();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(localAuthChannel, (methodCall) async {
        switch (methodCall.method) {
          case 'isDeviceSupported':
          case 'deviceSupportsBiometrics':
          case 'canCheckBiometrics':
            return biometricCompleter.future;
          case 'getAvailableBiometrics':
            return <String>['fingerprint'];
        }
        return null;
      });

      final env = await mountPreferencesDetailPage(
        tester,
        viewportSize: const Size(800, 3200),
        settle: false,
      );

      expect(find.text(env.l10n.biometricNotAvailable), findsOneWidget);
      env.buildCounts.clear();

      biometricCompleter.complete(true);
      await tester.pumpAndSettle();

      expect(
        env.buildCounts,
        equals(<String, int>{'require_biometric_for_hidden': 1}),
      );
      expect(find.text(env.l10n.requireBiometricForHiddenDesc), findsOneWidget);
    },
  );

  testWidgets(
    '受限视口下首屏按区块懒加载：底部 AI 快捷开关与隐私安全区块延迟构建',
    (tester) async {
      final env = await mountPreferencesDetailPage(
        tester,
        viewportSize: const Size(800, 600),
      );

      // 首屏顶部区块已构建
      expect(env.buildCounts['root'] ?? 0, 1);
      expect(env.buildCounts['section_header'] ?? 0, 1);
      expect(env.buildCounts['section_home_cards'] ?? 0, 1);

      // 视口外的底部区块尚未构建
      expect(env.buildCounts['section_ai_quick_toggles'] ?? 0, 0);
      expect(env.buildCounts['section_privacy_security'] ?? 0, 0);

      // 滚动至底部后触发懒加载构建
      final biometricFinder = find.text(env.l10n.requireBiometricForHidden);
      await tester.scrollUntilVisible(
        biometricFinder,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      expect(
        env.buildCounts['section_ai_quick_toggles'] ?? 0,
        greaterThanOrEqualTo(1),
      );
      expect(
        env.buildCounts['section_privacy_security'] ?? 0,
        greaterThanOrEqualTo(1),
      );
    },
  );
}
