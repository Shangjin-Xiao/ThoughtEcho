import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../extensions/note_tag_localization_extension.dart';
import '../gen_l10n/app_localizations.dart';
import '../models/note_tag.dart';
import '../services/biometric_service.dart';
import '../services/clipboard_service.dart';
import '../services/database_service.dart';
import '../services/excerpt_intent_service.dart';
import '../services/settings_service.dart';
import '../utils/app_logger.dart';
import '../utils/icon_utils.dart';
import '../widgets/app_snackbar.dart';
import 'ai_settings_page.dart';
import '../theme/theme_style.dart';

/// 二级设置页：整合常用偏好与AI快捷开关
class PreferencesDetailPage extends StatefulWidget {
  /// Debug-only callback invoked when `PreferencesDetailPage` or its isolated
  /// subtrees build, used by widget tests to assert rebuild isolation.
  @visibleForTesting
  static void Function(String target)? debugOnBuild;

  /// [excerptIntentSupported] 只给测试用：不传就按真实平台判断
  /// （「摘录到心迹」只有 Android 原生侧实现）。
  const PreferencesDetailPage({super.key, this.excerptIntentSupported});

  final bool? excerptIntentSupported;

  @override
  State<PreferencesDetailPage> createState() => _PreferencesDetailPageState();
}

class _PreferencesDetailPageState extends State<PreferencesDetailPage> {
  static const int _sectionCount = 6;

  final BiometricService _biometricService = BiometricService();
  final ValueNotifier<bool> _biometricAvailable = ValueNotifier<bool>(false);

  @override
  void initState() {
    super.initState();
    _checkBiometricAvailability();
  }

  @override
  void dispose() {
    _biometricAvailable.dispose();
    super.dispose();
  }

  Future<void> _checkBiometricAvailability() async {
    final available = await _biometricService.isBiometricAvailable();
    if (mounted) {
      _biometricAvailable.value = available;
    }
  }

  @override
  Widget build(BuildContext context) {
    assert(() {
      PreferencesDetailPage.debugOnBuild?.call('root');
      return true;
    }());
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = AppLocalizations.of(context);

    return Scaffold(
      backgroundColor: colorScheme.surface,
      appBar: AppBar(
        title: Text(l10n.prefSettingsTitle),
        centerTitle: true,
        backgroundColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded),
          tooltip: MaterialLocalizations.of(context).backButtonTooltip,
          onPressed: () => Navigator.of(context).pop(),
        ),
      ),
      body: ListView.builder(
        padding: const EdgeInsets.all(16),
        itemCount: _sectionCount,
        itemBuilder: _buildSection,
      ),
    );
  }

  Widget _buildSection(BuildContext context, int index) {
    switch (index) {
      case 0:
        return _buildHeaderSection(context);
      case 1:
        return Padding(
          padding: const EdgeInsets.only(bottom: 24),
          child: _buildHomeCardsSection(context),
        );
      case 2:
        return _buildCommonPreferencesSection(context);
      case 3:
        return _buildNoteAutoFillSection(context);
      case 4:
        return _buildAiQuickTogglesSection(context);
      case 5:
        return _buildPrivacySecuritySection(context);
      default:
        return const SizedBox.shrink();
    }
  }

  Widget _buildHeaderSection(BuildContext context) {
    assert(() {
      PreferencesDetailPage.debugOnBuild?.call('section_header');
      return true;
    }());
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final l10n = AppLocalizations.of(context);

    // 头部说明。
    //
    // 原来这里是 primaryContainer → 同色 80% 透明的对角渐变。两个问题：
    // 渐变本身是 DESIGN.md 明令排除的装饰手段；而且 80% 那一头是**和页面
    // 底色混出来的**，纸墨风格下 primaryContainer 与底纸本来就只差一点，
    // 混完右下角几乎就是底色，整块卡片看着像没画完。实色 + 一道描边，
    // 层次由「块和纸的边界」给，不由光晕给。
    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: colorScheme.primaryContainer,
          borderRadius:
              BorderRadius.circular(AppShapeTokens.of(context).cardRadius),
          border: Border.all(color: colorScheme.outlineVariant),
          boxShadow: AppShapeTokens.of(context).restShadow,
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: colorScheme.primary,
                borderRadius: BorderRadius.circular(
                    AppShapeTokens.of(context).buttonRadius),
              ),
              child: Icon(
                Icons.tune,
                color: colorScheme.onPrimary,
                size: 24,
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.personalizationSettings,
                    style: theme.textTheme.titleMedium
                        ?.copyWith(color: colorScheme.onPrimaryContainer),
                  ),
                  const SizedBox(height: 4),
                  // 不压透明度：onPrimaryContainer 的取值是按「落在
                  // primaryContainer 上」验过对比度的，乘 0.8 等于把验算结果
                  // 作废，而层级已经由字号（titleMedium / bodyMedium）给了。
                  Text(
                    l10n.personalizationSettingsDesc,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onPrimaryContainer,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCommonPreferencesSection(BuildContext context) {
    assert(() {
      PreferencesDetailPage.debugOnBuild?.call('section_common_preferences');
      return true;
    }());
    final l10n = AppLocalizations.of(context);

    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 常用偏好
          _buildSectionHeader(
            context,
            l10n.commonPreferences,
            Icons.settings_outlined,
          ),
          const SizedBox(height: 12),
          _buildPreferenceCard(
            context,
            children: [
              Selector<ClipboardService, bool>(
                selector: (_, clipboard) => clipboard.enableClipboardMonitoring,
                builder: (context, enabled, _) {
                  assert(() {
                    PreferencesDetailPage.debugOnBuild
                        ?.call('clipboard_monitoring');
                    return true;
                  }());
                  return _buildSwitchTile(
                    context: context,
                    title: l10n.clipboardMonitoring,
                    subtitle: l10n.clipboardMonitoringDesc,
                    icon: Icons.content_paste_outlined,
                    value: enabled,
                    onChanged: (v) => context
                        .read<ClipboardService>()
                        .setEnableClipboardMonitoring(v),
                  );
                },
              ),
              _buildDivider(),
              _buildSettingsSwitchTile(
                debugTarget: 'show_favorite_button',
                title: l10n.showFavoriteButton,
                subtitle: l10n.showFavoriteButtonDesc,
                icon: Icons.favorite_outline,
                selector: (s) => s.showFavoriteButton,
                onChanged: (s, v) => s.setShowFavoriteButton(v),
              ),
              _buildDivider(),
              _buildSettingsSwitchTile(
                debugTarget: 'show_exact_time',
                title: l10n.showExactTime,
                subtitle: l10n.showExactTimeDesc,
                icon: Icons.access_time,
                selector: (s) => s.showExactTime,
                onChanged: (s, v) => s.setShowExactTime(v),
              ),
              _buildDivider(),
              _buildSettingsSwitchTile(
                debugTarget: 'show_note_edit_time',
                title: l10n.showNoteEditTime,
                subtitle: l10n.showNoteEditTimeDesc,
                icon: Icons.edit_calendar_outlined,
                selector: (s) => s.showNoteEditTime,
                onChanged: (s, v) => s.setShowNoteEditTime(v),
              ),
              _buildDivider(),
              _buildSettingsSwitchTile(
                debugTarget: 'prioritize_bold_content',
                title: l10n.prioritizeBoldContent,
                subtitle: l10n.prioritizeBoldContentDesc,
                icon: Icons.format_bold,
                selector: (s) => s.prioritizeBoldContentInCollapse,
                onChanged: (s, v) => s.setPrioritizeBoldContentInCollapse(v),
              ),
              _buildDivider(),
              _buildOfflineQuoteSourceSection(context, l10n: l10n),
              _buildDivider(),
              _buildSettingsSwitchTile(
                debugTarget: 'auto_attach_location',
                title: l10n.settingsAutoAttachLocation,
                subtitle: l10n.settingsAutoAttachLocationDesc,
                icon: Icons.location_on_outlined,
                selector: (s) => s.autoAttachLocation,
                onChanged: (s, v) => s.setAutoAttachLocation(v),
              ),
              _buildDivider(),
              _buildSettingsSwitchTile(
                debugTarget: 'auto_attach_weather',
                title: l10n.settingsAutoAttachWeather,
                subtitle: l10n.settingsAutoAttachWeatherDesc,
                icon: Icons.cloud_outlined,
                selector: (s) => s.autoAttachWeather,
                onChanged: (s, v) => s.setAutoAttachWeather(v),
              ),
              _buildDivider(),
              // 「摘录到心迹」只有 Android 原生侧实现，其他平台不展示该开关。
              if (ExcerptIntentService(
                supported: widget.excerptIntentSupported,
              ).isSupported) ...[
                _buildSettingsSwitchTile(
                  debugTarget: 'excerpt_intent_enabled',
                  title: l10n.excerptIntentEnabled,
                  subtitle: l10n.excerptIntentEnabledDesc,
                  icon: Icons.short_text_rounded,
                  selector: (s) => s.excerptIntentEnabled,
                  onChanged: (s, v) => s.setExcerptIntentEnabled(v),
                ),
                _buildDivider(),
              ],
              _buildSettingsSwitchTile(
                debugTarget: 'skip_non_fullscreen_editor',
                title: l10n.skipNonFullscreenEditor,
                subtitle: l10n.skipNonFullscreenEditorDesc,
                icon: Icons.fullscreen_outlined,
                selector: (s) => s.skipNonFullscreenEditor,
                onChanged: (s, v) => s.setSkipNonFullscreenEditor(v),
              ),
              _buildDivider(),
              _buildExportFormatTile(context, l10n: l10n),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildExportFormatTile(
    BuildContext context, {
    required AppLocalizations l10n,
  }) {
    return Selector<SettingsService, String>(
      selector: (_, settings) => settings.exportFormat,
      builder: (context, exportFormat, _) {
        assert(() {
          PreferencesDetailPage.debugOnBuild?.call('export_format');
          return true;
        }());
        final theme = Theme.of(context);
        final shapeTokens = AppShapeTokens.of(context);
        final effectiveFormat = const ['card', 'pdf'].contains(exportFormat)
            ? exportFormat
            : 'card';
        final isPdf = effectiveFormat == 'pdf';

        return ListTile(
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
          leading: Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: isPdf
                  ? theme.colorScheme.primaryContainer
                  : theme.colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(shapeTokens.buttonRadius),
            ),
            child: Icon(
              Icons.output_outlined,
              color: isPdf
                  ? theme.colorScheme.onPrimaryContainer
                  : theme.colorScheme.onSurfaceVariant,
              size: 20,
            ),
          ),
          title: Text(
            l10n.exportFormatLabel,
            style: theme.textTheme.titleSmall,
          ),
          subtitle: Text(
            l10n.exportFormatDesc,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          trailing: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              value: effectiveFormat,
              dropdownColor: theme.colorScheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(shapeTokens.inputRadius),
              style: theme.textTheme.bodyMedium
                  ?.copyWith(color: theme.colorScheme.onSurface),
              onChanged: (String? newValue) {
                final settings = context.read<SettingsService>();
                if (newValue != null && newValue != settings.exportFormat) {
                  settings.setExportFormat(newValue);
                  if (newValue == 'pdf') {
                    AppSnackBar.warning(
                      context,
                      l10n.pdfExportExperimentalWarning,
                    );
                  }
                }
              },
              items: [
                DropdownMenuItem(
                  value: 'card',
                  child: Text(l10n.exportFormatCard),
                ),
                DropdownMenuItem(
                  value: 'pdf',
                  child: Text(l10n.exportFormatPdf),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildNoteAutoFillSection(BuildContext context) {
    assert(() {
      PreferencesDetailPage.debugOnBuild?.call('section_note_auto_fill');
      return true;
    }());
    final l10n = AppLocalizations.of(context);

    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 笔记默认填充
          _buildSectionHeader(
            context,
            l10n.noteAutoFillSection,
            Icons.edit_note_outlined,
          ),
          const SizedBox(height: 12),
          _buildPreferenceCard(
            context,
            children: [
              _buildSettingsTextTile(
                debugTarget: 'default_author',
                title: l10n.defaultAuthor,
                emptySubtitle: l10n.defaultAuthorDesc,
                icon: Icons.person_outline,
                hintText: l10n.defaultAuthorHint,
                selector: (s) => s.defaultAuthor,
                onSave: (s, value) => s.setDefaultAuthor(value),
              ),
              _buildDivider(),
              _buildSettingsTextTile(
                debugTarget: 'default_source',
                title: l10n.defaultSource,
                emptySubtitle: l10n.defaultSourceDesc,
                icon: Icons.book_outlined,
                hintText: l10n.defaultSourceHint,
                selector: (s) => s.defaultSource,
                onSave: (s, value) => s.setDefaultSource(value),
              ),
              _buildDivider(),
              _buildTagSettingTile(context: context, l10n: l10n),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAiQuickTogglesSection(BuildContext context) {
    assert(() {
      PreferencesDetailPage.debugOnBuild?.call('section_ai_quick_toggles');
      return true;
    }());
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);

    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // AI 快捷开关
          _buildSectionHeader(
            context,
            l10n.aiSmartFeatures,
            Icons.auto_awesome_outlined,
          ),
          const SizedBox(height: 12),
          _buildPreferenceCard(
            context,
            children: [
              _buildSettingsSwitchTile(
                debugTarget: 'today_thoughts_use_ai',
                title: l10n.aiGenerateDailyPrompt,
                subtitle: l10n.aiGenerateDailyPromptDesc,
                icon: Icons.lightbulb_outline,
                selector: (s) => s.todayThoughtsUseAI,
                onChanged: (s, v) => s.setTodayThoughtsUseAI(v),
              ),
              _buildDivider(),
              _buildSettingsSwitchTile(
                debugTarget: 'report_insights_use_ai',
                title: l10n.periodicReportAiInsights,
                subtitle: l10n.periodicReportAiInsightsDesc,
                icon: Icons.insights_outlined,
                selector: (s) => s.reportInsightsUseAI,
                onChanged: (s, v) => s.setReportInsightsUseAI(v),
              ),
              _buildDivider(),
              _buildSettingsSwitchTile(
                debugTarget: 'ai_card_generation_enabled',
                title: l10n.aiCardGenerationLabel,
                subtitle: l10n.aiCardGenerationLabelDesc,
                icon: Icons.image_outlined,
                selector: (s) => s.aiCardGenerationEnabled,
                onChanged: (s, v) => s.setAICardGenerationEnabled(v),
              ),
              _buildDivider(),
              ListTile(
                leading: Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.secondaryContainer,
                    borderRadius: BorderRadius.circular(
                        AppShapeTokens.of(context).buttonRadius),
                  ),
                  child: Icon(
                    Icons.auto_awesome,
                    color: theme.colorScheme.onSecondaryContainer,
                    size: 20,
                  ),
                ),
                title: Text(l10n.moreAiSettings),
                subtitle: Text(l10n.moreAiSettingsDesc),
                trailing: Icon(
                  Icons.chevron_right,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const AISettingsPage()),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPrivacySecuritySection(BuildContext context) {
    assert(() {
      PreferencesDetailPage.debugOnBuild?.call('section_privacy_security');
      return true;
    }());
    final l10n = AppLocalizations.of(context);

    return Padding(
      padding: const EdgeInsets.only(bottom: 32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 隐私与安全
          _buildSectionHeader(
            context,
            l10n.privacyAndSecurity,
            Icons.security_outlined,
          ),
          const SizedBox(height: 12),
          _buildPreferenceCard(
            context,
            children: [
              ValueListenableBuilder<bool>(
                valueListenable: _biometricAvailable,
                builder: (context, biometricAvailable, _) {
                  return Selector<SettingsService, bool>(
                    selector: (_, settings) =>
                        settings.requireBiometricForHidden,
                    builder: (context, requireBiometric, _) {
                      assert(() {
                        PreferencesDetailPage.debugOnBuild
                            ?.call('require_biometric_for_hidden');
                        return true;
                      }());
                      return _buildSwitchTile(
                        context: context,
                        title: l10n.requireBiometricForHidden,
                        subtitle: biometricAvailable
                            ? l10n.requireBiometricForHiddenDesc
                            : l10n.biometricNotAvailable,
                        icon: Icons.fingerprint,
                        value: requireBiometric,
                        onChanged: biometricAvailable
                            ? (v) => _handleBiometricToggle(context, v)
                            : null,
                      );
                    },
                  );
                },
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSettingsSwitchTile({
    required String debugTarget,
    required String title,
    required String subtitle,
    required IconData icon,
    required bool Function(SettingsService settings) selector,
    required void Function(SettingsService settings, bool value) onChanged,
  }) {
    return Selector<SettingsService, bool>(
      selector: (_, settings) => selector(settings),
      builder: (context, value, _) {
        assert(() {
          PreferencesDetailPage.debugOnBuild?.call(debugTarget);
          return true;
        }());
        return _buildSwitchTile(
          context: context,
          title: title,
          subtitle: subtitle,
          icon: icon,
          value: value,
          onChanged: (v) => onChanged(context.read<SettingsService>(), v),
        );
      },
    );
  }

  Widget _buildSettingsTextTile({
    required String debugTarget,
    required String title,
    required String emptySubtitle,
    required IconData icon,
    required String hintText,
    required String? Function(SettingsService settings) selector,
    required Future<void> Function(SettingsService settings, String? value)
        onSave,
  }) {
    return Selector<SettingsService, String?>(
      selector: (_, settings) => selector(settings),
      builder: (context, currentValue, _) {
        assert(() {
          PreferencesDetailPage.debugOnBuild?.call(debugTarget);
          return true;
        }());
        return _buildTextSettingTile(
          context: context,
          title: title,
          subtitle:
              currentValue?.isNotEmpty == true ? currentValue! : emptySubtitle,
          icon: icon,
          currentValue: currentValue,
          hintText: hintText,
          onSave: (value) => onSave(context.read<SettingsService>(), value),
        );
      },
    );
  }

  /// 处理生物识别验证开关
  Future<void> _handleBiometricToggle(
      BuildContext context, bool enabled) async {
    final settings = context.read<SettingsService>();
    final l10n = AppLocalizations.of(context);

    try {
      // 开启或关闭隐蔽笔记生物识别保护前均需验证身份
      final authenticated = await _biometricService.authenticate(
        localizedReason: l10n.biometricToggleAuthReason,
      );

      if (authenticated) {
        await settings.setRequireBiometricForHidden(enabled);
      } else {
        if (context.mounted) {
          AppSnackBar.error(context, l10n.biometricAuthFailed);
        }
      }
    } catch (e) {
      if (context.mounted) {
        AppSnackBar.error(context, l10n.biometricAuthFailed);
      }
    }
  }

  Widget _buildHomeCardsSection(BuildContext context) {
    assert(() {
      PreferencesDetailPage.debugOnBuild?.call('section_home_cards');
      return true;
    }());
    final theme = Theme.of(context);
    final shapeTokens = AppShapeTokens.of(context);
    final colorScheme = theme.colorScheme;
    final l10n = AppLocalizations.of(context);

    final cardEntries = <({
      String debugTarget,
      String title,
      String subtitle,
      IconData icon,
      bool Function(SettingsService settings) selector,
      Future<bool> Function(SettingsService settings, bool enabled) onToggle,
    })>[
      (
        debugTarget: 'home_memory_card',
        title: l10n.homeMemoryCardTitle,
        subtitle: l10n.homeMemoryCardDesc,
        icon: Icons.history_edu_outlined,
        selector: (s) => s.homeMemoryCardEnabled,
        onToggle: (s, enabled) => s.setHomeMemoryCardEnabled(enabled),
      ),
      (
        debugTarget: 'home_daily_quote_card',
        title: l10n.homeDailyQuoteCardTitle,
        subtitle: l10n.homeDailyQuoteCardDesc,
        icon: Icons.format_quote_outlined,
        selector: (s) => s.homeDailyQuoteCardEnabled,
        onToggle: (s, enabled) => s.setHomeDailyQuoteCardEnabled(enabled),
      ),
    ];

    final children = <Widget>[];
    for (var i = 0; i < cardEntries.length; i++) {
      final entry = cardEntries[i];
      if (i > 0) {
        children.add(_buildDivider());
      }
      children.add(
        Selector<SettingsService, bool>(
          selector: (_, settings) => entry.selector(settings),
          builder: (context, value, _) {
            assert(() {
              PreferencesDetailPage.debugOnBuild?.call(entry.debugTarget);
              return true;
            }());
            return SwitchListTile(
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
              secondary: Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: value
                      ? colorScheme.primaryContainer
                      : colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(shapeTokens.buttonRadius),
                ),
                child: Icon(
                  entry.icon,
                  color: value
                      ? colorScheme.onPrimaryContainer
                      : colorScheme.onSurfaceVariant,
                  size: 20,
                ),
              ),
              title: Text(
                entry.title,
                style: theme.textTheme.titleSmall,
              ),
              subtitle: Text(
                entry.subtitle,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              value: value,
              onChanged: (enabled) => _handleHomeCardToggle(
                context,
                enabled: enabled,
                onToggle: (nextEnabled) => entry.onToggle(
                  context.read<SettingsService>(),
                  nextEnabled,
                ),
              ),
            );
          },
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildSectionHeader(
          context,
          l10n.homeCardsSectionTitle,
          Icons.view_carousel_outlined,
        ),
        const SizedBox(height: 4),
        Text(
          l10n.homeCardsSectionSubtitle,
          style: theme.textTheme.bodySmall?.copyWith(
            color: colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 12),
        _buildPreferenceCard(context, children: children),
      ],
    );
  }

  Future<void> _handleHomeCardToggle(
    BuildContext context, {
    required bool enabled,
    required Future<bool> Function(bool enabled) onToggle,
  }) async {
    final l10n = AppLocalizations.of(context);
    try {
      final updated = await onToggle(enabled);
      if (!updated && context.mounted) {
        AppSnackBar.warning(context, l10n.homeCardsAtLeastOneRequired);
      }
    } catch (e, stackTrace) {
      AppLogger.w(
        '保存首页卡片开关失败: enabled=$enabled',
        error: e,
        stackTrace: stackTrace,
      );
      if (context.mounted) {
        AppSnackBar.error(context, l10n.operationFailedSimple);
      }
    }
  }

  Widget _buildSectionHeader(
    BuildContext context,
    String title,
    IconData icon,
  ) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Icon(icon, size: 20, color: theme.colorScheme.primary),
        const SizedBox(width: 8),
        Text(
          title,
          style: theme.textTheme.titleMedium
              ?.copyWith(color: theme.colorScheme.primary),
        ),
      ],
    );
  }

  /// 分组卡。**必须是 `Card`，不能是自绘 `Container`。**
  ///
  /// 原来这里是 `Container(color: colorScheme.surface)` —— 而 `surface` 正是
  /// 页面底色（`Scaffold` 用的就是它），两套手工色板里 `card` 比 `surface` 亮
  /// 一档才是「纸叠在纸上」。也就是说这些卡和底纸**同色**，全靠一道 20% 的描边
  /// 撑边界，真机上等于没有：整页设置项直接摊在底纸上，就是那个「对比度太低」。
  ///
  /// `Card` 从 `cardTheme` 拿底色、圆角、描边和投影，material 用投影分层、
  /// 手工风格用发丝边框分层，两条路都不用这里操心（见 `AppTheme._styleCardTheme`）。
  Widget _buildPreferenceCard(
    BuildContext context, {
    required List<Widget> children,
  }) {
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(children: children),
    );
  }

  Widget _buildSwitchTile({
    required BuildContext context,
    required String title,
    required String subtitle,
    required IconData icon,
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) {
    final theme = Theme.of(context);
    final isEnabled = onChanged != null;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
      leading: Container(
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: value && isEnabled
              ? theme.colorScheme.primaryContainer
              : theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Icon(
          icon,
          color: value && isEnabled
              ? theme.colorScheme.onPrimaryContainer
              : theme.colorScheme.onSurfaceVariant,
          size: 20,
        ),
      ),
      title: Text(
        title,
        style: theme.textTheme.titleSmall?.copyWith(
          color: isEnabled
              ? null
              : theme.colorScheme.onSurface.withValues(alpha: 0.38),
        ),
      ),
      // 次要文字走 onSurfaceVariant，不要 onSurface 乘个透明度：那支墨是按
      // 「在纸和卡片两种底色上都到 7:1」验过的（见 ThemeStyleColors.inkMuted），
      // 而随手乘 0.7 得到的灰没人验算过，衬线体下尤其发虚。
      // 禁用态才用透明度——那是 M3 表达「不可用」的标准手段，取值也是它的 0.38。
      subtitle: Text(
        subtitle,
        style: theme.textTheme.bodySmall?.copyWith(
          color: isEnabled
              ? theme.colorScheme.onSurfaceVariant
              : theme.colorScheme.onSurface.withValues(alpha: 0.38),
        ),
      ),
      trailing: Switch(
        value: value,
        onChanged: onChanged,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      onTap: isEnabled ? () => onChanged(!value) : null,
    );
  }

  Widget _buildDivider() {
    return const Divider(height: 1, indent: 68, endIndent: 20);
  }

  Widget _buildOfflineQuoteSourceSection(
    BuildContext context, {
    required AppLocalizations l10n,
  }) {
    final theme = Theme.of(context);
    final shapeTokens = AppShapeTokens.of(context);

    Widget buildOption({
      required BuildContext context,
      required String title,
      required String value,
      required String currentSource,
    }) {
      final isSelected = currentSource == value;
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Material(
          // 未选中项取卡片色：它落在**下沉的分组底**上，比底更亮才读得出
          // 「这是一个可以点的选项」。原来取 surfaceContainerLow，
          // 那时候分组底是卡片色，两者几乎同色。
          color: isSelected
              ? theme.colorScheme.secondaryContainer
              : theme.colorScheme.surfaceContainerLowest,
          borderRadius: BorderRadius.circular(shapeTokens.buttonRadius),
          child: InkWell(
            borderRadius: BorderRadius.circular(shapeTokens.buttonRadius),
            onTap: () =>
                context.read<SettingsService>().setOfflineQuoteSource(value),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: RadioListTile<String>(
                value: value,
                contentPadding: EdgeInsets.zero,
                visualDensity: VisualDensity.compact,
                activeColor: theme.colorScheme.primary,
                title: Text(
                  title,
                  style: isSelected
                      ? theme.textTheme.titleSmall
                      : theme.textTheme.bodyMedium,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
      // 「仅展示本地记录 + 无网络时展示什么」是一组联动设置，所以它在卡片里
      // 再下沉一层。**方向必须是下沉**：原来这块取 surfaceContainerLowest，
      // 那是卡片自己的底色——分组卡改回卡片色之后它就完全同色了；而在改之前，
      // 卡片是页面底色，这一块反而是整页唯一的纯白块，突兀得像贴错了地方
      // （用户截图里就是它）。surfaceContainerHigh 比卡片暗一档，
      // 读起来是「嵌进卡片的一格」。
      child: Container(
        padding: const EdgeInsets.only(bottom: 4),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(shapeTokens.cardRadius),
          border: Border.all(color: theme.colorScheme.outlineVariant),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Selector<SettingsService, bool>(
                selector: (_, settings) => settings.useLocalQuotesOnly,
                builder: (context, useLocalQuotesOnly, _) {
                  assert(() {
                    PreferencesDetailPage.debugOnBuild
                        ?.call('use_local_quotes_only');
                    return true;
                  }());
                  return SwitchListTile(
                    title: Text(
                      l10n.useLocalNotesOnly,
                      style: theme.textTheme.titleSmall,
                    ),
                    subtitle: Text(
                      l10n.useLocalNotesOnlyDesc,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    secondary: Icon(
                      Icons.offline_bolt_outlined,
                      color: theme.colorScheme.primary,
                    ),
                    value: useLocalQuotesOnly,
                    onChanged: (v) => context
                        .read<SettingsService>()
                        .setUseLocalQuotesOnly(v),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 4,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.vertical(
                        top: Radius.circular(shapeTokens.cardRadius),
                      ),
                    ),
                  );
                },
              ),
              const Divider(height: 1, indent: 16, endIndent: 16),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.offlineQuoteSourceTitle,
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      l10n.offlineQuoteSourceDesc,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Selector<SettingsService, String>(
                      selector: (_, settings) => settings.offlineQuoteSource,
                      builder: (context, offlineQuoteSource, _) {
                        assert(() {
                          PreferencesDetailPage.debugOnBuild
                              ?.call('offline_quote_source');
                          return true;
                        }());
                        return RadioGroup<String>(
                          groupValue: offlineQuoteSource,
                          onChanged: (selectedValue) {
                            if (selectedValue != null) {
                              context
                                  .read<SettingsService>()
                                  .setOfflineQuoteSource(selectedValue);
                            }
                          },
                          child: Column(
                            children: [
                              buildOption(
                                context: context,
                                title: l10n.offlineQuoteSourceTagOnly,
                                value: 'tagOnly',
                                currentSource: offlineQuoteSource,
                              ),
                              buildOption(
                                context: context,
                                title: l10n.offlineQuoteSourceAll,
                                value: 'allNotes',
                                currentSource: offlineQuoteSource,
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 构建文本设置项（点击弹出编辑对话框）
  Widget _buildTextSettingTile({
    required BuildContext context,
    required String title,
    required String subtitle,
    required IconData icon,
    required String? currentValue,
    required String hintText,
    required Future<void> Function(String?) onSave,
  }) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);
    final hasValue = currentValue != null && currentValue.isNotEmpty;

    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
      leading: Container(
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: hasValue
              ? theme.colorScheme.primaryContainer
              : theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Icon(
          icon,
          color: hasValue
              ? theme.colorScheme.onPrimaryContainer
              : theme.colorScheme.onSurfaceVariant,
          size: 20,
        ),
      ),
      title: Text(
        title,
        style: theme.textTheme.titleSmall,
      ),
      subtitle: Text(
        subtitle,
        style: theme.textTheme.bodySmall?.copyWith(
          color: hasValue
              ? theme.colorScheme.primary
              : theme.colorScheme.onSurfaceVariant,
          fontWeight: hasValue ? FontWeight.w500 : null,
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Icon(
        Icons.chevron_right,
        color: theme.colorScheme.onSurfaceVariant,
      ),
      onTap: () => _showTextEditDialog(
        context: context,
        title: title,
        hintText: hintText,
        currentValue: currentValue,
        onSave: onSave,
        l10n: l10n,
      ),
    );
  }

  /// 显示文本编辑对话框
  Future<void> _showTextEditDialog({
    required BuildContext context,
    required String title,
    required String hintText,
    required String? currentValue,
    required Future<void> Function(String?) onSave,
    required AppLocalizations l10n,
  }) async {
    final controller = TextEditingController(text: currentValue ?? '');
    final result = await showDialog<String?>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          title: Text(title),
          content: TextField(
            controller: controller,
            decoration: InputDecoration(
              hintText: hintText,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(
                    AppShapeTokens.of(context).inputRadius),
              ),
            ),
            autofocus: true,
          ),
          actions: [
            TextButton(
              onPressed: () {
                controller.text = '';
                Navigator.pop(ctx, '');
              },
              child: Text(l10n.clearDefaultValue),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, controller.text),
              child: Text(l10n.saveDefaultValue),
            ),
          ],
        );
      },
    );

    if (result != null) {
      await onSave(result.isEmpty ? null : result);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              result.isEmpty
                  ? l10n.defaultValueCleared
                  : l10n.defaultValueSaved,
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    }
    controller.dispose();
  }

  /// 构建标签设置项（点击弹出多选对话框）
  Widget _buildTagSettingTile({
    required BuildContext context,
    required AppLocalizations l10n,
  }) {
    return Selector<SettingsService, int>(
      selector: (_, settings) => settings.defaultTagIds.length,
      builder: (context, selectedCount, _) {
        assert(() {
          PreferencesDetailPage.debugOnBuild?.call('default_tags');
          return true;
        }());
        final theme = Theme.of(context);
        final hasValue = selectedCount > 0;

        return ListTile(
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
          leading: Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: hasValue
                  ? theme.colorScheme.primaryContainer
                  : theme.colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(
                  AppShapeTokens.of(context).buttonRadius),
            ),
            child: Icon(
              Icons.label_outline,
              color: hasValue
                  ? theme.colorScheme.onPrimaryContainer
                  : theme.colorScheme.onSurfaceVariant,
              size: 20,
            ),
          ),
          title: Text(
            l10n.defaultTags,
            style: theme.textTheme.titleSmall,
          ),
          subtitle: Text(
            hasValue
                ? l10n.defaultTagsCount(selectedCount)
                : l10n.defaultTagsDesc,
            style: theme.textTheme.bodySmall?.copyWith(
              color: hasValue
                  ? theme.colorScheme.primary
                  : theme.colorScheme.onSurfaceVariant,
            ),
          ),
          trailing: Icon(
            Icons.chevron_right,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          onTap: () => _showTagSelectionDialog(context, l10n),
        );
      },
    );
  }

  /// 显示标签多选对话框
  Future<void> _showTagSelectionDialog(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    final settings = context.read<SettingsService>();
    final db = Provider.of<DatabaseService>(context, listen: false);
    final categories = await db.getTags();
    final selectedIds = List<String>.from(settings.defaultTagIds);
    String searchQuery = '';

    if (!context.mounted) return;

    final result = await showDialog<List<String>?>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final List<NoteTag> filteredCategories = categories
                .where(
                  (tag) => tag
                      .localizedName(l10n)
                      .toLowerCase()
                      .contains(searchQuery.toLowerCase().trim()),
                )
                .toList();

            return AlertDialog(
              title: Row(
                children: [
                  const Icon(Icons.label_important_outline),
                  const SizedBox(width: 8),
                  Expanded(child: Text(l10n.selectDefaultTags)),
                ],
              ),
              content: SizedBox(
                width: double.maxFinite,
                child: categories.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(
                          l10n.defaultTagsNone,
                          textAlign: TextAlign.center,
                        ),
                      )
                    : ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 420),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                              decoration: BoxDecoration(
                                color: Theme.of(context)
                                    .colorScheme
                                    .surfaceContainerHighest,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                l10n.defaultTagsCount(selectedIds.length),
                                style: Theme.of(context).textTheme.bodyMedium,
                              ),
                            ),
                            const SizedBox(height: 10),
                            TextField(
                              decoration: InputDecoration(
                                hintText: l10n.searchTags,
                                prefixIcon: const Icon(Icons.search),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(
                                      AppShapeTokens.of(context).inputRadius),
                                ),
                                isDense: true,
                              ),
                              onChanged: (value) {
                                setDialogState(() {
                                  searchQuery = value;
                                });
                              },
                            ),
                            const SizedBox(height: 10),
                            Flexible(
                              child: filteredCategories.isEmpty
                                  ? Center(child: Text(l10n.noMatchingTags))
                                  : ListView.separated(
                                      shrinkWrap: true,
                                      itemCount: filteredCategories.length,
                                      separatorBuilder: (_, __) =>
                                          const Divider(
                                        height: 1,
                                        indent: 52,
                                      ),
                                      itemBuilder: (_, index) {
                                        final tag = filteredCategories[index];
                                        final isSelected =
                                            selectedIds.contains(tag.id);
                                        return ListTile(
                                          dense: true,
                                          contentPadding:
                                              const EdgeInsets.symmetric(
                                            horizontal: 4,
                                            vertical: 2,
                                          ),
                                          leading: _buildTagIcon(
                                            context,
                                            tag.iconName,
                                          ),
                                          title: Text(
                                            tag.localizedName(l10n),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          trailing: Checkbox(
                                            value: isSelected,
                                            onChanged: (checked) {
                                              setDialogState(() {
                                                if (checked == true) {
                                                  selectedIds.add(tag.id);
                                                } else {
                                                  selectedIds.remove(tag.id);
                                                }
                                              });
                                            },
                                          ),
                                          onTap: () {
                                            setDialogState(() {
                                              if (isSelected) {
                                                selectedIds.remove(tag.id);
                                              } else {
                                                selectedIds.add(tag.id);
                                              }
                                            });
                                          },
                                        );
                                      },
                                    ),
                            ),
                          ],
                        ),
                      ),
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    Navigator.pop(ctx, <String>[]);
                  },
                  child: Text(l10n.clearDefaultValue),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(l10n.cancel),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, selectedIds),
                  child: Text(l10n.saveDefaultValue),
                ),
              ],
            );
          },
        );
      },
    );

    if (result != null) {
      await settings.setDefaultTagIds(result);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              result.isEmpty
                  ? l10n.defaultValueCleared
                  : l10n.defaultValueSaved,
            ),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    }
  }

  Widget _buildTagIcon(BuildContext context, String? iconName) {
    final theme = Theme.of(context);
    final icon = iconName ?? 'label';

    if (IconUtils.isEmoji(icon)) {
      return Text(
        IconUtils.getDisplayIcon(icon),
        style: const TextStyle(fontSize: 20),
      );
    }

    return Icon(
      IconUtils.getIconData(icon),
      size: 20,
      color: theme.colorScheme.onSurfaceVariant,
    );
  }
}
