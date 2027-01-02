import 'dart:async';

import 'package:thoughtecho/theme/app_semantic_colors.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'package:thoughtecho/constants/app_constants.dart';
import 'package:thoughtecho/extensions/note_tag_localization_extension.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:thoughtecho/models/note_tag.dart';
import 'package:thoughtecho/models/smart_push_settings.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/smart_push_service.dart';
import 'package:thoughtecho/theme/theme_style.dart';
import 'package:thoughtecho/utils/app_logger.dart';
import 'package:thoughtecho/utils/aptabase_helper.dart';
import '../widgets/app_snackbar.dart';
import '../core/config/distribution_config.dart';

part 'smart_push_settings_page_basic_sections.dart';
part 'smart_push_settings_page_custom_sections.dart';
part 'smart_push_settings_page_misc_sections.dart';

/// 智能推送设置页面
/// 重构版：简洁现代的UI设计，智能推送为默认模式
// Refactored: settings categories split into separate part files.
class SmartPushSettingsPage extends StatefulWidget {
  const SmartPushSettingsPage({
    super.key,
    @visibleForTesting this.requestNotificationPermissionOverride,
  });

  /// 仅测试用：覆盖通知权限请求结果，便于在桌面测试环境验证权限被拒分支。
  @visibleForTesting
  final Future<bool> Function()? requestNotificationPermissionOverride;

  @override
  State<SmartPushSettingsPage> createState() => _SmartPushSettingsPageState();
}

class _SmartPushSettingsPageState extends State<SmartPushSettingsPage> {
  static const Duration _sliderSaveDebounceDuration =
      Duration(milliseconds: 300);

  SmartPushSettings _settings = SmartPushSettings.defaultSettings();
  List<NoteTag> _availableTags = [];
  bool _isLoading = true;
  bool _isTesting = false;
  SmartPushService? _smartPushService;
  Timer? _saveDebounceTimer;
  SmartPushSettings? _pendingDebouncedSettings;
  int _saveRequestSequence = 0;

  void _updateState(VoidCallback fn) {
    if (!mounted) return;
    setState(fn);
  }

  /// 提交设置变更并静默持久化。
  ///
  /// 离散开关/选项变更立即落盘并取消挂起的防抖任务；
  /// 滑块拖动开启 [debounce]，避免连续拖动高频触发闹钟重调度。
  void _applySettingsChange(
    SmartPushSettings next, {
    bool debounce = false,
  }) {
    if (!mounted) return;
    _smartPushService ??= context.read<SmartPushService>();
    setState(() {
      _settings = next;
    });

    if (debounce) {
      _pendingDebouncedSettings = next;
      _saveDebounceTimer?.cancel();
      _saveDebounceTimer = Timer(_sliderSaveDebounceDuration, () {
        _saveDebounceTimer = null;
        final pending = _pendingDebouncedSettings;
        _pendingDebouncedSettings = null;
        if (pending == null) return;
        unawaited(_persistSettings(pending));
      });
      return;
    }

    _saveDebounceTimer?.cancel();
    _saveDebounceTimer = null;
    _pendingDebouncedSettings = null;
    unawaited(_persistSettings(next));
  }

  /// 页面返回或销毁时立即落盘尚未执行的防抖变更（幂等）。
  void _flushPendingSave() {
    _saveDebounceTimer?.cancel();
    _saveDebounceTimer = null;
    final pending = _pendingDebouncedSettings;
    _pendingDebouncedSettings = null;
    if (pending == null) return;
    unawaited(_persistSettings(pending));
  }

  Future<void> _persistSettings(SmartPushSettings next) async {
    final service = _smartPushService ??
        (mounted ? context.read<SmartPushService>() : null);
    if (service == null) return;
    _smartPushService = service;

    final requestSeq = ++_saveRequestSequence;
    try {
      await service.saveSettings(next);
    } catch (e, stack) {
      logError(
        '自动保存智能推送设置失败',
        error: e,
        stackTrace: stack,
        source: 'SmartPushSettingsPage',
      );
      if (!mounted) return;
      if (requestSeq != _saveRequestSequence ||
          _pendingDebouncedSettings != null) {
        return;
      }
      final fallback = service.settings;
      setState(() {
        _settings = fallback.copyWith(
          showAdvancedOptions: _settings.showAdvancedOptions,
        );
      });
      AppSnackBar.error(
        context,
        AppLocalizations.of(context).saveFailed(e.toString()),
      );
    }
  }

  @override
  void initState() {
    super.initState();
    AptabaseHelper.trackPageView('smart_push_settings');
    _loadData();
  }

  @override
  void dispose() {
    _flushPendingSave();
    super.dispose();
  }

  Future<void> _loadData() async {
    try {
      final smartPushService = context.read<SmartPushService>();
      _smartPushService = smartPushService;
      final databaseService = context.read<DatabaseService>();

      final tags = await databaseService.getTags();
      final loadedSettings = smartPushService.settings;

      if (mounted) {
        setState(() {
          _settings = loadedSettings;
          _availableTags = tags;
          _isLoading = false;
        });

        // 检查是否有精确闹钟权限（如果已启用功能但缺少权限）
        // 延迟执行以确保页面已构建完成
        if ((_settings.enabled || _settings.dailyQuotePushEnabled) && mounted) {
          Future.delayed(const Duration(milliseconds: 500), () {
            _checkPermissionAndShowDialog();
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isLoading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              AppLocalizations.of(context).loadFailed(e.toString()),
            ),
            duration: AppConstants.snackBarDurationError,
          ),
        );
      }
    }
  }

  Future<void> _testPush() async {
    setState(() => _isTesting = true);
    AptabaseHelper.trackEvent('feature_used', {'action': 'smart_push_test'});
    try {
      final smartPushService = context.read<SmartPushService>();

      final hasPermission =
          await smartPushService.requestNotificationPermission();
      if (!hasPermission) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                AppLocalizations.of(context).smartPushPermissionRequired,
              ),
              duration: AppConstants.snackBarDurationError,
            ),
          );
        }
        return;
      }

      final previewNote = await smartPushService.previewPush();
      if (previewNote == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                AppLocalizations.of(context).smartPushNoMatchingNotes,
              ),
              duration: AppConstants.snackBarDurationNormal,
            ),
          );
        }
        return;
      }

      await smartPushService.triggerPush();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(AppLocalizations.of(context).smartPushTestSent),
            duration: AppConstants.snackBarDurationNormal,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              AppLocalizations.of(context).testFailed(e.toString()),
            ),
            duration: AppConstants.snackBarDurationError,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isTesting = false);
      }
    }
  }

  Future<void> _checkPermissionAndShowDialog() async {
    if (!mounted) return;
    try {
      final smartPushService = context.read<SmartPushService>();
      final hasExactAlarmPermission =
          await smartPushService.checkExactAlarmPermission();

      if (!hasExactAlarmPermission && mounted) {
        // 直接申请精确闹钟权限（无需询问）
        final granted = await smartPushService.requestExactAlarmPermission();
        if (!granted && mounted) {
          final l10n = AppLocalizations.of(context);
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(l10n.exactAlarmDeniedHint),
                behavior: SnackBarBehavior.floating,
              ),
            );
          }
        }
        // 刷新页面状态以更新警告卡片
        if (mounted) {
          setState(() {});
        }
      }
    } catch (e) {
      // 忽略检查错误
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    if (_isLoading) {
      return Scaffold(
        appBar: AppBar(title: Text(l10n.smartPushTitle)),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _flushPendingSave();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(l10n.smartPushTitle),
        ),
        body: ListView(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          children: [
            // 主开关卡片
            _buildMainSwitchCard(l10n, theme, colorScheme),

            if (_settings.enabled || _settings.dailyQuotePushEnabled) ...[
              const SizedBox(height: 16),

              // 权限状态卡片（检测所有必需权限）
              _buildPermissionStatusCard(l10n, theme, colorScheme),
            ],

            if (_settings.enabled) ...[
              const SizedBox(height: 16),

              // 推送模式选择（只显示 智能/自定义 两个选项）
              _buildModeSelectionCard(l10n, theme, colorScheme),

              const SizedBox(height: 16),

              // 智能模式：推送频率拨盘（上限，疲劳系统在其内做减法）
              // 自定义模式不显示——时段和频率都由用户自己排，再叠一层上限
              // 只会让用户排的东西推不出来
              if (_settings.pushMode == PushMode.smart)
                _buildIntensityCard(l10n, theme, colorScheme)
              else ...[
                // 推送时间设置
                _buildTimeSettingsCard(l10n, theme, colorScheme),

                const SizedBox(height: 16),

                // 推送频率
                _buildFrequencyCard(l10n, theme, colorScheme),

                const SizedBox(height: 16),

                // 高级选项（回顾类型、天气筛选、标签筛选）
                _buildAdvancedOptionsCard(l10n, theme, colorScheme),
              ],

              const SizedBox(height: 24),

              // 测试推送按钮 - 仅在开发者模式显示
              Consumer<SettingsService>(
                builder: (context, settingsService, _) {
                  if (!settingsService.appSettings.developerMode) {
                    return const SizedBox.shrink();
                  }
                  return _buildTestButton(l10n, theme, colorScheme);
                },
              ),

              const SizedBox(height: 16),

              // 每日一言独立推送（始终显示，独立于智能推送开关）
              _buildDailyQuoteCard(l10n, theme, colorScheme),

              const SizedBox(height: 16),

              // 说明卡片
              _buildNoticeCard(l10n, theme, colorScheme),
            ],

            // 当智能推送未启用时，每日一言卡片单独显示
            if (!_settings.enabled) ...[
              const SizedBox(height: 16),

              // 每日一言独立推送（始终显示，独立于智能推送开关）
              _buildDailyQuoteCard(l10n, theme, colorScheme),
            ],

            const SizedBox(height: 32),
          ],
        ),
      ),
    );
  }

  /// 主开关卡片
}
