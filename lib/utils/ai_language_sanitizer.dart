/// 纯 Dart 的 AI 回复语言清洗工具（无 Flutter / dart:ui / 领域模型依赖）。
///
/// 供 `AppSettings` 等模型层与 `AILanguageResolver` 共享，避免模型层耦合平台或业务对象。
const int maxAiCustomLanguageLength = 30;

final RegExp _controlAndDelimiterRegex = RegExp(
  r'[\x00-\x1F\x7F\u2028\u2029<>`{}[\]\\]',
);
final RegExp _multiWhitespaceRegex = RegExp(r'\s+');

/// 清洗并规范化用户输入的 AI 回复语言偏好。
///
/// - `null`、空白或 `auto`（大小写不敏感）均归一为 `null`（自动匹配）；
/// - 去除换行、控制字符与常见提示词定界符（`<>`、反引号、花括号等）；
/// - 按 Unicode 码点截断至 [maxAiCustomLanguageLength] 字符以内。
String? sanitizeAiResponseLanguage(String? raw) {
  if (raw == null) return null;
  final cleaned = raw
      .replaceAll(_controlAndDelimiterRegex, ' ')
      .replaceAll(_multiWhitespaceRegex, ' ')
      .trim();
  if (cleaned.isEmpty || cleaned.toLowerCase() == 'auto') {
    return null;
  }
  final runes = cleaned.runes;
  final clamped = runes.length <= maxAiCustomLanguageLength
      ? cleaned
      : String.fromCharCodes(runes.take(maxAiCustomLanguageLength)).trim();
  if (clamped.isEmpty || clamped.toLowerCase() == 'auto') {
    return null;
  }
  return clamped;
}
