import 'package:meta/meta.dart';

/// AI 对话记录与 Thoughter 长期记忆的 LWW 合并统计（不可变）
@immutable
class AssistantSyncStats {
  const AssistantSyncStats({
    this.sessionsAdded = 0,
    this.sessionsUpdated = 0,
    this.sessionsDeleted = 0,
    this.sessionsSkipped = 0,
    this.messagesAdded = 0,
    this.messagesUpdated = 0,
    this.messagesDeleted = 0,
    this.messagesSkipped = 0,
    this.profilesAdded = 0,
    this.profilesUpdated = 0,
    this.profilesDeleted = 0,
    this.factsAdded = 0,
    this.factsUpdated = 0,
    this.factsDeleted = 0,
    this.slicesAdded = 0,
    this.slicesUpdated = 0,
    this.slicesDeleted = 0,
    this.memorySkippedCount = 0,
    this.memorySkippedBecauseDisabled = false,
    this.errors = const <String>[],
  });

  final int sessionsAdded;
  final int sessionsUpdated;
  final int sessionsDeleted;
  final int sessionsSkipped;
  final int messagesAdded;
  final int messagesUpdated;
  final int messagesDeleted;
  final int messagesSkipped;

  final int profilesAdded;
  final int profilesUpdated;
  final int profilesDeleted;
  final int factsAdded;
  final int factsUpdated;
  final int factsDeleted;
  final int slicesAdded;
  final int slicesUpdated;
  final int slicesDeleted;
  final int memorySkippedCount;
  final bool memorySkippedBecauseDisabled;

  final List<String> errors;

  int get chatAdded => sessionsAdded + messagesAdded;
  int get chatUpdated => sessionsUpdated + messagesUpdated;
  int get chatDeleted => sessionsDeleted + messagesDeleted;
  int get chatSkipped => sessionsSkipped + messagesSkipped;
  bool get hasChatChanges =>
      chatAdded > 0 || chatUpdated > 0 || chatDeleted > 0;

  int get memoryAdded => profilesAdded + factsAdded + slicesAdded;
  int get memoryUpdated => profilesUpdated + factsUpdated + slicesUpdated;
  int get memoryDeleted => profilesDeleted + factsDeleted + slicesDeleted;
  bool get hasMemoryChanges =>
      memoryAdded > 0 || memoryUpdated > 0 || memoryDeleted > 0;

  bool get hasChanges => hasChatChanges || hasMemoryChanges;
  bool get hasErrors => errors.isNotEmpty;

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'sessionsAdded': sessionsAdded,
      'sessionsUpdated': sessionsUpdated,
      'sessionsDeleted': sessionsDeleted,
      'sessionsSkipped': sessionsSkipped,
      'messagesAdded': messagesAdded,
      'messagesUpdated': messagesUpdated,
      'messagesDeleted': messagesDeleted,
      'messagesSkipped': messagesSkipped,
      'profilesAdded': profilesAdded,
      'profilesUpdated': profilesUpdated,
      'profilesDeleted': profilesDeleted,
      'factsAdded': factsAdded,
      'factsUpdated': factsUpdated,
      'factsDeleted': factsDeleted,
      'slicesAdded': slicesAdded,
      'slicesUpdated': slicesUpdated,
      'slicesDeleted': slicesDeleted,
      'memorySkippedCount': memorySkippedCount,
      'memorySkippedBecauseDisabled': memorySkippedBecauseDisabled,
      'errors': errors,
    };
  }
}

/// 合并报告 - LWW 同步结果统计（扩展版）
///
/// 新增字段：
/// - insertedQuotes / updatedQuotes / deletedQuotes 区分新增、更新与删除
/// - insertedCategories / updatedCategories 区分类别新增与更新
/// - sameTimestampDiffQuotes 统计时间戳相同但内容不同（冲突保留本地）的条目
///
/// 兼容性：保留 appliedQuotes/appliedCategories 语义（= inserted + updated），
/// 旧代码仍可使用 addAppliedQuote/addAppliedCategory（标记为 @deprecated）。
class MergeReport {
  // 旧统计（兼容）: 应用的笔记与分类（新增 + 更新）
  @Deprecated('Use insertedQuotes and updatedQuotes instead')
  final int appliedQuotes;
  @Deprecated('Use insertedCategories and updatedCategories instead')
  final int appliedCategories;

  // 新增：细分统计
  final int insertedQuotes; // 新增的笔记
  final int updatedQuotes; // 覆盖/更新的笔记
  final int deletedQuotes; // 被删除的笔记（不含 tombstone 触发）
  final int deletedByTombstoneQuotes; // 因导入 tombstone 触发删除的笔记
  final int skippedQuotes; // 因本地较新而跳过的笔记
  final int sameTimestampDiffQuotes; // 时间戳相同但内容不同，被认定冲突且保留本地

  final int insertedCategories; // 新增的分类
  final int updatedCategories; // 更新的分类
  final int skippedCategories; // 跳过的分类

  /// 被清洗掉的字段值个数：外来数据里超出本应用词汇表的值（例如
  /// `sentiment: "thoughtful"`），入库前已归为空。
  ///
  /// 单独统计而不是并进 [errors]，是因为它既不是错误也不该沉默：这类值只可能来自
  /// 非本应用产生的数据，用户有权知道自己导入的文件被动过哪里、动了多少。
  final int sanitizedFields;

  /// 因正文为空而没有导入的笔记条数。
  ///
  /// 和 [skippedQuotes] 分开数：那个是 LWW 判定「本地更新」的正常跳过，属于合并
  /// 结果；这个是数据有问题进不来，需要让用户看见。
  final int skippedEmptyQuotes;

  /// 处理过程中的错误列表（前 N 条，外部可限制长度）
  final List<String> errors;

  /// 处理开始与结束时间
  final DateTime startTime;
  final DateTime? endTime;

  /// 源设备指纹（可选）
  final String? sourceDevice;

  /// 对话与长期记忆的同步统计（可选）
  final AssistantSyncStats? assistantStats;

  /// 本次合并实际新增、更新与删除的笔记 ID 集合（用于合并后差量修补与媒体引用维护）
  final Set<String> insertedQuoteIds;
  final Set<String> updatedQuoteIds;
  final Set<String> deletedQuoteIds;

  const MergeReport({
    @Deprecated('Use insertedQuotes and updatedQuotes instead')
    this.appliedQuotes = 0,
    @Deprecated('Use insertedCategories and updatedCategories instead')
    this.appliedCategories = 0,
    this.insertedQuotes = 0,
    this.updatedQuotes = 0,
    this.deletedQuotes = 0,
    this.deletedByTombstoneQuotes = 0,
    this.skippedQuotes = 0,
    this.sameTimestampDiffQuotes = 0,
    this.insertedCategories = 0,
    this.updatedCategories = 0,
    this.skippedCategories = 0,
    this.sanitizedFields = 0,
    this.skippedEmptyQuotes = 0,
    this.errors = const [],
    required this.startTime,
    this.endTime,
    this.sourceDevice,
    this.assistantStats,
    this.insertedQuoteIds = const <String>{},
    this.updatedQuoteIds = const <String>{},
    this.deletedQuoteIds = const <String>{},
  });

  /// 创建空的初始报告
  factory MergeReport.start({String? sourceDevice}) {
    return MergeReport(startTime: DateTime.now(), sourceDevice: sourceDevice);
  }

  /// 完成处理，设置结束时间
  MergeReport completed() {
    return copyWith(endTime: DateTime.now());
  }

  /// 添加：新增笔记
  MergeReport addInsertedQuote() {
    return copyWith(
      insertedQuotes: insertedQuotes + 1,
      appliedQuotes: appliedQuotes + 1,
    );
  }

  /// 添加：更新笔记
  MergeReport addUpdatedQuote() {
    return copyWith(
      updatedQuotes: updatedQuotes + 1,
      appliedQuotes: appliedQuotes + 1,
    );
  }

  /// 添加：删除笔记
  MergeReport addDeletedQuote() {
    return copyWith(
      deletedQuotes: deletedQuotes + 1,
    );
  }

  /// 添加：因导入 tombstone 而删除的笔记
  MergeReport addDeletedByTombstone() {
    return copyWith(
      deletedByTombstoneQuotes: deletedByTombstoneQuotes + 1,
    );
  }

  /// 添加：跳过笔记
  MergeReport addSkippedQuote() {
    return copyWith(skippedQuotes: skippedQuotes + 1);
  }

  /// 添加：时间戳相同但内容不同冲突笔记（保留本地）
  MergeReport addSameTimestampDiffQuote() {
    return copyWith(sameTimestampDiffQuotes: sameTimestampDiffQuotes + 1);
  }

  /// 添加：新增分类
  MergeReport addInsertedCategory() {
    return copyWith(
      insertedCategories: insertedCategories + 1,
      appliedCategories: appliedCategories + 1,
    );
  }

  /// 添加：更新分类
  MergeReport addUpdatedCategory() {
    return copyWith(
      updatedCategories: updatedCategories + 1,
      appliedCategories: appliedCategories + 1,
    );
  }

  /// 添加：跳过分类
  MergeReport addSkippedCategory() {
    return copyWith(skippedCategories: skippedCategories + 1);
  }

  /// 添加：被清洗的字段值
  MergeReport addSanitizedField() {
    return copyWith(sanitizedFields: sanitizedFields + 1);
  }

  /// 添加：因正文为空而没有导入的笔记
  MergeReport addSkippedEmptyQuote() {
    return copyWith(skippedEmptyQuotes: skippedEmptyQuotes + 1);
  }

  /// 添加错误信息
  MergeReport addError(String error) {
    return copyWith(errors: [...errors, error]);
  }

  /// 复制并修改
  MergeReport copyWith({
    @Deprecated('Use insertedQuotes and updatedQuotes instead')
    int? appliedQuotes,
    int? insertedQuotes,
    int? updatedQuotes,
    int? deletedQuotes,
    int? deletedByTombstoneQuotes,
    int? skippedQuotes,
    int? sameTimestampDiffQuotes,
    @Deprecated('Use insertedCategories and updatedCategories instead')
    int? appliedCategories,
    int? insertedCategories,
    int? updatedCategories,
    int? skippedCategories,
    int? sanitizedFields,
    int? skippedEmptyQuotes,
    List<String>? errors,
    DateTime? startTime,
    DateTime? endTime,
    String? sourceDevice,
    AssistantSyncStats? assistantStats,
    Set<String>? insertedQuoteIds,
    Set<String>? updatedQuoteIds,
    Set<String>? deletedQuoteIds,
  }) {
    return MergeReport(
      appliedQuotes: appliedQuotes ?? this.appliedQuotes,
      insertedQuotes: insertedQuotes ?? this.insertedQuotes,
      updatedQuotes: updatedQuotes ?? this.updatedQuotes,
      deletedQuotes: deletedQuotes ?? this.deletedQuotes,
      deletedByTombstoneQuotes:
          deletedByTombstoneQuotes ?? this.deletedByTombstoneQuotes,
      skippedQuotes: skippedQuotes ?? this.skippedQuotes,
      sameTimestampDiffQuotes:
          sameTimestampDiffQuotes ?? this.sameTimestampDiffQuotes,
      appliedCategories: appliedCategories ?? this.appliedCategories,
      insertedCategories: insertedCategories ?? this.insertedCategories,
      updatedCategories: updatedCategories ?? this.updatedCategories,
      skippedCategories: skippedCategories ?? this.skippedCategories,
      sanitizedFields: sanitizedFields ?? this.sanitizedFields,
      skippedEmptyQuotes: skippedEmptyQuotes ?? this.skippedEmptyQuotes,
      errors: errors ?? this.errors,
      startTime: startTime ?? this.startTime,
      endTime: endTime ?? this.endTime,
      sourceDevice: sourceDevice ?? this.sourceDevice,
      assistantStats: assistantStats ?? this.assistantStats,
      insertedQuoteIds: insertedQuoteIds ?? this.insertedQuoteIds,
      updatedQuoteIds: updatedQuoteIds ?? this.updatedQuoteIds,
      deletedQuoteIds: deletedQuoteIds ?? this.deletedQuoteIds,
    );
  }

  /// 是否存在任何笔记行的新增、更新或删除
  bool get hasQuoteChanges =>
      insertedQuotes > 0 ||
      updatedQuotes > 0 ||
      deletedQuotes > 0 ||
      deletedByTombstoneQuotes > 0;

  /// 本次合并新增或更新的笔记 ID 并集
  Set<String> get upsertedQuoteIds =>
      <String>{...insertedQuoteIds, ...updatedQuoteIds};

  /// 本次合并全部发生变更（新增、更新、删除）的笔记 ID 并集
  Set<String> get changedQuoteIds =>
      <String>{...insertedQuoteIds, ...updatedQuoteIds, ...deletedQuoteIds};

  /// 总处理笔记（不含分类）
  int get totalProcessedQuotes =>
      appliedQuotes +
      deletedQuotes +
      deletedByTombstoneQuotes +
      skippedQuotes +
      sameTimestampDiffQuotes;

  /// 总处理分类
  int get totalProcessedCategories => appliedCategories + skippedCategories;

  /// 总成功数（笔记+分类）
  int get totalApplied => appliedQuotes + appliedCategories;

  /// 总跳过数（笔记+分类，不含冲突）
  int get totalSkipped => skippedQuotes + skippedCategories;

  /// 是否有错误
  bool get hasErrors => errors.isNotEmpty;

  /// 处理耗时（毫秒）
  int get durationMs {
    if (endTime == null) return 0;
    return endTime!.difference(startTime).inMilliseconds;
  }

  /// 生成简洁的摘要文本
  String get summary {
    final parts = <String>[];

    if (insertedQuotes > 0) parts.add('新增 $insertedQuotes');
    if (updatedQuotes > 0) parts.add('更新 $updatedQuotes');
    if (deletedQuotes > 0) parts.add('删除 $deletedQuotes');
    if (deletedByTombstoneQuotes > 0) {
      parts.add('同步删除 $deletedByTombstoneQuotes');
    }
    if (skippedQuotes > 0) {
      parts.add('跳过 $skippedQuotes 条笔记');
    }
    if (sameTimestampDiffQuotes > 0) {
      parts.add('冲突(同时间不同内容) $sameTimestampDiffQuotes');
    }
    if (appliedCategories > 0) {
      parts.add('应用 $appliedCategories 个分类');
    }
    if (sanitizedFields > 0) {
      parts.add('忽略 $sanitizedFields 处无法识别的字段值');
    }
    if (skippedEmptyQuotes > 0) {
      parts.add('跳过 $skippedEmptyQuotes 条正文为空的笔记');
    }

    final assistant = assistantStats;
    if (assistant != null) {
      if (assistant.hasChatChanges) {
        final chatParts = <String>[];
        if (assistant.sessionsAdded > 0) {
          chatParts.add('新增 ${assistant.sessionsAdded} 个会话');
        }
        if (assistant.sessionsUpdated > 0) {
          chatParts.add('更新 ${assistant.sessionsUpdated} 个会话');
        }
        if (assistant.sessionsDeleted > 0) {
          chatParts.add('删除 ${assistant.sessionsDeleted} 个会话');
        }
        if (assistant.messagesAdded > 0) {
          chatParts.add('新增 ${assistant.messagesAdded} 条消息');
        }
        if (assistant.messagesUpdated > 0) {
          chatParts.add('更新 ${assistant.messagesUpdated} 条消息');
        }
        if (assistant.messagesDeleted > 0) {
          chatParts.add('删除 ${assistant.messagesDeleted} 条消息');
        }
        if (chatParts.isNotEmpty) {
          parts.add('对话(${chatParts.join('/')})');
        }
      }

      if (assistant.memorySkippedBecauseDisabled) {
        parts.add('长期记忆因开关关闭已跳过');
      } else if (assistant.hasMemoryChanges) {
        final memoryParts = <String>[];
        if (assistant.memoryAdded > 0) {
          memoryParts.add('新增 ${assistant.memoryAdded}');
        }
        if (assistant.memoryUpdated > 0) {
          memoryParts.add('更新 ${assistant.memoryUpdated}');
        }
        if (assistant.memoryDeleted > 0) {
          memoryParts.add('删除 ${assistant.memoryDeleted}');
        }
        if (memoryParts.isNotEmpty) {
          parts.add('长期记忆(${memoryParts.join('/')})');
        }
      }
    }

    if (hasErrors) {
      parts.add('${errors.length} 个错误');
    }

    if (parts.isEmpty) {
      return '无变更';
    }

    return parts.join('，');
  }

  /// 生成详细日志信息
  String get detailedLog {
    final buffer = StringBuffer();
    buffer.writeln('=== 合并报告 ===');
    buffer.writeln('开始时间: ${startTime.toIso8601String()}');
    if (endTime != null) {
      buffer.writeln('结束时间: ${endTime!.toIso8601String()}');
      buffer.writeln('耗时: ${durationMs}ms');
    }
    if (sourceDevice != null) {
      buffer.writeln('源设备: $sourceDevice');
    }
    buffer.writeln('');

    buffer.writeln('笔记统计:');
    buffer.writeln('  新增: $insertedQuotes');
    buffer.writeln('  更新: $updatedQuotes');
    buffer.writeln('  删除: $deletedQuotes');
    buffer.writeln('  同步删除(tombstone): $deletedByTombstoneQuotes');
    buffer.writeln('  跳过: $skippedQuotes');
    buffer.writeln('  冲突(同时间不同内容保留本地): $sameTimestampDiffQuotes');
    buffer.writeln('');

    buffer.writeln('分类统计:');
    buffer.writeln('  新增: $insertedCategories');
    buffer.writeln('  更新: $updatedCategories');
    buffer.writeln('  跳过: $skippedCategories');
    buffer.writeln('');

    if (sanitizedFields > 0) {
      buffer.writeln('已忽略 $sanitizedFields 处无法识别的字段值（非本应用产生的数据）');
      buffer.writeln('');
    }
    if (skippedEmptyQuotes > 0) {
      buffer.writeln('已跳过 $skippedEmptyQuotes 条正文为空的笔记');
      buffer.writeln('');
    }

    final assistant = assistantStats;
    if (assistant != null) {
      buffer.writeln('对话统计:');
      buffer.writeln(
        '  会话(新增/更新/删除/跳过): '
        '${assistant.sessionsAdded}/${assistant.sessionsUpdated}/'
        '${assistant.sessionsDeleted}/${assistant.sessionsSkipped}',
      );
      buffer.writeln(
        '  消息(新增/更新/删除/跳过): '
        '${assistant.messagesAdded}/${assistant.messagesUpdated}/'
        '${assistant.messagesDeleted}/${assistant.messagesSkipped}',
      );
      buffer.writeln('');

      buffer.writeln('长期记忆统计:');
      if (assistant.memorySkippedBecauseDisabled) {
        buffer.writeln('  状态: 因本机长期记忆开关关闭已跳过');
      } else {
        buffer.writeln(
          '  画像(新增/更新/删除): '
          '${assistant.profilesAdded}/${assistant.profilesUpdated}/${assistant.profilesDeleted}',
        );
        buffer.writeln(
          '  事实(新增/更新/删除): '
          '${assistant.factsAdded}/${assistant.factsUpdated}/${assistant.factsDeleted}',
        );
        buffer.writeln(
          '  近期切片(新增/更新/删除): '
          '${assistant.slicesAdded}/${assistant.slicesUpdated}/${assistant.slicesDeleted}',
        );
        if (assistant.memorySkippedCount > 0) {
          buffer.writeln('  跳过: ${assistant.memorySkippedCount}');
        }
      }
      buffer.writeln('');
    }

    if (hasErrors) {
      buffer.writeln('错误列表:');
      for (int i = 0; i < errors.length; i++) {
        buffer.writeln('  ${i + 1}. ${errors[i]}');
      }
    }

    return buffer.toString();
  }

  @override
  String toString() {
    return 'MergeReport($summary, 耗时: ${durationMs}ms)';
  }

  /// 转换为JSON（用于日志记录）
  Map<String, dynamic> toJson() {
    return {
      'appliedQuotes': appliedQuotes,
      'insertedQuotes': insertedQuotes,
      'updatedQuotes': updatedQuotes,
      'deletedQuotes': deletedQuotes,
      'deletedByTombstoneQuotes': deletedByTombstoneQuotes,
      'skippedQuotes': skippedQuotes,
      'sameTimestampDiffQuotes': sameTimestampDiffQuotes,
      'appliedCategories': appliedCategories,
      'insertedCategories': insertedCategories,
      'updatedCategories': updatedCategories,
      'skippedCategories': skippedCategories,
      'sanitizedFields': sanitizedFields,
      'skippedEmptyQuotes': skippedEmptyQuotes,
      'errors': errors,
      'startTime': startTime.toIso8601String(),
      'endTime': endTime?.toIso8601String(),
      'sourceDevice': sourceDevice,
      'durationMs': durationMs,
      if (assistantStats != null) 'assistantStats': assistantStats!.toJson(),
    };
  }
}

/// 可变的合并报告构建器，用于在合并过程中累积统计信息
class MergeReportBuilder {
  @Deprecated('Use _insertedQuotes and _updatedQuotes instead')
  int _appliedQuotes = 0; // 兼容旧逻辑
  int _insertedQuotes = 0;
  int _updatedQuotes = 0;
  int _deletedQuotes = 0;
  int _deletedByTombstoneQuotes = 0;
  int _sameTimestampDiffQuotes = 0;
  int _skippedQuotes = 0;

  @Deprecated('Use _insertedCategories and _updatedCategories instead')
  int _appliedCategories = 0; // 兼容旧逻辑
  int _insertedCategories = 0;
  int _updatedCategories = 0;
  int _skippedCategories = 0;
  int _sanitizedFields = 0;
  int _skippedEmptyQuotes = 0;
  final List<String> _errors = [];
  final Set<String> _insertedQuoteIds = <String>{};
  final Set<String> _updatedQuoteIds = <String>{};
  final Set<String> _deletedQuoteIds = <String>{};

  final DateTime _startTime;
  final String? _sourceDevice;

  MergeReportBuilder({String? sourceDevice})
      : _startTime = DateTime.now(),
        _sourceDevice = sourceDevice;

  // 细分方法
  void addInsertedQuote([String? quoteId]) {
    _insertedQuotes++;
    _appliedQuotes++;
    if (quoteId != null && quoteId.isNotEmpty) {
      _insertedQuoteIds.add(quoteId);
    }
  }

  void addUpdatedQuote([String? quoteId]) {
    _updatedQuotes++;
    _appliedQuotes++;
    if (quoteId != null && quoteId.isNotEmpty) {
      _updatedQuoteIds.add(quoteId);
    }
  }

  void addDeletedQuote([String? quoteId]) {
    _deletedQuotes++;
    if (quoteId != null && quoteId.isNotEmpty) {
      _deletedQuoteIds.add(quoteId);
    }
  }

  void addDeletedByTombstone([String? quoteId]) {
    _deletedByTombstoneQuotes++;
    if (quoteId != null && quoteId.isNotEmpty) {
      _deletedQuoteIds.add(quoteId);
    }
  }

  void addSameTimestampDiffQuote() {
    _sameTimestampDiffQuotes++;
  }

  void addSkippedQuote() => _skippedQuotes++;

  void addInsertedCategory() {
    _insertedCategories++;
    _appliedCategories++;
  }

  void addUpdatedCategory() {
    _updatedCategories++;
    _appliedCategories++;
  }

  void addSkippedCategory() => _skippedCategories++;

  /// 记一次被清洗的字段值（越界的 `sentiment`、非 `#RRGGBB` 的颜色等）
  void addSanitizedField([int count = 1]) => _sanitizedFields += count;

  /// 记一条因正文为空而没能导入的笔记
  void addSkippedEmptyQuote() => _skippedEmptyQuotes++;

  // 添加错误
  void addError(String error) => _errors.add(error);

  /// 构建最终报告
  MergeReport build() {
    return MergeReport(
      appliedQuotes: _appliedQuotes,
      insertedQuotes: _insertedQuotes,
      updatedQuotes: _updatedQuotes,
      deletedQuotes: _deletedQuotes,
      deletedByTombstoneQuotes: _deletedByTombstoneQuotes,
      skippedQuotes: _skippedQuotes,
      sameTimestampDiffQuotes: _sameTimestampDiffQuotes,
      appliedCategories: _appliedCategories,
      insertedCategories: _insertedCategories,
      updatedCategories: _updatedCategories,
      skippedCategories: _skippedCategories,
      sanitizedFields: _sanitizedFields,
      skippedEmptyQuotes: _skippedEmptyQuotes,
      errors: List.unmodifiable(_errors),
      startTime: _startTime,
      endTime: DateTime.now(),
      sourceDevice: _sourceDevice,
      insertedQuoteIds: Set<String>.unmodifiable(_insertedQuoteIds),
      updatedQuoteIds: Set<String>.unmodifiable(_updatedQuoteIds),
      deletedQuoteIds: Set<String>.unmodifiable(_deletedQuoteIds),
    );
  }
}
