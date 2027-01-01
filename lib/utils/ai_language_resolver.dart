import 'dart:ui' show Locale, PlatformDispatcher;

import '../models/quote_model.dart';
import 'ai_language_sanitizer.dart';
import 'localization_resolver.dart';
import 'string_utils.dart';
import 'untrusted_text.dart';

/// 解析后的 AI 回复语言配置。
class ResolvedAILanguage {
  const ResolvedAILanguage({
    required this.customLanguage,
    required this.fallbackLocaleTag,
  });

  /// 用户显式设置的 AI 回复语言（null 表示自动匹配）。
  final String? customLanguage;

  /// 无显式设置且内容无法判定语言时的回退语言标签（例如 `cs-CZ`、`en`、`zh`）。
  final String fallbackLocaleTag;

  /// 是否为用户显式锁定语言。
  bool get isExplicit => customLanguage != null;

  /// 面向提示词的可读语言描述。
  String get effectivePromptLabel => AILanguageResolver.promptLabelForLanguage(
        customLanguage ?? fallbackLocaleTag,
      );

  /// 面向提示词的回退语言描述。
  String get fallbackPromptLabel =>
      AILanguageResolver.promptLabelForLanguage(fallbackLocaleTag);

  /// 供周期洞察等缓存签名使用的稳定语言键。
  String get cacheSignatureKey {
    if (customLanguage != null) {
      return 'custom:${Uri.encodeComponent(customLanguage!)}';
    }
    return 'auto:${Uri.encodeComponent(fallbackLocaleTag)}';
  }
}

/// 统一的 AI 回复语言解析器与清洗工具。
///
/// 区分两套语言概念：
/// - **UI 有效语言**（[resolveEffectiveUiLocale]）：受限于应用内置的 8 个 ARB 语种，
///   用于本地兜底模板和枚举展示；
/// - **AI 兜底语言**（[resolveFallbackLocaleTag]）：保留设备原生系统语言
///   （如 `cs-CZ`、`pl-PL`、`vi-VN`），不截断到 UI 语种，绝不把 `null` 误当中文。
class AILanguageResolver {
  const AILanguageResolver._();

  /// 自定义语言输入最大长度（按 Unicode 码点计数）。
  static const int maxCustomLanguageLength = maxAiCustomLanguageLength;

  /// 预置快捷语言代码（与 App 支持语种一致）。
  static const List<String> presetCodes = <String>[
    'zh',
    'zh-Hant',
    'en',
    'ja',
    'ko',
    'es',
    'fr',
    'de',
  ];

  static const Map<String, String> _presetNativeLabels = <String, String>{
    'zh': '简体中文',
    'zh-Hant': '繁體中文',
    'en': 'English',
    'ja': '日本語',
    'ko': '한국어',
    'es': 'Español',
    'fr': 'Français',
    'de': 'Deutsch',
  };

  static const Map<String, String> _presetPromptLabels = <String, String>{
    'zh': 'Simplified Chinese (简体中文)',
    'zh-hant': 'Traditional Chinese (繁體中文)',
    'zh-tw': 'Traditional Chinese (繁體中文)',
    'zh-hk': 'Traditional Chinese (繁體中文)',
    'zh-mo': 'Traditional Chinese (繁體中文)',
    'zh-cn': 'Simplified Chinese (简体中文)',
    'zh-hans': 'Simplified Chinese (简体中文)',
    'en': 'English',
    'ja': 'Japanese (日本語)',
    'ko': 'Korean (한국어)',
    'es': 'Spanish (Español)',
    'fr': 'French (Français)',
    'de': 'German (Deutsch)',
  };

  static final RegExp _multiWhitespaceRegex = RegExp(r'\s+');
  static final RegExp _urlOnlyRegex = RegExp(
    r'^(?:(?:https?|ftp)://|www\.|[a-z0-9-]+(?:\.[a-z0-9-]+)*\.[a-z]{2,}(?::\d+)?(?:/\S*)?)\S*$',
    caseSensitive: false,
  );
  static final RegExp _linguisticCharRegex = RegExp(
    r'[\p{L}\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]',
    unicode: true,
  );

  /// 清洗并规范化用户输入的 AI 回复语言偏好。
  ///
  /// - `null`、空白或 `auto`（大小写不敏感）均归一为 `null`（自动匹配）；
  /// - 去除换行、控制字符与常见提示词定界符（`<>`、反引号、花括号等）；
  /// - 按 Unicode 码点截断至 [maxCustomLanguageLength] 字符以内。
  static String? sanitizeResponseLanguage(String? raw) =>
      sanitizeAiResponseLanguage(raw);

  /// 是否为内置预置快捷语言代码。
  static bool isPresetCode(String? value) {
    if (value == null) return false;
    return _presetNativeLabels.containsKey(value);
  }

  /// 返回预置语言代码的原生展示名；非预置值原样返回。
  static String displayLabel(String language) {
    return _presetNativeLabels[language] ?? language;
  }

  /// 将语言代码或自由输入转换为模型容易准确识别的语言描述。
  static String promptLabelForLanguage(String codeOrCustom) {
    final normalized = codeOrCustom.trim();
    if (normalized.isEmpty) return 'English';
    final lower = normalized.toLowerCase().replaceAll('_', '-');
    final exact = _presetPromptLabels[lower];
    if (exact != null) return exact;
    final base = lower.split('-').first;
    if (base == 'zh') {
      if (lower.contains('hant') ||
          lower.contains('tw') ||
          lower.contains('hk') ||
          lower.contains('mo')) {
        return 'Traditional Chinese (繁體中文)';
      }
      return 'Simplified Chinese (简体中文)';
    }
    if (lower.contains('-') && _presetPromptLabels.containsKey(base)) {
      return '${_presetPromptLabels[base]} ($normalized)';
    }
    return normalized;
  }

  /// 解析原生设备系统语言，不截断到应用 UI 支持的 8 个语种。
  static Locale resolveRawSystemLocale({Locale? systemLocaleOverride}) {
    if (systemLocaleOverride != null) {
      return systemLocaleOverride;
    }
    final locales = PlatformDispatcher.instance.locales;
    if (locales.isNotEmpty) {
      return locales.first;
    }
    return PlatformDispatcher.instance.locale;
  }

  /// 解析 AI 回退语言标签：
  /// - 若用户在 App 内显式选择了界面语言（[appLocaleCode] 非空），返回该代码；
  /// - 若用户保持「跟随系统」（[appLocaleCode] 为空），返回原生系统语言标签（如 `cs-CZ`）。
  static String resolveFallbackLocaleTag({
    String? appLocaleCode,
    Locale? systemLocaleOverride,
  }) {
    final trimmedApp = appLocaleCode?.trim();
    if (trimmedApp != null && trimmedApp.isNotEmpty) {
      return trimmedApp.replaceAll('_', '-');
    }
    final rawLocale = resolveRawSystemLocale(
      systemLocaleOverride: systemLocaleOverride,
    );
    final tag = rawLocale.toLanguageTag().trim();
    if (tag.isEmpty || tag.toLowerCase() == 'und') {
      return 'en';
    }
    return tag;
  }

  /// 解析面向本地兜底模板的有效 UI 语言（受限于 AppLocalizations 支持列表）。
  ///
  /// 修复过去把 `null` 误当中文的缺陷：跟随系统时交由 [resolveEffectiveLocale]
  /// 依据设备系统语言协商，未支持的语种（如捷克语）回退英文 `en`。
  static Locale resolveEffectiveUiLocale({
    String? appLocaleCode,
    List<Locale>? systemLocalesOverride,
  }) {
    final systemLocales =
        systemLocalesOverride ?? PlatformDispatcher.instance.locales;
    return resolveEffectiveLocale(
      preferredLocale: parseLocale(appLocaleCode),
      systemLocales: systemLocales.isNotEmpty ? systemLocales : null,
    );
  }

  /// 综合用户 AI 回复语言设置与 App/系统语言，产出结构化结果。
  static ResolvedAILanguage resolve({
    String? aiResponseLanguage,
    String? appLocaleCode,
    Locale? systemLocaleOverride,
  }) {
    final custom = sanitizeResponseLanguage(aiResponseLanguage);
    final fallback = resolveFallbackLocaleTag(
      appLocaleCode: appLocaleCode,
      systemLocaleOverride: systemLocaleOverride,
    );
    return ResolvedAILanguage(
      customLanguage: custom,
      fallbackLocaleTag: fallback,
    );
  }

  /// 计算周期洞察等缓存签名所需的语言键。
  static String cacheSignatureKey({
    String? aiResponseLanguage,
    String? appLocaleCode,
    Locale? systemLocaleOverride,
  }) {
    return resolve(
      aiResponseLanguage: aiResponseLanguage,
      appLocaleCode: appLocaleCode,
      systemLocaleOverride: systemLocaleOverride,
    ).cacheSignatureKey;
  }

  /// 面向遥测的脱敏桶值（绝不上报自由输入原文）。
  static String telemetryBucket(String? aiResponseLanguage) {
    final sanitized = sanitizeResponseLanguage(aiResponseLanguage);
    if (sanitized == null) return 'auto';
    if (isPresetCode(sanitized)) return sanitized;
    return 'custom';
  }

  /// 从笔记列表中筛选**原创笔记**的短摘样本，供「今日思考」或「空周期洞察」识别写作语言。
  ///
  /// 严格经 [Quote.isOriginal] 过滤：
  /// - 排除任何带他人作者/出处的摘录（`excerpt`），绝不拿外文摘录凑数；
  /// - 兼容用户自填昵称/默认作者/笔名；
  /// - 跳过空文本、纯链接或缺乏有效语言文字的片段；
  /// - 若没有任何符合条件的原创笔记，返回空列表（调用方回退至原生 OS / 自定义语言）。
  static List<String> selectRecentOriginalSnippets(
    Iterable<Quote> quotes, {
    String? userNickname,
    String? defaultAuthor,
    String? defaultSource,
    Iterable<String>? userAliases,
    int maxCount = 3,
    int maxCharsPerSnippet = 100,
  }) {
    if (maxCount <= 0 || maxCharsPerSnippet <= 0) {
      return const <String>[];
    }
    final result = <String>[];
    for (final quote in quotes) {
      if (result.length >= maxCount) break;
      if (!quote.isOriginal(
        userNickname: userNickname,
        defaultAuthor: defaultAuthor,
        defaultSource: defaultSource,
        userAliases: userAliases,
      )) {
        continue;
      }
      final rawText = StringUtils.removeObjectReplacementChar(quote.content)
          .replaceAll(_multiWhitespaceRegex, ' ')
          .trim();
      if (rawText.isEmpty || _urlOnlyRegex.hasMatch(rawText)) {
        continue;
      }
      if (_linguisticCharRegex.allMatches(rawText).length < 2) {
        continue;
      }
      final runes = rawText.runes;
      final clamped = runes.length <= maxCharsPerSnippet
          ? rawText
          : (maxCharsPerSnippet <= 1
              ? String.fromCharCodes(runes.take(maxCharsPerSnippet))
              : '${String.fromCharCodes(runes.take(maxCharsPerSnippet - 1)).trim()}…');
      final escaped = escapeUntrustedText(clamped)
          .replaceAll('<', '＜')
          .replaceAll('>', '＞');
      if (escaped.isNotEmpty) {
        result.add(escaped);
      }
    }
    return List<String>.unmodifiable(result);
  }

  /// 分页加载并筛选**原创笔记**短摘，避免最近若干条被摘录或纯链接占满时漏掉更早的原创样本。
  ///
  /// [onFirstPage] 在拉取到第一页后立即回调，方便调用方复用同一批数据读取最新笔记时间，
  /// 避免额外查库。
  static Future<List<String>> loadRecentOriginalSnippets({
    required Future<List<Quote>> Function(int offset, int limit) fetchPage,
    String? userNickname,
    String? defaultAuthor,
    String? defaultSource,
    Iterable<String>? userAliases,
    int maxCount = 3,
    int maxCharsPerSnippet = 100,
    int pageSize = 20,
    int maxPages = 10,
    void Function(List<Quote> firstPage)? onFirstPage,
    bool Function()? shouldCancel,
  }) async {
    if (maxCount <= 0 ||
        maxCharsPerSnippet <= 0 ||
        pageSize <= 0 ||
        maxPages <= 0) {
      return const <String>[];
    }
    final collected = <String>[];
    for (var page = 0; page < maxPages && collected.length < maxCount; page++) {
      if (shouldCancel?.call() ?? false) {
        break;
      }
      final batch = await fetchPage(page * pageSize, pageSize);
      if (shouldCancel?.call() ?? false) {
        break;
      }
      if (page == 0) {
        onFirstPage?.call(batch);
      }
      if (batch.isEmpty) {
        break;
      }
      final remaining = maxCount - collected.length;
      final snippets = selectRecentOriginalSnippets(
        batch,
        userNickname: userNickname,
        defaultAuthor: defaultAuthor,
        defaultSource: defaultSource,
        userAliases: userAliases,
        maxCount: remaining,
        maxCharsPerSnippet: maxCharsPerSnippet,
      );
      collected.addAll(snippets);
      if (batch.length < pageSize) {
        break;
      }
    }
    return List<String>.unmodifiable(collected);
  }
}
