import 'dart:convert';

import 'package:openai_dart/openai_dart.dart' as openai;

/// 流式补全事件聚合器（兼容 OpenAI 标准分片及 Google OpenAI 兼容端点）。
///
/// 相比 `openai_dart` 内置的 `ChatStreamAccumulator`，额外处理了两类常见上游兼容问题：
/// 1. 同一次回复并行返回多个 `tool_calls` 时，Google Gemini 的 OpenAI 兼容接口
///    常对不同工具调用全部返回 `index: 0`（或省略 `index`），但每个调用带有不同的 `id`。
///    此时必须按 `id` 切分到独立槽位，并确保后续无 `id` 的参数续片继续追加到该 `index`
///    最近活跃的槽位。
/// 2. 某些上游省略 `id` 且全给 `index: 0`，此时若携带新的 `function.name`，或当前槽位已包含
///    完整的 JSON 对象参数且新片段以 `{` 开头（或携带新的函数名），同样切分到新槽位，
///    避免把多组工具参数拼接成 `{...}{...}` 引发 `FormatException`。
class AgentChatStreamAccumulator {
  final List<_AccumulatedChoice> _choices = [];

  _AccumulatedChoice _getOrCreateChoice(int index) {
    final safeIndex = index < 0 ? 0 : index;
    while (_choices.length <= safeIndex) {
      _choices.add(_AccumulatedChoice());
    }
    return _choices[safeIndex];
  }

  /// 聚合一条流式补全事件。
  void add(openai.ChatStreamEvent event) {
    final choices = event.choices;
    if (choices == null) return;

    for (final choice in choices) {
      final accumulated = _getOrCreateChoice(choice.index ?? 0);
      final delta = choice.delta;

      accumulated.role ??= delta.role;
      accumulated.finishReason ??= choice.finishReason;

      if (delta.content != null) {
        accumulated.content.write(delta.content);
      }

      if (delta.refusal != null) {
        accumulated.refusal.write(delta.refusal);
      }

      if (delta.reasoningContent != null) {
        accumulated.reasoningContent.write(delta.reasoningContent);
      }

      if (delta.reasoning != null) {
        accumulated.reasoning.write(delta.reasoning);
      }

      if (delta.toolCalls != null) {
        for (final tc in delta.toolCalls!) {
          _accumulateToolCall(accumulated, tc);
        }
      }
    }
  }

  void _accumulateToolCall(
    _AccumulatedChoice choice,
    openai.ToolCallDelta delta,
  ) {
    final rawIndex = delta.index;
    final incomingId = delta.id?.trim();
    final hasIncomingId = incomingId != null && incomingId.isNotEmpty;
    final incomingName = delta.function?.name;
    final hasIncomingName = incomingName != null && incomingName.isNotEmpty;
    final incomingArgs = delta.function?.arguments;
    final hasIncomingArgs =
        incomingArgs != null && incomingArgs.trim().isNotEmpty;

    _AccumulatedToolCall slot;

    if (hasIncomingId) {
      final existingById = choice.slotsById[incomingId];
      if (existingById != null) {
        // 已匹配 id 的分片必须留在原槽位，绝不拆出重复 id 槽位。
        slot = existingById;
        choice.activeSlotByIndex[rawIndex] = slot;
      } else {
        final current = choice.activeSlotByIndex[rawIndex];
        final currentName = current?.functionName.toString();
        final isLateIdContinuation = current != null &&
            (current.id == null || current.id!.isEmpty) &&
            !hasIncomingArgs &&
            (!hasIncomingName || incomingName == currentName);
        final canAttachToCurrentWithoutId = current != null &&
            (current.id == null || current.id!.isEmpty) &&
            (isLateIdContinuation ||
                !_shouldSplitSlot(
                  current,
                  incomingName: incomingName,
                  hasIncomingName: hasIncomingName,
                  incomingArgs: incomingArgs,
                  hasSameId: false,
                ));
        if (canAttachToCurrentWithoutId) {
          slot = current;
          slot.id = incomingId;
          choice.slotsById[incomingId] = slot;
        } else {
          slot = _createSlot(choice, rawIndex, id: incomingId);
        }
      }
    } else {
      final current = choice.activeSlotByIndex[rawIndex];
      if (current == null ||
          _shouldSplitSlot(
            current,
            incomingName: incomingName,
            hasIncomingName: hasIncomingName,
            incomingArgs: incomingArgs,
            hasSameId: false,
          )) {
        slot = _createSlot(choice, rawIndex);
      } else {
        slot = current;
      }
    }

    if (delta.type != null && delta.type!.isNotEmpty) {
      slot.type ??= delta.type;
    }
    if (hasIncomingName) {
      final currentName = slot.functionName.toString();
      if (currentName.isEmpty || incomingName != currentName) {
        slot.functionName.write(incomingName);
      }
    }
    if (incomingArgs != null) {
      slot.arguments.write(incomingArgs);
    }
  }

  _AccumulatedToolCall _createSlot(
    _AccumulatedChoice choice,
    int index, {
    String? id,
  }) {
    final slot = _AccumulatedToolCall(
      index: index,
      creationOrder: choice.toolCalls.length,
      id: id,
    );
    choice.toolCalls.add(slot);
    choice.activeSlotByIndex[index] = slot;
    if (id != null && id.isNotEmpty) {
      choice.slotsById[id] = slot;
    }
    return slot;
  }

  bool _shouldSplitSlot(
    _AccumulatedToolCall current, {
    required String? incomingName,
    required bool hasIncomingName,
    required String? incomingArgs,
    required bool hasSameId,
  }) {
    if (hasSameId) {
      return false;
    }

    final currentName = current.functionName.toString();
    final hasCurrentName = currentName.isNotEmpty;

    if (hasCurrentName && hasIncomingName && incomingName != currentName) {
      return true;
    }

    final startsNewJsonObject =
        incomingArgs != null && incomingArgs.trimLeft().startsWith('{');
    final repeatsFunctionName = hasCurrentName && hasIncomingName;
    if (!startsNewJsonObject && !repeatsFunctionName) {
      return false;
    }

    return _isCompleteJsonObject(current.arguments.toString());
  }

  static bool _isCompleteJsonObject(String raw) {
    final trimmed = raw.trim();
    if (trimmed.length < 2 ||
        !trimmed.startsWith('{') ||
        !trimmed.endsWith('}')) {
      return false;
    }
    try {
      return jsonDecode(trimmed) is Map;
    } catch (_) {
      return false;
    }
  }

  List<openai.ToolCall> _buildToolCalls(_AccumulatedChoice choice) {
    final orderedSlots = List<_AccumulatedToolCall>.of(choice.toolCalls)
      ..sort((a, b) {
        final byIndex = a.index.compareTo(b.index);
        if (byIndex != 0) return byIndex;
        return a.creationOrder.compareTo(b.creationOrder);
      });

    final usedIds = <String>{
      for (final tc in orderedSlots)
        if (tc.id != null && tc.id!.isNotEmpty) tc.id!,
    };
    var syntheticCounter = 0;
    final result = <openai.ToolCall>[];

    for (final tc in orderedSlots) {
      final name = tc.functionName.toString();
      if (name.isEmpty) continue;

      var id = tc.id;
      if (id == null || id.isEmpty) {
        do {
          id = 'call_stream_${syntheticCounter++}';
        } while (!usedIds.add(id));
      }

      result.add(
        openai.ToolCall(
          id: id,
          type:
              (tc.type != null && tc.type!.isNotEmpty) ? tc.type! : 'function',
          function: openai.FunctionCall(
            name: name,
            arguments: tc.arguments.toString(),
          ),
        ),
      );
    }

    return result;
  }

  /// Choice 0 的累计正文内容。
  String get content => _choices.isEmpty ? '' : _choices[0].content.toString();

  /// Choice 0 的累计拒答内容。
  String get refusal => _choices.isEmpty ? '' : _choices[0].refusal.toString();

  /// Choice 0 的累计推理内容。
  String get reasoningContent =>
      _choices.isEmpty ? '' : _choices[0].reasoningContent.toString();

  /// Choice 0 的累计推理摘要。
  String get reasoning =>
      _choices.isEmpty ? '' : _choices[0].reasoning.toString();

  /// Choice 0 的消息角色。
  String? get role => _choices.isEmpty ? null : _choices[0].role;

  /// Choice 0 的结束原因。
  openai.FinishReason? get finishReason =>
      _choices.isEmpty ? null : _choices[0].finishReason;

  /// Choice 0 的累计工具调用列表。
  List<openai.ToolCall> get toolCalls =>
      _choices.isEmpty ? const [] : _buildToolCalls(_choices[0]);

  /// 是否已收到至少一个有效工具调用。
  bool get hasToolCalls => toolCalls.isNotEmpty;
}

class _AccumulatedChoice {
  String? role;
  openai.FinishReason? finishReason;
  final StringBuffer content = StringBuffer();
  final StringBuffer refusal = StringBuffer();
  final StringBuffer reasoningContent = StringBuffer();
  final StringBuffer reasoning = StringBuffer();
  final List<_AccumulatedToolCall> toolCalls = [];
  final Map<int, _AccumulatedToolCall> activeSlotByIndex = {};
  final Map<String, _AccumulatedToolCall> slotsById = {};
}

class _AccumulatedToolCall {
  _AccumulatedToolCall({
    required this.index,
    required this.creationOrder,
    this.id,
  });

  final int index;
  final int creationOrder;
  String? id;
  String? type;
  final StringBuffer functionName = StringBuffer();
  final StringBuffer arguments = StringBuffer();
}
