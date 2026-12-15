import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'constants.dart';
import 'models/session_status.dart';
import 'receive_controller.dart';
import 'package:flutter/foundation.dart';

import 'package:thoughtecho/services/media_sync_manifest.dart';
import 'package:thoughtecho/utils/app_logger.dart';

class _ActiveSyncIntent {
  final String intentId;
  final String remoteIp;
  final String? fingerprint;
  final DateTime startedAt;
  bool superseded = false;

  _ActiveSyncIntent({
    required this.intentId,
    required this.remoteIp,
    required this.fingerprint,
    required this.startedAt,
  });
}

/// Simple HTTP server for LocalSend protocol
/// Based on LocalSend's server but simplified for ThoughtEcho
class LocalSendServer {
  HttpServer? _server;
  late ReceiveController _receiveController;
  bool _isRunning = false;
  int _port = defaultPort;
  final Map<String, String> _cancelledIntentIps = {};
  final DateTime Function() _now;
  final Duration intentReservationTimeout;
  final Duration intentApprovalTimeout;

  _ActiveSyncIntent? _activeIntent;
  String? _reservedPeerIp;
  String? _reservedIntentId;
  DateTime? _reservedUntil;

  /// 控制消息请求体最大字节数（不包含文件上传端点）
  static const int _maxRequestBodyBytes = 64 * 1024; // 64 KB
  Function(String sessionId, int totalBytes, String senderAlias)?
      _onReceiveSessionCreated;
  Future<bool> Function(String sessionId, int totalBytes, String senderAlias)?
      _onApprovalNeeded;
  void Function(String sessionId)? _onApprovalCancelled;
  void Function(String sessionId)? _onSessionFailed;
  void Function(String intentId)? _onIntentSuperseded;
  Future<MediaSyncManifest> Function()? _onMediaManifestRequested;
  Future<Map<String, dynamic>?> Function(String? senderFingerprint)?
      _onSyncWatermarksRequested;
  void Function(
    String sessionId,
    String? senderIp,
    int? senderPort,
    String? senderFingerprint,
  )? _onSenderInfoReceived;

  LocalSendServer({
    @visibleForTesting DateTime Function()? nowProvider,
    @visibleForTesting
    this.intentReservationTimeout = const Duration(seconds: 60),
    @visibleForTesting this.intentApprovalTimeout = const Duration(minutes: 2),
  }) : _now = nowProvider ?? DateTime.now;

  bool get isRunning => _isRunning;
  int get port => _port;

  _ActiveSyncIntent? _getActiveSyncIntent() {
    final active = _activeIntent;
    if (active == null) return null;
    if (_now().difference(active.startedAt) > intentApprovalTimeout) {
      active.superseded = true;
      _activeIntent = null;
      _onIntentSuperseded?.call(active.intentId);
      return null;
    }
    return active;
  }

  bool _canSamePeerSupersedeIntent(
    _ActiveSyncIntent active,
    String incomingIp,
    String? incomingFingerprint,
  ) {
    if (active.remoteIp != incomingIp) return false;
    final normalizedIncomingFp = incomingFingerprint?.trim();
    if (active.fingerprint != null && active.fingerprint!.isNotEmpty) {
      return normalizedIncomingFp != null &&
          normalizedIncomingFp.isNotEmpty &&
          normalizedIncomingFp == active.fingerprint;
    }
    return true;
  }

  void _supersedeActiveIntent(_ActiveSyncIntent active) {
    active.superseded = true;
    if (identical(_activeIntent, active)) {
      _activeIntent = null;
    }
    _onIntentSuperseded?.call(active.intentId);
  }

  bool _hasActivePeerReservation() {
    if (_reservedPeerIp == null || _reservedUntil == null) {
      return false;
    }
    if (_now().isAfter(_reservedUntil!)) {
      clearPeerReservation();
      return false;
    }
    return true;
  }

  /// Clear any active post-`sync-intent` peer reservation lock.
  void clearPeerReservation() {
    _reservedPeerIp = null;
    _reservedIntentId = null;
    _reservedUntil = null;
  }

  /// Start the HTTP server
  /// [bindAddress] defaults to loopbackIPv4 for security.
  /// Set to [InternetAddress.anyIPv4] only if network access is required and handled.
  Future<void> start({
    int? port,
    InternetAddress? bindAddress,
    Function(String filePath)? onFileReceived,
    FutureOr<void> Function(String sessionId, String filePath)?
        onSessionFileReceived,
    void Function(String sessionId)? onSessionFailed,
    void Function(String intentId)? onIntentSuperseded,
    bool Function()? isReceiverBusy,
    Function(int received, int total)? onReceiveProgress,
    Function(String sessionId, int totalBytes, String senderAlias)?
        onReceiveSessionCreated,
    Future<bool> Function(String sessionId, int totalBytes, String senderAlias)?
        onApprovalNeeded,
    void Function(String sessionId)? onApprovalCancelled,
    Future<MediaSyncManifest> Function()? onMediaManifestRequested,
    Future<Map<String, dynamic>?> Function(String? senderFingerprint)?
        onSyncWatermarksRequested,
    void Function(
      String sessionId,
      String? senderIp,
      int? senderPort,
      String? senderFingerprint,
    )? onSenderInfoReceived,
  }) async {
    if (_isRunning) return;

    // Check if we're running on web platform
    if (kIsWeb) {
      debugPrint('LocalSend server not supported on web platform');
      _isRunning = false;
      return;
    }

    _port = port ?? defaultPort;
    _onReceiveSessionCreated = onReceiveSessionCreated;
    _onApprovalNeeded = onApprovalNeeded;
    _onApprovalCancelled = onApprovalCancelled;
    _onSessionFailed = onSessionFailed;
    _onIntentSuperseded = onIntentSuperseded;
    _onMediaManifestRequested = onMediaManifestRequested;
    _onSyncWatermarksRequested = onSyncWatermarksRequested;
    _onSenderInfoReceived = onSenderInfoReceived;
    _activeIntent = null;
    clearPeerReservation();
    _cancelledIntentIps.clear();

    _receiveController = ReceiveController(
      onFileReceived: onFileReceived,
      onSessionFileReceived: onSessionFileReceived,
      onSessionFailed: onSessionFailed,
      isReceiverBusy: isReceiverBusy,
      onReceiveProgress: onReceiveProgress,
      onSessionCreated: onReceiveSessionCreated,
      onApprovalNeeded: onApprovalNeeded,
      onSenderInfoReceived: onSenderInfoReceived,
      nowProvider: _now,
    );
    // ensure fingerprint ready before advertising info endpoint
    await _receiveController.initializeFingerprint();

    final address = bindAddress ?? InternetAddress.loopbackIPv4;
    try {
      logInfo(
        'server_start_attempt address=${address.address} port=$_port',
        source: 'LocalSend',
      );

      // Try to bind to the specified port
      _server = await HttpServer.bind(address, _port);
      _port = _server!.port;
      _server!.autoCompress = true;

      // Set up request handling
      _server!.listen(_handleRequest);

      _isRunning = true;
      logInfo(
        'server_started address=${address.address} port=$_port',
        source: 'LocalSend',
      );
    } catch (e) {
      logWarning('server_start_fail port=$_port error=$e', source: 'LocalSend');

      // Try alternative ports with better range and logging
      logInfo('server_alt_ports', source: 'LocalSend');
      final alternativePorts = [
        _port + 1, _port + 2, _port + 3, // Try nearby ports first
        _port - 1, _port - 2, _port - 3, // Try lower ports
        0, // Let system choose
      ];

      for (int altPort in alternativePorts) {
        try {
          logDebug('server_try_port port=$altPort', source: 'LocalSend');
          _server = await HttpServer.bind(address, altPort);
          _server!.autoCompress = true;
          _server!.listen(_handleRequest);
          _port = altPort == 0 ? _server!.port : altPort;
          _isRunning = true;
          logInfo(
            'server_started_alt address=${address.address} port=$_port',
            source: 'LocalSend',
          );
          break;
        } catch (e) {
          // Continue trying
          logWarning(
            'server_try_fail port=$altPort error=$e',
            source: 'LocalSend',
          );
        }
      }

      if (!_isRunning) {
        logError('server_all_ports_failed', source: 'LocalSend');
        throw Exception('Failed to start server on any port');
      }
    }
  }

  /// Stop the HTTP server
  Future<void> stop() async {
    if (!_isRunning) return;

    try {
      await _server?.close(force: true);
      _server = null;
      _activeIntent = null;
      _onSessionFailed = null;
      _onIntentSuperseded = null;
      clearPeerReservation();
      _cancelledIntentIps.clear();
      _receiveController.dispose();
      _isRunning = false;
      logInfo('server_stopped', source: 'LocalSend');
    } catch (e) {
      logWarning('server_stop_error error=$e', source: 'LocalSend');
    }
  }

  /// Handle incoming HTTP requests
  Future<void> _handleRequest(HttpRequest request) async {
    try {
      final remoteAddress = request.connectionInfo?.remoteAddress;
      logDebug(
        'req method=${request.method} path=${request.uri.path} remote=${remoteAddress?.address}',
        source: 'LocalSend',
      );

      // Security: Fail closed if remoteAddress is missing or not safe (loopback, link-local, or private)
      if (remoteAddress == null || !_isSafeAddress(remoteAddress)) {
        logSecurity(
          'blocked_request remote=${remoteAddress?.address ?? 'null'} path=${request.uri.path}',
          source: 'LocalSend',
        );
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
        return;
      }

      // Security: Reject requests carrying a non-empty Origin header (CSRF protection)
      final originValues = request.headers['origin'];
      if (originValues != null &&
          originValues.any((value) => value.trim().isNotEmpty)) {
        logSecurity(
          'blocked_origin_request remote=${remoteAddress.address} origin=${originValues.join(',')} path=${request.uri.path}',
          source: 'LocalSend',
        );
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
        return;
      }

      // Security: Validate Host header against DNS Rebinding
      final hostValues = request.headers[HttpHeaders.hostHeader];
      final hostHeader = (hostValues != null && hostValues.length == 1)
          ? hostValues.first
          : null;
      if (!_isValidHostHeader(hostHeader)) {
        logSecurity(
          'blocked_host_request remote=${remoteAddress.address} host=${hostValues?.join(',') ?? 'null'} path=${request.uri.path}',
          source: 'LocalSend',
        );
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
        return;
      }

      request.response.headers.add('Connection', 'keep-alive');

      final normalizedRemoteIp =
          ReceiveController.normalizeRemoteIp(remoteAddress.address) ??
              remoteAddress.address;
      final path = request.uri.path;
      final query = request.uri.queryParameters;

      // Route requests
      Map<String, dynamic> responseData;
      int statusCode = 200;

      try {
        logDebug(
          'route path=$path query=${query.isNotEmpty}',
          source: 'LocalSend',
        );

        if ((path == '/api/localsend/v2/info' ||
                path == '/api/localsend/v1/info') &&
            request.method == 'GET') {
          responseData = _receiveController.handleInfoRequest();
          logDebug('info_ok', source: 'LocalSend');
        } else if ((path == '/api/localsend/v2/register' ||
                path == '/api/localsend/v1/register') &&
            (request.method == 'POST' || request.method == 'GET')) {
          // Some LocalSend clients call /register (POST) as initial handshake.
          // We accept both GET and POST for robustness and simply answer with the same
          // payload as /info so the peer can obtain our meta information.
          try {
            if (request.method == 'POST') {
              // Drain body (ignore content, but enforce size limit)
              await _readLimitedBody(request);
            }
          } catch (e) {
            logWarning('register_body_read_fail error=$e', source: 'LocalSend');
          }
          responseData = _receiveController.handleInfoRequest();
          // Spec in original LocalSend also returns a token; we currently don't need it.
          // Add placeholder for future compatibility.
          responseData['token'] = 'compat';
          logDebug('register_ok', source: 'LocalSend');
        } else if (path == '/api/thoughtecho/v1/sync-intent/cancel' &&
            request.method == 'POST') {
          final bodyBytes = await _readLimitedBody(request);
          final req = await Isolate.run(
            () => jsonDecode(utf8.decode(bodyBytes)) as Map<String, dynamic>,
          );
          final intentId = req['intentId'];
          if (intentId is! String || intentId.isEmpty) {
            statusCode = HttpStatus.badRequest;
            responseData = {'error': 'missing intentId'};
          } else {
            final activeIntent = _getActiveSyncIntent();
            final activeIpMismatch = activeIntent != null &&
                activeIntent.remoteIp != normalizedRemoteIp;
            final reservedIpMismatch = _hasActivePeerReservation() &&
                _reservedPeerIp != normalizedRemoteIp;
            if (activeIpMismatch || reservedIpMismatch) {
              logSecurity(
                'sync_intent_cancel_forbidden intent=$intentId remote=$normalizedRemoteIp',
                source: 'LocalSend',
              );
              statusCode = HttpStatus.forbidden;
              responseData = {'error': 'Source IP mismatch'};
            } else {
              if (_cancelledIntentIps.length >= 100) {
                _cancelledIntentIps.remove(_cancelledIntentIps.keys.first);
              }
              _cancelledIntentIps[intentId] = normalizedRemoteIp;
              if (activeIntent != null &&
                  activeIntent.remoteIp == normalizedRemoteIp &&
                  activeIntent.intentId == intentId) {
                activeIntent.superseded = true;
                _activeIntent = null;
              }
              if (_hasActivePeerReservation() &&
                  _reservedPeerIp == normalizedRemoteIp &&
                  (_reservedIntentId == null ||
                      _reservedIntentId == intentId)) {
                clearPeerReservation();
              }
              _onApprovalCancelled?.call(intentId);
              responseData = {'ok': true};
            }
          }
        } else if (path == '/api/thoughtecho/v1/sync-intent' &&
            request.method == 'POST') {
          // 轻量意向握手：请求体包含 fingerprint, alias, estimatedNotes(optional)
          final bodyBytes = await _readLimitedBody(request);
          final bodyString = utf8.decode(bodyBytes);
          Map<String, dynamic> req = {};
          try {
            req = await Isolate.run(
              () => jsonDecode(bodyString) as Map<String, dynamic>,
            );
          } catch (e) {
            logDebug('[LocalSendServer] JSON decode failed: $e');
          }
          final senderAlias = req['alias'] as String? ?? '对方';
          final requestedIntentId = req['intentId'];
          final tempId =
              requestedIntentId is String && requestedIntentId.trim().isNotEmpty
                  ? requestedIntentId
                  : 'intent_${_now().millisecondsSinceEpoch}';
          final senderIp = normalizedRemoteIp;
          int? parsedReqPort;
          final rawPort = req['port'];
          if (rawPort is int) {
            parsedReqPort = rawPort;
          } else if (rawPort is num && rawPort == rawPort.toInt()) {
            parsedReqPort = rawPort.toInt();
          } else if (rawPort is String) {
            parsedReqPort = int.tryParse(rawPort.trim());
          }
          final senderPort = (parsedReqPort != null &&
                  parsedReqPort >= 1 &&
                  parsedReqPort <= 65535)
              ? parsedReqPort
              : null;
          final rawFingerprint = req['fingerprint']?.toString().trim();
          final senderFingerprint =
              (rawFingerprint != null && rawFingerprint.isNotEmpty)
                  ? rawFingerprint
                  : null;

          final reservedForOtherPeer = _hasActivePeerReservation() &&
              _reservedPeerIp != normalizedRemoteIp;
          final existingIntent = _getActiveSyncIntent();
          final canSupersedeExistingIntent = existingIntent != null &&
              !reservedForOtherPeer &&
              _canSamePeerSupersedeIntent(
                existingIntent,
                senderIp,
                senderFingerprint,
              );
          if (canSupersedeExistingIntent) {
            _supersedeActiveIntent(existingIntent);
          }
          final blockedByOtherIntent =
              existingIntent != null && !canSupersedeExistingIntent;

          if (blockedByOtherIntent ||
              reservedForOtherPeer ||
              _receiveController.isBusy(incomingRemoteIp: normalizedRemoteIp)) {
            logSecurity(
              'sync_intent_busy_rejected remote=$normalizedRemoteIp',
              source: 'LocalSend',
            );
            statusCode = HttpStatus.conflict;
            responseData = {'error': 'Receiver is busy with another session'};
          } else {
            final currentIntent = _ActiveSyncIntent(
              intentId: tempId,
              remoteIp: senderIp,
              fingerprint: senderFingerprint,
              startedAt: _now(),
            );
            _activeIntent = currentIntent;
            try {
              bool approved = true;
              final cancelledByIp = _cancelledIntentIps[tempId];
              if (cancelledByIp != null && cancelledByIp == senderIp) {
                _cancelledIntentIps.remove(tempId);
                approved = false;
              } else {
                try {
                  _onSenderInfoReceived?.call(
                    tempId,
                    senderIp,
                    senderPort,
                    senderFingerprint,
                  );
                } catch (e) {
                  logDebug(
                    '[LocalSendServer] onSenderInfoReceived callback failed: $e',
                  );
                }
                if (_onReceiveSessionCreated != null &&
                    _onApprovalNeeded != null) {
                  // 临时使用虚拟 sessionId 供审批显示大小未知
                  try {
                    _onReceiveSessionCreated!(tempId, 0, senderAlias);
                  } catch (e) {
                    logDebug(
                      '[LocalSendServer] onReceiveSessionCreated callback failed: $e',
                    );
                  }
                  try {
                    approved = await _onApprovalNeeded!(tempId, 0, senderAlias);
                  } catch (e) {
                    logDebug(
                      '[LocalSendServer] onApprovalNeeded callback failed: $e',
                    );
                    approved = false;
                  }
                }
              }
              if (currentIntent.superseded) {
                approved = false;
              } else {
                if (approved && _cancelledIntentIps[tempId] == senderIp) {
                  _cancelledIntentIps.remove(tempId);
                  approved = false;
                }
                if (approved) {
                  _reservedPeerIp = senderIp;
                  _reservedIntentId = tempId;
                  _reservedUntil = _now().add(intentReservationTimeout);
                } else if (_reservedPeerIp == senderIp &&
                    (_reservedIntentId == null ||
                        _reservedIntentId == tempId)) {
                  clearPeerReservation();
                }
              }
              if (identical(_activeIntent, currentIntent)) {
                _activeIntent = null;
              }
              MediaSyncManifest? mediaManifest;
              if (approved && _onMediaManifestRequested != null) {
                try {
                  mediaManifest = await _onMediaManifestRequested!();
                } catch (e) {
                  logWarning(
                    'media_manifest_scan_failed error=$e',
                    source: 'LocalSend',
                  );
                }
              }
              Map<String, dynamic>? peerWatermarks;
              if (approved && _onSyncWatermarksRequested != null) {
                try {
                  peerWatermarks =
                      await _onSyncWatermarksRequested!(senderFingerprint);
                } catch (e) {
                  logWarning(
                    'sync_watermarks_lookup_failed error=$e',
                    source: 'LocalSend',
                  );
                }
              }
              if (currentIntent.superseded ||
                  _cancelledIntentIps[tempId] == senderIp) {
                _cancelledIntentIps.remove(tempId);
                approved = false;
                mediaManifest = null;
                peerWatermarks = null;
                if (!currentIntent.superseded && _reservedIntentId == tempId) {
                  clearPeerReservation();
                }
              }
              responseData = {
                'approved': approved,
                if (approved) 'supportsShardedSync': true,
                if (approved && mediaManifest != null)
                  'mediaManifest': mediaManifest.toJson(),
                if (approved && peerWatermarks != null)
                  'peerWatermarks': peerWatermarks,
              };
            } finally {
              if (identical(_activeIntent, currentIntent)) {
                _activeIntent = null;
              }
            }
          }
        } else if ((path == '/api/localsend/v2/prepare-upload' ||
                path == '/api/localsend/v1/send-request') &&
            request.method == 'POST') {
          logDebug('prepare_start', source: 'LocalSend');
          final bodyBytes = await _readLimitedBody(request);
          final bodyString = utf8.decode(bodyBytes);
          logDebug(
            'prepare_body_len=${bodyString.length}',
            source: 'LocalSend',
          );

          final preDecodeIntent = _getActiveSyncIntent();
          final reservedForOtherPeer = _hasActivePeerReservation() &&
              _reservedPeerIp != normalizedRemoteIp;
          final blockedPreDecode = (preDecodeIntent != null &&
                  preDecodeIntent.remoteIp != normalizedRemoteIp) ||
              reservedForOtherPeer ||
              (preDecodeIntent == null &&
                  _receiveController.isBusy(
                    incomingRemoteIp: normalizedRemoteIp,
                  ));
          if (blockedPreDecode) {
            logSecurity(
              'prepare_busy_rejected remote=$normalizedRemoteIp path=$path',
              source: 'LocalSend',
            );
            statusCode = HttpStatus.conflict;
            responseData = {'error': 'Receiver is busy with another session'};
          } else {
            final requestData = await Isolate.run(
              () => jsonDecode(bodyString) as Map<String, dynamic>,
            );
            final rawInfo = requestData['info'];
            final incomingFingerprint = rawInfo is Map
                ? rawInfo['fingerprint']?.toString().trim()
                : null;
            final postDecodeIntent = _getActiveSyncIntent();
            final reservedOtherPostDecode = _hasActivePeerReservation() &&
                _reservedPeerIp != normalizedRemoteIp;
            final canSupersedePostDecode = postDecodeIntent != null &&
                !reservedOtherPostDecode &&
                _canSamePeerSupersedeIntent(
                  postDecodeIntent,
                  normalizedRemoteIp,
                  incomingFingerprint,
                );
            if (canSupersedePostDecode) {
              _supersedeActiveIntent(postDecodeIntent);
            }
            final blockedByIntentPostDecode =
                postDecodeIntent != null && !canSupersedePostDecode;
            if (blockedByIntentPostDecode ||
                reservedOtherPostDecode ||
                _receiveController.isBusy(
                  incomingRemoteIp: normalizedRemoteIp,
                )) {
              logSecurity(
                'prepare_busy_post_decode remote=$normalizedRemoteIp path=$path',
                source: 'LocalSend',
              );
              statusCode = HttpStatus.conflict;
              responseData = {'error': 'Receiver is busy with another session'};
            } else {
              if (_hasActivePeerReservation() &&
                  _reservedPeerIp == normalizedRemoteIp) {
                clearPeerReservation();
              }
              try {
                responseData = await _receiveController.handlePrepareUpload(
                  requestData,
                  remoteIp: normalizedRemoteIp,
                  remotePort: request.connectionInfo?.remotePort,
                );
                logDebug('prepare_ok', source: 'LocalSend');
              } on ReceiveSessionBusyException catch (e) {
                statusCode = HttpStatus.conflict;
                responseData = {'error': e.message};
              }
            }
          }
        } else if ((path == '/api/localsend/v2/upload' ||
                path == '/api/localsend/v1/send') &&
            request.method == 'POST') {
          logDebug('upload_route', source: 'LocalSend');
          final sessionId = query['sessionId'];
          final fileId = query['fileId'];
          final token = query['token'];

          if (sessionId == null || fileId == null || token == null) {
            logWarning(
              'upload_missing_params sessionId=$sessionId fileId=$fileId token=$token',
              source: 'LocalSend',
            );
            statusCode = 400;
            responseData = {'error': 'Missing required parameters'};
          } else {
            try {
              responseData = await _receiveController.handleFileUpload(
                sessionId,
                fileId,
                token,
                request,
                remoteIp: normalizedRemoteIp,
              );
              logInfo(
                'upload_ok sessionId=$sessionId fileId=$fileId',
                source: 'LocalSend',
              );
            } on ReceiveSessionForbiddenException catch (e) {
              logSecurity(
                'upload_forbidden sessionId=$sessionId fileId=$fileId remote=$normalizedRemoteIp',
                source: 'LocalSend',
              );
              request.response.headers.set(
                HttpHeaders.connectionHeader,
                'close',
              );
              statusCode = HttpStatus.forbidden;
              responseData = {'error': e.message};
            } catch (e) {
              logError(
                'upload_fail sessionId=$sessionId fileId=$fileId error=$e',
                source: 'LocalSend',
              );
              statusCode = 500;
              responseData = {'error': 'File upload failed: $e'};
            }
          }
        } else {
          // 取消会话接口（兼容 v2 与 v1）
          if ((path == '/api/localsend/v2/cancel' ||
                  path == '/api/localsend/v1/cancel') &&
              request.method == 'POST') {
            try {
              final bodyBytes = await _readLimitedBody(request);
              final body = utf8.decode(bodyBytes).trim();
              String? sessionId = request.uri.queryParameters['sessionId'];
              if (body.isNotEmpty) {
                final data = await Isolate.run(
                  () => jsonDecode(body) as Map<String, dynamic>,
                );
                final bodySessionId = data['sessionId'];
                if (bodySessionId is String && bodySessionId.isNotEmpty) {
                  sessionId = bodySessionId;
                }
              }
              if (sessionId != null && sessionId.isNotEmpty) {
                final existingSession = _receiveController.getSession(
                  sessionId,
                );
                final wasWaitingApproval =
                    existingSession?.status == SessionStatus.waiting;
                _receiveController.cancelSession(
                  sessionId,
                  remoteIp: normalizedRemoteIp,
                );
                if (wasWaitingApproval) {
                  _onApprovalCancelled?.call(sessionId);
                } else {
                  _onSessionFailed?.call(sessionId);
                }
                responseData = {'ok': true};
                logInfo(
                  'cancel_marked session=$sessionId wasWaiting=$wasWaitingApproval',
                  source: 'LocalSend',
                );
              } else {
                statusCode = 400;
                responseData = {'error': 'missing sessionId'};
              }
            } on ReceiveSessionForbiddenException catch (e) {
              statusCode = HttpStatus.forbidden;
              responseData = {'error': e.message};
            } catch (e) {
              statusCode = 400;
              responseData = {'error': 'bad request'};
            }
          } else {
            // 404 Not Found
            statusCode = 404;
            responseData = {'error': 'Not found', 'path': path};
            logWarning('route_404 path=$path', source: 'LocalSend');
          }
        }
      } catch (e, stack) {
        logError(
          'handle_error error=$e',
          error: e,
          stackTrace: stack,
          source: 'LocalSend',
        );
        statusCode = 500;
        responseData = {'error': e.toString()};
      }

      // Send response
      request.response.statusCode = statusCode;
      request.response.headers.contentType = ContentType.json;
      final body = await Isolate.run(() => jsonEncode(responseData));
      request.response.headers.set(
        HttpHeaders.contentLengthHeader,
        utf8.encode(body).length,
      );
      request.response.write(body);
      await request.response.close();
      logDebug('resp_sent status=$statusCode', source: 'LocalSend');
    } catch (e, stackTrace) {
      logError(
        'fatal_req error=$e',
        error: e,
        stackTrace: stackTrace,
        source: 'LocalSend',
      );

      try {
        request.response.statusCode = 500;
        request.response.headers.contentType = ContentType.json;
        const fallback = '{"error":"Internal server error"}';
        request.response.headers.set(
          HttpHeaders.contentLengthHeader,
          fallback.length,
        );
        request.response.write(fallback);
        await request.response.close();
      } catch (e) {
        // Ignore errors when trying to send error response
        logWarning('fatal_resp_send_fail error=$e', source: 'LocalSend');
      }
    }
  }

  /// 读取请求体并强制限制大小，超过 [_maxRequestBodyBytes] 时抛出 [HttpException]。
  /// 仅用于控制消息类接口，文件上传不通过此方法而是直接流式传输。
  Future<List<int>> _readLimitedBody(HttpRequest request) async {
    final buffer = <int>[];
    await for (final chunk in request) {
      buffer.addAll(chunk);
      if (buffer.length > _maxRequestBodyBytes) {
        // 请求过大，拒绝并关闭连接
        logSecurity(
          'request_body_too_large path=${request.uri.path} size>${_maxRequestBodyBytes}B',
          source: 'LocalSend',
        );
        throw HttpException(
          'Request body exceeds limit of $_maxRequestBodyBytes bytes',
          uri: request.uri,
        );
      }
    }
    return buffer;
  }

  /// Get server info
  Map<String, dynamic> getServerInfo() {
    return {
      'isRunning': _isRunning,
      'port': _port,
      'sessions': _receiveController.sessions.length,
    };
  }

  /// Get receive controller
  ReceiveController get receiveController => _receiveController;

  /// Check if the address is safe (loopback, link-local, or private network)
  bool _isSafeAddress(InternetAddress address) =>
      isSafeAddressForTesting(address);

  @visibleForTesting
  bool isSafeAddressForTesting(InternetAddress address) {
    if (address.isLoopback || address.isLinkLocal) return true;

    if (address.type == InternetAddressType.IPv4) {
      final bytes = address.rawAddress;
      // 10.0.0.0/8
      if (bytes[0] == 10) return true;
      // 172.16.0.0/12
      if (bytes[0] == 172 && (bytes[1] >= 16 && bytes[1] <= 31)) return true;
      // 192.168.0.0/16
      if (bytes[0] == 192 && bytes[1] == 168) return true;
    } else if (address.type == InternetAddressType.IPv6) {
      final bytes = address.rawAddress;
      // fc00::/7 (Unique Local Address)
      if ((bytes[0] & 0xfe) == 0xfc) return true;
    }

    return false;
  }

  /// Validate incoming Host header against DNS Rebinding attacks.
  bool _isValidHostHeader(String? hostHeader) =>
      isValidHostHeaderForTesting(hostHeader);

  @visibleForTesting
  bool isValidHostHeaderForTesting(String? hostHeader) {
    if (hostHeader == null || hostHeader.isEmpty) {
      return false;
    }

    if (RegExp(r'[\s/\\@\x00-\x1f\x7f]').hasMatch(hostHeader)) {
      return false;
    }

    if (hostHeader.startsWith('[')) {
      final closeIdx = hostHeader.indexOf(']');
      if (closeIdx <= 1) {
        return false;
      }
      final ipv6Part = hostHeader.substring(1, closeIdx);
      final rest = hostHeader.substring(closeIdx + 1);
      if (rest.isNotEmpty) {
        if (!rest.startsWith(':') || !_isValidPortString(rest.substring(1))) {
          return false;
        }
      }
      return _isSafeIpv6Literal(ipv6Part);
    }

    if (hostHeader.contains('[') || hostHeader.contains(']')) {
      return false;
    }

    final firstColon = hostHeader.indexOf(':');
    if (firstColon == -1) {
      if (hostHeader.toLowerCase() == 'localhost') {
        return true;
      }
      final addr = InternetAddress.tryParse(hostHeader);
      return addr != null &&
          addr.type == InternetAddressType.IPv4 &&
          _isSafeAddress(addr);
    }

    // Multiple colons indicate a bare IPv6 literal (no port).
    if (hostHeader.indexOf(':', firstColon + 1) != -1) {
      return _isSafeIpv6Literal(hostHeader);
    }

    // Single colon: host:port (localhost or IPv4).
    final hostPart = hostHeader.substring(0, firstColon);
    final portPart = hostHeader.substring(firstColon + 1);
    if (!_isValidPortString(portPart)) {
      return false;
    }
    if (hostPart.toLowerCase() == 'localhost') {
      return true;
    }
    final addr = InternetAddress.tryParse(hostPart);
    return addr != null &&
        addr.type == InternetAddressType.IPv4 &&
        _isSafeAddress(addr);
  }

  bool _isValidPortString(String portPart) {
    if (portPart.isEmpty || !RegExp(r'^[0-9]+$').hasMatch(portPart)) {
      return false;
    }
    final port = int.tryParse(portPart);
    return port != null && port >= 1 && port <= 65535;
  }

  bool _isSafeIpv6Literal(String rawIpv6) {
    if (rawIpv6.isEmpty) {
      return false;
    }
    var addressOnly = rawIpv6;
    final zoneIdx = rawIpv6.indexOf('%');
    if (zoneIdx != -1) {
      final zone = rawIpv6.substring(zoneIdx + 1);
      if (zone.isEmpty || !RegExp(r'^[a-zA-Z0-9._-]+$').hasMatch(zone)) {
        return false;
      }
      addressOnly = rawIpv6.substring(0, zoneIdx);
    }
    final addr = InternetAddress.tryParse(addressOnly);
    return addr != null &&
        addr.type == InternetAddressType.IPv6 &&
        _isSafeAddress(addr);
  }
}
