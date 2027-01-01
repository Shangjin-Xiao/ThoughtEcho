/// AI 连通性测试服务（生产环境工具）
///
/// 为 AI 设置页（`ai_settings_page.dart` 与 `ai_provider_edit_page.dart`）提供真实 API
/// 连通性测试服务的生产定位核心工具。
library;

import 'package:flutter/foundation.dart';
import 'package:openai_dart/openai_dart.dart' as openai;

import '../gen_l10n/app_localizations.dart';
import '../models/ai_provider_settings.dart';
import '../services/openai_stream_service.dart';

/// 设置页「测试连接」按钮背后的实际请求。
///
/// **必须和真正聊天时走同一条链路**（[OpenAIStreamService] → openai_dart），否则
/// 测试结论和实际可用性对不上。原来这里走的是 `AINetworkManager.makeRequest`，
/// 它把用户填的 `apiUrl` 当成完整 endpoint 直接 POST；而服务商文档给的通常是
/// base URL（`https://api.deepseek.com/v1`），往 `/v1` 发 POST 得到的正是
/// **405 Method Not Allowed**——一份能正常聊天的配置被测试按钮判死。
///
/// 真实链路早就迁到 openai_dart 了，由它按 base URL 自己拼 `/chat/completions`
/// （见 [OpenAIStreamService.normalizeOpenAIBaseUrl]），只有这两个测试按钮留在了
/// 老路上。
class AIConnectionTester {
  const AIConnectionTester._();

  @visibleForTesting
  static Future<String> Function({
    required AIProviderSettings provider,
    required String systemPrompt,
    required String userMessage,
    Duration timeout,
  })? testOverrideForTesting;

  /// 发一次最小的聊天请求验证配置。
  ///
  /// 返回模型的回复文本（可能为空字符串）。任何失败都以异常抛出，调用方负责转成
  /// 用户可读的提示。
  ///
  /// 严格使用 [provider] 携带的密钥，包括空值。已保存配置的调用方负责将密钥
  /// 与其保存的地址一起传入；编辑草稿清空密钥时，不能按保留的 ID 重新取旧密钥。
  static Future<String> test({
    required AIProviderSettings provider,
    required String systemPrompt,
    required String userMessage,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (testOverrideForTesting != null) {
      return await testOverrideForTesting!(
        provider: provider,
        systemPrompt: systemPrompt,
        userMessage: userMessage,
        timeout: timeout,
      );
    }
    // 超时交给 client 自己：`Future.timeout` 只让等待方提前返回，底层请求会继续
    // 跑到底，`chatCompletion` 里的 `client.close()` 也要等它跑完才执行——用户
    // 连点几次「测试连接」就会攒下一批在飞的连接。
    final testMaxTokens = provider.isAlwaysOnThinkingModel
        ? _thinkingTestMaxTokens
        : _testMaxTokens;
    return await OpenAIStreamService().chatCompletion(
      provider: provider,
      messages: [
        openai.ChatMessage.system(systemPrompt),
        openai.ChatMessage.user(userMessage),
      ],
      temperature: 0.1,
      maxTokens: testMaxTokens,
      isConnectionTest: true,
      timeout: timeout,
    );
  }

  /// 普通模型测试请求的 token 上限。
  static const int _testMaxTokens = 64;

  /// 思考模型测试请求的 token 上限（为无法关闭思考的常驻推理模型预留足够余量）。
  static const int _thinkingTestMaxTokens = 256;

  /// 将连接测试异常转换为面向当前界面语言的提示文本。
  static String formatError(Object error, AppLocalizations l10n) {
    if (error is UnsupportedAIProtocolError) {
      return l10n.aiUnsupportedAnthropicMessagesProtocol;
    }
    return error.toString();
  }
}
