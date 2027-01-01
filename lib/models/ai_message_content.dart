import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:openai_dart/openai_dart.dart' as openai;

/// 协议无关的多模态消息内容块，为后续笔记图片读取功能预留稳定契约。
@immutable
sealed class AIContentPart {
  const AIContentPart();
}

/// 纯文本内容块。
@immutable
final class AITextPart extends AIContentPart {
  const AITextPart(this.text);

  final String text;
}

/// 图像内容块（延迟在发送边界编码为 data URI，绝不持久化 base64 到 SQLite）。
@immutable
final class AIImagePart extends AIContentPart {
  const AIImagePart({
    required this.bytes,
    required this.mimeType,
    this.detail,
  });

  final Uint8List bytes;
  final String mimeType;
  final String? detail;

  String toDataUri() => 'data:$mimeType;base64,${base64Encode(bytes)}';
}

/// 协议无关的聊天消息载体（兼容纯文本与未来的图文混排）。
@immutable
class AIChatMessagePayload {
  const AIChatMessagePayload({
    required this.role,
    required this.parts,
  });

  factory AIChatMessagePayload.text({
    required String role,
    required String text,
  }) {
    return AIChatMessagePayload(
      role: role,
      parts: <AIContentPart>[AITextPart(text)],
    );
  }

  final String role;
  final List<AIContentPart> parts;

  bool get hasImages => parts.any((part) => part is AIImagePart);

  String get textContent =>
      parts.whereType<AITextPart>().map((part) => part.text).join('\n').trim();

  /// 转为 OpenAI Chat Completions JSON；若目标模型不支持图片则安全降级为文本占位。
  Map<String, dynamic> toOpenAIMessageJson({required bool allowImages}) {
    if (!hasImages) {
      return <String, dynamic>{
        'role': role,
        'content': parts.whereType<AITextPart>().map((p) => p.text).join(),
      };
    }

    if (!allowImages) {
      final fallback = StringBuffer();
      for (final part in parts) {
        switch (part) {
          case AITextPart(:final text):
            fallback.write(text);
          case AIImagePart():
            if (fallback.isNotEmpty) fallback.write('\n');
            fallback.write('[image omitted: model does not support vision]');
        }
      }
      return <String, dynamic>{
        'role': role,
        'content': fallback.toString(),
      };
    }

    final encodedParts = <Map<String, dynamic>>[];
    for (final part in parts) {
      switch (part) {
        case AITextPart(:final text):
          encodedParts.add(<String, dynamic>{
            'type': 'text',
            'text': text,
          });
        case AIImagePart(:final detail):
          encodedParts.add(<String, dynamic>{
            'type': 'image_url',
            'image_url': <String, dynamic>{
              'url': part.toDataUri(),
              if (detail != null && detail.isNotEmpty) 'detail': detail,
            },
          });
      }
    }
    return <String, dynamic>{
      'role': role,
      'content': encodedParts,
    };
  }
}

/// 单张图片的固定 token 估算预算，防止 base64 长度污染上下文裁剪计算。
const int estimatedTokensPerImage = 1200;

/// 按内容块估算 token 数：文本走字符估算，图片走固定预算。
int estimateContentPartsTokens(
  List<AIContentPart> parts, {
  required int Function(String text) estimateTextTokens,
}) {
  var total = 0;
  for (final part in parts) {
    switch (part) {
      case AITextPart(:final text):
        total += estimateTextTokens(text);
      case AIImagePart():
        total += estimatedTokensPerImage;
    }
  }
  return total;
}

/// 面向 `openai_dart` 消息的图文感知 token 估算，避免多模态 base64 图片撑爆裁剪阈值。
int estimateOpenAIMessageTokens(
  openai.ChatMessage message, {
  required int Function(String text) estimateTextTokens,
}) {
  if (message is openai.UserMessage) {
    final content = message.content;
    if (content is openai.UserPartsContent) {
      var total = 4; // role + structural overhead
      for (final part in content.parts) {
        if (part is openai.TextContentPart) {
          total += estimateTextTokens(part.text);
        } else if (part is openai.ImageContentPart) {
          total += estimatedTokensPerImage;
        } else {
          total += estimateTextTokens(jsonEncode(part.toJson()));
        }
      }
      return total;
    }
  }
  return estimateTextTokens(jsonEncode(message.toJson()));
}
