import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:thoughtecho/gen_l10n/app_localizations.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:geolocator/geolocator.dart';
import '../models/app_settings.dart';
import '../services/settings_service.dart';
import '../services/unified_log_service.dart';
import 'ai_settings_page.dart';
import 'hitokoto_settings_page.dart';
import 'theme_settings_page.dart';
import 'logs_settings_page.dart';
import 'mmkv_migration_diagnostic_page.dart';
import '../services/location_service.dart';
import '../services/weather_service.dart';
import '../services/version_check_service.dart';
import '../widgets/update_dialog.dart';
import '../core/config/distribution_config.dart';
import '../constants/app_constants.dart';
import 'backup_restore_page.dart';
import 'note_sync_page.dart';
import 'trash_page.dart';
import '../widgets/app_snackbar.dart';
import '../widgets/city_search_widget.dart';
import '../controllers/weather_search_controller.dart';
import 'tag_settings_page.dart';
import 'license_page.dart' as license;
import 'preferences_detail_page.dart';
import 'user_guide_page.dart';
import 'feedback_contact_page.dart';
import 'release_notes_page.dart';
import '../utils/app_scroll_behavior.dart';
import '../utils/feature_guide_helper.dart';
import 'storage_management_page.dart';
import 'local_ai_settings_page.dart'; // 导入本地 AI 设置页面
import 'smart_push_settings_page.dart'; // 导入智能推送设置页面
import '../widgets/anniversary_animation_overlay.dart';
import '../widgets/anniversary_badges.dart';
import '../widgets/anniversary_notebook_icon.dart';
import '../utils/anniversary_banner_text_utils.dart';
import '../utils/anniversary_display_utils.dart';
import 'webdav_sync_page.dart';
import '../services/webdav_sync_service.dart';
import '../utils/aptabase_helper.dart';
import '../utils/lww_utils.dart';
import '../theme/theme_style.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  SettingsPageState createState() => SettingsPageState();
}

class SettingsPageState extends State<SettingsPage> {
  // --- 定义链接地址 ---
  final String _projectUrl = 'https://github.com/Shangjin-Xiao/ThoughtEcho';
  final String _websiteUrl = 'https://note.shangjinyun.cn/';
  final String _privacyUrl = AppConstants.privacyPolicyUrl;
  final String _termsUrl = AppConstants.termsOfServiceUrl;
  // --- 链接地址结束 ---
  final TextEditingController _locationController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  // --- 版本检查相关状态 ---
  bool _isCheckingUpdate = false;
  String? _updateCheckMessage;

  // --- 开发者模式相关 ---
  int _logoTapCount = 0;
  DateTime? _lastLogoTap;

  // 功能引导 keys
  final GlobalKey _preferencesGuideKey = GlobalKey();
  final GlobalKey _startupPageGuideKey = GlobalKey();
  final GlobalKey _themeGuideKey = GlobalKey();
  bool _guidesTriggered = false;

  @override
  void initState() {
    super.initState();
    // 初始化位置控制器
    _initLocationController();
  }

  /// 当设置页真正可见时触发功能引导。
  ///
  /// 返回是否真的弹了一个气泡——调用方（`HomeGuideCoordinator`）用它来记账，
  /// 保证一次会话里全应用只打扰用户一次。
  Future<bool> showGuidesIfNeeded({bool Function()? shouldShow}) async {
    if (_guidesTriggered) return false;

    final allShown =
        FeatureGuideHelper.hasShown(context, 'settings_preferences') &&
            FeatureGuideHelper.hasShown(context, 'settings_startup') &&
            FeatureGuideHelper.hasShown(context, 'settings_theme');

    if (allShown) {
      _guidesTriggered = true;
      return false;
    }

    _guidesTriggered = true;
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) return false;
    return _showSettingsGuides(shouldShow: shouldShow);
  }

  /// 显示设置页功能引导：三个候选里只放最靠前的那个，其余留到下次进设置页。
  Future<bool> _showSettingsGuides({bool Function()? shouldShow}) {
    return FeatureGuideHelper.showFirstAvailable(
      context: context,
      guides: [
        ('settings_preferences', _preferencesGuideKey),
        ('settings_startup', _startupPageGuideKey),
        ('settings_theme', _themeGuideKey),
      ],
      shouldShow: () {
        if (!mounted) {
          return false;
        }
        if (shouldShow != null && !shouldShow()) {
          return false;
        }
        return true;
      },
    );
  }

  void _initLocationController() {
    // 延迟初始化，确保 Provider 可用
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        final locationService = Provider.of<LocationService>(
          context,
          listen: false,
        );
        _locationController.text = locationService.getFormattedLocation();
      }
    });
  }

  @override
  void dispose() {
    _locationController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  // --- 辅助函数：启动 URL ---
  Future<void> _launchUrl(String url) async {
    final Uri uri = Uri.parse(url);
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      final messenger = ScaffoldMessenger.of(context);
      messenger.showSnackBar(
        SnackBar(
          content: Text(l10n.cannotOpenLink(url)),
          duration: AppConstants.snackBarDurationError,
        ),
      );
    }
  }
  // --- 启动 URL 辅助函数结束 ---

  // --- 版本检查方法 ---
  Future<void> _checkForUpdates({bool showNoUpdateMessage = true}) async {
    if (_isCheckingUpdate) return;

    if (!kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android &&
        DistributionConfig.isPlayStore) {
      await UpdateBottomSheet.openGooglePlayStore(context);
      return;
    }

    setState(() {
      _isCheckingUpdate = true;
      _updateCheckMessage = null;
    });

    try {
      final versionInfo = await VersionCheckService.checkForUpdates(
        forceRefresh: true,
      );

      setState(() {
        _isCheckingUpdate = false;
      });

      if (mounted) {
        await UpdateBottomSheet.show(
          context,
          versionInfo,
          showNoUpdateMessage: showNoUpdateMessage,
        );
      }
    } catch (e) {
      setState(() {
        _isCheckingUpdate = false;
        _updateCheckMessage = e.toString();
      });

      if (mounted) {
        final l10n = AppLocalizations.of(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.checkUpdateFailed(e.toString())),
            backgroundColor: Theme.of(context).colorScheme.error,
            duration: AppConstants.snackBarDurationError,
          ),
        );
      }
    }
  }

  // --- 版本检查方法结束 ---

  // 显示城市搜索对话框
  void _showCitySearchDialog(BuildContext context) {
    final locationService = Provider.of<LocationService>(
      context,
      listen: false,
    );
    final weatherService = Provider.of<WeatherService>(context, listen: false);

    // 创建天气搜索控制器
    final weatherController = WeatherSearchController(
      locationService,
      weatherService,
    );

    showDialog(
      context: context,
      builder: (dialogContext) => ChangeNotifierProvider.value(
        value: weatherController,
        child: Dialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(
              AppShapeTokens.of(context).dialogRadius,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 16.0,
            vertical: 24.0,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 520,
              maxHeight: MediaQuery.sizeOf(context).height * 0.82,
            ),
            child: CitySearchWidget(
              weatherController: weatherController,
              onSuccess: () {
                // 刷新设置页面的状态
                if (mounted) {
                  setState(() {
                    _locationController.text =
                        locationService.getFormattedLocation();
                  });
                }
              },
            ),
          ),
        ),
      ),
    ).then((_) {
      // 对话框关闭后，释放控制器
      weatherController.dispose();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    final l10n = AppLocalizations.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.settingsTitle),
      ),
      body: wrapWithDesktopScrollbar(
        context,
        controller: _scrollController,
        child: ListView(
          controller: _scrollController,
          children: [
            // 周年庆典横幅（每届 3-23 至 4-30 期间显示，开发者模式可模拟）
            _buildAnniversaryBanner(context),

            // 位置和天气设置 Card
            Consumer<LocationService>(
              builder: (context, locationService, _) => Card(
                margin: const EdgeInsets.all(8.0),
                child: Column(
                  children: [
                    ListTile(
                      title: Text(l10n.settingsLocationWeather),
                      leading: const Icon(Icons.location_on),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16.0),
                      child: Divider(
                        color: theme.colorScheme.outline.withAlpha(
                          (0.2 * 255).round(),
                        ),
                      ),
                    ),
                    SwitchListTile(
                      title: Text(l10n.settingsUseLocationService),
                      subtitle: Text(
                        locationService.hasLocationPermission
                            ? (locationService.isLocationServiceEnabled
                                ? l10n.settingsLocationEnabled
                                : l10n.settingsLocationPermissionOnly)
                            : l10n.settingsLocationNoPermission,
                        style: TextStyle(
                          fontSize: 12,
                          color: locationService.hasLocationPermission &&
                                  locationService.isLocationServiceEnabled
                              ? theme.colorScheme.primary
                              : theme.colorScheme.error,
                        ),
                      ),
                      value: locationService.hasLocationPermission &&
                          locationService.isLocationServiceEnabled,
                      onChanged: (value) async {
                        if (value) {
                          bool permissionGranted =
                              await locationService.requestLocationPermission();
                          if (!permissionGranted) {
                            if (mounted && context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(l10n.locationPermissionDenied),
                                  duration: AppConstants.snackBarDurationError,
                                ),
                              );
                            }
                            return;
                          }

                          bool serviceEnabled =
                              await Geolocator.isLocationServiceEnabled();
                          if (!mounted) return; // Add this check
                          if (!serviceEnabled) {
                            if (mounted && context.mounted) {
                              final currentContext =
                                  context; // Capture context before async gap
                              showDialog(
                                context: currentContext,
                                builder: (context) => AlertDialog(
                                  title: Text(l10n.enableLocationService),
                                  content: Text(l10n.enableLocationServiceDesc),
                                  actions: [
                                    TextButton(
                                      onPressed: () =>
                                          Navigator.pop(currentContext),
                                      child: Text(l10n.cancel),
                                    ),
                                    TextButton(
                                      onPressed: () async {
                                        if (!currentContext.mounted) {
                                          return; // Check mounted before pop
                                        }
                                        Navigator.pop(currentContext);
                                        await Geolocator.openLocationSettings();
                                        if (!mounted) return; // Add this check
                                      },
                                      child: Text(l10n.goToSettings),
                                    ),
                                  ],
                                ),
                              );
                            }
                            return;
                          }

                          if (mounted && context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(l10n.gettingLocation),
                                duration: const Duration(seconds: 2),
                              ),
                            );
                          }
                          final position =
                              await locationService.getCurrentLocation();
                          if (!mounted) return; // Add this check
                          if (position != null) {
                            if (context.mounted) {
                              final scaffoldMessenger = ScaffoldMessenger.of(
                                context,
                              );
                              scaffoldMessenger.removeCurrentSnackBar();
                              scaffoldMessenger.showSnackBar(
                                SnackBar(
                                  content: Text(l10n.locationServiceEnabled),
                                  duration:
                                      AppConstants.snackBarDurationImportant,
                                ),
                              );
                            }
                            setState(() {
                              _locationController.text =
                                  locationService.getFormattedLocation();
                            });
                          } else {
                            if (!mounted) return;
                            if (context.mounted) {
                              final scaffoldMessenger = ScaffoldMessenger.of(
                                context,
                              );
                              scaffoldMessenger.removeCurrentSnackBar();
                              scaffoldMessenger.showSnackBar(
                                SnackBar(
                                  content: Text(l10n.cannotGetLocation),
                                  duration: AppConstants.snackBarDurationError,
                                ),
                              );
                            }
                          }
                        } else {
                          if (!mounted) return;
                          if (context.mounted) {
                            final scaffoldMessenger =
                                ScaffoldMessenger.of(context);
                            scaffoldMessenger.showSnackBar(
                              SnackBar(
                                content: Text(l10n.locationServiceDisabled),
                                duration: AppConstants.snackBarDurationNormal,
                              ),
                            );
                          }
                        }
                        if (mounted) {
                          setState(() {});
                        }
                      },
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16.0,
                        vertical: 8.0,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l10n.settingsSetLocation,
                            style: theme.textTheme.titleSmall,
                          ),
                          const SizedBox(height: 8.0),
                          FilledButton.tonalIcon(
                            icon: const Icon(Icons.search),
                            label: Text(l10n.settingsSearchCity),
                            style: FilledButton.styleFrom(
                              minimumSize: const Size.fromHeight(50),
                            ),
                            onPressed: () {
                              _showCitySearchDialog(context);
                            },
                          ),
                          const SizedBox(height: 8.0),
                          Text(
                            '${l10n.settingsCurrentLocation}: ${locationService.currentAddress ?? l10n.settingsNotSet}',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 8.0),
                        ],
                      ),
                    ),
                    // 当前天气信息已移动到"搜索并选择城市"对话框内
                  ],
                ),
              ),
            ),

            // 应用设置 Card (保持不变)
            Card(
              margin: const EdgeInsets.all(8.0),
              child: Column(
                children: [
                  ListTile(
                    title: Text(l10n.settingsAppSettings),
                    leading: const Icon(Icons.settings),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16.0),
                    child: Divider(
                      color: theme.colorScheme.outline.withAlpha(
                        (0.2 * 255).round(),
                      ),
                    ),
                  ),
                  // 语言设置
                  _buildLanguageItem(context),
                  // 二级页面入口：偏好设置
                  ListTile(
                    key: _preferencesGuideKey, // 功能引导 key
                    title: Text(l10n.settingsPreferences),
                    subtitle: Text(l10n.settingsPreferencesDesc),
                    leading: const Icon(Icons.tune),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => const PreferencesDetailPage(),
                        ),
                      );
                    },
                  ),

                  // 添加默认启动页面设置
                  _buildDefaultStartPageItem(context),

                  ListTile(
                    key: _themeGuideKey, // 功能引导 key
                    title: Text(l10n.settingsTheme),
                    subtitle: Text(l10n.settingsThemeDesc),
                    leading: const Icon(Icons.color_lens_outlined),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => const ThemeSettingsPage(),
                        ),
                      );
                    },
                  ),
                  ListTile(
                    title: Text(l10n.settingsAI),
                    subtitle: Text(l10n.settingsAIDesc),
                    leading: const Icon(Icons.auto_awesome),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => const AISettingsPage(),
                        ),
                      );
                    },
                  ),
                  // 智能推送
                  Builder(
                    builder: (context) {
                      return ListTile(
                        title: Text(l10n.smartPushTitle),
                        subtitle: Text(l10n.smartPushDesc),
                        leading:
                            const Icon(Icons.notifications_active_outlined),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) =>
                                  const SmartPushSettingsPage(),
                            ),
                          );
                        },
                      );
                    },
                  ),
                  ListTile(
                    title: Text(l10n.settingsHitokoto),
                    subtitle: Text(l10n.settingsHitokotoDesc),
                    leading: const Icon(Icons.format_quote_outlined),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => const HitokotoSettingsPage(),
                        ),
                      );
                    },
                  ),
                  // 日志和实验性开关已移至「实验室」Card（_buildLabSection）
                  // 存储管理
                  ListTile(
                    title: Text(l10n.settingsStorage),
                    subtitle: Text(l10n.settingsStorageDesc),
                    leading: const Icon(Icons.storage_outlined),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => const StorageManagementPage(),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),

            // 内容管理 Card (保持不变)
            Card(
              margin: const EdgeInsets.all(8.0),
              child: Column(
                children: [
                  ListTile(
                    title: Text(l10n.settingsContentManagement),
                    leading: const Icon(Icons.category),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16.0),
                    child: Divider(
                      color: theme.colorScheme.outline.withAlpha(
                        (0.2 * 255).round(),
                      ),
                    ),
                  ),
                  ListTile(
                    title: Text(l10n.settingsTags),
                    subtitle: Text(l10n.settingsTagsDesc),
                    leading: const Icon(Icons.label_outline),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => const TagSettingsPage(),
                        ),
                      );
                    },
                  ),
                  ListTile(
                    title: Text(l10n.settingsBackup),
                    subtitle: Text(l10n.settingsBackupDesc),
                    leading: const Icon(Icons.backup_outlined),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => const BackupRestorePage(),
                        ),
                      );
                    },
                  ),
                  ListTile(
                    title: Text(l10n.trash),
                    subtitle: Consumer<SettingsService>(
                      builder: (context, settingsService, _) => Text(
                        _retentionLabel(
                          l10n,
                          settingsService.trashRetentionDays,
                        ),
                      ),
                    ),
                    leading: const Icon(Icons.delete_outline),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => const TrashPage(),
                        ),
                      );
                    },
                  ),
                  ListTile(
                    title: Text(l10n.settingsSync),
                    subtitle: Text(l10n.settingsSyncDesc),
                    leading: const Icon(Icons.sync),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => const NoteSyncPage(),
                        ),
                      );
                    },
                  ),
                  ListTile(
                    title: Row(
                      children: [
                        Text(l10n.webdavSyncTitle),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.tertiaryContainer,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            'Preview',
                            style: theme.textTheme.labelSmall?.copyWith(
                                color: theme.colorScheme.onTertiaryContainer),
                          ),
                        ),
                      ],
                    ),
                    subtitle: Consumer<WebDAVSyncService>(
                      builder: (context, webdavSync, _) {
                        if (!webdavSync.enabled) {
                          return Text(l10n.webdavSyncSubtitle);
                        }
                        String statusStr = '';
                        if (webdavSync.syncStatus == WebDAVSyncStatus.syncing) {
                          statusStr = l10n.webdavStatusSyncing;
                        } else if (webdavSync.syncStatus ==
                            WebDAVSyncStatus.success) {
                          statusStr = l10n.webdavStatusSuccess;
                        } else if (webdavSync.syncStatus ==
                            WebDAVSyncStatus.failed) {
                          statusStr = l10n.webdavStatusFailed;
                        }

                        final timeStr = webdavSync.lastSyncTime.isNotEmpty
                            ? LWWUtils.formatTimestamp(webdavSync.lastSyncTime)
                            : l10n.webdavNeverSynced;

                        return Text(statusStr.isNotEmpty
                            ? l10n.settingsWebdavStatusWithTime(
                                statusStr, timeStr)
                            : l10n.settingsWebdavEnabledWithTime(timeStr));
                      },
                    ),
                    leading: const Icon(Icons.cloud_sync_outlined),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => const WebDAVSyncPage(),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),

            // --- 修改后的关于信息 Card ---
            Card(
              margin: const EdgeInsets.all(8.0),
              child: Column(
                children: [
                  // --- 修改：关于标题 ListTile，点击弹出包含链接的对话框 ---
                  ListTile(
                    title: Text(l10n.settingsAbout),
                    leading: const Icon(Icons.info_outline),
                    trailing: const Icon(Icons.chevron_right), // 添加箭头指示可点击
                    onTap: () {
                      // 使用自定义关于对话框替代 showAboutDialog，以避免系统自动添加 "查看许可证" 按钮
                      showDialog(
                        context: context,
                        builder: (dialogContext) => AlertDialog(
                          // **不给 title。** 「关于 心迹 (ThoughtEcho)」在对话框那点
                          // 宽度里必然折行，折出来的第二行是孤零零一个
                          // 「(ThoughtEcho)」压在图标上方。应用名本来就该在图标
                          // 底下——那是关于页的读法，也不用再重复一遍「关于」。
                          contentPadding: const EdgeInsets.only(top: 28),
                          content: SizedBox(
                            width: double.maxFinite,
                            child: SingleChildScrollView(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  GestureDetector(
                                    onTap: _handleLogoTap,
                                    child: Image.asset(
                                      'assets/icon.png',
                                      width: 64,
                                      height: 64,
                                      errorBuilder:
                                          (context, error, stackTrace) {
                                        return Container(
                                          width: 64,
                                          height: 64,
                                          decoration: BoxDecoration(
                                            color: Theme.of(
                                              context,
                                            ).colorScheme.primary,
                                            borderRadius: BorderRadius.circular(
                                              AppShapeTokens.of(context)
                                                  .buttonRadius,
                                            ),
                                          ),
                                          // 前景取 onPrimary 而不是白：动态取色下
                                          // primary 可能是浅色，白图标会糊在上面。
                                          child: Center(
                                            child: Icon(
                                              Icons.apps,
                                              color: Theme.of(
                                                context,
                                              ).colorScheme.onPrimary,
                                              size: 36,
                                            ),
                                          ),
                                        );
                                      },
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                  Text(
                                    l10n.appTitle,
                                    textAlign: TextAlign.center,
                                    style: theme.textTheme.titleLarge,
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    l10n.settingsAboutSlogan,
                                    textAlign: TextAlign.center,
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      color: theme.colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                  const SizedBox(height: 20),
                                  // 五个入口过去是五颗等宽的实心主按钮，从上到下
                                  // 摞成一堵棕色的墙：全都长得像「主操作」，等于
                                  // 一个都不是，对话框也被撑得比屏幕还高。
                                  // 它们本来就是导航项，按导航项排——一行一条，
                                  // 图标 + 文字 + 去向指示。
                                  Divider(
                                    height: 1,
                                    color: theme.colorScheme.outlineVariant,
                                  ),
                                  _buildAboutEntry(
                                    context: context,
                                    icon: Icons.language_outlined,
                                    text: l10n.settingsVisitWebsite,
                                    onTap: () => _launchUrl(_websiteUrl),
                                    isExternal: true,
                                  ),
                                  _buildAboutEntry(
                                    context: context,
                                    icon: Icons.code_outlined,
                                    text: l10n.settingsViewSource,
                                    onTap: () => _launchUrl(_projectUrl),
                                    isExternal: true,
                                  ),
                                  _buildAboutEntry(
                                    context: context,
                                    icon: Icons.help_outline,
                                    text: l10n.userGuide,
                                    onTap: () {
                                      Navigator.pop(dialogContext);
                                      Navigator.push(
                                        context,
                                        MaterialPageRoute(
                                          builder: (context) =>
                                              const UserGuidePage(),
                                        ),
                                      );
                                    },
                                  ),
                                  _buildAboutEntry(
                                    context: context,
                                    icon: Icons.article_outlined,
                                    text: l10n.settingsViewLicenses,
                                    onTap: () {
                                      Navigator.pop(dialogContext);
                                      Navigator.push(
                                        context,
                                        MaterialPageRoute(
                                          builder: (context) =>
                                              const license.LicensePage(),
                                        ),
                                      );
                                    },
                                  ),
                                  _buildAboutEntry(
                                    context: context,
                                    icon: Icons.privacy_tip_outlined,
                                    text: l10n.settingsPrivacyPolicy,
                                    onTap: () => _launchUrl(_privacyUrl),
                                    isExternal: true,
                                  ),
                                  _buildAboutEntry(
                                    context: context,
                                    icon: Icons.description_outlined,
                                    text: l10n.settingsTermsOfService,
                                    onTap: () => _launchUrl(_termsUrl),
                                    isExternal: true,
                                  ),
                                ],
                              ),
                            ),
                          ),
                          actions: [
                            TextButton(
                              style: _textButtonStyle(dialogContext),
                              onPressed: () => Navigator.pop(dialogContext),
                              child: Text(l10n.close),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                  // --- 关于标题 ListTile 结束 ---

                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16.0),
                    child: Divider(
                      color: theme.colorScheme.outline.withAlpha(
                        (0.2 * 255).round(),
                      ),
                    ),
                  ),
                  ListTile(
                    title: Text(l10n.feedbackAndContact),
                    leading: const Icon(Icons.feedback_outlined),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) => const FeedbackContactPage(),
                        ),
                      );
                    },
                  ),

                  // 添加分隔线
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16.0),
                    child: Divider(
                      color: Theme.of(
                        context,
                      ).colorScheme.outline.withAlpha((0.2 * 255).round()),
                    ),
                  ),

                  // 更新内容 ListTile：升级时自动弹过一次，这里是回头再看的入口
                  ListTile(
                    title: Text(l10n.settingsReleaseNotes),
                    subtitle: Text(l10n.settingsReleaseNotesDesc),
                    leading: const Icon(Icons.auto_stories_outlined),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) =>
                              const ReleaseNotesPage.currentRelease(),
                        ),
                      );
                    },
                  ),

                  // 添加分隔线
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16.0),
                    child: Divider(
                      color: Theme.of(
                        context,
                      ).colorScheme.outline.withAlpha((0.2 * 255).round()),
                    ),
                  ),

                  // 检查更新 ListTile
                  ListTile(
                    title: Text(l10n.settingsCheckUpdate),
                    subtitle: _updateCheckMessage != null
                        ? Text(
                            _updateCheckMessage!,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          )
                        : Text(l10n.settingsCheckUpdateDesc),
                    leading: _isCheckingUpdate
                        ? const SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.system_update),
                    trailing: _isCheckingUpdate
                        ? null
                        : const Icon(Icons.chevron_right),
                    onTap: _isCheckingUpdate ? null : () => _checkForUpdates(),
                  ),
                ],
              ),
            ),

            // --- 关于信息 Card 结束 ---

            // 实验室 Card（仅开发者模式可见，放在最后避免干扰普通用户）
            _buildLabSection(context),

            const SizedBox(height: 20), // 底部增加一些间距
          ],
        ),
      ),
    );
  }

  String _retentionLabel(AppLocalizations l10n, int days) {
    switch (days) {
      case 7:
        return l10n.trashRetentionOption7Days;
      case 90:
        return l10n.trashRetentionOption90Days;
      case 30:
      default:
        return l10n.trashRetentionOption30Days;
    }
  }

  // --- 处理 Logo 三击激活开发者模式 ---
  void _handleLogoTap() async {
    final now = DateTime.now();

    // 如果距离上次点击超过2秒，重置计数
    if (_lastLogoTap != null && now.difference(_lastLogoTap!).inSeconds > 2) {
      _logoTapCount = 0;
    }

    _lastLogoTap = now;
    _logoTapCount++;

    if (_logoTapCount >= 3) {
      _logoTapCount = 0;
      final settingsService = context.read<SettingsService>();
      final currentSettings = settingsService.appSettings;
      final newDeveloperMode = !currentSettings.developerMode;

      await settingsService.updateAppSettings(
        currentSettings.copyWith(developerMode: newDeveloperMode),
      );

      // 同步更新日志服务的持久化状态
      UnifiedLogService.instance.setPersistenceEnabled(newDeveloperMode);

      if (!mounted) return;
      final l10n = AppLocalizations.of(context);

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            newDeveloperMode
                ? l10n.developerModeEnabled
                : l10n.developerModeDisabled,
          ),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );

      // 关闭对话框
      Navigator.of(context).pop();
    }
  }

  /// 实验室：开发者模式下的调试入口和实验性开关。
  ///
  /// 这些项过去散落在「应用设置」Card 里，每一项各自包一层
  /// `Consumer<SettingsService>` 重复判断 `developerMode`，普通用户看到的是一张
  /// 混了实验开关的设置卡。现在整张 Card 只判断一次，非开发者模式完全不渲染。
  Widget _buildLabSection(BuildContext context) {
    return Consumer<SettingsService>(
      builder: (context, settingsService, _) {
        if (!settingsService.appSettings.developerMode) {
          return const SizedBox.shrink();
        }
        final l10n = AppLocalizations.of(context);
        final theme = Theme.of(context);

        return Card(
          margin: const EdgeInsets.all(8.0),
          child: Column(
            children: [
              ListTile(
                title: Text(l10n.settingsLab),
                subtitle: Text(l10n.settingsLabDesc),
                leading: const Icon(Icons.science_outlined),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16.0),
                child: Divider(
                  color: theme.colorScheme.outline.withValues(alpha: 0.2),
                ),
              ),

              // 日志设置入口
              ListTile(
                title: Text(l10n.settingsLogs),
                subtitle: Text(l10n.settingsLogsDesc),
                leading: const Icon(Icons.article_outlined),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (context) => const LogsSettingsPage(),
                    ),
                  );
                },
              ),

              // MMKV 迁移与解析诊断入口
              ListTile(
                key: const Key('settings_lab_mmkv_diagnostic_tile'),
                title: Text(l10n.mmkvDiagnosticTitle),
                subtitle: Text(l10n.mmkvDiagnosticSubtitle),
                leading: const Icon(Icons.storage_outlined),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (context) => const MmkvMigrationDiagnosticPage(),
                    ),
                  );
                },
              ),

              // 本地 AI 功能入口（实验室统一收口开发者模式可见性）
              ListTile(
                title: Row(
                  children: [
                    Flexible(
                      child: Text(
                        l10n.localAiFeatures,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.tertiary.withValues(
                          alpha: 0.2,
                        ),
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(
                          color: theme.colorScheme.tertiary.withValues(
                            alpha: 0.5,
                          ),
                        ),
                      ),
                      child: Text(
                        l10n.localAiFeaturesPreview,
                        style: Theme.of(context)
                            .textTheme
                            .labelSmall
                            ?.copyWith(color: theme.colorScheme.tertiary),
                      ),
                    ),
                  ],
                ),
                subtitle: Text(l10n.localAiFeaturesDesc),
                leading: const Icon(Icons.device_hub),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (context) => const LocalAISettingsPage(),
                    ),
                  );
                },
              ),

              // 记录页禁用卡片阴影
              SwitchListTile(
                title: Text(l10n.noteListDisableCardShadowsExperiment),
                subtitle: Text(l10n.noteListDisableCardShadowsExperimentDesc),
                secondary: const Icon(Icons.layers_clear_outlined),
                value: settingsService.noteListDisableCardShadows,
                onChanged: settingsService.setNoteListDisableCardShadows,
              ),

              // 首屏滚动性能监测
              // 注意：这一项过去错误复用了 l10n.logDebugInfo（「日志调试信息」），
              // 和下面真正的调试信息入口标题完全相同，现已改用专属文案。
              SwitchListTile(
                title: Text(l10n.firstOpenScrollPerfMonitorExperiment),
                subtitle: Text(l10n.firstOpenScrollPerfMonitorExperimentDesc),
                secondary: const Icon(Icons.speed_outlined),
                value: settingsService.enableFirstOpenScrollPerfMonitor,
                onChanged: settingsService.setEnableFirstOpenScrollPerfMonitor,
              ),

              // AddNote 自动聚焦
              SwitchListTile(
                title: Text(l10n.addNoteAutoFocusExperiment),
                subtitle: Text(l10n.addNoteAutoFocusExperimentDesc),
                secondary: const Icon(Icons.keyboard_outlined),
                value: settingsService.addNoteDialogAutoFocus,
                onChanged: settingsService.setAddNoteDialogAutoFocus,
              ),

              // AddNote 延迟获取元数据
              SwitchListTile(
                title: Text(l10n.addNoteDeferMetadataExperiment),
                subtitle: Text(l10n.addNoteDeferMetadataExperimentDesc),
                secondary: const Icon(Icons.timer_outlined),
                value: settingsService.addNoteDialogDeferAutoMetadata,
                onChanged: settingsService.setAddNoteDialogDeferAutoMetadata,
              ),

              // 记录页图片显示方式
              ListTile(
                isThreeLine: true,
                title: Text(l10n.noteCardMediaStyleExperiment),
                subtitle: Text(
                  _noteCardMediaStyleDesc(
                    l10n,
                    settingsService.noteCardMediaStyle,
                  ),
                ),
                leading: const Icon(Icons.photo_size_select_large_outlined),
                trailing: DropdownButton<String>(
                  value: settingsService.noteCardMediaStyle,
                  items: [
                    DropdownMenuItem(
                      value: NoteCardMediaStyle.thumbnail,
                      child: Text(l10n.noteCardMediaStyleThumbnail),
                    ),
                    DropdownMenuItem(
                      value: NoteCardMediaStyle.inline,
                      child: Text(l10n.noteCardMediaStyleInline),
                    ),
                    DropdownMenuItem(
                      value: NoteCardMediaStyle.banner,
                      child: Text(l10n.noteCardMediaStyleBanner),
                    ),
                  ],
                  onChanged: (value) {
                    if (value != null) {
                      settingsService.setNoteCardMediaStyle(value);
                    }
                  },
                ),
              ),

              // 记录页添加笔记动画
              ListTile(
                title: Text(l10n.noteInsertAnimationExperiment),
                subtitle: Text(
                  l10n.noteInsertAnimationCurrent(
                    _noteInsertAnimationLabel(
                      l10n,
                      settingsService.noteInsertAnimationType,
                    ),
                  ),
                ),
                leading: const Icon(Icons.animation_outlined),
                trailing: DropdownButton<String>(
                  value: settingsService.noteInsertAnimationType,
                  items: [
                    DropdownMenuItem(
                      value: 'scale',
                      child: Text(l10n.noteInsertAnimationScale),
                    ),
                    DropdownMenuItem(
                      value: 'slide',
                      child: Text(l10n.noteInsertAnimationSlide),
                    ),
                    DropdownMenuItem(
                      value: 'none',
                      child: Text(l10n.noteInsertAnimationNone),
                    ),
                  ],
                  onChanged: (value) {
                    if (value != null) {
                      settingsService.setNoteInsertAnimationType(value);
                    }
                  },
                ),
              ),

              // 周年庆典模拟
              _buildAnniversarySimulationTile(settingsService, l10n),

              // 日志调试信息（仅 Debug 构建）
              if (kDebugMode)
                ListTile(
                  title: Text(l10n.logDebugInfo),
                  subtitle: Text(l10n.logDebugInfoDesc),
                  leading: const Icon(Icons.bug_report),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _showLogDebugInfo(context),
                ),
            ],
          ),
        );
      },
    );
  }

  /// 实验室里唯一的周年庆典调试项：一个开关，打开就把整届庆典拉到当下。
  ///
  /// 一周年那版铺了五项（模拟届数下拉、动画开关、已参与记录、清空记录、立即预览），
  /// 可实际调试时它们基本都要一起动。现在收成一个开关：打开就把下一届拉到当下 ——
  /// 设置页横幅按那一届展示，启动时也不再受「每届只自动播一次」限制，每次都播；
  /// 关掉回到按真实日期判断。全程不碰参与记录，勋章是用户自己的东西。
  Widget _buildAnniversarySimulationTile(
    SettingsService settingsService,
    AppLocalizations l10n,
  ) {
    final simulatedYear = settingsService.anniversarySimulatedYear;
    final enabled = simulatedYear > 0;
    final targetYear = AnniversaryDisplayUtils.nextEditionYear(DateTime.now());

    return SwitchListTile(
      title: Text(l10n.developerAnniversarySimulate),
      subtitle: Text(
        enabled
            ? l10n.developerAnniversarySimulateDescActive(simulatedYear)
            : l10n.developerAnniversarySimulateDescOff(targetYear),
      ),
      secondary: const Icon(Icons.cake_outlined),
      value: enabled,
      onChanged: (value) => settingsService.setAnniversarySimulationEnabled(
        value,
        year: targetYear,
      ),
    );
  }

  /// 记录页媒体版式的说明文案。三种版式的取舍差别较大，直接把代价写在副标题上，
  /// 省得每次都要回去翻代码注释。
  String _noteCardMediaStyleDesc(AppLocalizations l10n, String style) {
    switch (style) {
      case NoteCardMediaStyle.inline:
        return l10n.noteCardMediaStyleInlineDesc;
      case NoteCardMediaStyle.banner:
        return l10n.noteCardMediaStyleBannerDesc;
      default:
        return l10n.noteCardMediaStyleThumbnailDesc;
    }
  }

  /// 记录页插入动画方案的显示名。
  String _noteInsertAnimationLabel(AppLocalizations l10n, String type) {
    switch (type) {
      case 'scale':
        return l10n.noteInsertAnimationScale;
      case 'slide':
        return l10n.noteInsertAnimationSlide;
      default:
        return l10n.noteInsertAnimationNone;
    }
  }

  /// 展示日志数据库状态和统计信息（Debug 构建的调试入口）。
  Future<void> _showLogDebugInfo(BuildContext context) async {
    final l10n = AppLocalizations.of(context);
    final logService = Provider.of<UnifiedLogService>(context, listen: false);

    try {
      final dbStatus = await logService.getDatabaseStatus();
      final logSummary = logService.getLogSummary();

      if (!context.mounted) return;
      showDialog(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(l10n.logDebugInfo),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  l10n.databaseStatus,
                  style: Theme.of(dialogContext).textTheme.titleSmall,
                ),
                ...dbStatus.entries.map((e) => Text('${e.key}: ${e.value}')),
                const SizedBox(height: 16),
                Text(
                  l10n.logStatistics,
                  style: Theme.of(dialogContext).textTheme.titleSmall,
                ),
                ...logSummary.entries.map((e) => Text('${e.key}: ${e.value}')),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: Text(l10n.close),
            ),
          ],
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      AppSnackBar.error(context, l10n.getDebugInfoFailed(e.toString()));
    }
  }

  /// 关于对话框里的一条入口。
  ///
  /// [isExternal] 为 true 表示这一条会离开应用（浏览器），尾部图标因此是
  /// 「新窗口打开」而不是「进入下一页」——两种去向不该长一个样。
  Widget _buildAboutEntry({
    required BuildContext context,
    required IconData icon,
    required String text,
    required VoidCallback onTap,
    bool isExternal = false,
  }) {
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 24),
          leading: Icon(icon, color: theme.colorScheme.primary),
          title: Text(text, style: theme.textTheme.bodyLarge),
          trailing: Icon(
            isExternal ? Icons.open_in_new : Icons.chevron_right,
            size: 18,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          onTap: onTap,
        ),
        Divider(height: 1, color: theme.colorScheme.outlineVariant),
      ],
    );
  }

  ButtonStyle _textButtonStyle(BuildContext context) =>
      TextButton.styleFrom(minimumSize: const Size.fromHeight(44));

  // 相关设置已移动到“偏好设置”二级页面

  // 构建语言设置项
  Widget _buildLanguageItem(BuildContext context) {
    final settingsService = Provider.of<SettingsService>(context);
    final locationService = Provider.of<LocationService>(
      context,
      listen: false,
    );
    final currentLocale = settingsService.localeCode;
    final l10n = AppLocalizations.of(context);

    String getLanguageName(String? code) {
      switch (code) {
        case 'zh':
          return l10n.languageChinese;
        case 'zh-Hant':
          return l10n.languageTraditionalChinese;
        case 'en':
          return l10n.languageEnglish;
        case 'ja':
          return l10n.languageJapanese;
        case 'ko':
          return l10n.languageKorean;
        case 'es':
          return l10n.languageSpanish;
        case 'fr':
          return l10n.languageFrench;
        case 'de':
          return l10n.languageGerman;
        default:
          return l10n.languageFollowSystem;
      }
    }

    return ListTile(
      title: Text(l10n.languageSettings),
      subtitle: Text(getLanguageName(currentLocale)),
      leading: const Icon(Icons.translate),
      onTap: () {
        showDialog(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(l10n.selectLanguage),
            scrollable: true,
            content: StatefulBuilder(
              builder: (context, setState) {
                return RadioGroup<String?>(
                  groupValue: currentLocale,
                  onChanged: (value) async {
                    await settingsService.setLocale(value);
                    // 同步更新位置服务的语言设置
                    locationService.currentLocaleCode = value;
                    if (dialogContext.mounted) Navigator.pop(dialogContext);
                  },
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      RadioListTile<String?>(
                        title: Text(l10n.languageFollowSystem),
                        value: null,
                      ),
                      RadioListTile<String?>(
                        title: Text(l10n.languageChinese),
                        value: 'zh',
                      ),
                      RadioListTile<String?>(
                        title: Text(l10n.languageTraditionalChinese),
                        value: 'zh-Hant',
                      ),
                      RadioListTile<String?>(
                        title: Text(l10n.languageEnglish),
                        value: 'en',
                      ),
                      RadioListTile<String?>(
                        title: Text(l10n.languageJapanese),
                        value: 'ja',
                      ),
                      RadioListTile<String?>(
                        title: Text(l10n.languageKorean),
                        value: 'ko',
                      ),
                      RadioListTile<String?>(
                        title: Text(l10n.languageSpanish),
                        value: 'es',
                      ),
                      RadioListTile<String?>(
                        title: Text(l10n.languageFrench),
                        value: 'fr',
                      ),
                      RadioListTile<String?>(
                        title: Text(l10n.languageGerman),
                        value: 'de',
                      ),
                    ],
                  ),
                );
              },
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: Text(l10n.cancel),
              ),
            ],
          ),
        );
      },
    );
  }

  // 构建默认启动页面设置项
  Widget _buildDefaultStartPageItem(BuildContext context) {
    // 从 SettingsService 获取设置
    final settingsService = Provider.of<SettingsService>(context);
    final currentValue = settingsService.appSettings.defaultStartPage;
    final l10n = AppLocalizations.of(context);

    return ListTile(
      key: _startupPageGuideKey, // 功能引导 key
      title: Text(l10n.settingsDefaultStartPage),
      subtitle: Text(
        currentValue == 0
            ? l10n.settingsStartPageHome
            : l10n.settingsStartPageNotes,
      ),
      leading: const Icon(Icons.home_outlined),
      onTap: () {
        showDialog(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(l10n.settingsSelectStartPage),
            content: StatefulBuilder(
              builder: (context, setState) {
                return RadioGroup<int>(
                  groupValue: currentValue,
                  onChanged: (value) {
                    if (value != null) {
                      settingsService.updateAppSettings(
                        settingsService.appSettings.copyWith(
                          defaultStartPage: value,
                        ),
                      );
                      // 启动页走批量写入通道，这里单独补一条选择事件
                      //（value 只有 0/1 两个固定取值）。
                      AptabaseHelper.trackEvent('feature_used', {
                        'action': 'select_setting',
                        'setting': 'default_start_page',
                        'value': value,
                      });
                      Navigator.pop(dialogContext);
                    }
                  },
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      RadioListTile<int>(
                        title: Text(l10n.settingsStartPageHome),
                        value: 0,
                      ),
                      RadioListTile<int>(
                        title: Text(l10n.settingsStartPageNotes),
                        value: 1,
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }

  // --- 周年庆典横幅 ---
  Widget _buildAnniversaryBanner(BuildContext context) {
    // 开发者模式的模拟届数会切换横幅，所以这里要 watch。
    final simulatedYear = context.select<SettingsService, int>(
      (service) => service.anniversarySimulatedYear,
    );
    // 勋章要跟着参与记录走。select 得比较得出「变没变」，所以取的是拼好的字符串，
    // 而不是每次都新建、恒不相等的 List。
    final shownYearsKey = context.select<SettingsService, String>(
      (service) => service.anniversaryShownYears.join(','),
    );
    final edition = AnniversaryDisplayUtils.currentEdition(
      DateTime.now(),
      simulatedYear: simulatedYear,
    );
    if (edition == null) {
      return const SizedBox.shrink();
    }

    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    // 已经攒下的纪念勋章：参与过第几届就有第几枚。
    final badgeYears = AnniversaryDisplayUtils.earnedBadgeYears(
      shownYears: shownYearsKey.isEmpty
          ? const []
          : shownYearsKey.split(',').map(int.parse).toList(),
      currentYear: edition.year,
    );

    // 天蓝配色：庆典横幅一年只出现一次，用固定的天蓝比跟着主题走的 tertiary 更稳
    // ——后者在不少取色下会偏成灰紫，跟蓝色封面的笔记本插画也打架。深色模式换一套
    // 压暗的蓝，保证文字对比度。
    // （更早那版是硬编码的 Tailwind indigo/slate 加两层 RadialGradient 光晕，浅色
    // 模式下几乎全白的底会让白色笔记本插画糊进背景，这里不再走回头路。）
    final surfaceColors = isDark
        ? const [Color(0xFF14324C), Color(0xFF1D4A73)]
        : const [Color(0xFFE9F5FF), Color(0xFFC2E2FB)];
    final onSurface =
        isDark ? const Color(0xFFDCEDFF) : const Color(0xFF0B3D6B);
    final accent = isDark ? const Color(0xFF8FC8F7) : const Color(0xFF1565C0);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Card(
        margin: EdgeInsets.zero,
        color: Colors.transparent,
        clipBehavior: Clip.antiAlias,
        child: Ink(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: surfaceColors,
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          child: InkWell(
            onTap: () => _showAnniversaryAnimationInSettings(context),
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Row(
                children: [
                  // 左侧：笔记本插画（封面数字跟着届数走）
                  AnniversaryNotebookIcon(years: edition.year),
                  const SizedBox(width: 20),
                  // 右侧：文本和指示器
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.anniversaryBannerTitle(edition.year),
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.3,
                            color: onSurface,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          formatAnniversaryBannerSubtitleForTile(
                            l10n.anniversaryBannerSubtitle(edition.rangeLabel),
                          ),
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: onSurface.withValues(alpha: 0.75),
                            height: 1.4,
                          ),
                          softWrap: true,
                        ),
                        if (badgeYears.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          AnniversaryBadgeRow(
                            years: badgeYears,
                            overflowColor: onSurface,
                          ),
                        ],
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Text(
                              l10n.anniversaryBannerTap,
                              style: theme.textTheme.labelMedium?.copyWith(
                                color: accent,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Icon(
                              Icons.arrow_forward_rounded,
                              size: 14,
                              color: accent,
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 播放庆典动画。[edition] 为空时按当前（含模拟）届数取，再没有就退回一周年，
  /// 这样开发者模式在非庆典期点横幅也能看到东西。
  void _showAnniversaryAnimationInSettings(
    BuildContext context, {
    AnniversaryEdition? edition,
  }) {
    final settingsService = context.read<SettingsService>();
    final resolved = edition ??
        AnniversaryDisplayUtils.currentEdition(
          DateTime.now(),
          simulatedYear: settingsService.anniversarySimulatedYear,
        ) ??
        AnniversaryDisplayUtils.editionForYear(1);
    showAnniversaryAnimationOverlay(context, edition: resolved);
  }
}
