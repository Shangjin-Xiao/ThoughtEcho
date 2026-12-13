import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../gen_l10n/app_localizations.dart';
import '../../services/agent_memory_service.dart';
import '../../services/chat_session_service.dart';
import '../../services/settings_service.dart';
import '../../theme/theme_style.dart';
import '../../utils/app_logger.dart';
import '../app_snackbar.dart';
import 'experimental_badge.dart';

/// Thoughter 引导页分流人群。
enum ThoughterOnboardingAudience {
  /// 首次接触 Thoughter 的新用户（4 页：欢迎 → 联网控制 → 长期记忆 → 自动整理记忆）。
  newUser,

  /// 曾使用过旧版 Thoughter 的升级用户（3 页：正式上线 → 联网控制 → 自动整理记忆）。
  upgradingUser,
}

/// 判断当前用户属于新用户还是旧版 Thoughter 升级用户。
///
/// 判定优先级：
/// 1. 已有旧版 MMKV 提示标记（`dontShowAgentExperimentalNotice` 或 `agentMemoryNoticeShown`）；
/// 2. 兜底检查本地对话库或长期记忆库是否已有历史数据（覆盖备份还原/换机迁移场景）。
Future<ThoughterOnboardingAudience> resolveThoughterOnboardingAudience({
  required SettingsService settingsService,
  ChatSessionService? chatSessionService,
  AgentMemoryService? agentMemoryService,
}) async {
  if (settingsService.dontShowAgentExperimentalNotice ||
      settingsService.agentMemoryNoticeShown) {
    return ThoughterOnboardingAudience.upgradingUser;
  }

  if (chatSessionService != null) {
    try {
      final sessions = await ChatSessionService.getRecentAgentSessions(
        chatSessionService,
        limit: 1,
      );
      if (sessions.isNotEmpty) {
        return ThoughterOnboardingAudience.upgradingUser;
      }
    } catch (error, stackTrace) {
      logError(
        '检测 Thoughter 历史会话用于引导分流失败，回退后续判定',
        error: error,
        stackTrace: stackTrace,
        source: 'ThoughterOnboarding',
      );
    }
  }

  if (agentMemoryService != null) {
    try {
      final counts = await agentMemoryService.counts();
      if (counts.profileCount + counts.factCount > 0) {
        return ThoughterOnboardingAudience.upgradingUser;
      }
    } catch (error, stackTrace) {
      logError(
        '检测 Thoughter 历史记忆用于引导分流失败，回退为新用户引导',
        error: error,
        stackTrace: stackTrace,
        source: 'ThoughterOnboarding',
      );
    }
  }

  return ThoughterOnboardingAudience.newUser;
}

/// 展示居中卡片式 Thoughter 引导（新用户 4 页 / 旧用户 3 页）。
Future<void> showThoughterOnboardingDialog(
  BuildContext context, {
  required ThoughterOnboardingAudience audience,
}) async {
  final settingsService = context.read<SettingsService>();

  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) => _ThoughterOnboardingDialog(
      audience: audience,
    ),
  );

  // 完成或跳过均视为已完成当前版本引导，同步补写旧版记忆提示标记避免状态分裂。
  try {
    await settingsService.setThoughterOnboardingVersion(
      SettingsService.currentThoughterOnboardingVersion,
    );
  } catch (error, stackTrace) {
    logError(
      '保存 Thoughter 引导完成状态失败',
      error: error,
      stackTrace: stackTrace,
      source: 'ThoughterOnboarding',
    );
  }

  if (!settingsService.agentMemoryNoticeShown) {
    try {
      await settingsService.setAgentMemoryNoticeShown(true);
    } catch (error, stackTrace) {
      logError(
        '同步保存旧版记忆提示已读标记失败',
        error: error,
        stackTrace: stackTrace,
        source: 'ThoughterOnboarding',
      );
    }
  }
}

enum _OnboardingStep {
  welcomeNew,
  welcomeUpgrade,
  webAccess,
  memory,
  dreaming,
}

class _ThoughterOnboardingDialog extends StatefulWidget {
  const _ThoughterOnboardingDialog({
    required this.audience,
  });

  final ThoughterOnboardingAudience audience;

  @override
  State<_ThoughterOnboardingDialog> createState() =>
      _ThoughterOnboardingDialogState();
}

class _ThoughterOnboardingDialogState
    extends State<_ThoughterOnboardingDialog> {
  late final PageController _pageController;
  late final List<_OnboardingStep> _steps;
  int _currentPage = 0;

  @override
  void initState() {
    super.initState();
    _pageController = PageController();
    _steps = widget.audience == ThoughterOnboardingAudience.newUser
        ? const <_OnboardingStep>[
            _OnboardingStep.welcomeNew,
            _OnboardingStep.webAccess,
            _OnboardingStep.memory,
            _OnboardingStep.dreaming,
          ]
        : const <_OnboardingStep>[
            _OnboardingStep.welcomeUpgrade,
            _OnboardingStep.webAccess,
            _OnboardingStep.dreaming,
          ];
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  bool get _isLastPage => _currentPage >= _steps.length - 1;

  void _goToPage(int index) {
    if (index < 0 || index >= _steps.length) return;
    _pageController.animateToPage(
      index,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  Future<void> _toggleWebAccess(bool value) async {
    final l10n = AppLocalizations.of(context);
    try {
      await context.read<SettingsService>().setAgentWebAccessEnabled(value);
    } catch (error, stackTrace) {
      logError(
        '引导页切换 Thoughter 联网访问失败（value=$value）',
        error: error,
        stackTrace: stackTrace,
        source: 'ThoughterOnboarding',
      );
      if (!mounted) return;
      AppSnackBar.error(context, l10n.agentWebAccessSwitchFailed);
    }
  }

  Future<void> _toggleMemory(bool value) async {
    final l10n = AppLocalizations.of(context);
    try {
      await context.read<SettingsService>().setAgentMemoryEnabled(value);
    } catch (error, stackTrace) {
      logError(
        '引导页切换 Thoughter 长期记忆失败（value=$value）',
        error: error,
        stackTrace: stackTrace,
        source: 'ThoughterOnboarding',
      );
      if (!mounted) return;
      AppSnackBar.error(context, l10n.agentMemorySwitchFailed);
    }
  }

  Future<void> _toggleDreaming(bool value) async {
    final l10n = AppLocalizations.of(context);
    try {
      await context.read<SettingsService>().setDreamingEnabled(value);
    } catch (error, stackTrace) {
      logError(
        '引导页切换 Dreaming 开关失败（value=$value）',
        error: error,
        stackTrace: stackTrace,
        source: 'ThoughterOnboarding',
      );
      if (!mounted) return;
      AppSnackBar.error(context, l10n.dreamingSwitchFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final l10n = AppLocalizations.of(context);
    final settingsService = context.watch<SettingsService>();
    final shapeTokens = AppShapeTokens.of(context);

    final String primaryLabel = _isLastPage
        ? (widget.audience == ThoughterOnboardingAudience.newUser
            ? l10n.thoughterOnboardingStart
            : l10n.thoughterOnboardingGotIt)
        : l10n.thoughterOnboardingNext;

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(shapeTokens.dialogRadius),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text(
                    '${_currentPage + 1} / ${_steps.length}',
                    key: const ValueKey('thoughter_onboarding.step_counter'),
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontFeatures: const <FontFeature>[
                        FontFeature.tabularFigures(),
                      ],
                    ),
                  ),
                  const Spacer(),
                  if (!_isLastPage)
                    TextButton(
                      key: const ValueKey('thoughter_onboarding.skip_button'),
                      onPressed: () => Navigator.of(context).pop(),
                      child: Text(l10n.thoughterOnboardingSkip),
                    ),
                ],
              ),
              SizedBox(
                height: 336,
                child: PageView.builder(
                  controller: _pageController,
                  itemCount: _steps.length,
                  onPageChanged: (index) {
                    setState(() {
                      _currentPage = index;
                    });
                  },
                  itemBuilder: (context, index) {
                    return SingleChildScrollView(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: _buildStepBody(
                        context,
                        step: _steps[index],
                        settingsService: settingsService,
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: List<Widget>.generate(_steps.length, (index) {
                      final active = index == _currentPage;
                      return AnimatedContainer(
                        duration: const Duration(milliseconds: 180),
                        margin: const EdgeInsets.only(right: 6),
                        width: active ? 18 : 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: active
                              ? colorScheme.primary
                              : colorScheme.outlineVariant,
                          borderRadius: BorderRadius.circular(999),
                        ),
                      );
                    }),
                  ),
                  const Spacer(),
                  if (_currentPage > 0)
                    TextButton(
                      key: const ValueKey('thoughter_onboarding.back_button'),
                      onPressed: () => _goToPage(_currentPage - 1),
                      child: Text(l10n.thoughterOnboardingBack),
                    ),
                  const SizedBox(width: 4),
                  FilledButton(
                    key: const ValueKey('thoughter_onboarding.primary_button'),
                    onPressed: _isLastPage
                        ? () => Navigator.of(context).pop()
                        : () => _goToPage(_currentPage + 1),
                    child: Text(primaryLabel),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildStepBody(
    BuildContext context, {
    required _OnboardingStep step,
    required SettingsService settingsService,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final l10n = AppLocalizations.of(context);

    switch (step) {
      case _OnboardingStep.welcomeNew:
        return _StepLayout(
          icon: Icons.psychology_alt_outlined,
          title: Text(
            l10n.thoughterOnboardingWelcomeTitle,
            style: theme.textTheme.titleLarge,
          ),
          body: l10n.thoughterOnboardingWelcomeBody,
          note: l10n.thoughterOnboardingWelcomeSafetyNote,
        );
      case _OnboardingStep.welcomeUpgrade:
        return _StepLayout(
          icon: Icons.verified_outlined,
          title: Text(
            l10n.thoughterOnboardingUpgradeTitle,
            style: theme.textTheme.titleLarge,
          ),
          body: l10n.thoughterOnboardingUpgradeBody,
          note: l10n.thoughterOnboardingUpgradeSyncNote,
        );
      case _OnboardingStep.webAccess:
        return _StepLayout(
          icon: Icons.public_outlined,
          title: Text(
            l10n.thoughterOnboardingWebTitle,
            style: theme.textTheme.titleLarge,
          ),
          body: l10n.thoughterOnboardingWebBody,
          note: l10n.thoughterOnboardingWebPrivacyNote,
          toggleCard: _ToggleCard(
            key: const ValueKey('thoughter_onboarding.web_toggle'),
            title: Text(l10n.agentWebAccessEnableTitle),
            subtitle: Text(l10n.thoughterOnboardingCanChangeInSettings),
            value: settingsService.agentWebAccessEnabled,
            onChanged: _toggleWebAccess,
          ),
        );
      case _OnboardingStep.memory:
        return _StepLayout(
          icon: Icons.history_edu_outlined,
          title: Text(
            l10n.thoughterOnboardingMemoryTitle,
            style: theme.textTheme.titleLarge,
          ),
          body: l10n.thoughterOnboardingMemoryBody,
          note: l10n.thoughterOnboardingMemorySyncNote,
          toggleCard: _ToggleCard(
            key: const ValueKey('thoughter_onboarding.memory_toggle'),
            title: Text(l10n.agentMemoryEnableTitle),
            subtitle: Text(l10n.thoughterOnboardingCanChangeInSettings),
            value: settingsService.agentMemoryEnabled,
            onChanged: _toggleMemory,
          ),
        );
      case _OnboardingStep.dreaming:
        final memoryOn = settingsService.agentMemoryEnabled;
        return _StepLayout(
          icon: Icons.auto_awesome_outlined,
          title: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              Text(
                l10n.thoughterOnboardingDreamingTitle,
                style: theme.textTheme.titleLarge,
              ),
              const ExperimentalBadge(compact: true),
            ],
          ),
          body: l10n.thoughterOnboardingDreamingBody,
          note: memoryOn
              ? l10n.thoughterOnboardingDreamingNote
              : l10n.thoughterOnboardingDreamingRequiresMemory,
          noteColor: memoryOn ? null : colorScheme.error,
          toggleCard: _ToggleCard(
            key: const ValueKey('thoughter_onboarding.dreaming_toggle'),
            title: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 6,
              runSpacing: 4,
              children: [
                Text(l10n.dreamingEnableTitle),
                const ExperimentalBadge(compact: true),
              ],
            ),
            subtitle: Text(
              memoryOn
                  ? l10n.thoughterOnboardingCanChangeInSettings
                  : l10n.thoughterOnboardingDreamingRequiresMemory,
            ),
            value: settingsService.dreamingEnabled,
            onChanged: memoryOn ? _toggleDreaming : null,
          ),
        );
    }
  }
}

class _StepLayout extends StatelessWidget {
  const _StepLayout({
    required this.icon,
    required this.title,
    required this.body,
    required this.note,
    this.noteColor,
    this.toggleCard,
  });

  final IconData icon;
  final Widget title;
  final String body;
  final String note;
  final Color? noteColor;
  final Widget? toggleCard;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: colorScheme.primaryContainer,
            borderRadius:
                BorderRadius.circular(AppShapeTokens.of(context).buttonRadius),
          ),
          child: Icon(
            icon,
            color: colorScheme.onPrimaryContainer,
          ),
        ),
        const SizedBox(height: 14),
        title,
        const SizedBox(height: 10),
        Text(
          body,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: colorScheme.onSurface,
          ),
        ),
        const SizedBox(height: 10),
        Text(
          note,
          style: theme.textTheme.bodySmall?.copyWith(
            color: noteColor ?? colorScheme.onSurfaceVariant,
          ),
        ),
        if (toggleCard != null) ...[
          const SizedBox(height: 14),
          toggleCard!,
        ],
      ],
    );
  }
}

class _ToggleCard extends StatelessWidget {
  const _ToggleCard({
    super.key,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final Widget title;
  final Widget subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final shapeTokens = AppShapeTokens.of(context);

    return Material(
      color: colorScheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(shapeTokens.cardRadius),
        side: BorderSide(
          color: colorScheme.outlineVariant.withValues(alpha: 0.7),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: SwitchListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
        title: title,
        subtitle: subtitle,
        value: value,
        onChanged: onChanged,
      ),
    );
  }
}
