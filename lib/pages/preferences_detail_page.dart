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
  /// [excerptIntentSupported] 只给测试用：不传就按真实平台判断
  /// （「摘录到心迹」只有 Android 原生侧实现）。
  const PreferencesDetailPage({super.key, this.excerptIntentSupported});

  final bool? excerptIntentSupported;

  @override
  State<PreferencesDetailPage> createState() => _PreferencesDetailPageState();
}

class _PreferencesDetailPageState extends State<PreferencesDetailPage> {
  final BiometricService _biometricService = BiometricService();
  bool _biometricAvailable = false;

  @override
  void initState() {
    super.initState();
    _checkBiometricAvailability();
  }

  Future<void> _checkBiometricAvailability() async {
    final available = await _biometricService.isBiometricAvailable();
    if (mounted) {
      setState(() {
        _biometricAvailable = available;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final settings = context.watch<SettingsService>();
    final clipboard = context.watch<ClipboardService>();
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
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 头部说明。
            //
            // 原来这里是 primaryContainer → 同色 80% 透明的对角渐变。两个问题：
            // 渐变本身是 DESIGN.md 明令排除的装饰手段；而且 80% 那一头是**和页面
            // 底色混出来的**，纸墨风格下 primaryContainer 与底纸本来就只差一点，
            // 混完右下角几乎就是底色，整块卡片看着像没画完。实色 + 一道描边，
            // 层次由「块和纸的边界」给，不由光晕给。
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(
                    AppShapeTokens.of(context).cardRadius),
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

            const SizedBox(height: 24),

            // 首页卡片（可扩展列表，后续新增卡片直接追加条目）
            _buildHomeCardsSection(
              context,
              settings: settings,
              l10n: l10n,
            ),

            const SizedBox(height: 24),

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
                _buildSwitchTile(
                  context: context,
                  title: l10n.clipboardMonitoring,
                  subtitle: l10n.clipboardMonitoringDesc,
                  icon: Icons.content_paste_outlined,
                  value: clipboard.enableClipboardMonitoring,
                  onChanged: (v) => clipboard.setEnableClipboardMonitoring(v),
                ),
                _buildDivider(),
                _buildSwitchTile(
                  context: context,
                  title: l10n.showFavoriteButton,
                  subtitle: l10n.showFavoriteButtonDesc,
                  icon: Icons.favorite_outline,
                  value: settings.showFavoriteButton,
                  onChanged: (v) => settings.setShowFavoriteButton(v),
                ),
                _buildDivider(),
                _buildSwitchTile(
                  context: context,
                  title: l10n.showExactTime,
                  subtitle: l10n.showExactTimeDesc,
                  icon: Icons.access_time,
                  value: settings.showExactTime,
                  onChanged: (v) => settings.setShowExactTime(v),
                ),
                _buildDivider(),
                _buildSwitchTile(
                  context: context,
                  title: l10n.showNoteEditTime,
                  subtitle: l10n.showNoteEditTimeDesc,
                  icon: Icons.edit_calendar_outlined,
                  value: settings.showNoteEditTime,
                  onChanged: (v) => settings.setShowNoteEditTime(v),
                ),
                _buildDivider(),
                _buildSwitchTile(
                  context: context,
                  title: l10n.prioritizeBoldContent,
                  subtitle: l10n.prioritizeBoldContentDesc,
                  icon: Icons.format_bold,
                  value: settings.prioritizeBoldContentInCollapse,
                  onChanged: (v) =>
                      settings.setPrioritizeBoldContentInCollapse(v),
                ),
                _buildDivider(),
                _buildOfflineQuoteSourceSection(
                  context,
                  settings: settings,
                  l10n: l10n,
                ),
                _buildDivider(),
                _buildSwitchTile(
                  context: context,
                  title: l10n.settingsAutoAttachLocation,
                  subtitle: l10n.settingsAutoAttachLocationDesc,
                  icon: Icons.location_on_outlined,
                  value: settings.autoAttachLocation,
                  onChanged: (v) => settings.setAutoAttachLocation(v),
                ),
                _buildDivider(),
                _buildSwitchTile(
                  context: context,
                  title: l10n.settingsAutoAttachWeather,
                  subtitle: l10n.settingsAutoAttachWeatherDesc,
                  icon: Icons.cloud_outlined,
                  value: settings.autoAttachWeather,
                  onChanged: (v) => settings.setAutoAttachWeather(v),
                ),
                _buildDivider(),
                // 「摘录到心迹」只有 Android 原生侧实现，其他平台不展示该开关。
                if (ExcerptIntentService(
                  supported: widget.excerptIntentSupported,
                ).isSupported) ...[
                  _buildSwitchTile(
                    context: context,
                    title: l10n.excerptIntentEnabled,
                    subtitle: l10n.excerptIntentEnabledDesc,
                    icon: Icons.short_text_rounded,
                    value: settings.excerptIntentEnabled,
                    onChanged: (v) => settings.setExcerptIntentEnabled(v),
                  ),
                  _buildDivider(),
                ],
                _buildSwitchTile(
                  context: context,
                  title: l10n.skipNonFullscreenEditor,
                  subtitle: l10n.skipNonFullscreenEditorDesc,
                  icon: Icons.fullscreen_outlined,
                  value: settings.skipNonFullscreenEditor,
                  onChanged: (v) => settings.setSkipNonFullscreenEditor(v),
                ),
                _buildDivider(),
                ListTile(
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color:
                          (const ['card', 'pdf'].contains(settings.exportFormat)
                                      ? settings.exportFormat
                                      : 'card') ==
                                  'pdf'
                              ? theme.colorScheme.primaryContainer
                              : theme.colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Icon(
                      Icons.output_outlined,
                      color:
                          (const ['card', 'pdf'].contains(settings.exportFormat)
                                      ? settings.exportFormat
                                      : 'card') ==
                                  'pdf'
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
                      value:
                          const ['card', 'pdf'].contains(settings.exportFormat)
                              ? settings.exportFormat
                              : 'card',
                      dropdownColor: theme.colorScheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(
                          AppShapeTokens.of(context).inputRadius),
                      style: theme.textTheme.bodyMedium
                          ?.copyWith(color: theme.colorScheme.onSurface),
                      onChanged: (String? newValue) {
                        if (newValue != null &&
                            newValue != settings.exportFormat) {
                          settings.setExportFormat(newValue);
                          if (newValue == 'pdf') {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content:
                                    Text(l10n.pdfExportExperimentalWarning),
                                duration: const Duration(seconds: 4),
                                behavior: SnackBarBehavior.floating,
                              ),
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
                ),
              ],
            ),

            const SizedBox(height: 24),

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
                _buildTextSettingTile(
                  context: context,
                  title: l10n.defaultAuthor,
                  subtitle: settings.defaultAuthor?.isNotEmpty == true
                      ? settings.defaultAuthor!
                      : l10n.defaultAuthorDesc,
                  icon: Icons.person_outline,
                  currentValue: settings.defaultAuthor,
                  hintText: l10n.defaultAuthorHint,
                  onSave: (value) => settings.setDefaultAuthor(value),
                ),
                _buildDivider(),
                _buildTextSettingTile(
                  context: context,
                  title: l10n.defaultSource,
                  subtitle: settings.defaultSource?.isNotEmpty == true
                      ? settings.defaultSource!
                      : l10n.defaultSourceDesc,
                  icon: Icons.book_outlined,
                  currentValue: settings.defaultSource,
                  hintText: l10n.defaultSourceHint,
                  onSave: (value) => settings.setDefaultSource(value),
                ),
                _buildDivider(),
                _buildTagSettingTile(
                  context: context,
                  settings: settings,
                  l10n: l10n,
                ),
              ],
            ),

            const SizedBox(height: 24),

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
                _buildSwitchTile(
                  context: context,
                  title: l10n.aiGenerateDailyPrompt,
                  subtitle: l10n.aiGenerateDailyPromptDesc,
                  icon: Icons.lightbulb_outline,
                  value: settings.todayThoughtsUseAI,
                  onChanged: (v) async => settings.setTodayThoughtsUseAI(v),
                ),
                _buildDivider(),
                _buildSwitchTile(
                  context: context,
                  title: l10n.periodicReportAiInsights,
                  subtitle: l10n.periodicReportAiInsightsDesc,
                  icon: Icons.insights_outlined,
                  value: settings.reportInsightsUseAI,
                  onChanged: (v) async => settings.setReportInsightsUseAI(v),
                ),
                _buildDivider(),
                _buildSwitchTile(
                  context: context,
                  title: l10n.aiCardGenerationLabel,
                  subtitle: l10n.aiCardGenerationLabelDesc,
                  icon: Icons.image_outlined,
                  value: settings.aiCardGenerationEnabled,
                  onChanged: (v) async =>
                      settings.setAICardGenerationEnabled(v),
                ),
                _buildDivider(),
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(8),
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

            const SizedBox(height: 24),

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
                _buildSwitchTile(
                  context: context,
                  title: l10n.requireBiometricForHidden,
                  subtitle: _biometricAvailable
                      ? l10n.requireBiometricForHiddenDesc
                      : l10n.biometricNotAvailable,
                  icon: Icons.fingerprint,
                  value: settings.requireBiometricForHidden,
                  onChanged: _biometricAvailable
                      ? (v) => _handleBiometricToggle(context, v)
                      : null,
                ),
              ],
            ),

            const SizedBox(height: 32),
          ],
        ),
      ),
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

  Widget _buildHomeCardsSection(
    BuildContext context, {
    required SettingsService settings,
    required AppLocalizations l10n,
  }) {
    final theme = Theme.of(context);
    final shapeTokens = AppShapeTokens.of(context);
    final colorScheme = theme.colorScheme;

    final cardEntries = <({
      String title,
      String subtitle,
      IconData icon,
      bool value,
      Future<bool> Function(bool enabled) onToggle,
    })>[
      (
        title: l10n.homeMemoryCardTitle,
        subtitle: l10n.homeMemoryCardDesc,
        icon: Icons.history_edu_outlined,
        value: settings.homeMemoryCardEnabled,
        onToggle: settings.setHomeMemoryCardEnabled,
      ),
      (
        title: l10n.homeDailyQuoteCardTitle,
        subtitle: l10n.homeDailyQuoteCardDesc,
        icon: Icons.format_quote_outlined,
        value: settings.homeDailyQuoteCardEnabled,
        onToggle: settings.setHomeDailyQuoteCardEnabled,
      ),
    ];

    final children = <Widget>[];
    for (var i = 0; i < cardEntries.length; i++) {
      final entry = cardEntries[i];
      if (i > 0) {
        children.add(_buildDivider());
      }
      children.add(
        SwitchListTile(
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
          secondary: Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: entry.value
                  ? colorScheme.primaryContainer
                  : colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(shapeTokens.buttonRadius),
            ),
            child: Icon(
              entry.icon,
              color: entry.value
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
          value: entry.value,
          onChanged: (enabled) => _handleHomeCardToggle(
            context,
            enabled: enabled,
            onToggle: entry.onToggle,
          ),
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
    required SettingsService settings,
    required AppLocalizations l10n,
  }) {
    final theme = Theme.of(context);

    Widget buildOption({
      required String title,
      required String value,
    }) {
      final isSelected = settings.offlineQuoteSource == value;
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Material(
          // 未选中项取卡片色：它落在**下沉的分组底**上，比底更亮才读得出
          // 「这是一个可以点的选项」。原来取 surfaceContainerLow，
          // 那时候分组底是卡片色，两者几乎同色。
          color: isSelected
              ? theme.colorScheme.secondaryContainer
              : theme.colorScheme.surfaceContainerLowest,
          borderRadius:
              BorderRadius.circular(AppShapeTokens.of(context).buttonRadius),
          child: InkWell(
            borderRadius:
                BorderRadius.circular(AppShapeTokens.of(context).buttonRadius),
            onTap: () => settings.setOfflineQuoteSource(value),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              child: RadioListTile<String>(
                value: value,
                contentPadding: EdgeInsets.zero,
                visualDensity: VisualDensity.compact,
                activeColor: theme.colorScheme.primary,
                title: Text(
                  title,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: isSelected ? FontWeight.w500 : FontWeight.w400,
                  ),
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
          borderRadius:
              BorderRadius.circular(AppShapeTokens.of(context).cardRadius),
          border: Border.all(color: theme.colorScheme.outlineVariant),
        ),
        child: Material(
          type: MaterialType.transparency,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SwitchListTile(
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
                value: settings.useLocalQuotesOnly,
                onChanged: (v) => settings.setUseLocalQuotesOnly(v),
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.vertical(
                    top: Radius.circular(AppShapeTokens.of(context).cardRadius),
                  ),
                ),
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
                        height: 1.35,
                      ),
                    ),
                    const SizedBox(height: 8),
                    RadioGroup<String>(
                      groupValue: settings.offlineQuoteSource,
                      onChanged: (selectedValue) {
                        if (selectedValue != null) {
                          settings.setOfflineQuoteSource(selectedValue);
                        }
                      },
                      child: Column(
                        children: [
                          buildOption(
                            title: l10n.offlineQuoteSourceTagOnly,
                            value: 'tagOnly',
                          ),
                          buildOption(
                            title: l10n.offlineQuoteSourceAll,
                            value: 'allNotes',
                          ),
                        ],
                      ),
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
    required SettingsService settings,
    required AppLocalizations l10n,
  }) {
    final theme = Theme.of(context);
    final selectedIds = settings.defaultTagIds;
    final hasValue = selectedIds.isNotEmpty;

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
            ? l10n.defaultTagsCount(selectedIds.length)
            : l10n.defaultTagsDesc,
        style: theme.textTheme.bodySmall?.copyWith(
          color: hasValue
              ? theme.colorScheme.primary
              : theme.colorScheme.onSurfaceVariant,
          fontWeight: hasValue ? FontWeight.w500 : null,
        ),
      ),
      trailing: Icon(
        Icons.chevron_right,
        color: theme.colorScheme.onSurfaceVariant,
      ),
      onTap: () => _showTagSelectionDialog(context, settings, l10n),
    );
  }

  /// 显示标签多选对话框
  Future<void> _showTagSelectionDialog(
    BuildContext context,
    SettingsService settings,
    AppLocalizations l10n,
  ) async {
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
