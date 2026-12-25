import 'quote_model.dart';

/// 首页顶部可滑动卡片槽位标识。
///
/// 扩展说明（面向后续新增首页卡片类型）：
/// 若需接入新的卡片槽位，仅需在此枚举追加成员，并在
/// `HomeCardDeckController` 的槽位描述组装逻辑及卡片容器构建器中补齐对应映射，
/// 无需改动现有槽位优先级排序与循环翻页机制。
enum HomeCardSlotId {
  memory,
  dailyQuote,
}

/// 首页往日回忆卡片的命中原因。
enum HomeMemoryReason {
  yearAgoToday,
  monthAgoToday,
  weekAgoToday,
  sameLocation,
  sameWeather,
  sameTimeOfDay,
  randomMemory,
  notificationPush,
}

/// 首页卡片槽位描述符，承载排序优先级与临时覆盖标记。
class HomeCardSlotDescriptor {
  /// 每日一言卡片的基线优先级。
  static const int dailyQuoteBaselinePriority = 64;

  /// 回忆卡片晋升到首页首张卡片（超越每日一言）的优先级阈值。
  static const int memoryPromotionThreshold = 65;

  final HomeCardSlotId id;
  final int priority;

  /// 当用户关闭了回忆卡片开关、但点击智能推送通知直达某条回忆时，
  /// 仅本次临时展示回忆槽位，不修改持久化设置。
  final bool isTemporaryOverride;

  const HomeCardSlotDescriptor({
    required this.id,
    required this.priority,
    this.isTemporaryOverride = false,
  });

  HomeCardSlotDescriptor copyWith({
    HomeCardSlotId? id,
    int? priority,
    bool? isTemporaryOverride,
  }) {
    return HomeCardSlotDescriptor(
      id: id ?? this.id,
      priority: priority ?? this.priority,
      isTemporaryOverride: isTemporaryOverride ?? this.isTemporaryOverride,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is HomeCardSlotDescriptor &&
        other.id == id &&
        other.priority == priority &&
        other.isTemporaryOverride == isTemporaryOverride;
  }

  @override
  int get hashCode => Object.hash(id, priority, isTemporaryOverride);

  @override
  String toString() {
    return 'HomeCardSlotDescriptor(id: $id, priority: $priority, '
        'isTemporaryOverride: $isTemporaryOverride)';
  }
}

/// 首页往日回忆候选条目。
class HomeMemoryCandidate {
  final Quote quote;
  final HomeMemoryReason reason;
  final int basePriority;
  final double score;
  final int? yearsAgo;
  final String? locationLabel;

  const HomeMemoryCandidate({
    required this.quote,
    required this.reason,
    required this.basePriority,
    required this.score,
    this.yearsAgo,
    this.locationLabel,
  });

  /// 是否达到晋升门槛（超越每日一言，展示在首页第 0 位）。
  bool get beatsDailyQuote =>
      basePriority >= HomeCardSlotDescriptor.memoryPromotionThreshold ||
      reason == HomeMemoryReason.notificationPush;

  HomeMemoryCandidate copyWith({
    Quote? quote,
    HomeMemoryReason? reason,
    int? basePriority,
    double? score,
    int? yearsAgo,
    String? locationLabel,
  }) {
    return HomeMemoryCandidate(
      quote: quote ?? this.quote,
      reason: reason ?? this.reason,
      basePriority: basePriority ?? this.basePriority,
      score: score ?? this.score,
      yearsAgo: yearsAgo ?? this.yearsAgo,
      locationLabel: locationLabel ?? this.locationLabel,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is HomeMemoryCandidate &&
        other.quote.hasSameContentAs(quote) &&
        other.reason == reason &&
        other.basePriority == basePriority &&
        other.score == score &&
        other.yearsAgo == yearsAgo &&
        other.locationLabel == locationLabel;
  }

  @override
  int get hashCode => Object.hash(
        quote.id,
        quote.favoriteCount,
        quote.lastModified,
        reason,
        basePriority,
        score,
        yearsAgo,
        locationLabel,
      );

  @override
  String toString() {
    // 遵循隐私脱敏规则，仅输出笔记 ID 与元状态，不打印笔记正文或具体地点。
    return 'HomeMemoryCandidate(quoteId: ${quote.id}, reason: $reason, '
        'basePriority: $basePriority, score: $score, yearsAgo: $yearsAgo, '
        'hasLocationLabel: ${locationLabel != null})';
  }
}

/// 异步定位解析完成后发现的高优「故地重游」非抢占式提示载荷。
class HomeMemoryLocationCue {
  final HomeMemoryCandidate candidate;
  final String? placeLabel;

  const HomeMemoryLocationCue({
    required this.candidate,
    this.placeLabel,
  });

  HomeMemoryLocationCue copyWith({
    HomeMemoryCandidate? candidate,
    String? placeLabel,
  }) {
    return HomeMemoryLocationCue(
      candidate: candidate ?? this.candidate,
      placeLabel: placeLabel ?? this.placeLabel,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is HomeMemoryLocationCue &&
        other.candidate == candidate &&
        other.placeLabel == placeLabel;
  }

  @override
  int get hashCode => Object.hash(candidate, placeLabel);

  @override
  String toString() {
    return 'HomeMemoryLocationCue(quoteId: ${candidate.quote.id}, '
        'hasPlaceLabel: ${placeLabel != null})';
  }
}
