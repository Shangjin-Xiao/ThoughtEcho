import 'anniversary_participation.dart';
import '../utils/ai_language_sanitizer.dart';

class AppSettings {
  static const Set<int> allowedTrashRetentionDays = {7, 30, 90};
  static const Set<String> _supportedDailyQuoteProviders = {
    'hitokoto',
    'zenquotes',
    'api_ninjas',
    'meigen',
    'kadvice',
  };
  static const Set<String> _supportedApiNinjasCategories = {
    'wisdom',
    'philosophy',
    'life',
    'truth',
    'inspirational',
    'relationships',
    'love',
    'faith',
    'humor',
    'success',
    'courage',
    'happiness',
    'art',
    'writing',
    'fear',
    'nature',
    'time',
    'freedom',
    'death',
    'leadership',
  };

  final String hitokotoType;
  final String dailyQuoteProvider;
  final List<String> apiNinjasCategories;
  final bool clipboardMonitoringEnabled; // 添加剪贴板监控设置
  final int defaultStartPage; // 添加默认启动页面设置，0=首页，1=记录页
  final bool hasCompletedOnboarding; // 添加是否完成引导页的标志
  final bool aiCardGenerationEnabled; // 添加AI卡片生成功能开关
  final bool reportInsightsUseAI; // 新增：周期报告洞察是否使用AI（流式）
  final bool todayThoughtsUseAI; // 新增：今日思考是否使用AI（默认开启）
  final bool prioritizeBoldContentInCollapse; // 新增：折叠时优先显示加粗内容
  final bool showFavoriteButton; // 新增：是否显示心形按钮
  final bool useLocalQuotesOnly; // 新增：仅使用本地笔记作为一言，不请求API
  final String? localeCode; // 新增：语言代码，null 表示跟随系统
  final String? aiResponseLanguage; // AI 回复语言（null 表示自动匹配）
  final bool showExactTime; // 新增：是否在笔记中显示精确时间（时:分）
  final bool showNoteEditTime; // 新增：是否显示笔记编辑时间
  final bool enableHiddenNotes; // 新增：是否启用隐藏笔记功能
  final bool requireBiometricForHidden; // 新增：访问隐藏笔记是否需要生物识别验证
  final bool developerMode; // 新增：开发者模式
  final bool enableFirstOpenScrollPerfMonitor; // 新增：首次打开后首次滑动性能监测
  final bool noteListDisableCardShadows; // 开发者实验：记录页卡片禁用阴影
  final bool noteListDisableBackdropBlur; // 开发者实验：记录页折叠遮罩禁用背景模糊
  final bool addNoteDialogAutoFocus; // 实验：打开添加笔记对话框后是否延迟自动聚焦输入框（默认开启）
  final bool addNoteDialogDeferAutoMetadata; // 实验：是否延迟获取位置/天气元数据（默认关闭）
  final bool autoAttachLocation; // 新增：添加笔记时自动勾选位置
  final bool autoAttachWeather; // 新增：添加笔记时自动勾选天气
  final bool excerptIntentEnabled; // 新增：允许从外部文本摘录到应用
  final String? defaultAuthor; // 新增：默认作者（自动填充）
  final String? defaultSource; // 新增：默认出处（自动填充）
  final List<String> defaultTagIds; // 新增：默认标签 ID 列表（自动填充）
  /// 参与过的周年庆典记录，按届数升序。
  ///
  /// 一周年时这里是个 bool，两周年就分不清「没看过」和「上一届看过」了。存成记录
  /// 列表：每届各自只自动播一次靠它，老用户标记也靠它，之后想做「你从 N 周年起
  /// 就在这里」这类回顾同样从它取。
  final List<AnniversaryParticipation> anniversaryParticipation;
  final bool anniversaryAnimationEnabled; // 庆典动画是否启用（开发者模式控制）

  /// 开发者模式模拟的周年届数，0 表示不模拟、按真实日期判断。
  final int anniversarySimulatedYear;
  final int trashRetentionDays; // 回收站保留天数（7/30/90）
  final String? trashRetentionLastModified; // 回收站保留设置更新时间（UTC ISO）
  final bool skipNonFullscreenEditor; // 新增：跳过非全屏编辑器，直接进入全屏编辑器
  final String offlineQuoteSource;
  final String exportFormat;
  final bool sentryEnabled; // 是否启用 Sentry 诊断与性能上报
  final bool telemetryEnabled; // 是否启用匿名功能改进统计（Aptabase）
  /// 3.7.0 的 Sentry 上报提示弹窗是否显示过。
  ///
  /// 弹窗本身已经被更新说明页取代，这个字段留下来是因为它是**唯一能证明用户
  /// 用过 3.7.0** 的痕迹：`SettingsService.lastSeenReleaseVersion` 在读不到已读
  /// 版本号时靠它推断基线。不要删，也不要再拿它去控制任何弹窗。
  final bool sentryDisclosureShown;
  final String
      noteInsertAnimationType; // 记录页卡片增加/修改动画类型: 'scale'、'slide' 或 'none'

  /// 记录页折叠卡片里媒体的显示方式，取值见 [NoteCardMediaStyle]。
  final String noteCardMediaStyle;

  /// 首页卡片：是否启用「往日回忆」卡片（与 [homeDailyQuoteCardEnabled] 至少保留一个开启）。
  final bool homeMemoryCardEnabled;

  /// 首页卡片：是否启用「每日一言」卡片（与 [homeMemoryCardEnabled] 至少保留一个开启）。
  final bool homeDailyQuoteCardEnabled;

  AppSettings({
    this.hitokotoType = 'a,b,c,d,e,f,g,h,i,j,k', // 默认全选所有类型
    this.dailyQuoteProvider = 'hitokoto',
    this.apiNinjasCategories = const [],
    this.clipboardMonitoringEnabled = false, // 默认不启用剪贴板监控
    this.defaultStartPage = 0, // 默认启动显示首页
    this.hasCompletedOnboarding = false, // 默认未完成引导
    this.aiCardGenerationEnabled = true, // 默认启用AI卡片生成
    this.reportInsightsUseAI = false, // 默认关闭AI洞察，使用本地生成
    this.todayThoughtsUseAI = true, // 默认开启今日思考AI
    this.prioritizeBoldContentInCollapse = false, // 默认关闭优先显示加粗内容
    this.showFavoriteButton = true, // 默认显示心形按钮
    this.useLocalQuotesOnly = false, // 默认允许请求一言API
    this.localeCode, // 默认跟随系统
    String? aiResponseLanguage, // 默认自动匹配
    this.showExactTime = false, // 默认不显示精确时间
    this.showNoteEditTime = false, // 默认不显示笔记编辑时间
    this.enableHiddenNotes = false, // 默认不启用隐藏笔记功能
    this.requireBiometricForHidden = false, // 默认不需要生物识别验证
    this.developerMode = false, // 默认关闭开发者模式
    this.enableFirstOpenScrollPerfMonitor = false, // 默认关闭首次滑动性能监测
    this.noteListDisableCardShadows = false, // 默认保持原始卡片阴影
    this.noteListDisableBackdropBlur = false, // 默认保持折叠遮罩背景模糊
    this.addNoteDialogAutoFocus = true, // 默认延迟自动聚焦
    this.addNoteDialogDeferAutoMetadata = false, // 默认不延迟元数据
    this.autoAttachLocation = false, // 默认不自动勾选位置
    this.autoAttachWeather = false, // 默认不自动勾选天气
    this.excerptIntentEnabled = true, // 默认启用外部摘录入口
    this.defaultAuthor, // 默认无自动填充作者
    this.defaultSource, // 默认无自动填充出处
    this.defaultTagIds = const [], // 默认无自动填充标签
    this.anniversaryParticipation = const [], // 默认没参与过任何一届
    this.anniversaryAnimationEnabled = true, // 默认启用庆典动画
    this.anniversarySimulatedYear = 0, // 默认不模拟
    int? trashRetentionDays, // 回收站保留天数（7/30/90）
    this.trashRetentionLastModified,
    this.skipNonFullscreenEditor = false, // 默认不跳过非全屏编辑器
    this.offlineQuoteSource = 'tagOnly', // 默认仅展示带每日一言标签的笔记
    this.exportFormat = 'card', // 默认精致分享卡片
    this.sentryEnabled = false, // 默认不启用 Sentry 诊断与性能上报
    this.telemetryEnabled = false, // 默认不启用匿名功能统计
    this.sentryDisclosureShown = false, // 默认未显示提示
    this.noteInsertAnimationType = 'slide', // 默认平滑上升
    String noteCardMediaStyle = NoteCardMediaStyle.thumbnail,
    this.homeMemoryCardEnabled = true,
    bool homeDailyQuoteCardEnabled = true,
  })  : aiResponseLanguage = sanitizeAiResponseLanguage(aiResponseLanguage),
        trashRetentionDays = normalizeTrashRetentionDays(trashRetentionDays),
        // 在构造函数里统一兜底，default / copyWith / fromJson 三条路径就都覆盖了。
        // 只在 fromJson 里兜的话，绕过 setNoteCardMediaStyle 的写法
        // （updateAppSettings(appSettings.copyWith(noteCardMediaStyle: x))）
        // 会把非法值写进持久化 JSON。
        noteCardMediaStyle = NoteCardMediaStyle.normalize(noteCardMediaStyle),
        homeDailyQuoteCardEnabled =
            (!homeMemoryCardEnabled && !homeDailyQuoteCardEnabled)
                ? true
                : homeDailyQuoteCardEnabled;

  /// 参与过的庆典届数，升序。由 [anniversaryParticipation] 派生，别单独存一份。
  List<int> get anniversaryShownYears => [
        for (final record in anniversaryParticipation) record.year,
      ];

  static int normalizeTrashRetentionDays(int? days) {
    if (days == null) {
      return 30;
    }
    return allowedTrashRetentionDays.contains(days) ? days : 30;
  }

  Map<String, dynamic> toJson() {
    return {
      'hitokotoType': hitokotoType,
      'dailyQuoteProvider': dailyQuoteProvider,
      'apiNinjasCategories': apiNinjasCategories,
      'clipboardMonitoringEnabled': clipboardMonitoringEnabled,
      'defaultStartPage': defaultStartPage,
      'hasCompletedOnboarding': hasCompletedOnboarding,
      'aiCardGenerationEnabled': aiCardGenerationEnabled,
      'reportInsightsUseAI': reportInsightsUseAI,
      'todayThoughtsUseAI': todayThoughtsUseAI,
      'prioritizeBoldContentInCollapse': prioritizeBoldContentInCollapse,
      'showFavoriteButton': showFavoriteButton,
      'useLocalQuotesOnly': useLocalQuotesOnly,
      'localeCode': localeCode,
      'aiResponseLanguage': aiResponseLanguage,
      'showExactTime': showExactTime,
      'showNoteEditTime': showNoteEditTime,
      'enableHiddenNotes': enableHiddenNotes,
      'requireBiometricForHidden': requireBiometricForHidden,
      'developerMode': developerMode,
      'enableFirstOpenScrollPerfMonitor': enableFirstOpenScrollPerfMonitor,
      'noteListDisableCardShadows': noteListDisableCardShadows,
      'noteListDisableBackdropBlur': noteListDisableBackdropBlur,
      'addNoteDialogAutoFocus': addNoteDialogAutoFocus,
      'addNoteDialogDeferAutoMetadata': addNoteDialogDeferAutoMetadata,
      'autoAttachLocation': autoAttachLocation,
      'autoAttachWeather': autoAttachWeather,
      'excerptIntentEnabled': excerptIntentEnabled,
      'defaultAuthor': defaultAuthor,
      'defaultSource': defaultSource,
      'defaultTagIds': defaultTagIds,
      'anniversaryParticipation':
          anniversaryParticipation.map((e) => e.toJson()).toList(),
      // 旧版本只认这个 bool，降级安装时至少还能识别一周年老用户。
      'anniversaryShown': anniversaryShownYears.contains(1),
      'anniversaryAnimationEnabled': anniversaryAnimationEnabled,
      'anniversarySimulatedYear': anniversarySimulatedYear,
      'trashRetentionDays': trashRetentionDays,
      'trashRetentionLastModified': trashRetentionLastModified,
      'skipNonFullscreenEditor': skipNonFullscreenEditor,
      'offlineQuoteSource': offlineQuoteSource,
      'exportFormat': exportFormat,
      'sentryEnabled': sentryEnabled,
      'telemetryEnabled': telemetryEnabled,
      'sentryDisclosureShown': sentryDisclosureShown,
      'noteInsertAnimationType': noteInsertAnimationType,
      'noteCardMediaStyle': noteCardMediaStyle,
      'homeMemoryCardEnabled': homeMemoryCardEnabled,
      'homeDailyQuoteCardEnabled': homeDailyQuoteCardEnabled,
    };
  }

  static List<String> _readStringList(dynamic value) {
    if (value is! List) {
      return const [];
    }

    return value.whereType<String>().toList();
  }

  static String _readString(dynamic value, String fallback) {
    return value is String ? value : fallback;
  }

  static int _readInt(dynamic value, int fallback) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return fallback;
  }

  /// 读取庆典参与记录，并兼容一周年时期的 `anniversaryShown` 布尔值。
  ///
  /// 旧值只说明「看过一周年动画」，没有时间也没有版本，迁移成一条空信息的记录。
  static List<AnniversaryParticipation> _readAnniversaryParticipation(
    Map<String, dynamic> map,
  ) {
    final raw = map['anniversaryParticipation'];
    if (raw is List) {
      final records = <int, AnniversaryParticipation>{};
      for (final item in raw) {
        final record = AnniversaryParticipation.fromJson(item);
        if (record != null) {
          records[record.year] = record;
        }
      }
      final years = records.keys.toList()..sort();
      return [for (final year in years) records[year]!];
    }
    return map['anniversaryShown'] == true
        ? const [AnniversaryParticipation(year: 1)]
        : const [];
  }

  factory AppSettings.fromJson(Map<String, dynamic> map) {
    final dynamic rawRetentionDays = map['trashRetentionDays'];
    int? parsedRetentionDays;
    if (rawRetentionDays is int) {
      parsedRetentionDays = rawRetentionDays;
    } else if (rawRetentionDays is num) {
      parsedRetentionDays = rawRetentionDays == rawRetentionDays.roundToDouble()
          ? rawRetentionDays.toInt()
          : null;
    } else if (rawRetentionDays is String) {
      parsedRetentionDays = int.tryParse(rawRetentionDays);
    }

    final normalizedProvider = _readString(
      map['dailyQuoteProvider'],
      'hitokoto',
    );
    final normalizedApiNinjasCategories = _readStringList(
      map['apiNinjasCategories'],
    ).where(_supportedApiNinjasCategories.contains).toList(growable: false);

    final homeMemoryCardEnabled = map['homeMemoryCardEnabled'] is bool
        ? map['homeMemoryCardEnabled'] as bool
        : true;
    final rawHomeDailyQuoteCardEnabled =
        map['homeDailyQuoteCardEnabled'] is bool
            ? map['homeDailyQuoteCardEnabled'] as bool
            : true;
    final homeDailyQuoteCardEnabled =
        (!homeMemoryCardEnabled && !rawHomeDailyQuoteCardEnabled)
            ? true
            : rawHomeDailyQuoteCardEnabled;

    return AppSettings(
      hitokotoType: _readString(map['hitokotoType'], 'a,b,c,d,e,f,g,h,i,j,k'),
      dailyQuoteProvider:
          _supportedDailyQuoteProviders.contains(normalizedProvider)
              ? normalizedProvider
              : 'hitokoto',
      apiNinjasCategories: normalizedApiNinjasCategories,
      clipboardMonitoringEnabled: map['clipboardMonitoringEnabled'] ?? false,
      defaultStartPage: map['defaultStartPage'] ?? 0,
      hasCompletedOnboarding: map['hasCompletedOnboarding'] ?? false,
      aiCardGenerationEnabled: map['aiCardGenerationEnabled'] ?? true,
      reportInsightsUseAI: map['reportInsightsUseAI'] ?? false,
      todayThoughtsUseAI: map['todayThoughtsUseAI'] ?? true,
      prioritizeBoldContentInCollapse:
          map['prioritizeBoldContentInCollapse'] ?? false,
      showFavoriteButton: map['showFavoriteButton'] ?? true,
      useLocalQuotesOnly: map['useLocalQuotesOnly'] ?? false,
      localeCode: map['localeCode'] as String?,
      aiResponseLanguage: sanitizeAiResponseLanguage(
        _readString(map['aiResponseLanguage'], ''),
      ),
      showExactTime: map['showExactTime'] ?? false,
      showNoteEditTime: map['showNoteEditTime'] ?? false,
      enableHiddenNotes: map['enableHiddenNotes'] ?? false,
      requireBiometricForHidden: map['requireBiometricForHidden'] ?? false,
      developerMode: map['developerMode'] ?? false,
      enableFirstOpenScrollPerfMonitor:
          map['enableFirstOpenScrollPerfMonitor'] ?? false,
      noteListDisableCardShadows: map['noteListDisableCardShadows'] ?? false,
      noteListDisableBackdropBlur: map['noteListDisableBackdropBlur'] ?? false,
      addNoteDialogAutoFocus: map['addNoteDialogAutoFocus'] ?? true,
      addNoteDialogDeferAutoMetadata:
          map['addNoteDialogDeferAutoMetadata'] ?? false,
      autoAttachLocation: map['autoAttachLocation'] ?? false,
      autoAttachWeather: map['autoAttachWeather'] ?? false,
      excerptIntentEnabled: map['excerptIntentEnabled'] ?? true,
      defaultAuthor: map['defaultAuthor'] as String?,
      defaultSource: map['defaultSource'] as String?,
      defaultTagIds: _readStringList(map['defaultTagIds']),
      anniversaryParticipation: _readAnniversaryParticipation(map),
      anniversaryAnimationEnabled: map['anniversaryAnimationEnabled'] ?? true,
      anniversarySimulatedYear: _readInt(map['anniversarySimulatedYear'], 0),
      trashRetentionDays: parsedRetentionDays,
      trashRetentionLastModified: map['trashRetentionLastModified'] as String?,
      skipNonFullscreenEditor: map['skipNonFullscreenEditor'] ?? false,
      offlineQuoteSource: _readString(map['offlineQuoteSource'], 'tagOnly'),
      exportFormat: _readString(map['exportFormat'], 'card'),
      sentryEnabled: map['sentryEnabled'] ?? false,
      telemetryEnabled: map['telemetryEnabled'] ?? false,
      sentryDisclosureShown: map['sentryDisclosureShown'] ?? false,
      noteInsertAnimationType: _readString(
        map['noteInsertAnimationType'],
        'scale',
      ),
      noteCardMediaStyle: NoteCardMediaStyle.normalize(
        map['noteCardMediaStyle'],
      ),
      homeMemoryCardEnabled: homeMemoryCardEnabled,
      homeDailyQuoteCardEnabled: homeDailyQuoteCardEnabled,
    );
  }

  factory AppSettings.defaultSettings() => AppSettings(
        hitokotoType: 'a,b,c,d,e,f,g,h,i,j,k',
        dailyQuoteProvider: 'hitokoto',
        apiNinjasCategories: const [],
        clipboardMonitoringEnabled: false,
        defaultStartPage: 0,
        hasCompletedOnboarding: false,
        aiCardGenerationEnabled: true,
        reportInsightsUseAI: false,
        todayThoughtsUseAI: true,
        prioritizeBoldContentInCollapse: false,
        showFavoriteButton: true,
        useLocalQuotesOnly: false,
        localeCode: null, // 默认跟随系统
        aiResponseLanguage: null, // 默认自动匹配
        showExactTime: false, // 默认不显示精确时间
        showNoteEditTime: false, // 默认不显示笔记编辑时间
        enableHiddenNotes: false, // 默认不启用隐藏笔记功能
        requireBiometricForHidden: false, // 默认不需要生物识别验证
        developerMode: false, // 默认关闭开发者模式
        enableFirstOpenScrollPerfMonitor: false,
        noteListDisableCardShadows: false,
        noteListDisableBackdropBlur: false,
        addNoteDialogAutoFocus: true, // 默认延迟自动聚焦
        addNoteDialogDeferAutoMetadata: false, // 默认不延迟元数据
        autoAttachLocation: false, // 默认不自动勾选位置
        autoAttachWeather: false, // 默认不自动勾选天气
        excerptIntentEnabled: true,
        defaultAuthor: null,
        defaultSource: null,
        defaultTagIds: const [],
        anniversaryParticipation: const [],
        anniversaryAnimationEnabled: true,
        anniversarySimulatedYear: 0,
        trashRetentionDays: 30,
        trashRetentionLastModified: null,
        skipNonFullscreenEditor: false, // 默认不跳过非全屏编辑器
        offlineQuoteSource: 'tagOnly',
        exportFormat: 'card',
        sentryEnabled: false,
        telemetryEnabled: false,
        sentryDisclosureShown: false,
        noteInsertAnimationType: 'slide',
        noteCardMediaStyle: NoteCardMediaStyle.thumbnail,
        homeMemoryCardEnabled: true,
        homeDailyQuoteCardEnabled: true,
      );

  /// 使用特殊标记来区分"未指定"和"设置为null（跟随系统）"
  AppSettings copyWith({
    String? hitokotoType,
    String? dailyQuoteProvider,
    List<String>? apiNinjasCategories,
    bool? clipboardMonitoringEnabled,
    int? defaultStartPage,
    bool? hasCompletedOnboarding,
    bool? aiCardGenerationEnabled,
    bool? reportInsightsUseAI,
    bool? todayThoughtsUseAI,
    bool? prioritizeBoldContentInCollapse,
    bool? showFavoriteButton,
    bool? useLocalQuotesOnly,
    String? localeCode,
    bool clearLocale = false, // 新增：是否清除 localeCode（设置为跟随系统）
    String? aiResponseLanguage,
    bool clearAiResponseLanguage = false,
    bool? showExactTime,
    bool? showNoteEditTime,
    bool? enableHiddenNotes,
    bool? requireBiometricForHidden,
    bool? developerMode,
    bool? enableFirstOpenScrollPerfMonitor,
    bool? noteListDisableCardShadows,
    bool? noteListDisableBackdropBlur,
    bool? addNoteDialogAutoFocus,
    bool? addNoteDialogDeferAutoMetadata,
    bool? autoAttachLocation,
    bool? autoAttachWeather,
    bool? excerptIntentEnabled,
    String? defaultAuthor,
    bool clearDefaultAuthor = false,
    String? defaultSource,
    bool clearDefaultSource = false,
    List<String>? defaultTagIds,
    List<AnniversaryParticipation>? anniversaryParticipation,
    bool? anniversaryAnimationEnabled,
    int? anniversarySimulatedYear,
    int? trashRetentionDays,
    String? trashRetentionLastModified,
    bool clearTrashRetentionLastModified = false,
    bool? skipNonFullscreenEditor,
    String? offlineQuoteSource,
    String? exportFormat,
    bool? sentryEnabled,
    bool? telemetryEnabled,
    bool? sentryDisclosureShown,
    String? noteInsertAnimationType,
    String? noteCardMediaStyle,
    bool? homeMemoryCardEnabled,
    bool? homeDailyQuoteCardEnabled,
  }) {
    return AppSettings(
      hitokotoType: hitokotoType ?? this.hitokotoType,
      dailyQuoteProvider: dailyQuoteProvider ?? this.dailyQuoteProvider,
      apiNinjasCategories: apiNinjasCategories ?? this.apiNinjasCategories,
      clipboardMonitoringEnabled:
          clipboardMonitoringEnabled ?? this.clipboardMonitoringEnabled,
      defaultStartPage: defaultStartPage ?? this.defaultStartPage,
      hasCompletedOnboarding:
          hasCompletedOnboarding ?? this.hasCompletedOnboarding,
      aiCardGenerationEnabled:
          aiCardGenerationEnabled ?? this.aiCardGenerationEnabled,
      reportInsightsUseAI: reportInsightsUseAI ?? this.reportInsightsUseAI,
      todayThoughtsUseAI: todayThoughtsUseAI ?? this.todayThoughtsUseAI,
      prioritizeBoldContentInCollapse: prioritizeBoldContentInCollapse ??
          this.prioritizeBoldContentInCollapse,
      showFavoriteButton: showFavoriteButton ?? this.showFavoriteButton,
      useLocalQuotesOnly: useLocalQuotesOnly ?? this.useLocalQuotesOnly,
      localeCode: clearLocale ? null : (localeCode ?? this.localeCode),
      aiResponseLanguage: clearAiResponseLanguage
          ? null
          : (aiResponseLanguage ?? this.aiResponseLanguage),
      showExactTime: showExactTime ?? this.showExactTime,
      showNoteEditTime: showNoteEditTime ?? this.showNoteEditTime,
      enableHiddenNotes: enableHiddenNotes ?? this.enableHiddenNotes,
      requireBiometricForHidden:
          requireBiometricForHidden ?? this.requireBiometricForHidden,
      developerMode: developerMode ?? this.developerMode,
      enableFirstOpenScrollPerfMonitor: enableFirstOpenScrollPerfMonitor ??
          this.enableFirstOpenScrollPerfMonitor,
      noteListDisableCardShadows:
          noteListDisableCardShadows ?? this.noteListDisableCardShadows,
      noteListDisableBackdropBlur:
          noteListDisableBackdropBlur ?? this.noteListDisableBackdropBlur,
      addNoteDialogAutoFocus:
          addNoteDialogAutoFocus ?? this.addNoteDialogAutoFocus,
      addNoteDialogDeferAutoMetadata:
          addNoteDialogDeferAutoMetadata ?? this.addNoteDialogDeferAutoMetadata,
      autoAttachLocation: autoAttachLocation ?? this.autoAttachLocation,
      autoAttachWeather: autoAttachWeather ?? this.autoAttachWeather,
      excerptIntentEnabled: excerptIntentEnabled ?? this.excerptIntentEnabled,
      defaultAuthor:
          clearDefaultAuthor ? null : (defaultAuthor ?? this.defaultAuthor),
      defaultSource:
          clearDefaultSource ? null : (defaultSource ?? this.defaultSource),
      defaultTagIds: defaultTagIds ?? this.defaultTagIds,
      anniversaryParticipation:
          anniversaryParticipation ?? this.anniversaryParticipation,
      anniversaryAnimationEnabled:
          anniversaryAnimationEnabled ?? this.anniversaryAnimationEnabled,
      anniversarySimulatedYear:
          anniversarySimulatedYear ?? this.anniversarySimulatedYear,
      trashRetentionDays: normalizeTrashRetentionDays(
        trashRetentionDays ?? this.trashRetentionDays,
      ),
      trashRetentionLastModified: clearTrashRetentionLastModified
          ? null
          : (trashRetentionLastModified ?? this.trashRetentionLastModified),
      skipNonFullscreenEditor:
          skipNonFullscreenEditor ?? this.skipNonFullscreenEditor,
      offlineQuoteSource: offlineQuoteSource ?? this.offlineQuoteSource,
      exportFormat: exportFormat ?? this.exportFormat,
      sentryEnabled: sentryEnabled ?? this.sentryEnabled,
      telemetryEnabled: telemetryEnabled ?? this.telemetryEnabled,
      sentryDisclosureShown:
          sentryDisclosureShown ?? this.sentryDisclosureShown,
      noteInsertAnimationType:
          noteInsertAnimationType ?? this.noteInsertAnimationType,
      noteCardMediaStyle: noteCardMediaStyle ?? this.noteCardMediaStyle,
      homeMemoryCardEnabled:
          homeMemoryCardEnabled ?? this.homeMemoryCardEnabled,
      homeDailyQuoteCardEnabled:
          homeDailyQuoteCardEnabled ?? this.homeDailyQuoteCardEnabled,
    );
  }

  static bool _listEquals<T>(List<T> a, List<T> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is AppSettings &&
        other.hitokotoType == hitokotoType &&
        other.dailyQuoteProvider == dailyQuoteProvider &&
        _listEquals(other.apiNinjasCategories, apiNinjasCategories) &&
        other.clipboardMonitoringEnabled == clipboardMonitoringEnabled &&
        other.defaultStartPage == defaultStartPage &&
        other.hasCompletedOnboarding == hasCompletedOnboarding &&
        other.aiCardGenerationEnabled == aiCardGenerationEnabled &&
        other.reportInsightsUseAI == reportInsightsUseAI &&
        other.todayThoughtsUseAI == todayThoughtsUseAI &&
        other.prioritizeBoldContentInCollapse ==
            prioritizeBoldContentInCollapse &&
        other.showFavoriteButton == showFavoriteButton &&
        other.useLocalQuotesOnly == useLocalQuotesOnly &&
        other.localeCode == localeCode &&
        other.aiResponseLanguage == aiResponseLanguage &&
        other.showExactTime == showExactTime &&
        other.showNoteEditTime == showNoteEditTime &&
        other.enableHiddenNotes == enableHiddenNotes &&
        other.requireBiometricForHidden == requireBiometricForHidden &&
        other.developerMode == developerMode &&
        other.enableFirstOpenScrollPerfMonitor ==
            enableFirstOpenScrollPerfMonitor &&
        other.noteListDisableCardShadows == noteListDisableCardShadows &&
        other.noteListDisableBackdropBlur == noteListDisableBackdropBlur &&
        other.addNoteDialogAutoFocus == addNoteDialogAutoFocus &&
        other.addNoteDialogDeferAutoMetadata ==
            addNoteDialogDeferAutoMetadata &&
        other.autoAttachLocation == autoAttachLocation &&
        other.autoAttachWeather == autoAttachWeather &&
        other.excerptIntentEnabled == excerptIntentEnabled &&
        other.defaultAuthor == defaultAuthor &&
        other.defaultSource == defaultSource &&
        _listEquals(other.defaultTagIds, defaultTagIds) &&
        _listEquals(other.anniversaryParticipation, anniversaryParticipation) &&
        other.anniversaryAnimationEnabled == anniversaryAnimationEnabled &&
        other.anniversarySimulatedYear == anniversarySimulatedYear &&
        other.trashRetentionDays == trashRetentionDays &&
        other.trashRetentionLastModified == trashRetentionLastModified &&
        other.skipNonFullscreenEditor == skipNonFullscreenEditor &&
        other.offlineQuoteSource == offlineQuoteSource &&
        other.exportFormat == exportFormat &&
        other.sentryEnabled == sentryEnabled &&
        other.telemetryEnabled == telemetryEnabled &&
        other.sentryDisclosureShown == sentryDisclosureShown &&
        other.noteInsertAnimationType == noteInsertAnimationType &&
        other.noteCardMediaStyle == noteCardMediaStyle &&
        other.homeMemoryCardEnabled == homeMemoryCardEnabled &&
        other.homeDailyQuoteCardEnabled == homeDailyQuoteCardEnabled;
  }

  @override
  int get hashCode => Object.hashAll([
        hitokotoType,
        dailyQuoteProvider,
        Object.hashAll(apiNinjasCategories),
        clipboardMonitoringEnabled,
        defaultStartPage,
        hasCompletedOnboarding,
        aiCardGenerationEnabled,
        reportInsightsUseAI,
        todayThoughtsUseAI,
        prioritizeBoldContentInCollapse,
        showFavoriteButton,
        useLocalQuotesOnly,
        localeCode,
        aiResponseLanguage,
        showExactTime,
        showNoteEditTime,
        enableHiddenNotes,
        requireBiometricForHidden,
        developerMode,
        enableFirstOpenScrollPerfMonitor,
        noteListDisableCardShadows,
        noteListDisableBackdropBlur,
        addNoteDialogAutoFocus,
        addNoteDialogDeferAutoMetadata,
        autoAttachLocation,
        autoAttachWeather,
        excerptIntentEnabled,
        defaultAuthor,
        defaultSource,
        Object.hashAll(defaultTagIds),
        Object.hashAll(anniversaryParticipation),
        anniversaryAnimationEnabled,
        anniversarySimulatedYear,
        trashRetentionDays,
        trashRetentionLastModified,
        skipNonFullscreenEditor,
        offlineQuoteSource,
        exportFormat,
        sentryEnabled,
        telemetryEnabled,
        sentryDisclosureShown,
        noteInsertAnimationType,
        noteCardMediaStyle,
        homeMemoryCardEnabled,
        homeDailyQuoteCardEnabled,
      ]);
}

/// 记录页折叠卡片里媒体的显示方式。
///
/// 三种版式换的只是「媒体画在哪、画多大」，正文渲染路径完全一致。开发者模式下
/// 可切换，用来对着真实笔记比较取舍：
///
/// - [thumbnail]：媒体摘出正文，画成卡片右侧的方形缩略图。**只有它能保证
///   「有媒体就一定看得见」**——另外两种在正文较长时媒体会被折叠高度截掉。
///   `BoxFit.cover` 居中裁切，辨识度也最高。
/// - [inline]：媒体留在正文原位，由 Quill 按 delta 顺序渲染（旧版式）。图文顺序
///   完全保真，代价是媒体重新受制于富文本物化时序，且音视频会在滚动列表里
///   实例化播放器。
/// - [banner]：媒体摘出正文，画成卡片顶部的通栏图。位置归一化、照片是主角，
///   适合「一张图 + 一句话」为主的用法；单张解码开销也最大。
abstract final class NoteCardMediaStyle {
  static const String thumbnail = 'thumbnail';
  static const String inline = 'inline';
  static const String banner = 'banner';

  static const List<String> values = [thumbnail, inline, banner];

  /// 读设置时兜底：历史数据、手改配置或未来删掉的取值一律回落到 [thumbnail]。
  static String normalize(Object? raw) {
    final value = raw?.toString();
    return values.contains(value) ? value! : thumbnail;
  }
}
