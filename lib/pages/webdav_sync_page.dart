import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../gen_l10n/app_localizations.dart';
import '../models/quote_model.dart';
import '../services/database_service.dart';
import '../services/app_preferences_service.dart';
import '../services/webdav_sync_service.dart';
import '../utils/lww_utils.dart';
import '../utils/app_logger.dart';
import '../utils/aptabase_helper.dart';
import '../theme/app_semantic_colors.dart';
import '../widgets/app_error_view.dart';
import '../widgets/app_loading_view.dart';
import '../widgets/app_snackbar.dart';
import '../theme/theme_style.dart';

class WebDAVSyncPage extends StatefulWidget {
  const WebDAVSyncPage({super.key});

  @override
  State<WebDAVSyncPage> createState() => _WebDAVSyncPageState();
}

class _WebDAVSyncPageState extends State<WebDAVSyncPage> {
  final _formKey = GlobalKey<FormState>();

  late TextEditingController _urlController;
  late TextEditingController _usernameController;
  late TextEditingController _passwordController;

  String _selectedProvider = 'custom';
  bool _obscurePassword = true;
  bool _isTestingConnection = false;
  bool _hasConflicts = false;
  int _conflictNotesCount = 0;

  @override
  void initState() {
    super.initState();
    AptabaseHelper.trackPageView('webdav_sync');
    final syncService = Provider.of<WebDAVSyncService>(context, listen: false);

    _selectedProvider = syncService.provider;
    var initialUrl = syncService.url.trim();
    final lowerInitial = initialUrl.toLowerCase();
    if (lowerInitial.startsWith('https://')) {
      initialUrl = initialUrl.substring(8);
    } else if (lowerInitial.startsWith('http://')) {
      // 存量明文地址升级显示为裸主机，下次保存落库为 https。
      initialUrl = initialUrl.substring(7);
    }
    _urlController = TextEditingController(text: initialUrl);
    _usernameController = TextEditingController(text: syncService.username);
    _passwordController = TextEditingController(); // 密码仅在保存时输入或读取

    _loadSecurePassword();
    _checkConflictNotes();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _showExperimentalWarningIfNeeded();
    });
  }

  String _getNormalizedUrl(String raw) {
    var trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('https://')) {
      return trimmed;
    }
    if (lower.startsWith('http://')) {
      // 强制 https：明文 scheme 升级而非原样保留，避免旁路开关静默落库 http。
      return 'https://${trimmed.substring(7)}';
    }
    return 'https://$trimmed';
  }

  /// 弹出实验性功能预览提示（符合国际化，支持临时关闭或永久忽略）
  Future<void> _showExperimentalWarningIfNeeded() async {
    final prefs = AppPreferencesService();
    final ignoreWarning =
        prefs.getBool('webdav_ignore_experimental_warning') ?? false;
    if (ignoreWarning) return;

    if (!mounted) return;

    final l10n = AppLocalizations.of(context);

    showDialog(
      context: context,
      barrierDismissible: false, // 强制用户阅读并交互
      builder: (BuildContext context) {
        return AlertDialog(
          icon: Icon(
            Icons.warning_amber_rounded,
            color: AppSemanticColors.of(context).warning,
            size: 40,
          ),
          title: Text(l10n.webdavExperimentalTitle),
          content: Text(
            l10n.webdavExperimentalContent,
            style: TextStyle(height: 1.5),
          ),
          actionsAlignment: MainAxisAlignment.spaceBetween,
          actions: [
            TextButton(
              onPressed: () async {
                final prefs = AppPreferencesService();
                await prefs.setBool('webdav_ignore_experimental_warning', true);
                if (context.mounted) {
                  Navigator.pop(context);
                }
              },
              child: Text(
                l10n.webdavExperimentalIgnore,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
            FilledButton(
              onPressed: () {
                Navigator.pop(context);
              },
              child: Text(l10n.webdavExperimentalClose),
            ),
          ],
        );
      },
    );
  }

  Future<void> _loadSecurePassword() async {
    final password =
        await Provider.of<WebDAVSyncService>(context, listen: false)
            .getPassword();
    if (password != null && mounted) {
      setState(() {
        _passwordController.text = password;
      });
    }
  }

  /// 检查是否有冲突笔记，用于动态显示“查看冲突”按钮
  Future<void> _checkConflictNotes() async {
    try {
      final count = await DatabaseService().getNotesCountByCategory(
        WebDAVSyncService.conflictCategoryId,
      );
      if (mounted) {
        setState(() {
          _conflictNotesCount = count;
          _hasConflicts = count > 0;
        });
      }
    } catch (e, stackTrace) {
      AppLogger.e(
        '检查冲突笔记失败',
        error: e,
        stackTrace: stackTrace,
        source: 'WebDAVSyncPage',
      );
    }
  }

  @override
  void dispose() {
    _urlController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  /// 预设云盘地址自动填入
  void _onProviderChanged(String? provider) {
    if (provider == null) return;
    setState(() {
      _selectedProvider = provider;
      if (provider == 'nutstore') {
        _urlController.text = 'dav.jianguoyun.com/dav/';
      } else if (provider == 'infinicloud') {
        _urlController.text = 'dav.teracloud.jp/dav/';
      } else if (provider == 'nextcloud') {
        final norm = _getNormalizedUrl(_urlController.text)
            .replaceAll(RegExp(r'/+$'), '');
        if (norm == 'https://dav.jianguoyun.com/dav' ||
            norm == 'https://dav.teracloud.jp/dav') {
          _urlController.text = '';
        }
      } else {
        // 自定义保持原有内容
      }
    });
  }

  /// 打开第三方应用密码的帮助指南链接
  Future<void> _launchHelpGuide() async {
    final l10n = AppLocalizations.of(context);
    Uri url;
    if (_selectedProvider == 'nutstore') {
      url = Uri.parse('https://help.jianguoyun.com/?p=2064');
    } else if (_selectedProvider == 'infinicloud') {
      url = Uri.parse('https://infinicloud.com/en/support.html');
    } else {
      url = Uri.parse(
          'https://google.com/search?q=how+to+setup+webdav+app+password');
    }

    try {
      final launched = await launchUrl(url, mode: LaunchMode.platformDefault);
      if (!launched && mounted) {
        AppSnackBar.error(context, l10n.webdavOpenHelpFailed);
      }
    } on Exception {
      if (mounted) {
        AppSnackBar.error(context, l10n.webdavOpenHelpFailed);
      }
    }
  }

  /// 测试连接
  Future<void> _testConnection() async {
    if (_isTestingConnection) return;
    if (!_formKey.currentState!.validate()) return;

    setState(() {
      _isTestingConnection = true;
    });

    AptabaseHelper.trackEvent(
      'feature_used',
      {'action': 'webdav_test_connection'},
    );

    final l10n = AppLocalizations.of(context);
    final syncService = Provider.of<WebDAVSyncService>(context, listen: false);

    WebDAVConnectionTestResult result = const WebDAVConnectionTestResult(
      errorType: WebDAVConnectionErrorType.unknown,
    );
    try {
      result = await syncService.testConnectionDetailed(
        _getNormalizedUrl(_urlController.text),
        _usernameController.text,
        _passwordController.text,
      );
    } catch (e, stackTrace) {
      AppLogger.e('连接测试异常', error: e, stackTrace: stackTrace);
      result = const WebDAVConnectionTestResult(
        errorType: WebDAVConnectionErrorType.unknown,
      );
    } finally {
      if (mounted) {
        setState(() {
          _isTestingConnection = false;
        });
      }
    }

    if (!mounted) return;
    if (result.isSuccess) {
      AppSnackBar.success(context, l10n.webdavTestSuccess);
    } else {
      _showConnectionTestFailure(result, l10n);
    }
  }

  /// 根据结构化诊断结果弹出对应原因的多语言提示与快捷恢复动作
  void _showConnectionTestFailure(
    WebDAVConnectionTestResult result,
    AppLocalizations l10n,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final semantic = AppSemanticColors.of(context);

    switch (result.errorType) {
      case WebDAVConnectionErrorType.authFailed:
        final code = result.statusCode ?? 401;
        final message = _selectedProvider == 'nutstore'
            ? l10n.webdavTestErrorAuthNutstore(code)
            : l10n.webdavTestErrorAuth(code);
        AppSnackBar.error(
          context,
          message,
          action: SnackBarAction(
            label: l10n.webdavViewGuide,
            textColor: colorScheme.onErrorContainer,
            onPressed: _launchHelpGuide,
          ),
        );
        return;
      case WebDAVConnectionErrorType.pathNotFound:
        AppSnackBar.error(context, l10n.webdavTestErrorNotFound);
        return;
      case WebDAVConnectionErrorType.methodNotAllowed:
        AppSnackBar.error(context, l10n.webdavTestErrorMethodNotAllowed);
        return;
      case WebDAVConnectionErrorType.insufficientStorage:
        AppSnackBar.warning(context, l10n.webdavTestErrorInsufficientStorage);
        return;
      case WebDAVConnectionErrorType.serverError:
        final code = result.statusCode ?? 500;
        AppSnackBar.error(
          context,
          l10n.webdavTestErrorServer(code),
          action: SnackBarAction(
            label: l10n.webdavRetry,
            textColor: colorScheme.onErrorContainer,
            onPressed: _testConnection,
          ),
        );
        return;
      case WebDAVConnectionErrorType.networkUnreachable:
        AppSnackBar.warning(
          context,
          l10n.webdavTestErrorNetwork,
          action: SnackBarAction(
            label: l10n.webdavRetry,
            textColor: semantic.onWarningContainer,
            onPressed: _testConnection,
          ),
        );
        return;
      case WebDAVConnectionErrorType.timeout:
        AppSnackBar.warning(
          context,
          l10n.webdavTestErrorTimeout,
          action: SnackBarAction(
            label: l10n.webdavRetry,
            textColor: semantic.onWarningContainer,
            onPressed: _testConnection,
          ),
        );
        return;
      case WebDAVConnectionErrorType.tlsCertificateError:
        AppSnackBar.error(context, l10n.webdavTestErrorTls);
        return;
      case WebDAVConnectionErrorType.insecureTransport:
        AppSnackBar.error(context, l10n.webdavTestErrorHttpsRequired);
        return;
      case WebDAVConnectionErrorType.httpError:
        final code = result.statusCode;
        AppSnackBar.error(
          context,
          code != null ? l10n.webdavTestErrorHttp(code) : l10n.webdavTestFailed,
        );
        return;
      case WebDAVConnectionErrorType.none:
      case WebDAVConnectionErrorType.unknown:
        AppSnackBar.error(context, l10n.webdavTestFailed);
        return;
    }
  }

  /// 保存配置并触发首次同步
  Future<void> _saveAndSync(WebDAVSyncService syncService) async {
    if (!_formKey.currentState!.validate()) return;

    final l10n = AppLocalizations.of(context);

    try {
      // 1. 保存设置
      await syncService.saveSettings(
        enabled: true,
        provider: _selectedProvider,
        url: _getNormalizedUrl(_urlController.text),
        username: _usernameController.text,
        password: _passwordController.text,
        syncOnLaunch: syncService.syncOnLaunch,
        syncOnChange: syncService.syncOnChange,
        syncOnCellular: syncService.syncOnCellular,
        syncNotesOnlyOnCellular: syncService.syncNotesOnlyOnCellular,
      );
    } catch (e, stackTrace) {
      logError(
        '保存 WebDAV 配置失败',
        error: e,
        stackTrace: stackTrace,
        source: 'WebDAVSyncPage',
      );
      if (mounted) {
        AppSnackBar.error(context, l10n.webdavStatusFailed);
      }
      return;
    }

    // 2. 触发一次手动同步
    await _triggerManualSync(syncService, l10n);
  }

  /// 触发手动同步
  Future<void> _triggerManualSync(
      WebDAVSyncService syncService, AppLocalizations l10n) async {
    AptabaseHelper.trackEvent('feature_used', {'action': 'webdav_sync_manual'});
    await syncService.triggerSync();
    await _checkConflictNotes();

    if (mounted) {
      if (syncService.syncStatus == WebDAVSyncStatus.success) {
        // 如果同步产生冲突，弹出包含 [查看] 按钮的 SnackBar
        if (syncService.lastConflictCount > 0) {
          final semantic = AppSemanticColors.of(context);
          AppSnackBar.show(
            context,
            l10n.webdavConflictNotification(syncService.lastConflictCount),
            backgroundColor: semantic.warningContainer,
            foregroundColor: semantic.onWarningContainer,
            duration: const Duration(seconds: 8),
            action: SnackBarAction(
              label: l10n.webdavViewNow,
              textColor: semantic.onWarningContainer,
              onPressed: _navigateToConflicts,
            ),
          );
        } else {
          AppSnackBar.success(context, l10n.webdavStatusSuccess);
        }
      } else if (syncService.syncStatus == WebDAVSyncStatus.failed) {
        AppSnackBar.error(context, l10n.webdavStatusFailed);
      }
    }
  }

  /// 导航到冲突笔记列表（以分类过滤的独立页面展示）
  void _navigateToConflicts() {
    final l10n = AppLocalizations.of(context);
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => Scaffold(
          appBar: AppBar(
            title: Text(l10n.webdavConflictCategoryName),
            elevation: 0,
          ),
          body: QuoteListViewByConflict(),
        ),
      ),
    ).then((_) => _checkConflictNotes());
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.webdavSyncTitle),
        elevation: 0,
      ),
      body: Consumer<WebDAVSyncService>(
        builder: (context, syncService, _) {
          return SingleChildScrollView(
            padding:
                const EdgeInsets.symmetric(horizontal: 20.0, vertical: 16.0),
            child: Form(
              key: _formKey,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // --- 云端同步状态总览 Card ---
                  _buildStatusCard(syncService, l10n, theme),
                  SizedBox(height: 24),

                  // --- 账号配置表单 Section ---
                  Text(
                    l10n.webdavProviderConfig,
                    style: theme.textTheme.titleMedium
                        ?.copyWith(color: theme.colorScheme.primary),
                  ),
                  SizedBox(height: 12),
                  Card(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(
                          AppShapeTokens.of(context).cardRadius),
                      side: BorderSide(
                          color: theme.colorScheme.outlineVariant
                              .withValues(alpha: 0.5)),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(16.0),
                      child: Column(
                        children: [
                          // 1. 服务商下拉选择
                          DropdownButtonFormField<String>(
                            initialValue: _selectedProvider,
                            decoration: InputDecoration(
                              labelText: l10n.webdavProvider,
                              prefixIcon: Icon(Icons.cloud_outlined),
                            ),
                            items: [
                              DropdownMenuItem(
                                  value: 'nutstore',
                                  child: Text(l10n.webdavProviderNutstore)),
                              DropdownMenuItem(
                                  value: 'nextcloud',
                                  child: Text(l10n.webdavProviderNextcloud)),
                              DropdownMenuItem(
                                  value: 'infinicloud',
                                  child: Text(l10n.webdavProviderInfinicloud)),
                              DropdownMenuItem(
                                  value: 'custom',
                                  child: Text(l10n.webdavProviderCustom)),
                            ],
                            onChanged: _onProviderChanged,
                          ),
                          SizedBox(height: 16),

                          // 2. 服务器 URL
                          ValueListenableBuilder<TextEditingValue>(
                            valueListenable: _urlController,
                            builder: (context, value, child) {
                              final trimmed = value.text.trim().toLowerCase();
                              final hasScheme = trimmed.startsWith('http://') ||
                                  trimmed.startsWith('https://');
                              return TextFormField(
                                controller: _urlController,
                                enabled: _selectedProvider == 'custom' ||
                                    _selectedProvider == 'nextcloud',
                                decoration: InputDecoration(
                                  labelText: l10n.webdavServerUrl,
                                  hintText: l10n.webdavServerUrlHint,
                                  prefixIcon: Icon(Icons.link),
                                  prefixText: hasScheme ? null : 'https://',
                                  prefixStyle: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    color:
                                        Theme.of(context).colorScheme.primary,
                                  ),
                                ),
                                validator: (val) {
                                  final raw = (val ?? '').trim();
                                  if (raw.isEmpty) {
                                    return l10n.webdavServerUrlEmptyError;
                                  }
                                  if (raw.toLowerCase().startsWith('http://')) {
                                    return l10n.webdavServerUrlInvalidError;
                                  }
                                  return null;
                                },
                              );
                            },
                          ),
                          SizedBox(height: 16),

                          // 3. 用户名
                          TextFormField(
                            controller: _usernameController,
                            decoration: InputDecoration(
                              labelText: l10n.webdavUsername,
                              prefixIcon: Icon(Icons.person_outline),
                            ),
                            validator: (val) =>
                                (val == null || val.trim().isEmpty)
                                    ? l10n.webdavUsernameEmptyError
                                    : null,
                          ),
                          SizedBox(height: 16),

                          // 4. 密码/Token
                          TextFormField(
                            controller: _passwordController,
                            obscureText: _obscurePassword,
                            decoration: InputDecoration(
                              labelText: l10n.webdavPassword,
                              prefixIcon: Icon(Icons.lock_outline),
                              suffixIcon: IconButton(
                                tooltip: _obscurePassword
                                    ? l10n.webdavShowPasswordTooltip
                                    : l10n.webdavHidePasswordTooltip,
                                icon: Icon(_obscurePassword
                                    ? Icons.visibility_off
                                    : Icons.visibility),
                                onPressed: () => setState(
                                    () => _obscurePassword = !_obscurePassword),
                              ),
                            ),
                            validator: (val) => (val == null || val.isEmpty)
                                ? l10n.webdavPasswordEmptyError
                                : null,
                          ),

                          // 引导链接文字
                          Align(
                            alignment: Alignment.centerRight,
                            child: TextButton.icon(
                              onPressed: _launchHelpGuide,
                              icon: Icon(Icons.help_outline, size: 16),
                              label: Text(
                                l10n.webdavHowToGetAppPassword,
                                style: TextStyle(fontSize: 13),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  SizedBox(height: 20),

                  // --- 自动同步策略 Switch ---
                  Text(
                    l10n.webdavSyncStrategy,
                    style: theme.textTheme.titleMedium
                        ?.copyWith(color: theme.colorScheme.primary),
                  ),
                  SizedBox(height: 12),
                  Card(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(
                          AppShapeTokens.of(context).cardRadius),
                      side: BorderSide(
                          color: theme.colorScheme.outlineVariant
                              .withValues(alpha: 0.5)),
                    ),
                    child: Column(
                      children: [
                        SwitchListTile(
                          title: Text(l10n.webdavAutoSyncLaunch),
                          subtitle: Text(l10n.webdavAutoSyncLaunchSubtitle),
                          value: syncService.syncOnLaunch,
                          onChanged: (val) {
                            syncService.saveSettings(
                              enabled: syncService.enabled,
                              provider: _selectedProvider,
                              url: _getNormalizedUrl(_urlController.text),
                              username: _usernameController.text,
                              syncOnLaunch: val,
                              syncOnChange: syncService.syncOnChange,
                              syncOnCellular: syncService.syncOnCellular,
                              syncNotesOnlyOnCellular:
                                  syncService.syncNotesOnlyOnCellular,
                            );
                          },
                        ),
                        const Divider(height: 1),
                        SwitchListTile(
                          title: Text(l10n.webdavAutoSyncChange),
                          subtitle: Text(l10n.webdavAutoSyncChangeSubtitle),
                          value: syncService.syncOnChange,
                          onChanged: (val) {
                            syncService.saveSettings(
                              enabled: syncService.enabled,
                              provider: _selectedProvider,
                              url: _getNormalizedUrl(_urlController.text),
                              username: _usernameController.text,
                              syncOnLaunch: syncService.syncOnLaunch,
                              syncOnChange: val,
                              syncOnCellular: syncService.syncOnCellular,
                              syncNotesOnlyOnCellular:
                                  syncService.syncNotesOnlyOnCellular,
                            );
                          },
                        ),
                        const Divider(height: 1),
                        SwitchListTile(
                          title: Text(l10n.webdavSyncOnCellular),
                          subtitle: Text(l10n.webdavSyncOnCellularSubtitle),
                          value: syncService.syncOnCellular,
                          onChanged: (val) {
                            syncService.saveSettings(
                              enabled: syncService.enabled,
                              provider: _selectedProvider,
                              url: _getNormalizedUrl(_urlController.text),
                              username: _usernameController.text,
                              syncOnLaunch: syncService.syncOnLaunch,
                              syncOnChange: syncService.syncOnChange,
                              syncOnCellular: val,
                              syncNotesOnlyOnCellular:
                                  syncService.syncNotesOnlyOnCellular,
                            );
                          },
                        ),
                        const Divider(height: 1),
                        SwitchListTile(
                          title: Text(l10n.webdavSyncNotesOnlyOnCellular),
                          subtitle:
                              Text(l10n.webdavSyncNotesOnlyOnCellularSubtitle),
                          value: syncService.syncNotesOnlyOnCellular,
                          onChanged: syncService.syncOnCellular
                              ? null
                              : (val) {
                                  syncService.saveSettings(
                                    enabled: syncService.enabled,
                                    provider: _selectedProvider,
                                    url: _getNormalizedUrl(_urlController.text),
                                    username: _usernameController.text,
                                    syncOnLaunch: syncService.syncOnLaunch,
                                    syncOnChange: syncService.syncOnChange,
                                    syncOnCellular: syncService.syncOnCellular,
                                    syncNotesOnlyOnCellular: val,
                                  );
                                },
                        ),
                      ],
                    ),
                  ),
                  SizedBox(height: 24),

                  // --- 操作按钮板 Section ---
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed:
                              _isTestingConnection ? null : _testConnection,
                          icon: _isTestingConnection
                              ? SizedBox(
                                  width: 18,
                                  height: 18,
                                  child:
                                      CircularProgressIndicator(strokeWidth: 2))
                              : Icon(Icons.wifi_tethering),
                          label: Text(l10n.webdavTestConnection),
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                          ),
                        ),
                      ),
                      SizedBox(width: 16),
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: syncService.isSyncing
                              ? null
                              : () => _saveAndSync(syncService),
                          icon: syncService.isSyncing
                              ? SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: theme.colorScheme.onPrimary,
                                  ),
                                )
                              : Icon(
                                  syncService.enabled
                                      ? Icons.save_outlined
                                      : Icons.cloud_sync_outlined,
                                ),
                          label: Text(syncService.enabled
                              ? l10n.webdavSaveAndSync
                              : l10n.webdavEnableSync),
                          style: FilledButton.styleFrom(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                          ),
                        ),
                      ),
                    ],
                  ),

                  // 禁用云同步按钮（仅在已启用状态下显示）
                  if (syncService.enabled) ...[
                    SizedBox(height: 16),
                    TextButton.icon(
                      onPressed: () {
                        syncService.saveSettings(
                          enabled: false,
                          provider: _selectedProvider,
                          url: _getNormalizedUrl(_urlController.text),
                          username: _usernameController.text,
                          syncOnLaunch: syncService.syncOnLaunch,
                          syncOnChange: syncService.syncOnChange,
                          syncOnCellular: syncService.syncOnCellular,
                          syncNotesOnlyOnCellular:
                              syncService.syncNotesOnlyOnCellular,
                        );
                        AppSnackBar.info(
                          context,
                          l10n.webdavDisableSyncSuccess,
                        );
                      },
                      icon: Icon(Icons.cloud_off,
                          color: Theme.of(context).colorScheme.error),
                      label: Text(l10n.webdavDisableSync,
                          style: TextStyle(
                              color: Theme.of(context).colorScheme.error)),
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// 构建状态预览卡片
  Widget _buildStatusCard(
      WebDAVSyncService syncService, AppLocalizations l10n, ThemeData theme) {
    String stateTitle = l10n.webdavStatusNotEnabled;
    String stateDesc = l10n.webdavStatusNotEnabledDesc;
    IconData stateIcon = Icons.cloud_off_outlined;
    Color accentColor = theme.colorScheme.outline;

    if (syncService.enabled) {
      if (syncService.isSyncing) {
        stateTitle = l10n.webdavStatusSyncing;
        stateDesc = l10n.webdavStatusSyncingDesc;
        stateIcon = Icons.sync;
        accentColor = theme.colorScheme.primary;
      } else if (syncService.syncStatus == WebDAVSyncStatus.success) {
        stateTitle = l10n.webdavStatusRunning;
        final relativeTime = syncService.lastSyncTime.isNotEmpty
            ? LWWUtils.formatTimestamp(syncService.lastSyncTime)
            : l10n.webdavNeverSucceeded;
        stateDesc = l10n.webdavStatusRunningDesc(relativeTime);
        stateIcon = Icons.cloud_done;
        accentColor = AppSemanticColors.of(context).success;
      } else if (syncService.syncStatus == WebDAVSyncStatus.failed) {
        stateTitle = l10n.webdavStatusException;
        stateDesc = l10n.webdavStatusExceptionDesc;
        stateIcon = Icons.error_outline;
        accentColor = theme.colorScheme.error;
      } else {
        stateTitle = l10n.webdavStatusEnabled;
        final relativeTime = syncService.lastSyncTime.isNotEmpty
            ? LWWUtils.formatTimestamp(syncService.lastSyncTime)
            : l10n.webdavNeverSynced;
        stateDesc = l10n.webdavStatusEnabledDesc(relativeTime);
        stateIcon = Icons.cloud_queue;
        accentColor = theme.colorScheme.secondary;
      }
    }

    return Card(
      shape: RoundedRectangleBorder(
        borderRadius:
            BorderRadius.circular(AppShapeTokens.of(context).cardRadius),
        side: BorderSide(color: accentColor.withValues(alpha: 0.4), width: 1.5),
      ),
      child: Container(
        decoration: BoxDecoration(
          borderRadius:
              BorderRadius.circular(AppShapeTokens.of(context).cardRadius),
          gradient: LinearGradient(
            colors: [
              accentColor.withValues(alpha: 0.05),
              accentColor.withValues(alpha: 0.12),
            ],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
        ),
        padding: const EdgeInsets.all(20.0),
        child: Column(
          children: [
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: accentColor.withValues(alpha: 0.2),
                    shape: BoxShape.circle,
                  ),
                  child: syncService.isSyncing
                      ? SizedBox(
                          width: 28,
                          height: 28,
                          child: CircularProgressIndicator(
                            strokeWidth: 3,
                            color: theme.colorScheme.primary,
                          ),
                        )
                      : Icon(stateIcon, size: 28, color: accentColor),
                ),
                SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        stateTitle,
                        style: theme.textTheme.titleMedium
                            ?.copyWith(color: theme.colorScheme.onSurface),
                      ),
                      SizedBox(height: 4),
                      Text(
                        stateDesc,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                          height: 1.3,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),

            // 同步失败时显示错误摘要（位于冲突区块之前）
            if (syncService.syncStatus == WebDAVSyncStatus.failed &&
                syncService.lastSyncError.isNotEmpty) ...[
              const Divider(height: 24, thickness: 0.8),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color:
                      theme.colorScheme.errorContainer.withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.info_outline,
                      color: theme.colorScheme.onErrorContainer,
                      size: 18,
                    ),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        syncService.lastSyncError,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onErrorContainer,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            // 如果存在同步冲突，提供专属查看操作区
            if (_hasConflicts) ...[
              const Divider(height: 24, thickness: 0.8),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: AppSemanticColors.of(context).warningContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    Icon(Icons.warning_amber_rounded,
                        color: AppSemanticColors.of(context).warning, size: 20),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        l10n.webdavConflictPrompt(_conflictNotesCount),
                        style:
                            Theme.of(context).textTheme.labelMedium?.copyWith(
                                  color: AppSemanticColors.of(
                                    context,
                                  ).onWarningContainer,
                                ),
                      ),
                    ),
                    TextButton(
                      onPressed: _navigateToConflicts,
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 4),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: Text(l10n.webdavGoToResolve,
                          style: Theme.of(context).textTheme.titleSmall),
                    ),
                  ],
                ),
              ),
            ],

            // 立即同步按钮（仅在启用后且不在同步中时提供）
            if (syncService.enabled && !syncService.isSyncing) ...[
              const Divider(height: 24, thickness: 0.8),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () => _triggerManualSync(syncService, l10n),
                  icon: Icon(Icons.sync_outlined),
                  label: Text(l10n.webdavSyncNow),
                  style: FilledButton.styleFrom(
                    backgroundColor: theme.colorScheme.secondaryContainer,
                    foregroundColor: theme.colorScheme.onSecondaryContainer,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 冲突笔记专属查看过滤列表 (以系统特定分类 ID 过滤)
class QuoteListViewByConflict extends StatefulWidget {
  const QuoteListViewByConflict({super.key});

  @override
  State<QuoteListViewByConflict> createState() =>
      _QuoteListViewByConflictState();
}

class _QuoteListViewByConflictState extends State<QuoteListViewByConflict> {
  late DatabaseService _dbService;
  Stream<List<Quote>>? _conflictQuotesStream;
  int _retryGeneration = 0;

  DatabaseService _resolveDatabaseService(BuildContext context) {
    try {
      return Provider.of<DatabaseService>(context, listen: false);
    } on ProviderNotFoundException {
      return DatabaseService();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final resolved = _resolveDatabaseService(context);
    if (_conflictQuotesStream == null || !identical(_dbService, resolved)) {
      _dbService = resolved;
      _conflictQuotesStream = _createConflictStream();
    }
  }

  Stream<List<Quote>> _createConflictStream() {
    return _dbService.watchQuotes(
      categoryId: WebDAVSyncService.conflictCategoryId,
      includeDeleted: false,
    );
  }

  void _retryLoadConflictQuotes() {
    final previousStream = _conflictQuotesStream;
    final nextStream = _createConflictStream();
    setState(() {
      _retryGeneration++;
      _conflictQuotesStream = nextStream;
    });
    if (identical(previousStream, nextStream)) {
      _dbService.refreshQuotes();
    }
  }

  @override
  Widget build(BuildContext context) {
    final dbService = _dbService;
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);

    return StreamBuilder<List<Quote>>(
      key: ValueKey<int>(_retryGeneration),
      stream: _conflictQuotesStream,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          logErrorOnce(
            '加载同步冲突笔记失败: ${snapshot.error}',
            error: snapshot.error,
            stackTrace: snapshot.stackTrace,
            source: 'QuoteListViewByConflict',
          );
          final isTimeout = snapshot.error is TimeoutException ||
              snapshot.error.toString().contains('TimeoutException');
          return AppErrorView(
            text: isTimeout
                ? l10n.noteListLoadTimeoutHint
                : l10n.noteListLoadFailedHint,
            onRetry: _retryLoadConflictQuotes,
          );
        }

        if (snapshot.connectionState == ConnectionState.waiting) {
          return const AppLoadingView();
        }

        final quotes = snapshot.data ?? [];
        if (quotes.isEmpty) {
          return Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.check_circle_outline,
                    size: 64, color: AppSemanticColors.of(context).success),
                SizedBox(height: 16),
                Text(AppLocalizations.of(context).webdavNoConflicts,
                    style: theme.textTheme.titleMedium),
                SizedBox(height: 8),
                Text(AppLocalizations.of(context).webdavAllConflictsResolved,
                    style: theme.textTheme.bodyMedium
                        ?.copyWith(color: theme.colorScheme.outline)),
              ],
            ),
          );
        }

        return ListView.builder(
          itemCount: quotes.length,
          padding: const EdgeInsets.all(16),
          itemBuilder: (context, index) {
            final quote = quotes[index];
            return Card(
              margin: const EdgeInsets.only(bottom: 12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(
                    AppShapeTokens.of(context).cardRadius),
              ),
              child: ListTile(
                title: Text(
                  quote.content,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 6.0),
                  child: Row(
                    children: [
                      Icon(Icons.access_time,
                          size: 14, color: theme.colorScheme.outline),
                      SizedBox(width: 4),
                      Text(
                        LWWUtils.formatTimestamp(quote.lastModified),
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(color: theme.colorScheme.outline),
                      ),
                    ],
                  ),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // 一键恢复/移动：改分类至默认，使其移出冲突
                    IconButton(
                      icon: Icon(Icons.check,
                          color: AppSemanticColors.of(context).success),
                      tooltip: AppLocalizations.of(context)
                          .webdavConflictKeepTooltip,
                      onPressed: () async {
                        final quoteId = quote.id;
                        if (quoteId == null || quoteId.isEmpty) {
                          return;
                        }
                        try {
                          // 先通过 getQuoteById 读取完整记录，避免 watchQuotes 的列表精简对象
                          // 在整行 updateQuote 时把 ext_attributes / ai_analysis / summary 覆盖为 NULL。
                          final fullQuote =
                              await dbService.getQuoteById(quoteId);
                          if (fullQuote == null) {
                            dbService.refreshQuotes();
                            if (context.mounted) {
                              AppSnackBar.warning(
                                context,
                                AppLocalizations.of(context).noteNotFound,
                              );
                            }
                            return;
                          }

                          // 更新分类为默认（空）
                          final updated = fullQuote.copyWith(
                            categoryId: '',
                            content:
                                fullQuote.content.replaceFirst('[冲突备份] ', ''),
                            lastModified:
                                DateTime.now().toUtc().toIso8601String(),
                          );
                          final result = await dbService.updateQuote(updated);
                          dbService.refreshQuotes();

                          if (context.mounted) {
                            final l10n = AppLocalizations.of(context);
                            switch (result) {
                              case QuoteUpdateResult.updated:
                                AppSnackBar.success(
                                  context,
                                  l10n.webdavConflictKeepSuccess,
                                );
                              case QuoteUpdateResult.notFound:
                                AppSnackBar.warning(context, l10n.noteNotFound);
                              case QuoteUpdateResult.skippedDeleted:
                                AppSnackBar.warning(
                                  context,
                                  l10n.noteUpdateSkippedDeleted,
                                );
                            }
                          }
                        } catch (e, stackTrace) {
                          logError(
                            '保留同步冲突笔记失败: id=$quoteId',
                            error: e,
                            stackTrace: stackTrace,
                            source: 'QuoteListViewByConflict',
                          );
                          if (context.mounted) {
                            AppSnackBar.error(
                              context,
                              AppLocalizations.of(context)
                                  .saveFailed(e.toString()),
                            );
                          }
                        }
                      },
                    ),
                    // 一键丢弃/删除
                    IconButton(
                      icon: Icon(Icons.delete_outline,
                          color: Theme.of(context).colorScheme.error),
                      tooltip: AppLocalizations.of(context)
                          .webdavConflictDiscardTooltip,
                      onPressed: () async {
                        // 永久删除该笔记
                        await dbService.permanentlyDeleteQuote(quote.id!);
                        dbService.refreshQuotes();

                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(AppLocalizations.of(context)
                                  .webdavConflictDiscardSuccess),
                              behavior: SnackBarBehavior.floating,
                            ),
                          );
                        }
                      },
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}
