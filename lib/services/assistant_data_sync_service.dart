import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'agent_memory_service.dart';
import 'biometric_service.dart';
import 'chat_session_service.dart';
import 'database_service.dart';
import 'large_file_manager.dart';
import 'settings_service.dart';
import '../models/merge_report.dart';
import '../utils/app_logger.dart';
import '../utils/localization_resolver.dart';

/// AI 对话记录（`chat.db`）与 Thoughter 长期记忆（`agent_memory.db`）的跨端同步编排器。
///
/// 职责边界：
/// - 不直接操作 SQLite 表，SQL 由 [ChatSessionService] 与 [AgentMemoryService] 各自维护；
/// - 统一保证固定合并顺序：笔记（主库已先提交）→ 对话 → 长期记忆；
/// - 基于合并后的 [DatabaseService] 向长期记忆合并提供 Dreaming 笔记依据“看全了”判定；
/// - 严控异常与日志脱敏：任何错误摘要仅保留阶段与异常类型，绝不输出对话正文、笔记正文或记忆文本。
class AssistantDataSyncService {
  AssistantDataSyncService({
    required ChatSessionService chatSessionService,
    required AgentMemoryService agentMemoryService,
    required SettingsService settingsService,
    required DatabaseService databaseService,
  })  : _chatSessionService = chatSessionService,
        _agentMemoryService = agentMemoryService,
        _settingsService = settingsService,
        _databaseService = databaseService {
    _agentMemoryService.setBasisChecker(_boundBasisChecker);
  }

  late final AgentMemoryBatchBasisChecker _boundBasisChecker =
      _checkDreamingBasisBatch;

  ChatSessionService _chatSessionService;
  AgentMemoryService _agentMemoryService;
  SettingsService _settingsService;
  DatabaseService _databaseService;
  VoidCallback? _onChatLocalDataChanged;
  VoidCallback? _onChatLocalDataRestored;
  VoidCallback? _onMemoryLocalDataChanged;
  VoidCallback? _onMemoryPolicyChanged;
  int _observedMemoryPolicyGeneration = 0;
  bool _observingSettings = false;

  bool get isLocalMemoryEnabled => _agentMemoryService.isEnabled;

  int get memoryPolicyGeneration => _settingsService.agentMemoryGeneration;

  void _handleSettingsChanged() {
    final currentGen = _settingsService.agentMemoryGeneration;
    if (currentGen != _observedMemoryPolicyGeneration) {
      _observedMemoryPolicyGeneration = currentGen;
      _onMemoryPolicyChanged?.call();
    }
  }

  void _attachSettingsObserver() {
    if (_observingSettings) return;
    _observedMemoryPolicyGeneration = _settingsService.agentMemoryGeneration;
    _settingsService.addListener(_handleSettingsChanged);
    _observingSettings = true;
  }

  void _detachSettingsObserver() {
    if (!_observingSettings) return;
    _settingsService.removeListener(_handleSettingsChanged);
    _observingSettings = false;
  }

  void bindLocalDataChangedCallbacks({
    VoidCallback? onChatChanged,
    VoidCallback? onChatRestored,
    VoidCallback? onMemoryChanged,
    VoidCallback? onMemoryPolicyChanged,
  }) {
    _onChatLocalDataChanged = onChatChanged;
    _onChatLocalDataRestored = onChatRestored;
    _onMemoryLocalDataChanged = onMemoryChanged;
    _onMemoryPolicyChanged = onMemoryPolicyChanged;
    _chatSessionService.onLocalDataChanged = onChatChanged;
    _chatSessionService.onLocalDataRestored = onChatRestored;
    _agentMemoryService.onLocalDataChanged = onMemoryChanged;
    if (onMemoryPolicyChanged != null) {
      _attachSettingsObserver();
    } else {
      _detachSettingsObserver();
    }
  }

  void updateDependencies({
    required ChatSessionService chatSessionService,
    required AgentMemoryService agentMemoryService,
    required SettingsService settingsService,
    required DatabaseService databaseService,
  }) {
    if (!identical(_agentMemoryService, agentMemoryService)) {
      _agentMemoryService.detachBasisChecker(_boundBasisChecker);
      if (identical(
          _agentMemoryService.onLocalDataChanged, _onMemoryLocalDataChanged)) {
        _agentMemoryService.onLocalDataChanged = null;
      }
    }
    if (!identical(_chatSessionService, chatSessionService)) {
      if (identical(
          _chatSessionService.onLocalDataChanged, _onChatLocalDataChanged)) {
        _chatSessionService.onLocalDataChanged = null;
      }
      if (identical(
          _chatSessionService.onLocalDataRestored, _onChatLocalDataRestored)) {
        _chatSessionService.onLocalDataRestored = null;
      }
    }
    if (!identical(_settingsService, settingsService)) {
      _detachSettingsObserver();
    }
    _chatSessionService = chatSessionService;
    _agentMemoryService = agentMemoryService;
    _settingsService = settingsService;
    _databaseService = databaseService;
    _agentMemoryService.setBasisChecker(_boundBasisChecker);
    if (_onChatLocalDataChanged != null) {
      _chatSessionService.onLocalDataChanged = _onChatLocalDataChanged;
    }
    if (_onChatLocalDataRestored != null) {
      _chatSessionService.onLocalDataRestored = _onChatLocalDataRestored;
    }
    if (_onMemoryLocalDataChanged != null) {
      _agentMemoryService.onLocalDataChanged = _onMemoryLocalDataChanged;
    }
    if (_onMemoryPolicyChanged != null) {
      _attachSettingsObserver();
    }
  }

  void dispose() {
    _detachSettingsObserver();
    _agentMemoryService.detachBasisChecker(_boundBasisChecker);
    if (identical(
        _chatSessionService.onLocalDataChanged, _onChatLocalDataChanged)) {
      _chatSessionService.onLocalDataChanged = null;
    }
    if (identical(
        _chatSessionService.onLocalDataRestored, _onChatLocalDataRestored)) {
      _chatSessionService.onLocalDataRestored = null;
    }
    if (identical(
        _agentMemoryService.onLocalDataChanged, _onMemoryLocalDataChanged)) {
      _agentMemoryService.onLocalDataChanged = null;
    }
  }

  /// 向已写出前序键值（尚未写末尾 `}`）的顶层 JSON 流追加 `chat` 与（开启时）`agent_memory` 段。
  ///
  /// - 手动备份 / LocalSend 默认不传 [preservedRemoteAgentMemory]：本机记忆关闭时直接省略
  ///   `"agent_memory"` 键，绝不读取或暴露本机 `agent_memory.db`；
  /// - WebDAV 上传共享快照时传入本轮下载且已通过结构校验的 [preservedRemoteAgentMemory]：
  ///   若本机因记忆开关关闭跳过了远端记忆合并（[forceSkipLocalMemoryExport] 为 `true`）或导出
  ///   当下记忆处于关闭状态，则原样写回云端原有的 `agent_memory` 段，避免抹掉其他设备的共享记忆。
  Future<void> writeSections(
    IOSink sink, {
    CancelToken? cancelToken,
    Map<String, dynamic>? preservedRemoteAgentMemory,
    bool forceSkipLocalMemoryExport = false,
    List<ChatMessageShardDescriptor>? chatMessageShards,
  }) async {
    cancelToken?.throwIfCancelled();
    final useShards = chatMessageShards != null && chatMessageShards.isNotEmpty;
    sink.write(',"chat":');
    await _chatSessionService.exportChatSectionStreaming(
      sink,
      cancelToken: cancelToken,
      includeInlineMessages: !useShards,
      messageShards: chatMessageShards,
    );

    cancelToken?.throwIfCancelled();
    String? encodedLocalMemory;
    if (!forceSkipLocalMemoryExport) {
      encodedLocalMemory = await _agentMemoryService
          .encodeMemorySectionIfEnabled(cancelToken: cancelToken);
    }

    cancelToken?.throwIfCancelled();
    if (encodedLocalMemory != null) {
      sink.write(',"agent_memory":');
      sink.write(encodedLocalMemory);
    } else if (preservedRemoteAgentMemory != null) {
      sink.write(',"agent_memory":');
      sink.write(jsonEncode(preservedRemoteAgentMemory));
    }
  }

  /// 按单分片字节预算将本地全部对话消息流式切分为多个临时 JSON 分片文件。
  Future<List<File>> exportChatMessageShardJsonFiles(
    Directory outputDir, {
    required int maxShardJsonBytes,
    CancelToken? cancelToken,
  }) {
    return _chatSessionService.exportChatMessageShardJsonFiles(
      outputDir,
      maxShardJsonBytes: maxShardJsonBytes,
      cancelToken: cancelToken,
    );
  }

  /// 仅当本机长期记忆开启且未强制跳过时，编码 `agent_memory` JSON 段。
  Future<String?> encodeMemorySectionIfEnabled({
    CancelToken? cancelToken,
    bool forceSkipLocalMemoryExport = false,
  }) async {
    if (forceSkipLocalMemoryExport) return null;
    return _agentMemoryService.encodeMemorySectionIfEnabled(
      cancelToken: cancelToken,
    );
  }

  /// 单遍游标导出 `chat` 段，并在超过内联字节预算时实时分流至本地分片 JSON 文件。
  Future<
      ({
        bool sharded,
        File? inlineSectionFile,
        String? shardedHeaderJson,
        String? shardedFooterJson,
        List<File> shardJsonFiles,
      })> exportChatSectionSinglePass(
    Directory outputDir, {
    required int inlineBudgetBytes,
    required int maxShardJsonBytes,
    CancelToken? cancelToken,
  }) {
    return _chatSessionService.exportChatSectionSinglePass(
      outputDir,
      inlineBudgetBytes: inlineBudgetBytes,
      maxShardJsonBytes: maxShardJsonBytes,
      cancelToken: cancelToken,
    );
  }

  /// 按固定顺序合并载荷中的 `chat` 与 `agent_memory` 段。
  ///
  /// - [throwOnError] 为 `false`（默认，用于手动合并备份与 LocalSend 同步）时，
  ///   将异常脱敏记入 [AssistantSyncStats.errors]，不回滚已提交的主库笔记；
  /// - [throwOnError] 为 `true`（用于 WebDAV 同步）时，遇到任何异常立即抛出脱敏后的
  ///   [StateError]，由调用方中止后续快照上传与水位推进。
  Future<AssistantSyncStats> mergeSections(
    Map<String, dynamic> payload, {
    bool throwOnError = false,
    bool notifyLocalChange = true,
    List<String>? chatMessageShardPaths,
    int skippedMergedShardCount = 0,
  }) async {
    ChatMergeStats chatStats = const ChatMergeStats();
    MemoryMergeStats memoryStats = const MemoryMergeStats();
    final errors = <String>[];

    // 1. 先合并对话记录
    if (payload.containsKey('chat') && payload['chat'] != null) {
      final rawChat = payload['chat'];
      try {
        if (rawChat is! Map) {
          throw const FormatException('chat 段格式无效');
        }
        final chatMap = rawChat is Map<String, dynamic>
            ? rawChat
            : rawChat.map((k, v) => MapEntry(k.toString(), v));
        chatStats = await _chatSessionService.mergeChatSection(
          chatMap,
          chatMessageShardPaths: chatMessageShardPaths,
          skippedMergedShardCount: skippedMergedShardCount,
        );
      } catch (e, stack) {
        final safeMsg = _sanitizeSectionError('对话记录', e);
        AppLogger.e(
          safeMsg,
          error: StateError(safeMsg),
          stackTrace: stack,
          source: 'AssistantDataSyncService',
        );
        if (throwOnError) {
          throw StateError(safeMsg);
        }
        errors.add(safeMsg);
      }
    }

    // 2. 再合并长期记忆（基于已合并完成的本地主库批量判定 Dreaming 笔记依据）
    if (payload.containsKey('agent_memory') &&
        payload['agent_memory'] != null) {
      final rawMemory = payload['agent_memory'];
      try {
        memoryStats = await _agentMemoryService.mergeMemorySection(
          rawMemory,
          isBasisCovered: _isDreamingBasisCovered,
          checkBasisBatch: _checkDreamingBasisBatch,
        );
      } catch (e, stack) {
        final safeMsg = _sanitizeSectionError('长期记忆', e);
        AppLogger.e(
          safeMsg,
          error: StateError(safeMsg),
          stackTrace: stack,
          source: 'AssistantDataSyncService',
        );
        if (throwOnError) {
          throw StateError(safeMsg);
        }
        errors.add(safeMsg);
      }
    }

    if (notifyLocalChange) {
      final hasChatChanges = chatStats.sessionsAdded > 0 ||
          chatStats.sessionsUpdated > 0 ||
          chatStats.sessionsDeleted > 0 ||
          chatStats.messagesAdded > 0 ||
          chatStats.messagesUpdated > 0 ||
          chatStats.messagesDeleted > 0;
      if (hasChatChanges) {
        _onChatLocalDataChanged?.call();
      }
      final hasMemoryChanges = memoryStats.profilesAdded > 0 ||
          memoryStats.profilesUpdated > 0 ||
          memoryStats.profilesDeleted > 0 ||
          memoryStats.factsAdded > 0 ||
          memoryStats.factsUpdated > 0 ||
          memoryStats.factsDeleted > 0 ||
          memoryStats.slicesAdded > 0 ||
          memoryStats.slicesUpdated > 0 ||
          memoryStats.slicesDeleted > 0;
      if (hasMemoryChanges) {
        _onMemoryLocalDataChanged?.call();
      }
    }

    return AssistantSyncStats(
      sessionsAdded: chatStats.sessionsAdded,
      sessionsUpdated: chatStats.sessionsUpdated,
      sessionsDeleted: chatStats.sessionsDeleted,
      sessionsSkipped: chatStats.sessionsSkipped,
      messagesAdded: chatStats.messagesAdded,
      messagesUpdated: chatStats.messagesUpdated,
      messagesDeleted: chatStats.messagesDeleted,
      messagesSkipped: chatStats.messagesSkipped,
      profilesAdded: memoryStats.profilesAdded,
      profilesUpdated: memoryStats.profilesUpdated,
      profilesDeleted: memoryStats.profilesDeleted,
      factsAdded: memoryStats.factsAdded,
      factsUpdated: memoryStats.factsUpdated,
      factsDeleted: memoryStats.factsDeleted,
      slicesAdded: memoryStats.slicesAdded,
      slicesUpdated: memoryStats.slicesUpdated,
      slicesDeleted: memoryStats.slicesDeleted,
      memorySkippedCount: memoryStats.skippedCount,
      memorySkippedBecauseDisabled: memoryStats.skippedBecauseDisabled,
      errors: List<String>.unmodifiable(errors),
    );
  }

  /// 非破坏性前置结构预检：在执行任何覆盖恢复或解压媒体写入前校验笔记、`chat` 与 `agent_memory` 段容器结构。
  ///
  /// - 当 [requireNotesSection] 为 `true`（完整备份覆盖还原）时，强制要求载荷包含合法的 `notes` `Map`
  ///   （至少包含 `quotes` `List` 或 `categories` `List` 之一）或旧版扁平顶层 `quotes` / `categories` `List`；
  ///   若载荷显式携带了 `notes` 键，无论 [requireNotesSection] 取值如何均强校验其内部结构；
  /// - 兼容旧备份包（`chat` / `agent_memory` 缺省或为 `null` 时放行）；任一段容器结构非法时立即抛出 [FormatException]。
  static void validateRestorePayload(
    Map<String, dynamic> payload, {
    bool requireNotesSection = false,
  }) {
    if (requireNotesSection || payload.containsKey('notes')) {
      validateNotesRestorePayload(payload);
    }
    if (payload.containsKey('chat') && payload['chat'] != null) {
      ChatSessionService.validateChatSectionPayload(payload['chat']);
    }
    if (payload.containsKey('agent_memory') &&
        payload['agent_memory'] != null) {
      AgentMemoryService.validateMemorySectionPayload(payload['agent_memory']);
    }
  }

  /// 对齐 [DatabaseBackupService.validateBackupFile] 的笔记容器结构预检。
  ///
  /// 要求包含合法的顶层 `notes` `Map`（至少包含 `quotes` `List` 或 `categories` `List` 之一，允许空列表）
  /// 或旧版扁平顶层 `quotes` / `categories` `List`；对 `"notes": {}`、缺少笔记段或字段非列表立即抛出 [FormatException]。
  static void validateNotesRestorePayload(Map<String, dynamic> payload) {
    final Map<dynamic, dynamic> notesData;
    if (payload.containsKey('notes')) {
      final rawNotes = payload['notes'];
      if (rawNotes is! Map) {
        throw const FormatException('备份文件格式无效："notes" 必须是一个对象');
      }
      notesData = rawNotes;
    } else if (payload.containsKey('categories') ||
        payload.containsKey('quotes')) {
      notesData = payload;
    } else {
      throw const FormatException(
        '备份文件格式无效，缺少必要的笔记数据结构 (需要包含 "notes" 对象或 "categories"/"quotes" 列表)',
      );
    }

    if (notesData.containsKey('categories') &&
        notesData['categories'] is! List) {
      throw const FormatException('备份文件格式无效："categories" 必须是一个列表');
    }
    if (notesData.containsKey('quotes') && notesData['quotes'] is! List) {
      throw const FormatException('备份文件格式无效："quotes" 必须是一个列表');
    }
    if (notesData.containsKey('tombstones') &&
        notesData['tombstones'] != null &&
        notesData['tombstones'] is! List) {
      throw const FormatException('备份文件格式无效："tombstones" 必须是一个列表');
    }
    if (!notesData.containsKey('categories') &&
        !notesData.containsKey('quotes')) {
      throw const FormatException('备份文件格式无效：缺少 "categories" 或 "quotes" 数据');
    }
  }

  /// 覆盖恢复载荷中的 `chat` 与 `agent_memory` 段。
  ///
  /// 旧备份包不包含对应顶层键时，保持本地原有对话或记忆不动。
  /// 当本地启用隐藏笔记生物识别锁且未持有当次已认证签发的单次 [authToken] 时，
  /// 在预检与覆盖任何数据库前强制执行生物识别验证。
  /// 恢复前先一次性校验结构，防止 `chat` 已覆盖而 `agent_memory` 抛错导致半恢复损毁。
  Future<void> restoreSections(
    Map<String, dynamic> payload, {
    BiometricAuthToken? authToken,
  }) async {
    if (_settingsService.requireBiometricForHidden &&
        (authToken == null || !authToken.consume())) {
      final l10n = resolveAppLocalizations(_settingsService.localeCode);
      final authenticated = await BiometricService().authenticate(
        localizedReason: l10n.biometricAuthReason,
      );
      if (!authenticated) {
        throw BiometricAuthFailedError(l10n.biometricAuthFailed);
      }
    }

    validateRestorePayload(payload);

    if (payload.containsKey('chat') && payload['chat'] != null) {
      final rawChat = payload['chat'] as Map;
      final chatMap = rawChat is Map<String, dynamic>
          ? rawChat
          : rawChat.map((k, v) => MapEntry(k.toString(), v));
      await _chatSessionService.restoreChatSection(chatMap);
      _onChatLocalDataChanged?.call();
    }

    if (payload.containsKey('agent_memory') &&
        payload['agent_memory'] != null) {
      await _agentMemoryService.restoreMemorySection(payload['agent_memory']);
      _onMemoryLocalDataChanged?.call();
    }
  }

  Future<Map<(String, int), bool>> _checkDreamingBasisBatch(
    Set<(String, int)> pairs,
  ) async {
    if (pairs.isEmpty) {
      return const <(String, int), bool>{};
    }
    final validWatermarks = <String>{};
    for (final (watermark, noteCount) in pairs) {
      final trimmed = watermark.trim();
      if (noteCount >= 0 &&
          trimmed.isNotEmpty &&
          DateTime.tryParse(trimmed) != null) {
        validWatermarks.add(trimmed);
      }
    }
    final countsByWatermark = validWatermarks.isEmpty
        ? const <String, int>{}
        : await _databaseService.countActiveNotesUpToWatermarks(
            validWatermarks,
          );
    final result = <(String, int), bool>{};
    for (final pair in pairs) {
      final trimmed = pair.$1.trim();
      final noteCount = pair.$2;
      final actualCount = countsByWatermark[trimmed];
      result[pair] =
          noteCount >= 0 && actualCount != null && actualCount <= noteCount;
    }
    return result;
  }

  Future<bool> _isDreamingBasisCovered(
    String? basisWatermark,
    int? basisNoteCount,
  ) async {
    if (basisWatermark == null ||
        basisNoteCount == null ||
        basisNoteCount < 0) {
      return false;
    }
    final trimmed = basisWatermark.trim();
    if (trimmed.isEmpty || DateTime.tryParse(trimmed) == null) {
      return false;
    }
    final count = await _databaseService.countActiveNotesUpToWatermark(trimmed);
    return count <= basisNoteCount;
  }

  static String _sanitizeSectionError(String sectionLabel, Object error) {
    if (error is FormatException) {
      return '$sectionLabel同步数据格式无效';
    }
    return '$sectionLabel合并失败 (${error.runtimeType})';
  }
}
