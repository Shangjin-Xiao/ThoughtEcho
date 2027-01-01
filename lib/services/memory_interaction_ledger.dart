import 'dart:convert';
import 'dart:math';

import 'app_preferences_service.dart';

/// 首页回忆卡组与智能推送共享的互动事件类型。
enum MemoryInteractionKind {
  pushSent,
  pushOpen,
  pushDismiss,
  pushIgnore,
  homeImpression,
  homeOpen,
  homeFavorite,
  homeSkip,
  homeIgnore,
}

/// 单条笔记的最近互动记录（紧凑可序列化）。
class MemoryNoteEventRecord {
  final int epochMs;
  final MemoryInteractionKind kind;

  const MemoryNoteEventRecord({
    required this.epochMs,
    required this.kind,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        't': epochMs,
        'k': kind.index,
      };

  static MemoryNoteEventRecord? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final t = raw['t'];
    final k = raw['k'];
    if (t is! int || k is! int) return null;
    if (k < 0 || k >= MemoryInteractionKind.values.length) return null;
    return MemoryNoteEventRecord(
      epochMs: t,
      kind: MemoryInteractionKind.values[k],
    );
  }
}

/// 轻量 Beta 亲和度计数（严格纯端侧、仅统计用户真实交互）。
class MemoryBetaStat {
  final double alpha;
  final double beta;

  const MemoryBetaStat({required this.alpha, required this.beta});

  double get mean => (alpha + beta) <= 0 ? 0.5 : alpha / (alpha + beta);

  MemoryBetaStat updated({double pos = 0.0, double neg = 0.0}) {
    return MemoryBetaStat(
      alpha: alpha + pos,
      beta: beta + neg,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'a': double.parse(alpha.toStringAsFixed(3)),
        'b': double.parse(beta.toStringAsFixed(3)),
      };

  static MemoryBetaStat? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final a = raw['a'];
    final b = raw['b'];
    if (a is! num || b is! num) return null;
    return MemoryBetaStat(alpha: a.toDouble(), beta: b.toDouble());
  }
}

/// 不可变、可跨 Isolate (`compute()`) 传递的跨端互动账本只读快照。
class MemoryLedgerSnapshot {
  static const String untaggedKey = '__untagged__';

  final Map<String, MemoryNoteEventRecord> lastPushNoteEvents;
  final Map<String, MemoryNoteEventRecord> lastHomeNoteEvents;
  final Map<String, int> everSurfacedEpochMs;
  final Map<String, int> tagLastPushEpochMs;
  final Map<String, int> tagLastHomeEpochMs;
  final Map<String, int> typeLastPushEpochMs;
  final Set<String> lastPushTags;
  final String? lastPushType;
  final Map<String, MemoryBetaStat> tagAffinityStats;
  final Map<String, MemoryBetaStat> typeAffinityStats;
  final String? todayDateKey;
  final int todayPushCount;
  final bool todayHadPushOpen;

  const MemoryLedgerSnapshot({
    this.lastPushNoteEvents = const <String, MemoryNoteEventRecord>{},
    this.lastHomeNoteEvents = const <String, MemoryNoteEventRecord>{},
    this.everSurfacedEpochMs = const <String, int>{},
    this.tagLastPushEpochMs = const <String, int>{},
    this.tagLastHomeEpochMs = const <String, int>{},
    this.typeLastPushEpochMs = const <String, int>{},
    this.lastPushTags = const <String>{},
    this.lastPushType,
    this.tagAffinityStats = const <String, MemoryBetaStat>{},
    this.typeAffinityStats = const <String, MemoryBetaStat>{},
    this.todayDateKey,
    this.todayPushCount = 0,
    this.todayHadPushOpen = false,
  });

  static const MemoryLedgerSnapshot empty = MemoryLedgerSnapshot();

  bool get isEmpty =>
      lastPushNoteEvents.isEmpty &&
      lastHomeNoteEvents.isEmpty &&
      everSurfacedEpochMs.isEmpty &&
      tagAffinityStats.isEmpty &&
      typeAffinityStats.isEmpty;

  double tagAffinityScore(List<String> tagIds) {
    if (tagIds.isEmpty) {
      final stat = tagAffinityStats[untaggedKey];
      if (stat == null) return 1.2 / (1.2 + 1.8);
      return stat.mean;
    }
    var sum = 0.0;
    for (final tag in tagIds) {
      final stat = tagAffinityStats[tag];
      sum += stat == null ? 0.5 : stat.mean;
    }
    return sum / tagIds.length;
  }

  double contentTypeScore(
    String contentType, {
    Map<String, double>? externalScores,
  }) {
    final external = externalScores?[contentType];
    final local = typeAffinityStats[contentType];
    if (external != null && local != null) {
      return (external * 0.65 + local.mean * 0.35).clamp(0.0, 1.0);
    }
    if (external != null) {
      return external.clamp(0.0, 1.0);
    }
    if (local != null) {
      return local.mean.clamp(0.0, 1.0);
    }
    return 0.5;
  }
}

/// 跨端（首页回忆卡组 + 智能推送）统一轻量互动冷却与偏好账本。
///
/// 存储于 [AppPreferencesService] 单一紧凑 JSON 键下，零数据库迁移；
/// 严格执行 RingBuffer 上限（默认 `<= 300` 条笔记事件）与过期裁剪。
class MemoryInteractionLedger {
  static const String storageKey = 'memory_interaction_ledger_v1';
  static const int maxNoteEvents = 300;
  static const int maxTagEntries = 120;
  static const int retentionDays = 120;

  final AppPreferencesService? _storage;
  final DateTime Function() _nowProvider;

  final Map<String, MemoryNoteEventRecord> _lastPushNoteEvents =
      <String, MemoryNoteEventRecord>{};
  final Map<String, MemoryNoteEventRecord> _lastHomeNoteEvents =
      <String, MemoryNoteEventRecord>{};
  final Map<String, int> _everSurfacedEpochMs = <String, int>{};
  final Map<String, int> _tagLastPushEpochMs = <String, int>{};
  final Map<String, int> _tagLastHomeEpochMs = <String, int>{};
  final Map<String, int> _typeLastPushEpochMs = <String, int>{};
  Set<String> _lastPushTags = <String>{};
  String? _lastPushType;
  int _lastPushEpochMs = 0;
  final Map<String, MemoryBetaStat> _tagAffinityStats =
      <String, MemoryBetaStat>{};
  final Map<String, MemoryBetaStat> _typeAffinityStats =
      <String, MemoryBetaStat>{};
  final Map<String, int> _recordedDeliveryTokens = <String, int>{};
  String? _todayDateKey;
  int _todayPushCount = 0;
  bool _todayHadPushOpen = false;
  bool _loaded = false;
  Future<void> _writeChain = Future<void>.value();

  MemoryInteractionLedger({
    AppPreferencesService? storage,
    DateTime Function()? nowProvider,
  })  : _storage = storage,
        _nowProvider = nowProvider ?? DateTime.now;

  /// 纯内存模式构造（适用于单元测试或无持久化场景）。
  MemoryInteractionLedger.inMemory({
    DateTime Function()? nowProvider,
  })  : _storage = null,
        _nowProvider = nowProvider ?? DateTime.now,
        _loaded = true;

  /// 同步加载已持久化的账本快照（SharedPreferences 内存热缓存 0ns 读取）。
  void ensureLoaded() {
    if (_loaded) return;
    _loaded = true;
    final storage = _storage;
    if (storage == null) return;
    try {
      final raw = storage.getString(storageKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      _loadFromJsonMap(decoded);
    } catch (_) {
      // 损坏的旧快照安全降级为空账本，不影响推荐主链路。
    }
  }

  /// 强制从共享存储重新加载（跨 Isolate 同步场景），并与写队列串行化。
  Future<void> reloadFromStorage() {
    final storage = _storage;
    if (storage == null) return Future<void>.value();
    return _enqueueWrite(() async {
      try {
        await storage.reload();
      } catch (_) {}
      _clearInMemory();
      _loaded = false;
      ensureLoaded();
    });
  }

  /// 导出不可变快照供 [MemoryRecommendationEngine]（或 `compute()` Isolate）使用。
  MemoryLedgerSnapshot snapshot() {
    ensureLoaded();
    return MemoryLedgerSnapshot(
      lastPushNoteEvents:
          Map<String, MemoryNoteEventRecord>.unmodifiable(_lastPushNoteEvents),
      lastHomeNoteEvents:
          Map<String, MemoryNoteEventRecord>.unmodifiable(_lastHomeNoteEvents),
      everSurfacedEpochMs: Map<String, int>.unmodifiable(_everSurfacedEpochMs),
      tagLastPushEpochMs: Map<String, int>.unmodifiable(_tagLastPushEpochMs),
      tagLastHomeEpochMs: Map<String, int>.unmodifiable(_tagLastHomeEpochMs),
      typeLastPushEpochMs: Map<String, int>.unmodifiable(_typeLastPushEpochMs),
      lastPushTags: Set<String>.unmodifiable(_lastPushTags),
      lastPushType: _lastPushType,
      tagAffinityStats:
          Map<String, MemoryBetaStat>.unmodifiable(_tagAffinityStats),
      typeAffinityStats:
          Map<String, MemoryBetaStat>.unmodifiable(_typeAffinityStats),
      todayDateKey: _todayDateKey,
      todayPushCount: _todayPushCount,
      todayHadPushOpen: _todayHadPushOpen,
    );
  }

  /// 记录智能推送发送。
  ///
  /// 传入 [deliveryToken]（如 `notificationId:epochMs`）可保证重复记账幂等，
  /// 且迟到的发送记账不会覆盖已记录的 `pushOpen` 或当日打开状态。
  Future<void> recordPushSent({
    required String noteId,
    required String contentType,
    List<String> tagIds = const <String>[],
    DateTime? at,
    String? deliveryToken,
  }) {
    return _enqueueWrite(() async {
      await _reloadAndMergeBeforeWrite();
      final now = at ?? _nowProvider();
      final ms = now.millisecondsSinceEpoch;
      final token = deliveryToken?.trim();
      if (token != null && token.isNotEmpty) {
        if (_recordedDeliveryTokens.containsKey(token)) {
          return;
        }
        _recordedDeliveryTokens[token] = ms;
      }

      final dayKey = _formatDateKey(now);
      if (_todayDateKey == null || _todayDateKey!.compareTo(dayKey) < 0) {
        _todayDateKey = dayKey;
        _todayPushCount = 0;
        _todayHadPushOpen = false;
      }
      if (_todayDateKey == dayKey) {
        _todayPushCount++;
      }
      final isNewerOrSamePush = ms >= _lastPushEpochMs;
      if (isNewerOrSamePush) {
        _lastPushEpochMs = ms;
        _lastPushType = contentType;
        _lastPushTags = tagIds.where((t) => t.isNotEmpty).toSet();
      }
      final prevTypeMs = _typeLastPushEpochMs[contentType];
      if (prevTypeMs == null || ms > prevTypeMs) {
        _typeLastPushEpochMs[contentType] = ms;
      }
      if (noteId.isNotEmpty) {
        final existing = _lastPushNoteEvents[noteId];
        final shouldPreserveExistingOutcome = existing != null &&
            existing.kind != MemoryInteractionKind.pushSent &&
            existing.epochMs >= ms;
        if (!shouldPreserveExistingOutcome &&
            (existing == null || ms >= existing.epochMs)) {
          _lastPushNoteEvents[noteId] = MemoryNoteEventRecord(
            epochMs: ms,
            kind: MemoryInteractionKind.pushSent,
          );
        }
        final prevSurfaced = _everSurfacedEpochMs[noteId];
        if (prevSurfaced == null || ms > prevSurfaced) {
          _everSurfacedEpochMs[noteId] = ms;
        }
      }
      for (final tag in tagIds) {
        if (tag.isNotEmpty) {
          final prevTagMs = _tagLastPushEpochMs[tag];
          if (prevTagMs == null || ms > prevTagMs) {
            _tagLastPushEpochMs[tag] = ms;
          }
        }
      }
      _prune(now);
      await _persist();
    });
  }

  /// 记录智能推送交互结果（打开 / 划掉 / 忽略）。
  Future<void> recordPushOutcome({
    String? noteId,
    required String contentType,
    required MemoryInteractionKind outcome,
    List<String> tagIds = const <String>[],
    DateTime? at,
  }) {
    return _enqueueWrite(() async {
      await _reloadAndMergeBeforeWrite();
      final now = at ?? _nowProvider();
      final ms = now.millisecondsSinceEpoch;
      final dayKey = _formatDateKey(now);

      if (noteId != null && noteId.isNotEmpty) {
        final existing = _lastPushNoteEvents[noteId];
        if (existing == null || ms >= existing.epochMs) {
          _lastPushNoteEvents[noteId] = MemoryNoteEventRecord(
            epochMs: ms,
            kind: outcome,
          );
        }
        final prevSurfaced = _everSurfacedEpochMs[noteId];
        if (prevSurfaced == null || ms > prevSurfaced) {
          _everSurfacedEpochMs[noteId] = ms;
        }
      }

      switch (outcome) {
        case MemoryInteractionKind.pushOpen:
          if (_todayDateKey == null || _todayDateKey!.compareTo(dayKey) < 0) {
            _todayDateKey = dayKey;
            _todayPushCount = 0;
            _todayHadPushOpen = true;
          } else if (_todayDateKey == dayKey) {
            _todayHadPushOpen = true;
          }
          _updateTagAffinity(tagIds, pos: 1.2, neg: 0.0);
          _updateTypeAffinity(contentType, pos: 1.0, neg: 0.0);
          break;
        case MemoryInteractionKind.pushDismiss:
          _updateTagAffinity(tagIds, pos: 0.0, neg: 1.4);
          _updateTypeAffinity(contentType, pos: 0.0, neg: 1.0);
          break;
        case MemoryInteractionKind.pushIgnore:
          _updateTagAffinity(tagIds, pos: 0.0, neg: 0.45);
          _updateTypeAffinity(contentType, pos: 0.0, neg: 0.6);
          break;
        default:
          break;
      }

      _prune(now);
      await _persist();
    });
  }

  /// 记录首页回忆卡交互（曝光 / 打开全文 / 珍藏 / 换一条跳过 / 忽略）。
  Future<void> recordHomeInteraction({
    required String noteId,
    required String reasonKey,
    required MemoryInteractionKind kind,
    List<String> tagIds = const <String>[],
    DateTime? at,
  }) {
    if (noteId.isEmpty) return Future<void>.value();
    return _enqueueWrite(() async {
      await _reloadAndMergeBeforeWrite();
      final now = at ?? _nowProvider();
      final ms = now.millisecondsSinceEpoch;

      final existing = _lastHomeNoteEvents[noteId];
      if (existing == null || ms >= existing.epochMs) {
        _lastHomeNoteEvents[noteId] = MemoryNoteEventRecord(
          epochMs: ms,
          kind: kind,
        );
      }
      final prevSurfaced = _everSurfacedEpochMs[noteId];
      if (prevSurfaced == null || ms > prevSurfaced) {
        _everSurfacedEpochMs[noteId] = ms;
      }
      for (final tag in tagIds) {
        if (tag.isNotEmpty) {
          final prevTagMs = _tagLastHomeEpochMs[tag];
          if (prevTagMs == null || ms > prevTagMs) {
            _tagLastHomeEpochMs[tag] = ms;
          }
        }
      }

      switch (kind) {
        case MemoryInteractionKind.homeFavorite:
          _updateTagAffinity(tagIds, pos: 1.3, neg: 0.0);
          _updateTypeAffinity(reasonKey, pos: 0.35, neg: 0.0);
          break;
        case MemoryInteractionKind.homeOpen:
          _updateTagAffinity(tagIds, pos: 0.8, neg: 0.0);
          _updateTypeAffinity(reasonKey, pos: 0.25, neg: 0.0);
          break;
        case MemoryInteractionKind.homeSkip:
          _updateTagAffinity(tagIds, pos: 0.0, neg: 0.60);
          _updateTypeAffinity(reasonKey, pos: 0.0, neg: 0.15);
          break;
        case MemoryInteractionKind.homeIgnore:
          _updateTagAffinity(tagIds, pos: 0.0, neg: 0.18);
          break;
        case MemoryInteractionKind.homeImpression:
        default:
          break;
      }

      _prune(now);
      await _persist();
    });
  }

  Future<void> _enqueueWrite(Future<void> Function() action) {
    final next = _writeChain.then((_) => action());
    _writeChain = next.catchError((Object _, StackTrace __) {});
    return next;
  }

  Future<void> _reloadAndMergeBeforeWrite() async {
    ensureLoaded();
    final storage = _storage;
    if (storage == null) return;
    try {
      await storage.reload();
    } catch (_) {}
    try {
      final raw = storage.getString(storageKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      _mergeFromJsonMap(decoded);
    } catch (_) {}
  }

  void _mergeFromJsonMap(Map<dynamic, dynamic> map) {
    void mergeNoteEvents(
      Map<String, MemoryNoteEventRecord> target,
      Object? rawMap,
    ) {
      if (rawMap is! Map) return;
      rawMap.forEach((key, value) {
        final rec = MemoryNoteEventRecord.fromJson(value);
        if (key is! String || key.isEmpty || rec == null) return;
        final existing = target[key];
        if (existing == null ||
            rec.epochMs > existing.epochMs ||
            (rec.epochMs == existing.epochMs &&
                existing.kind == MemoryInteractionKind.pushSent &&
                rec.kind != MemoryInteractionKind.pushSent)) {
          target[key] = rec;
        }
      });
    }

    void mergeIntMax(Map<String, int> target, Object? rawMap) {
      if (rawMap is! Map) return;
      rawMap.forEach((key, value) {
        if (key is! String || key.isEmpty || value is! int) return;
        final existing = target[key];
        if (existing == null || value > existing) {
          target[key] = value;
        }
      });
    }

    void mergeBetaStats(Map<String, MemoryBetaStat> target, Object? rawMap) {
      if (rawMap is! Map) return;
      rawMap.forEach((key, value) {
        final stat = MemoryBetaStat.fromJson(value);
        if (key is! String || key.isEmpty || stat == null) return;
        final existing = target[key];
        if (existing == null ||
            (stat.alpha + stat.beta) > (existing.alpha + existing.beta)) {
          target[key] = stat;
        }
      });
    }

    mergeNoteEvents(_lastPushNoteEvents, map['pn']);
    mergeNoteEvents(_lastHomeNoteEvents, map['hn']);
    mergeIntMax(_everSurfacedEpochMs, map['es']);
    mergeIntMax(_tagLastPushEpochMs, map['tp']);
    mergeIntMax(_tagLastHomeEpochMs, map['th']);
    mergeIntMax(_typeLastPushEpochMs, map['ty']);
    mergeIntMax(_recordedDeliveryTokens, map['dt']);
    mergeBetaStats(_tagAffinityStats, map['ta']);
    mergeBetaStats(_typeAffinityStats, map['ca']);

    final remoteLastPushMs = map['lpm'] is int ? max(0, map['lpm'] as int) : 0;
    final lpt = map['lpt'];
    final lpr = map['lpr'];
    if (remoteLastPushMs > _lastPushEpochMs) {
      _lastPushEpochMs = remoteLastPushMs;
      _lastPushTags = lpt is List
          ? lpt.whereType<String>().where((s) => s.isNotEmpty).toSet()
          : <String>{};
      _lastPushType = (lpr is String && lpr.isNotEmpty) ? lpr : null;
    } else if (remoteLastPushMs == 0 && _lastPushEpochMs == 0) {
      if (lpt is List && _lastPushTags.isEmpty) {
        _lastPushTags =
            lpt.whereType<String>().where((s) => s.isNotEmpty).toSet();
      }
      if (lpr is String && lpr.isNotEmpty && _lastPushType == null) {
        _lastPushType = lpr;
      }
    }

    final remoteDay = map['td'];
    final remoteCount = map['tc'] is int ? max(0, map['tc'] as int) : 0;
    final remoteHadOpen = map['to'] is bool ? map['to'] as bool : false;
    if (remoteDay is String && remoteDay.isNotEmpty) {
      if (_todayDateKey == null || _todayDateKey!.compareTo(remoteDay) < 0) {
        _todayDateKey = remoteDay;
        _todayPushCount = remoteCount;
        _todayHadPushOpen = remoteHadOpen;
      } else if (_todayDateKey == remoteDay) {
        _todayPushCount = max(_todayPushCount, remoteCount);
        _todayHadPushOpen = _todayHadPushOpen || remoteHadOpen;
      }
    }
  }

  /// 导出当前紧凑 JSON 字符串（供测试与诊断校验）。
  String encodeToJson() {
    ensureLoaded();
    return jsonEncode(<String, dynamic>{
      'v': 1,
      'pn': _lastPushNoteEvents.map((k, v) => MapEntry(k, v.toJson())),
      'hn': _lastHomeNoteEvents.map((k, v) => MapEntry(k, v.toJson())),
      'es': _everSurfacedEpochMs,
      'tp': _tagLastPushEpochMs,
      'th': _tagLastHomeEpochMs,
      'ty': _typeLastPushEpochMs,
      'lpt': _lastPushTags.toList(growable: false),
      'lpr': _lastPushType,
      'lpm': _lastPushEpochMs,
      'ta': _tagAffinityStats.map((k, v) => MapEntry(k, v.toJson())),
      'ca': _typeAffinityStats.map((k, v) => MapEntry(k, v.toJson())),
      'dt': _recordedDeliveryTokens,
      'td': _todayDateKey,
      'tc': _todayPushCount,
      'to': _todayHadPushOpen,
    });
  }

  void _updateTagAffinity(
    List<String> tagIds, {
    required double pos,
    required double neg,
  }) {
    final validTags = tagIds.where((t) => t.isNotEmpty).toList(growable: false);
    if (validTags.isEmpty) {
      final prev = _tagAffinityStats[MemoryLedgerSnapshot.untaggedKey] ??
          const MemoryBetaStat(alpha: 1.2, beta: 1.8);
      _tagAffinityStats[MemoryLedgerSnapshot.untaggedKey] =
          prev.updated(pos: pos, neg: neg);
      return;
    }
    final weight = 1.0 / validTags.length;
    for (final tag in validTags) {
      final prev =
          _tagAffinityStats[tag] ?? const MemoryBetaStat(alpha: 1.2, beta: 1.2);
      _tagAffinityStats[tag] =
          prev.updated(pos: pos * weight, neg: neg * weight);
    }
  }

  void _updateTypeAffinity(
    String contentType, {
    required double pos,
    required double neg,
  }) {
    if (contentType.isEmpty) return;
    final prev = _typeAffinityStats[contentType] ??
        const MemoryBetaStat(alpha: 1.0, beta: 1.0);
    _typeAffinityStats[contentType] = prev.updated(pos: pos, neg: neg);
  }

  void _prune(DateTime now) {
    final cutoffMs = now
        .subtract(const Duration(days: retentionDays))
        .millisecondsSinceEpoch;
    _lastPushNoteEvents.removeWhere((_, rec) => rec.epochMs < cutoffMs);
    _lastHomeNoteEvents.removeWhere((_, rec) => rec.epochMs < cutoffMs);
    _everSurfacedEpochMs.removeWhere((_, ms) => ms < cutoffMs);
    _tagLastPushEpochMs.removeWhere((_, ms) => ms < cutoffMs);
    _tagLastHomeEpochMs.removeWhere((_, ms) => ms < cutoffMs);
    _typeLastPushEpochMs.removeWhere((_, ms) => ms < cutoffMs);
    _recordedDeliveryTokens.removeWhere((_, ms) => ms < cutoffMs);

    _trimNoteEventMap(_lastPushNoteEvents, maxNoteEvents);
    _trimNoteEventMap(_lastHomeNoteEvents, maxNoteEvents);
    _trimIntMap(_everSurfacedEpochMs, maxNoteEvents);
    _trimIntMap(_recordedDeliveryTokens, maxNoteEvents);
    _trimIntMap(_tagLastPushEpochMs, maxTagEntries);
    _trimIntMap(_tagLastHomeEpochMs, maxTagEntries);

    if (_tagAffinityStats.length > maxTagEntries) {
      final entries = _tagAffinityStats.entries.toList()
        ..sort(
          (a, b) => (b.value.alpha + b.value.beta)
              .compareTo(a.value.alpha + a.value.beta),
        );
      _tagAffinityStats
        ..clear()
        ..addEntries(entries.take(maxTagEntries));
    }
  }

  static void _trimNoteEventMap(
    Map<String, MemoryNoteEventRecord> map,
    int maxEntries,
  ) {
    if (map.length <= maxEntries) return;
    final sorted = map.entries.toList()
      ..sort((a, b) => b.value.epochMs.compareTo(a.value.epochMs));
    map
      ..clear()
      ..addEntries(sorted.take(maxEntries));
  }

  static void _trimIntMap(Map<String, int> map, int maxEntries) {
    if (map.length <= maxEntries) return;
    final sorted = map.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    map
      ..clear()
      ..addEntries(sorted.take(maxEntries));
  }

  void _clearInMemory() {
    _lastPushNoteEvents.clear();
    _lastHomeNoteEvents.clear();
    _everSurfacedEpochMs.clear();
    _tagLastPushEpochMs.clear();
    _tagLastHomeEpochMs.clear();
    _typeLastPushEpochMs.clear();
    _lastPushTags = <String>{};
    _lastPushType = null;
    _lastPushEpochMs = 0;
    _tagAffinityStats.clear();
    _typeAffinityStats.clear();
    _recordedDeliveryTokens.clear();
    _todayDateKey = null;
    _todayPushCount = 0;
    _todayHadPushOpen = false;
  }

  void _loadFromJsonMap(Map<dynamic, dynamic> map) {
    final pn = map['pn'];
    if (pn is Map) {
      pn.forEach((key, value) {
        final rec = MemoryNoteEventRecord.fromJson(value);
        if (key is String && key.isNotEmpty && rec != null) {
          _lastPushNoteEvents[key] = rec;
        }
      });
    }
    final hn = map['hn'];
    if (hn is Map) {
      hn.forEach((key, value) {
        final rec = MemoryNoteEventRecord.fromJson(value);
        if (key is String && key.isNotEmpty && rec != null) {
          _lastHomeNoteEvents[key] = rec;
        }
      });
    }
    final es = map['es'];
    if (es is Map) {
      es.forEach((key, value) {
        if (key is String && key.isNotEmpty && value is int) {
          _everSurfacedEpochMs[key] = value;
        }
      });
    }
    final tp = map['tp'];
    if (tp is Map) {
      tp.forEach((key, value) {
        if (key is String && key.isNotEmpty && value is int) {
          _tagLastPushEpochMs[key] = value;
        }
      });
    }
    final th = map['th'];
    if (th is Map) {
      th.forEach((key, value) {
        if (key is String && key.isNotEmpty && value is int) {
          _tagLastHomeEpochMs[key] = value;
        }
      });
    }
    final ty = map['ty'];
    if (ty is Map) {
      ty.forEach((key, value) {
        if (key is String && key.isNotEmpty && value is int) {
          _typeLastPushEpochMs[key] = value;
        }
      });
    }
    final lpt = map['lpt'];
    if (lpt is List) {
      _lastPushTags =
          lpt.whereType<String>().where((s) => s.isNotEmpty).toSet();
    }
    final lpr = map['lpr'];
    if (lpr is String && lpr.isNotEmpty) {
      _lastPushType = lpr;
    }
    final lpm = map['lpm'];
    if (lpm is int) {
      _lastPushEpochMs = max(0, lpm);
    }
    final ta = map['ta'];
    if (ta is Map) {
      ta.forEach((key, value) {
        final stat = MemoryBetaStat.fromJson(value);
        if (key is String && key.isNotEmpty && stat != null) {
          _tagAffinityStats[key] = stat;
        }
      });
    }
    final ca = map['ca'];
    if (ca is Map) {
      ca.forEach((key, value) {
        final stat = MemoryBetaStat.fromJson(value);
        if (key is String && key.isNotEmpty && stat != null) {
          _typeAffinityStats[key] = stat;
        }
      });
    }
    final dt = map['dt'];
    if (dt is Map) {
      dt.forEach((key, value) {
        if (key is String && key.isNotEmpty && value is int) {
          _recordedDeliveryTokens[key] = value;
        }
      });
    }
    final td = map['td'];
    if (td is String && td.isNotEmpty) {
      _todayDateKey = td;
    }
    final tc = map['tc'];
    if (tc is int) {
      _todayPushCount = max(0, tc);
    }
    final to = map['to'];
    if (to is bool) {
      _todayHadPushOpen = to;
    }
  }

  Future<void> _persist() async {
    final storage = _storage;
    if (storage == null) return;
    try {
      await storage.setString(storageKey, encodeToJson());
    } catch (_) {
      // 忽略轻量缓存持久化失败，不阻断主流程。
    }
  }

  static String _formatDateKey(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }
}
