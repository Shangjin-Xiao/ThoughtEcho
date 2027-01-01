import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../../models/ai_task.dart';
import '../../models/generated_card.dart';
import '../../models/quote_model.dart';
import '../../utils/ai_language_resolver.dart';
import '../../utils/app_logger.dart';
import '../../utils/string_utils.dart';
import '../ai_service.dart';
import '../settings_service.dart';
import 'ai_card_prompt_selector.dart';
import 'card_generation_strategy.dart';
import 'card_generation_utils.dart';
import 'fallback_card_generation_strategy.dart';
import 'svg_processing_isolate.dart';

class AiCardGenerationStrategy implements CardGenerationStrategy {
  final AIService _aiService;
  final SettingsService _settingsService;

  AiCardGenerationStrategy(this._aiService, this._settingsService);

  @override
  Future<GeneratedCard> generate({
    required Quote note,
    required String brandName,
    required String languageCode,
    String? customStyle,
    bool isRegeneration = false,
    CardType? excludeType,
  }) async {
    final noteId = note.id;
    if (noteId == null || noteId.isEmpty) {
      throw const AICardGenerationException('无法生成卡片：笔记ID为空');
    }

    if (excludeType == CardType.knowledge) {
      AppLogger.i(
        'AI卡片类型（knowledge）被排斥，AI策略自适应回退至Fallback策略',
        source: 'AICardGeneration',
      );
      return FallbackCardGenerationStrategy().generate(
        note: note,
        brandName: brandName,
        languageCode: languageCode,
        customStyle: customStyle,
        isRegeneration: isRegeneration,
        excludeType: excludeType,
      );
    }

    // 1. 先按四层 AI 回复语言策略解析目标语言，保持提示词与 SVG 后处理一致
    final resolvedLang = AILanguageResolver.resolve(
      aiResponseLanguage: _settingsService.aiResponseLanguage,
      appLocaleCode: _settingsService.localeCode,
    );
    final postProcessLang = resolvedLang.isExplicit
        ? _resolveSupportedTemplateLanguage(resolvedLang.customLanguage!)
        : null;
    final effectiveTemplateLang = postProcessLang ?? languageCode;
    final formattedDate = formatPromptDate(
      note.date,
      supportedTemplateLanguage: postProcessLang,
    );

    // 1.1 智能选择最适合的提示词
    var prompt = AICardPromptSelector.selectBestPrompt(
      note,
      customStyle,
      brandName: brandName,
      isRegeneration: isRegeneration,
      languageCode: effectiveTemplateLang,
      formattedDate: formattedDate,
    );

    final String langDirective;
    if (resolvedLang.isExplicit) {
      langDirective =
          'Use ${resolvedLang.effectivePromptLabel} for all footer metadata (date, weather, period). '
          'Do not mix unrelated languages. Keep the note body text verbatim in its original language. '
          'If some info is missing, omit it.';
    } else {
      langDirective =
          'Use the same language as the note content for all footer metadata (date, weather, period). '
          'If the note language is unclear, use ${resolvedLang.fallbackPromptLabel}. '
          'Do not mix unrelated languages. Keep the note body text verbatim in its original language. '
          'If some info is missing, omit it.';
    }

    prompt = '$prompt\n\n### 语言 / Language Constraint\n$langDirective';

    AppLogger.i(
      '开始AI生成SVG卡片，内容长度: ${note.content.length}',
      source: 'AICardGeneration',
    );

    // 2. 调用AI生成SVG
    final svgContent = await _generateSVGContent(prompt);

    // 3. 在后台 isolate 中处理 SVG (清理 + 同语言元数据补全；自定义或不支持的小语种跳过按 UI 语言补全)
    final processingData = AICardProcessingData(
      svgContent: svgContent,
      brandName: brandName,
      date: formattedDate,
      location: note.location,
      weather: note.weather,
      temperature: note.temperature,
      author: note.sourceAuthor,
      source: note.fullSource,
      dayPeriod: note.dayPeriod,
      languageCode: effectiveTemplateLang,
      skipMetadataInjection: postProcessLang == null,
    );

    final result = await compute(processSVGTask, processingData);

    // 4. 重放日志
    for (final log in result.logs) {
      switch (log.level) {
        case 'ERROR':
          AppLogger.e(log.message, source: 'AICardGeneration');
          break;
        case 'WARN':
          AppLogger.w(log.message, source: 'AICardGeneration');
          break;
        case 'INFO':
          AppLogger.i(log.message, source: 'AICardGeneration');
          break;
        case 'DEBUG':
        default:
          AppLogger.d(log.message, source: 'AICardGeneration');
          break;
      }
    }

    final cleanedSVG = result.svg;

    AppLogger.i(
      'AI生成SVG成功，长度: ${cleanedSVG.length}',
      source: 'AICardGeneration',
    );

    // 5. 创建卡片对象（AI生成默认类型：knowledge）
    return GeneratedCard(
      id: const Uuid().v4(),
      noteId: noteId,
      originalContent: StringUtils.removeObjectReplacementChar(note.content),
      svgContent: cleanedSVG,
      type: CardType.knowledge,
      createdAt: DateTime.now(),
      author: note.sourceAuthor,
      source: note.fullSource,
      location: note.location,
      weather: note.weather,
      temperature: note.temperature,
      date: note.date,
      dayPeriod: note.dayPeriod,
    );
  }

  /// 仅在目标语言属于原生支持的模板语种时做本地化日期格式化；
  /// 否则返回原始 ISO 日期（YYYY-MM-DD），避免把英文等 UI 语言日期混入其他语种提示词。
  @visibleForTesting
  static String formatPromptDate(
    String rawDate, {
    required String? supportedTemplateLanguage,
  }) {
    if (supportedTemplateLanguage != null) {
      return CardGenerationUtils.formatDate(
        rawDate,
        languageCode: supportedTemplateLanguage,
      );
    }
    final parsed = DateTime.tryParse(rawDate);
    if (parsed == null) return rawDate;
    final year = parsed.year.toString().padLeft(4, '0');
    final month = parsed.month.toString().padLeft(2, '0');
    final day = parsed.day.toString().padLeft(2, '0');
    return '$year-$month-$day';
  }

  /// 将解析出的语言标签映射至 [CardGenerationUtils] 原生支持的模板语种；
  /// 自定义语言或未内置支持的小语种返回 `null`，由后处理跳过 UI 语言元数据补全。
  static String? _resolveSupportedTemplateLanguage(String languageOrTag) {
    final normalized = languageOrTag.trim().toLowerCase().replaceAll('_', '-');
    if (normalized.isEmpty) return null;
    final parts = normalized.split('-');
    final base = parts.first;
    switch (base) {
      case 'zh':
        // CardGenerationUtils 仅内置简体中文元数据表，繁体变体跳过本地化注入，
        // 避免把简体词（如“多云”）追加到繁体卡片中导致简繁混杂。
        final subtags = parts.skip(1).toSet();
        if (subtags.contains('hant') ||
            subtags.contains('tw') ||
            subtags.contains('hk') ||
            subtags.contains('mo')) {
          return null;
        }
        return 'zh';
      case 'en':
      case 'ja':
      case 'fr':
        return base;
      default:
        return null;
    }
  }

  Future<String> _generateSVGContent(String prompt) async {
    // 检查卡片生成任务对应的 AI 服务是否可用
    if (!await _aiService.hasValidApiKeyAsync(task: AITask.cardGeneration)) {
      throw const AICardGenerationException('请先在设置中配置 API Key');
    }

    try {
      // 获取卡片生成任务生效的 provider
      final multiSettings = _settingsService.multiAISettings;
      final currentProvider = multiSettings.resolveProviderForTask(
        AITask.cardGeneration,
      );

      if (currentProvider == null || !currentProvider.isEnabled) {
        throw const AICardGenerationException('未找到可用的AI提供商配置');
      }

      // 使用专门的SVG生成方法
      final svgContent = await _aiService.generateSVG(
        prompt,
        task: AITask.cardGeneration,
      );

      // 验证生成的SVG是否有效
      if (svgContent.trim().isEmpty) {
        throw const AICardGenerationException('AI返回了空的SVG内容');
      }

      return svgContent;
    } catch (e) {
      AppLogger.e('AI SVG生成失败: $e', error: e, source: 'AICardGeneration');
      rethrow; // 重新抛出异常，让上层处理回退
    }
  }
}
