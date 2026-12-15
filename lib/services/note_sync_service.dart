import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:thoughtecho/models/merge_report.dart';
import 'package:thoughtecho/services/ai_analysis_database_service.dart';
import 'package:thoughtecho/services/app_preferences_service.dart';
import 'package:thoughtecho/services/backup_service.dart';
import 'package:thoughtecho/services/biometric_service.dart';
import 'package:thoughtecho/services/database_service.dart';
import 'package:thoughtecho/services/large_file_manager.dart' as lfm;
import 'package:thoughtecho/services/localsend/constants.dart';
import 'package:thoughtecho/services/localsend/localsend_server.dart';
import 'package:thoughtecho/services/localsend/localsend_send_provider.dart';
import 'package:thoughtecho/services/localsend/models/device.dart';
import 'package:thoughtecho/services/localsend/models/session_status.dart';
import 'package:thoughtecho/services/media_sync_manifest.dart';
import 'package:thoughtecho/services/settings_service.dart';
import 'package:thoughtecho/services/sync_change_log_service.dart';
import 'package:thoughtecho/services/thoughtecho_discovery_service.dart';
import 'package:thoughtecho/utils/app_logger.dart';
import 'package:thoughtecho/utils/localization_resolver.dart';

import 'device_identity_manager.dart';

/// 同步状态枚举
enum SyncStatus {
  idle, // 空闲
  packaging, // 打包中
  sending, // 发送中
  receiving, // 接收中
  merging, // 合并中
  completed, // 完成
  failed, // 失败
}

class SyncIntentApproval {
  final bool approved;
  final MediaSyncManifest? mediaManifest;
  final ThreeDomainWatermarks? peerWatermarks;
  final bool supportsShardedSync;

  const SyncIntentApproval({
    required this.approved,
    this.mediaManifest,
    this.peerWatermarks,
    this.supportsShardedSync = false,
  });
}

/// 目标设备当前正在处理其他同步请求（HTTP 409 Conflict），属于繁忙可重试状态而非协议不支持。
class SyncPeerBusyException implements Exception {
  final String message;

  const SyncPeerBusyException([
    this.message = '目标设备正在处理其他同步请求，请稍后重试',
  ]);

  @override
  String toString() => message;
}

/// 不可变的待审批接收会话快照，用于在确认弹窗同一帧内原子绑定展示元数据与会话标识。
@immutable
class ReceiveApprovalSnapshot {
  final String sessionId;
  final String? senderAlias;
  final String? senderIp;
  final int? senderPort;
  final String? senderFingerprint;
  final int? totalBytes;

  const ReceiveApprovalSnapshot({
    required this.sessionId,
    this.senderAlias,
    this.senderIp,
    this.senderPort,
    this.senderFingerprint,
    this.totalBytes,
  });
}

/// 笔记同步服务 - 基于LocalSend的P2P同步功能
///
/// 集成LocalSend的核心功能，实现设备间的笔记数据同步
/// 使用备份还原机制进行数据传输和合并
class NoteSyncService extends ChangeNotifier {
  BackupService _backupService;
  DatabaseService _databaseService;
  SettingsService _settingsService;
  AIAnalysisDatabaseService _aiAnalysisDbService;

  BackupService get backupService => _backupService;
  DatabaseService get databaseService => _databaseService;
  SettingsService get settingsService => _settingsService;
  AIAnalysisDatabaseService get aiAnalysisDbService => _aiAnalysisDbService;

  // LocalSend核心组件
  ThoughtEchoDiscoveryService? _discoveryService;
  LocalSendServer? _localSendServer;

  // LocalSend发送组件 (恢复使用优质的LocalSend代码)
  LocalSendProvider? _localSendProvider;

  // 同步状态管理
  SyncStatus _syncStatus = SyncStatus.idle;
  String _syncStatusMessage = '';
  double _syncProgress = 0.0;
  // UI节流：避免高频notify导致数字跳动与重建闪烁
  DateTime _lastUiNotify = DateTime.fromMillisecondsSinceEpoch(0);
  // 调整：进一步缩短 UI 通知节流时间以实现更实时的进度更新（用户期望更"实时"）
  static const int _minUiNotifyIntervalMs = 50; // ~20fps

  // 速度计算相关（滑动窗口）
  final List<_SpeedSample> _speedSamples = [];
  static const int _maxSpeedSamples = 10; // 保留最近10个样本
  DateTime? _lastProgressTime;
  int? _lastProgressBytes;
  MergeReport? _lastMergeReport; // 新增：最近一次合并报告
  String? _currentReceiveSessionId; // 当前接收会话ID
  String? _receiveSenderAlias;
  String? _receiveSenderIp;
  int? _receiveSenderPort;
  String? _receiveSenderFingerprint;
  int? _pendingReceiveTotalBytes; // 等待审批大小
  ReceiveApprovalSnapshot? _pendingApprovalSnapshot;
  String? _authorizedReceiveSessionId;
  _ReceiveBiometricAuthorization? _receiveBiometricAuth;
  bool _approvalAuthInFlight = false;
  bool _mergeInFlight = false;
  lfm.CancelToken? _mergeCancelToken;
  bool _awaitingUserApproval = false; // 是否处于接收审批阶段
  bool _awaitingPeerApproval = false; // 发送端等待对方审批
  CancelToken? _approvalCancelToken;
  lfm.CancelToken? _packagingCancelToken;
  Completer<void>? _sendCancellation;
  bool _sendCancelled = false;
  bool _sendInFlight = false;
  String? _currentIntentId;
  Device? _currentIntentTarget;
  Future<bool> Function(Device target)? _syncIntentHandlerForTesting;
  MediaSyncManifest? _receiverMediaManifestForTesting;
  ThreeDomainWatermarks? _receiverPeerWatermarksForTesting;
  bool _receiverSupportsShardedSyncForTesting = false;

  bool get awaitingUserApproval => _awaitingUserApproval;
  int? get pendingReceiveTotalBytes => _pendingReceiveTotalBytes;
  bool get awaitingPeerApproval => _awaitingPeerApproval;
  String? _currentSendSessionId; // 当前发送会话ID

  // 状态访问器
  SyncStatus get syncStatus => _syncStatus;
  String get syncStatusMessage => _syncStatusMessage;
  double get syncProgress => _syncProgress;
  MergeReport? get lastMergeReport => _lastMergeReport;
  String? get currentReceiveSessionId => _currentReceiveSessionId;
  ReceiveApprovalSnapshot? get pendingApprovalSnapshot =>
      _pendingApprovalSnapshot;
  String? get receiveSenderAlias => _receiveSenderAlias;
  String? get receiveSenderIp => _receiveSenderIp;
  int? get receiveSenderPort => _receiveSenderPort;
  String? get receiveSenderFingerprint => _receiveSenderFingerprint;

  NoteSyncService({
    required BackupService backupService,
    required DatabaseService databaseService,
    required SettingsService settingsService,
    required AIAnalysisDatabaseService aiAnalysisDbService,
  })  : _backupService = backupService,
        _databaseService = databaseService,
        _settingsService = settingsService,
        _aiAnalysisDbService = aiAnalysisDbService {
    AppLogger.d('NoteSyncService 构造函数完成', source: 'NoteSyncService');
  }

  /// 原位更新依赖引用（BackupService、DatabaseService、SettingsService、AIAnalysisDatabaseService）。
  ///
  /// 同步且幂等，不触发额外的 notifyListeners()。
  void updateDependencies({
    required BackupService backupService,
    required DatabaseService databaseService,
    required SettingsService settingsService,
    required AIAnalysisDatabaseService aiAnalysisDbService,
  }) {
    _backupService = backupService;
    _databaseService = databaseService;
    _settingsService = settingsService;
    _aiAnalysisDbService = aiAnalysisDbService;
  }

  bool get skipSyncConfirmation => _settingsService.syncSkipConfirm;

  @visibleForTesting
  set localSendProviderForTesting(LocalSendProvider provider) {
    _localSendProvider = provider;
  }

  @visibleForTesting
  set syncIntentHandlerForTesting(Future<bool> Function(Device target) value) {
    _syncIntentHandlerForTesting = value;
  }

  @visibleForTesting
  set receiverMediaManifestForTesting(MediaSyncManifest? value) {
    _receiverMediaManifestForTesting = value;
  }

  @visibleForTesting
  set receiverPeerWatermarksForTesting(ThreeDomainWatermarks? value) {
    _receiverPeerWatermarksForTesting = value;
  }

  @visibleForTesting
  set receiverSupportsShardedSyncForTesting(bool value) {
    _receiverSupportsShardedSyncForTesting = value;
  }

  static final RegExp _peerWatermarkKeySanitizer = RegExp(r'[^A-Za-z0-9_\-]');

  static String _peerWatermarkStorageKey(String fingerprint) {
    final safe = fingerprint.trim().replaceAll(_peerWatermarkKeySanitizer, '_');
    return 'localsend_peer_wm_$safe';
  }

  /// 读取按对端设备指纹持久化的三域同步水位。
  static ThreeDomainWatermarks? loadPeerWatermarks(String? fingerprint) {
    if (fingerprint == null || fingerprint.trim().isEmpty) return null;
    try {
      final raw = AppPreferencesService()
          .getString(_peerWatermarkStorageKey(fingerprint));
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return ThreeDomainWatermarks.fromJson(
        decoded is Map<String, dynamic>
            ? decoded
            : decoded.map((k, v) => MapEntry(k.toString(), v)),
      );
    } catch (_) {
      return null;
    }
  }

  /// 持久化与指定对端设备成功同步后的三域水位。
  static Future<void> savePeerWatermarks(
    String? fingerprint,
    ThreeDomainWatermarks watermarks,
  ) async {
    if (fingerprint == null || fingerprint.trim().isEmpty) return;
    try {
      await AppPreferencesService().setString(
        _peerWatermarkStorageKey(fingerprint),
        jsonEncode(watermarks.toJson()),
      );
    } catch (e) {
      AppLogger.w('持久化局域网对端水位失败: $e', source: 'NoteSyncService');
    }
  }

  /// 协商发送端与接收端的安全共同水位（逐域取双方较小值；任一端无记录时回退零水位触发全量分片基线）。
  static ThreeDomainWatermarks? negotiateCommonWatermarks({
    required ThreeDomainWatermarks? localSavedForPeer,
    required ThreeDomainWatermarks? peerReported,
  }) {
    if (localSavedForPeer == null || peerReported == null) return null;
    final notes = localSavedForPeer.notesSeq < peerReported.notesSeq
        ? localSavedForPeer.notesSeq
        : peerReported.notesSeq;
    final chat = localSavedForPeer.chatSeq < peerReported.chatSeq
        ? localSavedForPeer.chatSeq
        : peerReported.chatSeq;
    final memory = localSavedForPeer.memorySeq < peerReported.memorySeq
        ? localSavedForPeer.memorySeq
        : peerReported.memorySeq;
    final common = ThreeDomainWatermarks(
      notesSeq: notes,
      chatSeq: chat,
      memorySeq: memory,
    );
    return common.isZero ? null : common;
  }

  @visibleForTesting
  static Uri buildSyncIntentUri(Device target) {
    final protocol = target.https ? 'https' : 'http';
    return Uri.parse(
      '$protocol://${target.ip}:${target.port}/api/thoughtecho/v1/sync-intent',
    );
  }

  /// 在后台 isolate 中扫描媒体清单。
  ///
  /// 必须是 static：实例方法内创建的闭包可能捕获 `this`（含 Completer 等
  /// 不可跨 isolate 发送的对象），导致 Isolate.run 抛出 ArgumentError。
  @visibleForTesting
  static Future<MediaSyncManifest> scanMediaManifestInIsolate(
    String mediaDirPath,
  ) {
    return Isolate.run(
      () => MediaSyncManifest.scan(Directory(mediaDirPath)),
    );
  }

  static SyncIntentApproval parseSyncIntentApproval(
    Map<String, dynamic> response,
  ) {
    final approved = response['approved'];
    if (approved is! bool) {
      throw const FormatException('同步审批响应格式无效');
    }
    ThreeDomainWatermarks? peerWatermarks;
    if (approved && response['peerWatermarks'] is Map) {
      final raw = response['peerWatermarks'] as Map;
      peerWatermarks = ThreeDomainWatermarks.fromJson(
        raw is Map<String, dynamic>
            ? raw
            : raw.map((k, v) => MapEntry(k.toString(), v)),
      );
    }
    return SyncIntentApproval(
      approved: approved,
      mediaManifest: approved
          ? MediaSyncManifest.tryParse(response['mediaManifest'])
          : null,
      peerWatermarks: peerWatermarks,
      supportsShardedSync: approved && response['supportsShardedSync'] == true,
    );
  }

  /// 初始化同步服务
  Future<void> initialize() async {
    // 在打开同步页面时才启动服务器
    AppLogger.d(
      'NoteSyncService initialized, server will start when sync page opens',
    );
  }

  /// 启动服务器（在打开同步页面时调用）
  Future<void> startServer() async {
    // 检查是否已经启动
    if (_localSendServer?.isRunning == true) {
      AppLogger.i('同步服务器已经启动，跳过重复启动', source: 'NoteSyncService');
      return;
    }

    // Check if we're running on web platform
    if (kIsWeb) {
      AppLogger.w(
        'Note sync servers not supported on web platform',
        source: 'NoteSyncService',
      );
      return;
    }

    try {
      AppLogger.i('开始初始化同步服务组件...', source: 'NoteSyncService');

      // 确保先清理之前的资源
      await stopServer();

      // 安全地初始化服务组件
      _discoveryService = ThoughtEchoDiscoveryService();
      if (_discoveryService == null) {
        throw Exception('ThoughtEchoDiscoveryService创建失败');
      }

      _localSendServer = LocalSendServer();
      if (_localSendServer == null) {
        throw Exception('LocalSendServer创建失败');
      }

      _localSendProvider ??= LocalSendProvider();
      if (_localSendProvider == null) {
        throw Exception('LocalSendProvider创建失败');
      }

      AppLogger.i('所有服务组件创建成功，开始启动服务器...', source: 'NoteSyncService');

      // 启动LocalSend服务器
      // ensure fingerprint ready before server start
      await DeviceIdentityManager.I.getFingerprint();

      // 安全性：对于点对点同步，我们必须绑定到所有接口，
      // 以便在同一本地网络上的其他设备能够发现并访问。
      // 访问通过 LocalSendServer 中的 _isSafeAddress 过滤进行保护，
      // 并且任何数据传输都需要强制的手动审批机制。
      await _localSendServer!.start(
        port: defaultPort, // 明确指定端口
        bindAddress: InternetAddress.anyIPv4,
        onSessionFileReceived: (sessionId, filePath) async {
          try {
            // 文件接收完毕后校验授权会话并开始处理合并
            await processSyncPackage(filePath, sessionId: sessionId);
          } catch (e, stack) {
            AppLogger.e(
              '处理局域网接收同步包失败: $e',
              error: e,
              stackTrace: stack,
              source: 'NoteSyncService',
            );
          }
        },
        onSessionFailed: _handleReceiveSessionFailed,
        onIntentSuperseded: _supersedeIncomingIntent,
        isReceiverBusy: _hasActiveReceiveSession,
        onReceiveProgress: _handleReceiveProgress,
        onReceiveSessionCreated: _handleReceiveSessionCreated,
        onSenderInfoReceived: _handleReceiveSenderInfo,
        onSyncWatermarksRequested: (senderFingerprint) async {
          final saved = loadPeerWatermarks(senderFingerprint);
          return saved?.toJson();
        },
        onApprovalNeeded: (sid, totalBytes, alias) async {
          if (_hasConflictingActiveReceiveSession(sid)) {
            AppLogger.w(
              '拒绝并发同步审批请求: incoming=$sid active=$_currentReceiveSessionId',
              source: 'NoteSyncService',
            );
            return false;
          }
          final isTransferSession =
              _localSendServer?.receiveController.getSession(sid) != null;
          if (!isTransferSession) {
            // 新的 sync-intent 必须重新获取单次生物识别凭据，不允许沿用旧会话凭据。
            clearReceiveBiometricAuth();
          }
          // 如果设置了跳过确认,在当前空闲无并发会话时检查生物识别门禁后再放行
          if (skipSyncConfirmation) {
            _currentReceiveSessionId = sid;
            _receiveSenderAlias = alias;
            _pendingReceiveTotalBytes = totalBytes > 0 ? totalBytes : null;
            _pendingApprovalSnapshot = null;
            _awaitingUserApproval = false;
            if (_settingsService.requireBiometricForHidden) {
              final authorized = await _ensureReceiveBiometricAuthorized(
                sessionId: sid,
                isTransferSession: isTransferSession,
              );
              if (!authorized ||
                  _localSendServer?.isRunning != true ||
                  _currentReceiveSessionId != sid) {
                clearReceiveBiometricAuth();
                if (_currentReceiveSessionId == sid) {
                  _authorizedReceiveSessionId = null;
                  _currentReceiveSessionId = null;
                  _receiveSenderAlias = null;
                  _pendingReceiveTotalBytes = null;
                  _localSendServer?.clearPeerReservation();
                  _clearReceiveSenderInfo();
                  final l10n =
                      resolveAppLocalizations(_settingsService.localeCode);
                  _updateSyncStatus(
                    SyncStatus.failed,
                    l10n.biometricAuthFailed,
                    0.0,
                  );
                }
                return false;
              }
            }
            if (isTransferSession) {
              _authorizedReceiveSessionId = sid;
            }
            return true;
          }
          // 进入审批阶段，暂停进度显示（保持接收状态初始progress）
          _currentReceiveSessionId = sid;
          _receiveSenderAlias = alias;
          _pendingReceiveTotalBytes = totalBytes > 0 ? totalBytes : null;
          _pendingApprovalSnapshot = ReceiveApprovalSnapshot(
            sessionId: sid,
            senderAlias: alias,
            senderIp: _receiveSenderIp,
            senderPort: _receiveSenderPort,
            senderFingerprint: _receiveSenderFingerprint,
            totalBytes: _pendingReceiveTotalBytes,
          );
          _awaitingUserApproval = true;
          notifyListeners();
          // 等待 UI 调用 approve 或 reject
          final completer = Completer<bool>();
          _approvalWaiters[sid] = completer;
          return completer.future.timeout(
            const Duration(minutes: 2),
            onTimeout: () {
              if (identical(_approvalWaiters[sid], completer)) {
                _approvalWaiters.remove(sid);
              }
              if (_currentReceiveSessionId == sid) {
                _awaitingUserApproval = false;
                _pendingApprovalSnapshot = null;
                _authorizedReceiveSessionId = null;
                clearReceiveBiometricAuth();
                _currentReceiveSessionId = null;
                _receiveSenderAlias = null;
                _pendingReceiveTotalBytes = null;
                _localSendServer?.clearPeerReservation();
                _clearReceiveSenderInfo();
                _updateSyncStatus(SyncStatus.failed, '同步接收请求已超时', 0.0);
              }
              return false;
            },
          );
        },
        onApprovalCancelled: _cancelIncomingApproval,
        onMediaManifestRequested: () async {
          final requireBiometric = _settingsService.requireBiometricForHidden;
          final authSnapshot = _receiveBiometricAuth;
          if (requireBiometric && !_hasValidIntentBiometricAuth()) {
            final l10n = resolveAppLocalizations(_settingsService.localeCode);
            throw BiometricAuthFailedError(l10n.biometricAuthFailed);
          }
          final appDir = await getApplicationDocumentsDirectory();
          final mediaDirPath = p.join(appDir.path, 'media');
          final manifest = await scanMediaManifestInIsolate(mediaDirPath);
          if (_settingsService.requireBiometricForHidden &&
              (!_hasValidIntentBiometricAuth() ||
                  (requireBiometric &&
                      !identical(_receiveBiometricAuth, authSnapshot)))) {
            final l10n = resolveAppLocalizations(_settingsService.localeCode);
            throw BiometricAuthFailedError(l10n.biometricAuthFailed);
          }
          return manifest;
        },
      );
      final actualPort = _localSendServer!.port;
      AppLogger.i(
        'LocalSendServer启动成功，端口: $actualPort',
        source: 'NoteSyncService',
      );
      logInfo('sync_server_started port=$actualPort', source: 'LocalSend');

      // 设置设备发现服务与发送服务的实际端口
      _discoveryService!.setServerPort(actualPort);
      _localSendProvider!.localPort = actualPort;

      // 启动设备发现
      await _discoveryService!.startDiscovery();
      AppLogger.i('设备发现服务启动成功', source: 'NoteSyncService');
      AppLogger.i(
        'ThoughtEcho sync server started on port ${_localSendServer?.port}',
        source: 'NoteSyncService',
      );
    } catch (e) {
      logError('sync_server_start_fail $e', source: 'LocalSend');
      // Clean up on failure
      await stopServer();
      rethrow;
    }
  }

  // ===== 接收审批机制 =====
  final Map<String, Completer<bool>> _approvalWaiters = {};
  static const Duration _receiveBiometricAuthTtl = Duration(minutes: 2);

  /// 立即清除当前接收会话绑定的单次生物识别凭据（例如会话结束、取消、停止服务或应用退至后台）。
  void clearReceiveBiometricAuth() {
    _receiveBiometricAuth = null;
  }

  bool _hasValidIntentBiometricAuth() {
    final auth = _receiveBiometricAuth;
    if (auth == null || auth.isExpired) {
      clearReceiveBiometricAuth();
      return false;
    }
    return true;
  }

  bool _canReuseReceiveBiometricAuthForTransfer({
    required String? peerIp,
    required String? senderFingerprint,
  }) {
    final auth = _receiveBiometricAuth;
    if (auth == null || auth.isExpired) {
      clearReceiveBiometricAuth();
      return false;
    }
    if (auth.intentId == null || auth.transferSessionId != null) {
      return false;
    }
    if (peerIp == null || auth.peerIp == null || auth.peerIp != peerIp) {
      return false;
    }
    if (auth.senderFingerprint != null &&
        auth.senderFingerprint != senderFingerprint) {
      return false;
    }
    return true;
  }

  Future<BiometricAuthToken> _requireBiometricAuthToken() async {
    final l10n = resolveAppLocalizations(_settingsService.localeCode);
    final token = await BiometricService().authenticateWithToken(
      localizedReason: l10n.biometricAuthReason,
    );
    if (token == null) {
      throw BiometricAuthFailedError(l10n.biometricAuthFailed);
    }
    return token;
  }

  Future<bool> _ensureReceiveBiometricAuthorized({
    required String sessionId,
    required bool isTransferSession,
  }) async {
    final peerIp = _pendingApprovalSnapshot?.senderIp ?? _receiveSenderIp;
    final senderFingerprint = _pendingApprovalSnapshot?.senderFingerprint ??
        _receiveSenderFingerprint;
    if (isTransferSession &&
        _canReuseReceiveBiometricAuthForTransfer(
          peerIp: peerIp,
          senderFingerprint: senderFingerprint,
        )) {
      _receiveBiometricAuth!.transferSessionId = sessionId;
      return true;
    }

    clearReceiveBiometricAuth();
    final l10n = resolveAppLocalizations(_settingsService.localeCode);
    final token = await BiometricService().authenticateWithToken(
      localizedReason: l10n.biometricAuthReason,
    );
    if (token == null) {
      return false;
    }
    _receiveBiometricAuth = _ReceiveBiometricAuthorization(
      token: token,
      peerIp: peerIp,
      senderFingerprint: senderFingerprint,
      intentId: isTransferSession ? null : sessionId,
      transferSessionId: isTransferSession ? sessionId : null,
      expiresAt: DateTime.now().add(_receiveBiometricAuthTtl),
    );
    return true;
  }

  void _rejectApprovalAfterBiometricFailure(String sessionId) {
    final waiter = _approvalWaiters.remove(sessionId);
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete(false);
    }
    _localSendServer?.receiveController.cancelSession(sessionId);
    _localSendServer?.clearPeerReservation();
    clearReceiveBiometricAuth();
    _awaitingUserApproval = false;
    _pendingApprovalSnapshot = null;
    _authorizedReceiveSessionId = null;
    if (_currentReceiveSessionId == sessionId) {
      _currentReceiveSessionId = null;
      _receiveSenderAlias = null;
      _pendingReceiveTotalBytes = null;
      _clearReceiveSenderInfo();
    }
    final l10n = resolveAppLocalizations(_settingsService.localeCode);
    _updateSyncStatus(SyncStatus.failed, l10n.biometricAuthFailed, 0.0);
  }

  /// 用户批准指定会话的接收请求（显式绑定 UI 核验的 [sessionId]）
  Future<bool> approveIncoming(String sessionId) async {
    final trimmedId = sessionId.trim();
    if (_approvalAuthInFlight ||
        trimmedId.isEmpty ||
        !_awaitingUserApproval ||
        _currentReceiveSessionId != trimmedId) {
      AppLogger.w(
        '忽略无效或不匹配的审批批准请求: sessionId=$trimmedId current=$_currentReceiveSessionId awaiting=$_awaitingUserApproval',
        source: 'NoteSyncService',
      );
      return false;
    }
    final waiter = _approvalWaiters[trimmedId];
    if (waiter == null || waiter.isCompleted) {
      return false;
    }
    final isTransferSession =
        _localSendServer?.receiveController.getSession(trimmedId) != null;

    if (_settingsService.requireBiometricForHidden) {
      _approvalAuthInFlight = true;
      bool authorized;
      try {
        authorized = await _ensureReceiveBiometricAuthorized(
          sessionId: trimmedId,
          isTransferSession: isTransferSession,
        );
      } finally {
        _approvalAuthInFlight = false;
      }

      if (!_awaitingUserApproval ||
          _currentReceiveSessionId != trimmedId ||
          !identical(_approvalWaiters[trimmedId], waiter) ||
          waiter.isCompleted) {
        clearReceiveBiometricAuth();
        return false;
      }

      if (!authorized) {
        _rejectApprovalAfterBiometricFailure(trimmedId);
        return false;
      }
    }

    _approvalWaiters.remove(trimmedId);
    if (isTransferSession) {
      _authorizedReceiveSessionId = trimmedId;
    } else {
      _authorizedReceiveSessionId = null;
    }
    _awaitingUserApproval = false;
    _pendingApprovalSnapshot = null;
    waiter.complete(true);
    notifyListeners();
    return true;
  }

  /// 用户拒绝接收（传入 [sessionId] 时强制核验与当前待批会话一致）
  void rejectIncoming([String? sessionId]) {
    if (sessionId != null) {
      final trimmedId = sessionId.trim();
      if (trimmedId.isEmpty || _currentReceiveSessionId != trimmedId) {
        AppLogger.w(
          '忽略不匹配的审批拒绝请求: sessionId=$trimmedId current=$_currentReceiveSessionId',
          source: 'NoteSyncService',
        );
        return;
      }
    }
    if (_currentReceiveSessionId != null) {
      final targetSid = _currentReceiveSessionId!;
      final rejectedAlias =
          _pendingApprovalSnapshot?.senderAlias ?? _receiveSenderAlias;
      final c = _approvalWaiters.remove(targetSid);
      if (c != null && !c.isCompleted) {
        c.complete(false);
      }
      _localSendServer?.receiveController.cancelSession(targetSid);
      _localSendServer?.clearPeerReservation();
      clearReceiveBiometricAuth();
      _awaitingUserApproval = false;
      _pendingApprovalSnapshot = null;
      _authorizedReceiveSessionId = null;
      _currentReceiveSessionId = null;
      _receiveSenderAlias = null;
      _pendingReceiveTotalBytes = null;
      _clearReceiveSenderInfo();
      _updateSyncStatus(
        SyncStatus.failed,
        '已拒绝来自$rejectedAlias 的同步',
        0.0,
      );
    } else {
      clearReceiveBiometricAuth();
      _pendingApprovalSnapshot = null;
      _authorizedReceiveSessionId = null;
      _localSendServer?.clearPeerReservation();
      _clearReceiveSenderInfo();
    }
  }

  /// 停止服务器（在关闭同步页面时调用）
  Future<void> stopServer() async {
    AppLogger.i('开始停止同步服务器...', source: 'NoteSyncService');

    cancelOngoingSend();
    _mergeCancelToken?.cancel();
    _mergeCancelToken = null;
    for (final waiter in _approvalWaiters.values) {
      if (!waiter.isCompleted) waiter.complete(false);
    }
    _approvalWaiters.clear();
    clearReceiveBiometricAuth();
    _awaitingUserApproval = false;
    _pendingApprovalSnapshot = null;
    _authorizedReceiveSessionId = null;
    _currentReceiveSessionId = null;
    _receiveSenderAlias = null;
    _pendingReceiveTotalBytes = null;
    _clearReceiveSenderInfo();

    try {
      // 停止LocalSendServer
      if (_localSendServer != null) {
        AppLogger.d('停止LocalSendServer...', source: 'NoteSyncService');
        await _localSendServer!.stop();
        AppLogger.i('LocalSendServer已停止', source: 'NoteSyncService');
      }
    } catch (e) {
      AppLogger.e(
        '停止LocalSendServer时出错: $e',
        error: e,
        source: 'NoteSyncService',
      );
    }

    try {
      // 停止设备发现服务
      if (_discoveryService != null) {
        await _discoveryService!.stopDiscovery();
        AppLogger.i('设备发现服务已停止', source: 'NoteSyncService');
      }
    } catch (e) {
      AppLogger.e('停止设备发现服务时出错: $e', error: e, source: 'NoteSyncService');
    }

    try {
      // 清理LocalSend发送服务
      if (_localSendProvider != null) {
        AppLogger.d('清理LocalSend发送服务...', source: 'NoteSyncService');
        _localSendProvider!.dispose();
        AppLogger.i('LocalSend发送服务已清理', source: 'NoteSyncService');
      }
    } catch (e) {
      AppLogger.e(
        '清理LocalSend发送服务时出错: $e',
        error: e,
        source: 'NoteSyncService',
      );
    }

    // 清空所有引用
    _localSendServer = null;
    _discoveryService = null;
    _localSendProvider = null;

    AppLogger.i(
      'ThoughtEcho sync servers stopped and cleaned up',
      source: 'NoteSyncService',
    );
  }

  /// 发送笔记数据到指定设备（统一使用createSyncPackage）
  Future<void> sendNotesToDevice(Device targetDevice) async {
    // 使用统一的createSyncPackage方法
    await createSyncPackage(targetDevice); // 使用默认包含媒体文件
  }

  /// 创建同步包并发送到指定设备（若对方需要先审批，先走意向握手，再打包发送）
  /// [includeMediaFiles] 是否包含媒体文件（默认包含）
  Future<String> createSyncPackage(
    Device targetDevice, {
    bool includeMediaFiles = true,
  }) async {
    if (_localSendProvider == null) {
      throw Exception('同步服务未初始化');
    }
    if (_sendInFlight) {
      throw StateError('已有同步发送任务正在进行');
    }

    _sendInFlight = true;
    _sendCancelled = false;
    _sendCancellation = Completer<void>();
    _approvalCancelToken = CancelToken();
    _packagingCancelToken = lfm.CancelToken();
    _currentIntentId =
        'intent_${DateTime.now().microsecondsSinceEpoch}_${targetDevice.fingerprint.hashCode}';
    _currentIntentTarget = targetDevice;

    File? backupFile;
    try {
      // 0. Preflight: ensure target /info reachable
      _updateSyncStatus(SyncStatus.packaging, '正在连接目标设备...', 0.01);
      if (_syncIntentHandlerForTesting == null) {
        await _preflightCheck(targetDevice, _approvalCancelToken!);
      }
      _throwIfSendCancelled();

      // 0.1 发送意向握手（让对方先决定是否允许以及是否需要媒体）
      _setAwaitingPeerApproval(true);
      _updateSyncStatus(SyncStatus.packaging, '等待对方确认同步请求...', 0.02);
      final approvalFuture = _syncIntentHandlerForTesting != null
          ? _syncIntentHandlerForTesting!(targetDevice).then(
              (approved) => SyncIntentApproval(
                approved: approved,
                mediaManifest:
                    approved ? _receiverMediaManifestForTesting : null,
                peerWatermarks:
                    approved ? _receiverPeerWatermarksForTesting : null,
                supportsShardedSync:
                    approved && _receiverSupportsShardedSyncForTesting,
              ),
            )
          : _sendSyncIntent(targetDevice, _approvalCancelToken!);
      final approval = await Future.any<SyncIntentApproval>([
        approvalFuture,
        _sendCancellation!.future.then<SyncIntentApproval>(
          (_) => throw const lfm.CancelledException(),
        ),
      ]);
      _throwIfSendCancelled();
      if (!approval.approved) {
        _updateSyncStatus(SyncStatus.failed, '对方拒绝同步请求', 0.0);
        throw Exception('对方拒绝同步请求');
      }
      _setAwaitingPeerApproval(false);

      // 1. 更新状态：开始打包（不显示大小/数量）
      _updateSyncStatus(SyncStatus.packaging, '正在打包数据...', 0.1);
      _currentSendSessionId = null;

      // 2. 根据意向握手协商结果选择增量包、多条目分片基线或旧版单包导出
      final localSavedForPeer = loadPeerWatermarks(targetDevice.fingerprint);
      final commonWatermarks = negotiateCommonWatermarks(
        localSavedForPeer: localSavedForPeer,
        peerReported: approval.peerWatermarks,
      );
      ThreeDomainWatermarks? exportedWatermarks;
      final String backupPath;
      if (approval.supportsShardedSync || commonWatermarks != null) {
        final exported =
            await _backupService.exportIncrementalOrShardedSyncPackage(
          includeMediaFiles: includeMediaFiles,
          receiverMediaManifest:
              includeMediaFiles ? approval.mediaManifest : null,
          sinceWatermarks: commonWatermarks,
          supportsShardedSync: approval.supportsShardedSync,
          cancelToken: _packagingCancelToken,
          onProgress: (current, total) {
            if (_sendCancelled) return;
            final ratio = total > 0 ? (current / total).clamp(0.0, 1.0) : 0.0;
            final progress = 0.1 + ratio * 0.4; // 10%-50%
            _updateSyncStatus(
              SyncStatus.packaging,
              '正在打包数据... ${(ratio * 100).toStringAsFixed(0)}%',
              progress,
            );
          },
        );
        backupPath = exported.filePath;
        exportedWatermarks = exported.watermarks;
      } else {
        backupPath = await _backupService.exportAllData(
          includeMediaFiles: includeMediaFiles,
          receiverMediaManifest:
              includeMediaFiles ? approval.mediaManifest : null,
          cancelToken: _packagingCancelToken,
          onProgress: (current, total) {
            if (_sendCancelled) return;
            final ratio = total > 0 ? (current / total).clamp(0.0, 1.0) : 0.0;
            final progress = 0.1 + ratio * 0.4; // 10%-50%
            _updateSyncStatus(
              SyncStatus.packaging,
              '正在打包数据... ${(ratio * 100).toStringAsFixed(0)}%',
              progress,
            );
          },
        );
      }
      _throwIfSendCancelled();
      // 额外：打包完成后立即获取文件大小并校验
      backupFile = File(backupPath);
      int size = 0;
      try {
        if (await backupFile.exists()) {
          size = await backupFile.length();
        }
      } catch (e) {
        logDebug('[NoteSyncService] backup file size check failed: $e');
      }
      if (size == 0) {
        // 等待短暂时间再尝试（应对文件系统写入延迟）
        await Future.delayed(const Duration(milliseconds: 300));
        try {
          if (await backupFile.exists()) {
            size = await backupFile.length();
          }
        } catch (e) {
          logDebug('[NoteSyncService] backup file size retry failed: $e');
        }
      }
      logInfo(
        'backup_zip_ready path=$backupPath size=$size',
        source: 'LocalSend',
      );
      if (size == 0) {
        _updateSyncStatus(SyncStatus.failed, '备份文件大小为0，取消发送', 0.0);
        throw Exception('备份文件大小为0，可能生成失败');
      }

      // 3. 更新状态：开始发送
      _resetSpeedTracking(); // 重置速度跟踪
      _updateSyncStatus(SyncStatus.sending, '正在发送到目标设备...', 0.5);

      // 4. 发送文件 (使用LocalSend的优质代码)
      // 使用已验证的 backupFile
      if (_localSendServer != null) {
        _localSendProvider!.localPort = _localSendServer!.port;
      }
      final sessionId = await _localSendProvider!.startSession(
        target: targetDevice,
        files: [backupFile],
        background: true,
        onProgress: (sent, total) {
          if (_sendCancelled) return;
          // 打包阶段占 0-0.5 ，发送阶段占 0.5-0.9，余下 0.9-1.0 为完成收尾
          final ratio = total == 0 ? 0.0 : sent / total;
          final now = DateTime.now();
          _addSpeedSample(sent, now);
          final speed = _calculateAverageSpeed(); // bytes/s

          String extra = '';
          if (speed > 1024 * 100) {
            // 速度 > 100KB/s 时才显示
            final speedMBps = speed / 1024 / 1024;
            final remaining = (total - sent).clamp(0, total);
            final etaSec = remaining / speed;
            extra =
                ' | ${speedMBps.toStringAsFixed(2)}MB/s | 剩余${etaSec < 1 ? '<1' : etaSec.toStringAsFixed(0)}s';
          }

          final progress = 0.5 + ratio * 0.4; // 线性映射
          final sentMB = (sent / 1024 / 1024).toStringAsFixed(1);
          final totalMB = (total / 1024 / 1024).toStringAsFixed(1);
          _updateSyncStatus(
            SyncStatus.sending,
            'SENDING|$sentMB|$totalMB$extra',
            progress,
          );
        },
        onSessionCreated: (sid) {
          _currentSendSessionId = sid;
        },
      );
      _throwIfSendCancelled();

      // 5. 完成：记录与该对端成功同步的三域水位供后续增量协商
      if (exportedWatermarks != null) {
        await savePeerWatermarks(targetDevice.fingerprint, exportedWatermarks);
      }
      _updateSyncStatus(SyncStatus.completed, '发送完成', 1.0);

      return sessionId;
    } catch (e) {
      _setAwaitingPeerApproval(false);
      if (!_sendCancelled) {
        if (e is SyncPeerBusyException) {
          _updateSyncStatus(SyncStatus.failed, e.message, 0.0);
        } else if (e
            .toString()
            .contains('Failed to prepare upload: ${HttpStatus.conflict}')) {
          _updateSyncStatus(
            SyncStatus.failed,
            '目标设备正在处理其他同步请求，请稍后重试',
            0.0,
          );
        } else {
          _updateSyncStatus(SyncStatus.failed, '发送失败: $e', 0.0);
        }
      }
      rethrow;
    } finally {
      _approvalCancelToken = null;
      _packagingCancelToken = null;
      _sendCancellation = null;
      _sendInFlight = false;
      _currentIntentId = null;
      _currentIntentTarget = null;
      if (backupFile != null) {
        try {
          if (await backupFile.exists()) await backupFile.delete();
        } catch (e) {
          AppLogger.w('清理临时文件失败: $e', error: e, source: 'NoteSyncService');
        }
      }
    }
  }

  void _throwIfSendCancelled() {
    if (_sendCancelled) throw const lfm.CancelledException();
  }

  void _setAwaitingPeerApproval(bool value) {
    if (_awaitingPeerApproval == value) return;
    _awaitingPeerApproval = value;
    notifyListeners();
  }

  /// 发送同步意向，返回批准状态与可选的接收端媒体清单。
  Future<SyncIntentApproval> _sendSyncIntent(
    Device target,
    CancelToken cancelToken,
  ) async {
    // 注意：即使本地设置了 skipSyncConfirmation，我们仍然需要发送 intent
    // 以便接收方知道即将到来的同步，并且接收方可以根据自己的设置决定是否需要审批
    final uri = buildSyncIntentUri(target);
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 5),
        receiveTimeout: const Duration(minutes: 2),
        validateStatus: (_) => true,
      ),
    );
    try {
      final fp = await DeviceIdentityManager.I.getFingerprint();
      // 直接使用 discoveryService 的设备型号，它已经正确地从设备信息中获取
      String alias = 'ThoughtEcho';
      try {
        if (_discoveryService != null) {
          // 先尝试从 _deviceModel 字段（这是真实的设备型号）
          final reflectModel = await _getDiscoveryDeviceModel();
          if (reflectModel.isNotEmpty) {
            alias = reflectModel;
          } else {
            // Fallback: 查找本机设备项
            final self = _discoveryService!.devices.firstWhere(
              (d) => d.fingerprint == fp,
              orElse: () => Device(
                signalingId: null,
                ip: null,
                version: '',
                port: _localSendServer?.port ?? defaultPort,
                https: false,
                fingerprint: fp,
                alias: 'ThoughtEcho',
                deviceModel: null,
                deviceType: DeviceType.desktop,
                download: false,
                discoveryMethods: const {},
              ),
            );
            if ((self.deviceModel ?? '').trim().isNotEmpty) {
              alias = self.deviceModel!.trim();
            } else if ((self.alias).trim().isNotEmpty) {
              alias = self.alias.trim();
            }
          }
        }
      } catch (_) {
        // 忽略，Fallback 保持 ThoughtEcho
      }
      ThreeDomainWatermarks? localWatermarks;
      try {
        localWatermarks =
            await _backupService.readCurrentThreeDomainWatermarks();
      } catch (_) {}
      final response = await dio.postUri<Map<String, dynamic>>(
        uri,
        data: {
          'fingerprint': fp,
          'alias': alias,
          'port': _localSendServer?.port ?? defaultPort,
          'intentId': _currentIntentId,
          'supportsShardedSync': true,
          if (localWatermarks != null) 'watermarks': localWatermarks.toJson(),
        },
        options: Options(contentType: Headers.jsonContentType),
        cancelToken: cancelToken,
      );
      if (response.statusCode == HttpStatus.conflict) {
        throw const SyncPeerBusyException();
      }
      if (response.statusCode != HttpStatus.ok) {
        throw Exception('目标设备不支持同步审批 (${response.statusCode})');
      }
      final responseData = response.data ?? const {};
      // 直接在当前 isolate 解析：负载很小，且在实例方法内向 Isolate.run 传入闭包
      // 会捕获 this（NoteSyncService，含 Completer 等不可发送对象）导致崩溃。
      return parseSyncIntentApproval(responseData);
    } finally {
      dio.close(force: true);
    }
  }

  /// 通过反射获取 discoveryService 的真实设备型号
  Future<String> _getDiscoveryDeviceModel() async {
    try {
      // discoveryService 内部有 _deviceModel 字段但未公开
      // 这里通过一个间接方式：让 discovery 服务暴露该字段或使用公共接口
      // 临时方案：直接访问（需要添加 getter）
      // 由于无法直接访问私有字段，改为通过 DeviceInfoPlugin 直接获取
      if (kIsWeb) return 'Web';

      final plugin = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final info = await plugin.androidInfo;
        final brand = info.brand.trim();
        final m = info.model.trim();
        return [brand, m].where((e) => e.isNotEmpty).join(' ');
      } else if (Platform.isIOS) {
        final info = await plugin.iosInfo;
        final name = info.name.trim();
        final machine = info.utsname.machine.trim();
        return name.isNotEmpty && machine.isNotEmpty
            ? '$name ($machine)'
            : (name.isNotEmpty ? name : machine);
      } else if (Platform.isMacOS) {
        final info = await plugin.macOsInfo;
        return info.model.trim().isEmpty ? 'macOS' : info.model.trim();
      } else if (Platform.isWindows) {
        final info = await plugin.windowsInfo;
        return info.computerName.trim().isEmpty
            ? 'Windows'
            : info.computerName.trim();
      } else if (Platform.isLinux) {
        final info = await plugin.linuxInfo;
        return info.prettyName.trim().isEmpty
            ? 'Linux'
            : info.prettyName.trim();
      }
      return Platform.operatingSystem;
    } catch (e) {
      return '';
    }
  }

  Future<void> setSkipSyncConfirmation(
    bool value, {
    BiometricAuthToken? authToken,
  }) async {
    if (value && _settingsService.requireBiometricForHidden) {
      if (authToken == null || !authToken.consume()) {
        final freshToken = await _requireBiometricAuthToken();
        freshToken.consume();
      }
    }
    await _settingsService.setSyncSkipConfirm(value);
    notifyListeners();
  }

  /// 取消当前发送，包括等待审批、打包和传输阶段。
  void cancelOngoingSend() {
    final cancellable = _sendInFlight ||
        _awaitingPeerApproval ||
        _syncStatus == SyncStatus.packaging ||
        _syncStatus == SyncStatus.sending;
    if (!cancellable) {
      return;
    }
    try {
      _sendCancelled = true;
      unawaited(_cancelRemoteIntent());
      _approvalCancelToken?.cancel('用户取消发送');
      _packagingCancelToken?.cancel();
      final cancellation = _sendCancellation;
      if (cancellation != null && !cancellation.isCompleted) {
        cancellation.complete();
      }
      if (_currentSendSessionId != null) {
        _localSendProvider?.cancelSession(_currentSendSessionId!);
      }
      _setAwaitingPeerApproval(false);
      _updateSyncStatus(SyncStatus.failed, '发送已取消', 0.0);
    } catch (e) {
      AppLogger.e('取消发送失败: $e', error: e, source: 'NoteSyncService');
    }
  }

  Future<void> _cancelRemoteIntent() async {
    final target = _currentIntentTarget;
    final intentId = _currentIntentId;
    if (target == null || intentId == null) return;
    final protocol = target.https ? 'https' : 'http';
    final uri = Uri.parse(
      '$protocol://${target.ip}:${target.port}/api/thoughtecho/v1/sync-intent/cancel',
    );
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 2),
        receiveTimeout: const Duration(seconds: 2),
      ),
    );
    try {
      await dio.postUri<void>(uri, data: {'intentId': intentId});
    } catch (e) {
      AppLogger.d('通知接收端取消审批失败: $e', source: 'NoteSyncService');
    } finally {
      dio.close(force: true);
    }
  }

  void _cancelIncomingApproval(String sessionId) {
    final waiter = _approvalWaiters.remove(sessionId);
    final hadPendingWaiter = waiter != null && !waiter.isCompleted;
    if (hadPendingWaiter) {
      waiter.complete(false);
    }
    if (_authorizedReceiveSessionId == sessionId) {
      _authorizedReceiveSessionId = null;
    }
    if (_pendingApprovalSnapshot?.sessionId == sessionId) {
      _pendingApprovalSnapshot = null;
    }
    final isActiveIntentAwaitingPrepare =
        _currentReceiveSessionId == sessionId &&
            _localSendServer?.receiveController.getSession(sessionId) == null &&
            !_mergeInFlight &&
            _syncStatus != SyncStatus.merging;
    if ((_awaitingUserApproval &&
            (_currentReceiveSessionId == sessionId || hadPendingWaiter)) ||
        isActiveIntentAwaitingPrepare) {
      clearReceiveBiometricAuth();
      _awaitingUserApproval = false;
      _pendingApprovalSnapshot = null;
      _authorizedReceiveSessionId = null;
      if (_currentReceiveSessionId == sessionId) {
        _currentReceiveSessionId = null;
        _receiveSenderAlias = null;
        _pendingReceiveTotalBytes = null;
        _clearReceiveSenderInfo();
      }
      _localSendServer?.clearPeerReservation();
      _updateSyncStatus(SyncStatus.failed, '对方已取消同步请求', 0.0);
    }
  }

  void _supersedeIncomingIntent(String intentId) {
    final waiter = _approvalWaiters.remove(intentId);
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete(false);
    }
    if (_receiveBiometricAuth?.intentId == intentId) {
      clearReceiveBiometricAuth();
    }
    if (_currentReceiveSessionId == intentId &&
        !_mergeInFlight &&
        _syncStatus != SyncStatus.merging &&
        _localSendServer?.receiveController.getSession(intentId) == null) {
      _awaitingUserApproval = false;
      _pendingApprovalSnapshot = null;
      _authorizedReceiveSessionId = null;
      _currentReceiveSessionId = null;
      _receiveSenderAlias = null;
      _pendingReceiveTotalBytes = null;
      _clearReceiveSenderInfo();
    }
  }

  void _handleReceiveSessionFailed(String sessionId) {
    if (_authorizedReceiveSessionId == sessionId) {
      _authorizedReceiveSessionId = null;
    }
    if (_receiveBiometricAuth?.transferSessionId == sessionId) {
      clearReceiveBiometricAuth();
    }
    if (_pendingApprovalSnapshot?.sessionId == sessionId) {
      _pendingApprovalSnapshot = null;
    }
  }

  /// 取消接收（如果正在接收且尚未进入合并阶段）
  void cancelReceiving() {
    if (_syncStatus != SyncStatus.receiving ||
        _currentReceiveSessionId == null) {
      return;
    }
    try {
      final targetSid = _currentReceiveSessionId!;
      final rc = _localSendServer?.receiveController;
      rc?.cancelSession(targetSid);
      _localSendServer?.clearPeerReservation();
      clearReceiveBiometricAuth();
      _authorizedReceiveSessionId = null;
      _pendingApprovalSnapshot = null;
      _currentReceiveSessionId = null;
      _receiveSenderAlias = null;
      _pendingReceiveTotalBytes = null;
      _clearReceiveSenderInfo();
      _updateSyncStatus(SyncStatus.failed, '接收已取消', 0.0);
    } catch (e) {
      AppLogger.e('取消接收失败: $e', error: e, source: 'NoteSyncService');
    }
  }

  Future<void> _preflightCheck(
    Device target,
    CancelToken cancelToken,
  ) async {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 3),
        receiveTimeout: const Duration(seconds: 3),
        validateStatus: (_) => true,
      ),
    );
    try {
      final protocol = target.https ? 'https' : 'http';
      final infoUrlV2 =
          '$protocol://${target.ip}:${target.port}/api/localsend/v2/info';
      final infoUrlV1 =
          '$protocol://${target.ip}:${target.port}/api/localsend/v1/info';
      int statusCode = 0;
      try {
        final resp = await dio.get(infoUrlV2, cancelToken: cancelToken);
        statusCode = resp.statusCode ?? 0;
      } catch (_) {
        statusCode = 404;
      }
      if (statusCode == 404) {
        try {
          final resp = await dio.get(infoUrlV1, cancelToken: cancelToken);
          statusCode = resp.statusCode ?? 0;
        } catch (_) {
          // ignore
        }
      }
      if (statusCode >= 200 && statusCode < 300) {
        AppLogger.d('Preflight OK: $statusCode', source: 'NoteSyncService');
      } else {
        throw Exception('目标设备当前不可连接 ($statusCode)');
      }
    } finally {
      dio.close();
    }
  }

  /// 处理接收到的同步包
  /// 处理接收到的同步包 (使用LWW策略)
  Future<void> processSyncPackage(
    String backupFilePath, {
    String? sessionId,
  }) async {
    if (_mergeInFlight) {
      throw StateError('已有同步合并任务正在进行');
    }

    final requiresSessionAuthorization = sessionId != null ||
        _localSendServer?.isRunning == true ||
        _awaitingUserApproval ||
        _authorizedReceiveSessionId != null;
    if (requiresSessionAuthorization) {
      final normalizedSid = sessionId?.trim() ?? '';
      if (normalizedSid.isEmpty ||
          _authorizedReceiveSessionId == null ||
          _authorizedReceiveSessionId != normalizedSid) {
        AppLogger.e(
          '拒绝未授权的同步包合并请求: sessionId=${sessionId ?? 'null'}',
          source: 'NoteSyncService',
        );
        throw StateError('未授权或已失效的同步接收会话');
      }
      // 原子消费已授权会话，确保单次批准仅允许执行一次三库合并
      _authorizedReceiveSessionId = null;
    }

    BiometricAuthToken? sessionAuthToken;
    final pendingAuth = _receiveBiometricAuth;
    if (pendingAuth != null) {
      final normalizedSid = sessionId?.trim() ?? '';
      if (normalizedSid.isNotEmpty &&
          pendingAuth.transferSessionId == normalizedSid &&
          !pendingAuth.isExpired) {
        sessionAuthToken = pendingAuth.token;
      }
      clearReceiveBiometricAuth();
    }

    _mergeInFlight = true;
    final mergeCancelToken = lfm.CancelToken();
    _mergeCancelToken = mergeCancelToken;

    try {
      // 1. 更新状态：开始合并
      // 文案简化：去掉专业术语 LWW，避免用户困惑
      _updateSyncStatus(SyncStatus.merging, '正在合并数据...', 0.1);

      // 2. 使用新的统一 importData 接口（merge=true）
      final mergeReport = await _backupService.importData(
        backupFilePath,
        merge: true,
        clearExisting: false,
        cancelToken: mergeCancelToken,
        sourceDevice: 'P2P同步',
        authToken: sessionAuthToken,
        onProgress: (current, total) {
          final progress = 0.1 + (current / total) * 0.8;
          _updateSyncStatus(
            SyncStatus.merging,
            '正在导入数据... ($current/$total)',
            progress,
          );
        },
      );
      _lastMergeReport = mergeReport; // 保存最近一次报告

      // 3. 显示合并结果
      final summary = mergeReport?.summary ?? '无报告';
      if (mergeReport?.hasErrors == true) {
        _updateSyncStatus(SyncStatus.failed, '合并出现错误: $summary', 0.0);
        AppLogger.e('合并错误: ${mergeReport?.errors}', source: 'NoteSyncService');
      } else {
        if (_receiveSenderFingerprint != null &&
            _receiveSenderFingerprint!.trim().isNotEmpty) {
          try {
            final currentWatermarks =
                await _backupService.readCurrentThreeDomainWatermarks();
            await savePeerWatermarks(
              _receiveSenderFingerprint,
              currentWatermarks,
            );
          } catch (_) {}
        }
        _updateSyncStatus(SyncStatus.completed, '合并完成: $summary', 1.0);
        AppLogger.i('合并成功: $summary', source: 'NoteSyncService');
        try {
          _databaseService.refreshAllData();
        } catch (e) {
          AppLogger.w('刷新数据库数据流失败: $e', error: e, source: 'NoteSyncService');
        }
      }
    } catch (e) {
      _updateSyncStatus(SyncStatus.failed, '合并失败: $e', 0.0);
      AppLogger.e(
        'processSyncPackage失败: $e',
        error: e,
        source: 'NoteSyncService',
      );
      rethrow;
    } finally {
      if (identical(_mergeCancelToken, mergeCancelToken)) {
        _mergeCancelToken = null;
      }
      _mergeInFlight = false;
      clearReceiveBiometricAuth();
      if (sessionId != null && _currentReceiveSessionId == sessionId) {
        _currentReceiveSessionId = null;
        _receiveSenderAlias = null;
        _pendingReceiveTotalBytes = null;
        _pendingApprovalSnapshot = null;
        _clearReceiveSenderInfo();
      }
    }
  }

  /// 更新同步状态
  void _updateSyncStatus(SyncStatus status, String message, double progress) {
    // 约束 progress 合法区间
    if (progress.isNaN || progress.isInfinite) {
      progress = 0.0;
    }
    if (progress < 0) {
      progress = 0;
    } else if (progress > 1) {
      progress = 1;
    }

    final now = DateTime.now();
    final statusChanged = status != _syncStatus;
    final messageChanged = message != _syncStatusMessage;
    final progressDelta = (progress - _syncProgress).abs();
    final timeDeltaMs = now.difference(_lastUiNotify).inMilliseconds;

    _syncStatus = status;
    _syncStatusMessage = message;
    _syncProgress = progress;

    // 通知策略：
    // 1. 状态或消息变化立即通知
    // 2. 进度变化累计 >=0.5% 或 距上次>=_minUiNotifyIntervalMs 才通知（更实时）
    final shouldNotify = statusChanged ||
        messageChanged ||
        progressDelta >= 0.002 || // 0.2% 进度变化就刷新
        timeDeltaMs >= _minUiNotifyIntervalMs ||
        progress >= 1.0 ||
        status == SyncStatus.failed ||
        status == SyncStatus.completed;
    if (shouldNotify) {
      _lastUiNotify = now;
      notifyListeners();
    }
    if (shouldNotify || statusChanged) {
      AppLogger.d(
        '同步状态: $status - $message (${(_syncProgress * 100).toStringAsFixed(1)}%)',
        source: 'NoteSyncService',
      );
    }
  }

  /// 发现附近的设备
  ///
  /// [timeout] 可选，单位为毫秒，表示等待远端设备响应的时间。默认使用
  /// `defaultDiscoveryTimeout`，在较慢或不稳定网络上建议增加该值。
  Future<List<Device>> discoverNearbyDevices({int? timeout}) async {
    if (_discoveryService == null) {
      AppLogger.w(
        'Discovery service not initialized',
        source: 'NoteSyncService',
      );
      return [];
    }

    try {
      // 清空现有设备列表，重新开始发现
      _discoveryService!.clearDevices();

      // 发送设备公告，触发其他设备响应
      await _discoveryService!.announceDevice();

      // 等待一段时间收集响应（使用可配置的超时时间）
      final waitMs = timeout ?? defaultDiscoveryTimeout;
      await Future.delayed(Duration(milliseconds: waitMs));

      return _discoveryService!.devices;
    } catch (e) {
      AppLogger.e('发现附近设备失败: $e', error: e, source: 'NoteSyncService');
      return [];
    }
  }

  /// 流式发现附近设备，实时推送列表更新。
  /// 返回 `(Stream<List<Device>>, VoidCallback cancel)` 二元组。
  ///  - stream: 订阅后会立即收到第一次空列表，然后设备变化时推送。
  ///  - cancel: 调用后提前结束等待并完成 stream。
  /// [timeout] 总等待时长毫秒。
  (Stream<List<Device>>, VoidCallback) discoverNearbyDevicesStream({
    int? timeout,
  }) {
    if (_discoveryService == null) {
      final controller = StreamController<List<Device>>();
      // 立即关闭
      controller.close();
      return (controller.stream, () {});
    }

    final waitMs = timeout ?? defaultDiscoveryTimeout;
    final controller = StreamController<List<Device>>();
    bool cancelled = false;
    Timer? periodic;
    Timer? endTimer;
    Timer? fastTimer; // 快速轮询定时器

    // 清空 & 首次公告
    _discoveryService!.clearDevices();
    _discoveryService!.announceDevice();

    void emit() {
      if (!controller.isClosed) {
        controller.add(_discoveryService!.devices);
      }
    }

    // 周期性广播（提升发现概率）和推送更新
    periodic = Timer.periodic(const Duration(seconds: 3), (_) async {
      if (cancelled) return;
      try {
        await _discoveryService!.announceDevice();
        emit();
      } catch (e) {
        // 忽略公告错误，避免中断流
      }
    });

    // 快速轮询前几秒（前 5 秒每 1s 更新一次）
    int fastTicks = 0;
    fastTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (cancelled) {
        t.cancel();
        return;
      }
      fastTicks++;
      emit();
      if (fastTicks >= 5) {
        t.cancel();
        fastTimer = null;
      }
    });

    // 最终超时结束
    endTimer = Timer(Duration(milliseconds: waitMs), () {
      if (cancelled) return;
      cancelled = true;
      emit();
      controller.close();
      periodic?.cancel();
      fastTimer?.cancel();
    });

    // 初始立即一次
    emit();

    void cancel() {
      if (cancelled) return;
      cancelled = true;
      periodic?.cancel();
      endTimer?.cancel();
      fastTimer?.cancel();
      if (!controller.isClosed) {
        emit();
        controller.close();
      }
    }

    controller.onCancel = cancel;

    return (controller.stream, cancel);
  }

  @override
  void dispose() {
    clearReceiveBiometricAuth();
    // 清理LocalSend资源
    _localSendServer?.stop();
    _localSendProvider?.dispose();
    super.dispose();
  }

  /// 计算滑动窗口平均速度 (bytes/second)
  double _calculateAverageSpeed() {
    if (_speedSamples.isEmpty) return 0.0;

    // 移除过期样本（超过5秒的）
    final now = DateTime.now();
    _speedSamples.removeWhere(
      (s) => now.difference(s.timestamp).inMilliseconds > 5000,
    );

    if (_speedSamples.isEmpty) return 0.0;

    // 计算总字节数和总时间
    final totalBytes = _speedSamples.fold<int>(0, (sum, s) => sum + s.bytes);
    final earliest = _speedSamples.first.timestamp;
    final latest = _speedSamples.last.timestamp;
    final duration = latest.difference(earliest).inMilliseconds / 1000.0;

    if (duration < 0.1) return 0.0; // 避免除以很小的数

    return totalBytes / duration;
  }

  /// 添加速度样本
  void _addSpeedSample(int currentBytes, DateTime timestamp) {
    if (_lastProgressBytes != null && _lastProgressTime != null) {
      final deltaBytes = currentBytes - _lastProgressBytes!;
      if (deltaBytes > 0) {
        _speedSamples.add(
          _SpeedSample(bytes: deltaBytes, timestamp: timestamp),
        );

        // 限制样本数量
        while (_speedSamples.length > _maxSpeedSamples) {
          _speedSamples.removeAt(0);
        }
      }
    }

    _lastProgressBytes = currentBytes;
    _lastProgressTime = timestamp;
  }

  /// 重置速度跟踪
  void _resetSpeedTracking() {
    _speedSamples.clear();
    _lastProgressTime = null;
    _lastProgressBytes = null;
  }

  bool _isControllerSessionActive(String sessionId) {
    final rc = _localSendServer?.receiveController;
    if (rc == null) return false;
    final session = rc.getSession(sessionId);
    if (session == null || rc.isSessionExpired(session)) {
      return false;
    }
    if (rc.activeUploadCount(sessionId) > 0) {
      return true;
    }
    if (session.status == SessionStatus.waiting) {
      return true;
    }
    if (session.status == SessionStatus.sending) {
      return session.failedFileIds.isEmpty;
    }
    return false;
  }

  bool _hasActiveReceiveSession() {
    if (_awaitingUserApproval ||
        _mergeInFlight ||
        _syncStatus == SyncStatus.merging) {
      return true;
    }
    if (_authorizedReceiveSessionId != null) {
      if (_localSendServer == null ||
          _isControllerSessionActive(_authorizedReceiveSessionId!)) {
        return true;
      }
      _authorizedReceiveSessionId = null;
    }
    if (_syncStatus == SyncStatus.receiving &&
        _currentReceiveSessionId != null) {
      if (_localSendServer == null ||
          _isControllerSessionActive(_currentReceiveSessionId!)) {
        return true;
      }
    }
    return false;
  }

  bool _hasConflictingActiveReceiveSession(String incomingSessionId) {
    if (_awaitingUserApproval &&
        _currentReceiveSessionId != incomingSessionId) {
      return true;
    }
    if (_mergeInFlight || _syncStatus == SyncStatus.merging) {
      return true;
    }
    if (_authorizedReceiveSessionId != null &&
        _authorizedReceiveSessionId != incomingSessionId) {
      if (_localSendServer == null ||
          _isControllerSessionActive(_authorizedReceiveSessionId!)) {
        return true;
      }
      _authorizedReceiveSessionId = null;
    }
    if (_syncStatus == SyncStatus.receiving &&
        _currentReceiveSessionId != null &&
        _currentReceiveSessionId != incomingSessionId) {
      if (_localSendServer == null ||
          _isControllerSessionActive(_currentReceiveSessionId!)) {
        return true;
      }
    }
    return false;
  }

  bool _isReceiveEligibleState() {
    return _syncStatus == SyncStatus.idle ||
        _syncStatus == SyncStatus.receiving ||
        _syncStatus == SyncStatus.failed ||
        _syncStatus == SyncStatus.completed;
  }

  void _applyReceiveSenderInfo({
    String? senderIp,
    int? senderPort,
    String? senderFingerprint,
  }) {
    final trimmedIp = senderIp?.trim();
    final trimmedFingerprint = senderFingerprint?.trim();
    _receiveSenderIp =
        (trimmedIp != null && trimmedIp.isNotEmpty) ? trimmedIp : null;
    _receiveSenderPort =
        (senderPort != null && senderPort > 0) ? senderPort : null;
    _receiveSenderFingerprint =
        (trimmedFingerprint != null && trimmedFingerprint.isNotEmpty)
            ? trimmedFingerprint
            : null;
  }

  void _handleReceiveSenderInfo(
    String sessionId,
    String? senderIp,
    int? senderPort,
    String? senderFingerprint,
  ) {
    if (_hasConflictingActiveReceiveSession(sessionId)) {
      return;
    }
    final isExistingActiveSession = _currentReceiveSessionId == sessionId;
    if (!isExistingActiveSession) {
      _currentReceiveSessionId = sessionId;
      _receiveSenderAlias = null;
      _pendingReceiveTotalBytes = null;
      _pendingApprovalSnapshot = null;
    }
    _applyReceiveSenderInfo(
      senderIp: senderIp,
      senderPort: senderPort,
      senderFingerprint: senderFingerprint,
    );
    if (_pendingApprovalSnapshot?.sessionId == sessionId) {
      _pendingApprovalSnapshot = ReceiveApprovalSnapshot(
        sessionId: sessionId,
        senderAlias: _pendingApprovalSnapshot!.senderAlias,
        senderIp: _receiveSenderIp,
        senderPort: _receiveSenderPort,
        senderFingerprint: _receiveSenderFingerprint,
        totalBytes: _pendingApprovalSnapshot!.totalBytes,
      );
    }
    if (isExistingActiveSession) {
      notifyListeners();
    }
  }

  void _clearReceiveSenderInfo() {
    _receiveSenderIp = null;
    _receiveSenderPort = null;
    _receiveSenderFingerprint = null;
  }

  void _handleReceiveSessionCreated(
    String sessionId,
    int totalBytes,
    String senderAlias,
  ) {
    if (_hasConflictingActiveReceiveSession(sessionId)) {
      return;
    }
    if (_currentReceiveSessionId != sessionId) {
      _clearReceiveSenderInfo();
      _pendingApprovalSnapshot = null;
    }
    _currentReceiveSessionId = sessionId;
    _receiveSenderAlias = senderAlias;
    _pendingReceiveTotalBytes = totalBytes > 0 ? totalBytes : null;
    _resetSpeedTracking();

    if (_isReceiveEligibleState()) {
      final displayAlias = senderAlias.isEmpty ? '对方' : senderAlias;
      _updateSyncStatus(SyncStatus.receiving, '等待 $displayAlias 发送数据...', 0.02);
    } else {
      // 仍然需要同步 alias 信息供 UI 展示
      notifyListeners();
    }
  }

  void _handleReceiveProgress(int received, int total) {
    if (total <= 0) {
      return;
    }
    if (!_isReceiveEligibleState()) {
      return;
    }

    final ratio = received / total;
    final now = DateTime.now();
    _addSpeedSample(received, now);
    final speed = _calculateAverageSpeed();

    String extra = '';
    if (speed > 1024 * 100) {
      final speedMBps = speed / 1024 / 1024;
      final remaining = total - received;
      final etaSec = remaining / speed;
      extra =
          ' | ${speedMBps.toStringAsFixed(2)}MB/s | 剩余${etaSec < 1 ? '<1' : etaSec.toStringAsFixed(0)}s';
    }

    final receivedMB = (received / 1024 / 1024).toStringAsFixed(1);
    final totalMB = (total / 1024 / 1024).toStringAsFixed(1);
    final fromAlias = _receiveSenderAlias ?? '';
    _updateSyncStatus(
      SyncStatus.receiving,
      'RECEIVING|$fromAlias|$receivedMB|$totalMB$extra',
      0.05 + ratio * 0.75,
    );
  }

  @visibleForTesting
  int? get debugServerPort => _localSendServer?.port;

  @visibleForTesting
  void debugSetReceiveSenderInfo({
    String? senderIp,
    int? senderPort,
    String? senderFingerprint,
  }) {
    _applyReceiveSenderInfo(
      senderIp: senderIp,
      senderPort: senderPort,
      senderFingerprint: senderFingerprint,
    );
    notifyListeners();
  }

  @visibleForTesting
  void debugHandleReceiveSessionCreated(
    String sessionId,
    int totalBytes,
    String senderAlias,
  ) =>
      _handleReceiveSessionCreated(sessionId, totalBytes, senderAlias);

  @visibleForTesting
  void debugHandleReceiveProgress(int received, int total) =>
      _handleReceiveProgress(received, total);
}

/// 绑定单次局域网接收会话的生物识别凭据（从 sync-intent 延续到紧随其后的 prepare-upload / upload，单次消费即失效）。
class _ReceiveBiometricAuthorization {
  final BiometricAuthToken token;
  final String? peerIp;
  final String? senderFingerprint;
  final String? intentId;
  String? transferSessionId;
  final DateTime expiresAt;

  _ReceiveBiometricAuthorization({
    required this.token,
    required this.peerIp,
    required this.senderFingerprint,
    required this.intentId,
    required this.transferSessionId,
    required this.expiresAt,
  });

  bool get isExpired => DateTime.now().isAfter(expiresAt);
}

/// 速度样本（用于滑动窗口平均）
class _SpeedSample {
  final int bytes;
  final DateTime timestamp;

  _SpeedSample({required this.bytes, required this.timestamp});
}

// CrossFile模型（简化版）
class CrossFile {
  final String path;
  final String name;
  final int size;

  CrossFile({required this.path, required this.name, required this.size});

  factory CrossFile.fromFile(File file) {
    return CrossFile(
      path: file.path,
      name: LocalSendProvider.extractFileName(file.path),
      size: file.lengthSync(),
    );
  }
}
