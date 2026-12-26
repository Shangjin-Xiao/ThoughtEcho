import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../constants/ai_provider_presets.dart';
import '../models/ai_model_metadata.dart';
import '../models/ai_provider_settings.dart';
import '../utils/ai_endpoint_security.dart';
import '../utils/app_logger.dart';
import 'openai_stream_service.dart';

/// 远程 `/models` 探测失败的结构化错误类型（避免在服务层硬编码单一语言文案）。
enum AICatalogFetchErrorKind {
  insecureUrl,
  httpStatus,
  apiError,
  invalidPayload,
}

/// 远程 `/models` 探测异常。
class AICatalogFetchException implements Exception {
  const AICatalogFetchException(
    this.kind, {
    this.statusCode,
    this.detail,
  });

  final AICatalogFetchErrorKind kind;
  final int? statusCode;
  final String? detail;

  @override
  String toString() {
    switch (kind) {
      case AICatalogFetchErrorKind.insecureUrl:
        return 'HTTPS required for public endpoints';
      case AICatalogFetchErrorKind.httpStatus:
        return 'HTTP ${statusCode ?? 0}';
      case AICatalogFetchErrorKind.apiError:
        return detail ?? 'API error';
      case AICatalogFetchErrorKind.invalidPayload:
        return 'Invalid /models response format';
    }
  }
}

/// 目录中的一个可选服务商条目（来自 `models.dev` v2 轻量索引）。
@immutable
class AICatalogProviderEntry {
  const AICatalogProviderEntry({
    required this.id,
    required this.name,
    this.docUrl,
    this.hash,
    this.modelCount = 0,
    this.types = const <String>[],
    this.envKeys = const <String>[],
  });

  final String id;
  final String name;
  final String? docUrl;
  final String? hash;
  final int modelCount;
  final List<String> types;
  final List<String> envKeys;

  bool get requiresApiKey => envKeys.isNotEmpty;
}

/// 目录中的一个可选模型条目（来自 `models.dev` 分片、内置预设或服务商 `/v1/models`）。
@immutable
class AICatalogModelEntry {
  const AICatalogModelEntry({
    required this.id,
    required this.name,
    required this.metadata,
    this.isFromRemoteModels = false,
    this.isSuggested = false,
  });

  final String id;
  final String name;
  final AIModelMetadata metadata;
  final bool isFromRemoteModels;
  final bool isSuggested;

  bool get isDeprecated => metadata.isDeprecated;
  bool get supportsThinking => metadata.reasoning == true;
  bool get supportsVision => metadata.supportsVision;
  bool get supportsTools => metadata.toolCall == true;
}

/// 单个 `models.dev` 服务商分片解析结果。
@immutable
class AICatalogProviderShard {
  const AICatalogProviderShard({
    required this.id,
    required this.name,
    this.apiUrl,
    this.docUrl,
    this.npm,
    this.protocol = AIProtocolType.openAICompatible,
    this.requiresApiKey = true,
    this.models = const <AICatalogModelEntry>[],
  });

  final String id;
  final String name;
  final String? apiUrl;
  final String? docUrl;
  final String? npm;
  final AIProtocolType protocol;
  final bool requiresApiKey;
  final List<AICatalogModelEntry> models;
}

/// 本地优先的模型目录与远程 `/v1/models` 探测服务。
///
/// 数据来源按体积与可靠性分层：
/// 1. 内置精选预设（离线瞬开，零依赖）；
/// 2. `models.dev` 官方 v2 按供应商分片接口（`index.json` + `providers/{id}.json`）
///    搭配磁盘缓存与 `ETag/304`，按需只拉用户选中的那一家（通常仅几 KB–几十 KB）；
/// 3. `models.dev/models.json`（通用基础模型元数据，给中转站/Ollama 做只读能力补全）；
/// 4. 服务商实时 `GET /v1/models`（拿当前账号/中转站真实可用模型列表）。
///
/// 本服务与 AI 链路一样严格隔离在 `SentryNetworkTracing` 之外。
class AIModelCatalogService {
  AIModelCatalogService({
    http.Client Function()? httpClientFactory,
    Future<Directory?> Function()? cacheDirProvider,
    DateTime Function()? clock,
    this.cacheTtl = const Duration(hours: 24),
  })  : _httpClientFactory = httpClientFactory ?? http.Client.new,
        _cacheDirProvider = cacheDirProvider,
        _clock = clock ?? DateTime.now;

  static final AIModelCatalogService instance = AIModelCatalogService();

  static final Uri v2IndexUri =
      Uri.parse('https://models.dev/experimental/v2.0/index.json');
  static final Uri baseModelsUri = Uri.parse('https://models.dev/models.json');

  static Uri providerShardUri(String providerId) => Uri.parse(
        'https://models.dev/experimental/v2.0/providers/${Uri.encodeComponent(providerId)}.json',
      );

  /// 已知非 OpenAI 兼容或需要专属 OAuth/云端 SDK 的服务商，默认不放入「更多 OpenAI 兼容服务商」搜索列表。
  static const Set<String> _excludedCatalogProviderIds = <String>{
    'anthropic',
    'amazon-bedrock',
    'google-vertex',
    'google-vertex-anthropic',
    'azure',
    'azure-cognitive-services',
    'cloudflare-workers-ai',
    'github-copilot',
    'openai-codex',
    'openai-chatgpt',
    'google-ai-plan',
    'sap-ai-core',
    'vercel',
  };

  /// 非对话模型类型（用于过滤 v2 分片中的纯嵌入/重排/语音/图像生成条目）。
  static const Set<String> _nonChatModelTypes = <String>{
    'embedding',
    'reranking',
    'audio',
    'image',
    'video',
    'decision',
  };

  final http.Client Function() _httpClientFactory;
  final Future<Directory?> Function()? _cacheDirProvider;
  final DateTime Function() _clock;
  final Duration cacheTtl;

  List<AICatalogProviderEntry>? _memoryIndex;
  final Map<String, AICatalogProviderShard> _memoryShards =
      <String, AICatalogProviderShard>{};
  Map<String, AIModelMetadata>? _memoryBaseModels;

  /// 清空内存缓存（测试用）。
  @visibleForTesting
  void clearMemoryCache() {
    _memoryIndex = null;
    _memoryShards.clear();
    _memoryBaseModels = null;
  }

  /// 校验外部文档链接仅允许 `http` / `https` 协议且具备有效主机名。
  static String? sanitizeExternalHttpUrl(String? raw) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'http') return null;
    return uri.toString();
  }

  /// 获取「更多 OpenAI 兼容服务商」列表（来自 `models.dev/experimental/v2.0/index.json`）。
  Future<List<AICatalogProviderEntry>> loadCatalogProviders({
    bool forceRefresh = false,
    Duration timeout = const Duration(seconds: 12),
  }) async {
    if (!forceRefresh && _memoryIndex != null) {
      return _memoryIndex!;
    }

    final raw = await _fetchJsonWithCache(
      uri: v2IndexUri,
      cacheKey: 'v2_index',
      forceRefresh: forceRefresh,
      timeout: timeout,
      validator: (decoded) =>
          decoded is Map &&
          decoded['providers'] is Map &&
          (decoded['providers'] as Map).isNotEmpty,
    );
    if (raw is! Map) {
      return _memoryIndex ?? const <AICatalogProviderEntry>[];
    }

    final providersRaw = raw['providers'];
    if (providersRaw is! Map) {
      return _memoryIndex ?? const <AICatalogProviderEntry>[];
    }

    final featuredModelsDevIds = AIProviderPresets.all
        .map((preset) => preset.modelsDevProviderId?.toLowerCase())
        .whereType<String>()
        .toSet();

    final entries = <AICatalogProviderEntry>[];
    for (final entry in providersRaw.entries) {
      final id = entry.key.toString().trim();
      final lowerId = id.toLowerCase();
      if (id.isEmpty ||
          featuredModelsDevIds.contains(lowerId) ||
          _excludedCatalogProviderIds.contains(lowerId)) {
        continue;
      }
      if (entry.value is! Map) continue;
      final map = Map<String, dynamic>.from(entry.value as Map);
      final name = _asNonEmptyString(map['name']) ?? id;
      final types = _asStringList(map['types']);
      if (types.isNotEmpty &&
          !types.any((t) => t.toLowerCase() == 'chat') &&
          types.every((t) => _nonChatModelTypes.contains(t.toLowerCase()))) {
        continue;
      }
      final modelCount =
          map['model_count'] is num ? (map['model_count'] as num).toInt() : 0;
      if (modelCount <= 0) continue;

      entries.add(
        AICatalogProviderEntry(
          id: id,
          name: name,
          docUrl: sanitizeExternalHttpUrl(_asNonEmptyString(map['doc'])),
          hash: _asNonEmptyString(map['hash']),
          modelCount: modelCount,
          types: List<String>.unmodifiable(types),
          envKeys: List<String>.unmodifiable(_asStringList(map['env'])),
        ),
      );
    }

    entries.sort((a, b) {
      final byCount = b.modelCount.compareTo(a.modelCount);
      if (byCount != 0) return byCount;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });

    final result = List<AICatalogProviderEntry>.unmodifiable(entries);
    _memoryIndex = result;
    return result;
  }

  /// 按需加载指定服务商的 `models.dev` v2 分片（仅拉单个服务商 JSON，通常几十 KB）。
  Future<AICatalogProviderShard?> loadProviderShard(
    String providerId, {
    bool forceRefresh = false,
    Duration timeout = const Duration(seconds: 12),
  }) async {
    final normalizedId = providerId.trim().toLowerCase();
    if (normalizedId.isEmpty) return null;

    if (!forceRefresh && _memoryShards.containsKey(normalizedId)) {
      return _memoryShards[normalizedId];
    }

    final raw = await _fetchJsonWithCache(
      uri: providerShardUri(normalizedId),
      cacheKey: 'provider_${_encodeCacheKey(normalizedId)}',
      forceRefresh: forceRefresh,
      timeout: timeout,
      validator: (decoded) => decoded is Map && decoded['models'] is Map,
    );
    if (raw is! Map) {
      return _memoryShards[normalizedId];
    }

    final shard = parseProviderShardJson(
      Map<String, dynamic>.from(raw),
      fallbackProviderId: normalizedId,
    );
    _memoryShards[normalizedId] = shard;
    return shard;
  }

  /// 解析单个 `models.dev` v2 provider shard JSON（供运行时与单元测试共用）。
  @visibleForTesting
  static AICatalogProviderShard parseProviderShardJson(
    Map<String, dynamic> json, {
    required String fallbackProviderId,
  }) {
    final id = _asNonEmptyString(json['id']) ?? fallbackProviderId;
    final name = _asNonEmptyString(json['name']) ?? id;
    final npm = _asNonEmptyString(json['npm']);
    final apiUrl = _asNonEmptyString(json['api']);
    final docUrl = sanitizeExternalHttpUrl(_asNonEmptyString(json['doc']));
    final envKeys = _asStringList(json['env']);
    final preset = AIProviderPresets.bySlugOrId(id);

    final resolvedProtocol = preset != null
        ? preset.protocol
        : (apiUrl != null
            ? AIProtocolType.openAICompatible
            : AIProtocolType.fromModelsDevNpm(npm));
    final resolvedApiUrl =
        preset?.apiUrl.isNotEmpty == true ? preset!.apiUrl : apiUrl;

    final suggestedSet = preset?.suggestedModels.toSet() ?? const <String>{};
    final modelsRaw = json['models'];
    final models = <AICatalogModelEntry>[];

    if (modelsRaw is Map) {
      for (final entry in modelsRaw.entries) {
        final modelId = entry.key.toString().trim();
        if (modelId.isEmpty || entry.value is! Map) continue;
        final modelMap = Map<String, dynamic>.from(entry.value as Map);
        final modelType = _asNonEmptyString(modelMap['type'])?.toLowerCase();
        if (modelType != null && _nonChatModelTypes.contains(modelType)) {
          continue;
        }
        if (AIProviderSettings.isLikelyNonChatModel(modelId)) {
          continue;
        }
        final metadata = AIModelMetadata.fromModelsDevJson(
          modelMap,
          providerId: id,
          modelId: modelId,
        );
        models.add(
          AICatalogModelEntry(
            id: modelId,
            name: metadata.displayName ?? modelId,
            metadata: metadata,
            isSuggested: suggestedSet.contains(modelId),
          ),
        );
      }
    }

    models.sort(_compareCatalogModels);

    return AICatalogProviderShard(
      id: id,
      name: name,
      apiUrl: resolvedApiUrl,
      docUrl: docUrl ?? preset?.consoleUrl,
      npm: npm,
      protocol: resolvedProtocol,
      requiresApiKey: preset?.requiresApiKey ?? envKeys.isNotEmpty,
      models: List<AICatalogModelEntry>.unmodifiable(models),
    );
  }

  /// 加载 `models.dev/models.json` 基础模型字典，用于自定义中转站/Ollama 模型 ID 的只读能力匹配兜底。
  Future<Map<String, AIModelMetadata>> loadBaseModelsIndex({
    bool forceRefresh = false,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (!forceRefresh && _memoryBaseModels != null) {
      return _memoryBaseModels!;
    }

    final raw = await _fetchJsonWithCache(
      uri: baseModelsUri,
      cacheKey: 'base_models',
      forceRefresh: forceRefresh,
      timeout: timeout,
      validator: (decoded) => decoded is Map && decoded.isNotEmpty,
    );
    if (raw is! Map) {
      return _memoryBaseModels ?? const <String, AIModelMetadata>{};
    }

    final parsed = parseBaseModelsJson(Map<String, dynamic>.from(raw));
    _memoryBaseModels = parsed;
    return parsed;
  }

  /// 解析 `models.dev/models.json`（兼容扁平 `{id: {...}}` 或 `{lab/model: {...}}` 结构）。
  @visibleForTesting
  static Map<String, AIModelMetadata> parseBaseModelsJson(
    Map<String, dynamic> json,
  ) {
    final result = <String, AIModelMetadata>{};
    for (final entry in json.entries) {
      final key = entry.key.toString().trim();
      if (key.isEmpty || entry.value is! Map) continue;
      final modelMap = Map<String, dynamic>.from(entry.value as Map);
      final metadata = AIModelMetadata.fromModelsDevJson(
        modelMap,
        modelId: key,
      );
      result[key.toLowerCase()] = metadata;
      final normalizedLeaf = normalizeModelLookupKey(key);
      if (normalizedLeaf.isNotEmpty && !result.containsKey(normalizedLeaf)) {
        // 仅作模糊只读兜底：不继承具体供应商激进档位枚举
        result[normalizedLeaf] = metadata.copyWith(
          reasoningEfforts: const <String>[],
          reasoningToggle: null,
        );
      }
    }
    return Map<String, AIModelMetadata>.unmodifiable(result);
  }

  /// 直接向当前服务商的 `GET /v1/models` 拉取账号实时可用模型，并与 `models.dev` 元数据融合。
  Future<List<AICatalogModelEntry>> fetchRemoteProviderModels(
    AIProviderSettings provider, {
    AICatalogProviderShard? providerShard,
    Map<String, AIModelMetadata>? baseModels,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (provider.isAnthropicMessagesApi) {
      throw UnsupportedAIProtocolError();
    }
    final normalizedBase =
        OpenAIStreamService.normalizeOpenAIBaseUrl(provider.apiUrl);
    final modelsUri = Uri.parse('$normalizedBase/models');
    if (!isSecureAiEndpoint(modelsUri)) {
      throw const AICatalogFetchException(AICatalogFetchErrorKind.insecureUrl);
    }

    final hasApiKey = provider.apiKey.trim().isNotEmpty;
    final headers = Map<String, String>.from(provider.buildHeaders())
      ..removeWhere(
        (key, _) =>
            key.toLowerCase() == 'content-type' ||
            (!hasApiKey && key.toLowerCase() == 'authorization'),
      );
    headers['Accept'] = 'application/json';

    final client = _httpClientFactory();
    try {
      final response =
          await client.get(modelsUri, headers: headers).timeout(timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw AICatalogFetchException(
          AICatalogFetchErrorKind.httpStatus,
          statusCode: response.statusCode,
        );
      }

      final decoded = jsonDecode(
        utf8.decode(response.bodyBytes, allowMalformed: true),
      );
      if (decoded is Map && decoded['error'] != null) {
        final rawErr = decoded['error'];
        final detail = rawErr is Map
            ? _asNonEmptyString(rawErr['message']) ?? rawErr.toString()
            : rawErr.toString();
        throw AICatalogFetchException(
          AICatalogFetchErrorKind.apiError,
          detail: detail,
        );
      }

      final rawItems = _extractRemoteModelList(decoded);
      if (rawItems == null) {
        throw const AICatalogFetchException(
          AICatalogFetchErrorKind.invalidPayload,
        );
      }

      final shardMap = <String, AICatalogModelEntry>{
        if (providerShard != null)
          for (final m in providerShard.models) m.id.toLowerCase(): m,
      };
      final effectiveBaseModels = baseModels ?? _memoryBaseModels ?? const {};

      final seen = <String>{};
      final entries = <AICatalogModelEntry>[];

      for (final rawItem in rawItems) {
        final modelId = _extractRemoteModelId(rawItem);
        if (modelId == null || modelId.isEmpty) continue;
        final lowerId = modelId.toLowerCase();
        if (!seen.add(lowerId)) continue;
        if (AIProviderSettings.isLikelyNonChatModel(modelId)) continue;

        final remoteMetadata = _parseRemoteModelMetadata(
          rawItem,
          providerSlug: provider.providerSlug,
          modelId: modelId,
        );
        final shardMatch = shardMap[lowerId];
        final baseMatch = shardMatch == null
            ? _lookupBaseModel(effectiveBaseModels, modelId)
            : null;
        final mergedMetadata = _mergeMetadata(
          remote: remoteMetadata,
          catalog: shardMatch?.metadata ?? baseMatch,
          modelId: modelId,
          providerSlug: provider.providerSlug,
        );
        final displayName = shardMatch?.name ??
            _asNonEmptyString(rawItem['name']) ??
            mergedMetadata.displayName ??
            modelId;

        entries.add(
          AICatalogModelEntry(
            id: modelId,
            name: displayName,
            metadata: mergedMetadata,
            isFromRemoteModels: true,
            isSuggested: shardMatch?.isSuggested ?? false,
          ),
        );
      }

      entries.sort(_compareCatalogModels);
      return List<AICatalogModelEntry>.unmodifiable(entries);
    } finally {
      client.close();
    }
  }

  /// 构建预设/离线回退的模型候选列表（即使完全离线也始终有可用选项）。
  static List<AICatalogModelEntry> buildPresetFallbackModels(
    AIProviderPreset? preset,
  ) {
    if (preset == null || preset.suggestedModels.isEmpty) {
      return const <AICatalogModelEntry>[];
    }
    return preset.suggestedModels.map((modelId) {
      final probe = AIProviderSettings(
        id: preset.id,
        name: preset.id,
        apiUrl: preset.apiUrl,
        model: modelId,
        providerSlug: preset.modelsDevProviderId ?? preset.id,
      );
      return AICatalogModelEntry(
        id: modelId,
        name: modelId,
        metadata: AIModelMetadata(
          modelsDevProviderId: preset.modelsDevProviderId ?? preset.id,
          modelsDevModelId: modelId,
          reasoning: probe.supportsThinking,
          supportsVision: probe.supportsVision,
          toolCall: true,
        ),
        isSuggested: true,
      );
    }).toList(growable: false);
  }

  /// 根据当前缓存按模型 ID 查找元数据（用于手动输入或切模型时即时补全只读能力）。
  AIModelMetadata? lookupCachedMetadata(
    String modelId, {
    String? providerSlug,
  }) {
    final trimmed = modelId.trim();
    if (trimmed.isEmpty) return null;
    final lower = trimmed.toLowerCase();

    final slug = providerSlug?.trim().toLowerCase();
    if (slug != null && slug.isNotEmpty) {
      final shard = _memoryShards[slug];
      if (shard != null) {
        for (final entry in shard.models) {
          if (entry.id.toLowerCase() == lower) {
            return entry.metadata;
          }
        }
      }
    }

    final base = _memoryBaseModels;
    if (base != null) {
      return _lookupBaseModel(base, trimmed);
    }
    return null;
  }

  /// 标准化模型 ID 末段（去掉命名空间前缀与常见版本/免费后缀），仅用于只读能力兜底查找。
  @visibleForTesting
  static String normalizeModelLookupKey(String rawModelId) {
    var key = rawModelId.trim().toLowerCase();
    if (key.isEmpty) return '';
    final slashIdx = key.lastIndexOf('/');
    if (slashIdx >= 0 && slashIdx < key.length - 1) {
      key = key.substring(slashIdx + 1);
    }
    final colonIdx = key.indexOf(':');
    if (colonIdx > 0) {
      key = key.substring(0, colonIdx);
    }
    return key.trim();
  }

  // ========= 内部实现 =========

  static AIModelMetadata? _lookupBaseModel(
    Map<String, AIModelMetadata> baseModels,
    String modelId,
  ) {
    final lower = modelId.trim().toLowerCase();
    final exact = baseModels[lower];
    if (exact != null) return exact;
    final leaf = normalizeModelLookupKey(modelId);
    if (leaf.isEmpty) return null;
    return baseModels[leaf];
  }

  static List<Map<String, dynamic>>? _extractRemoteModelList(Object? decoded) {
    final List<dynamic>? rawList;
    if (decoded is Map && decoded['data'] is List) {
      rawList = decoded['data'] as List<dynamic>;
    } else if (decoded is Map && decoded['models'] is List) {
      rawList = decoded['models'] as List<dynamic>;
    } else if (decoded is List) {
      rawList = decoded;
    } else {
      rawList = null;
    }
    if (rawList == null) return null;

    final items = <Map<String, dynamic>>[];
    for (final item in rawList) {
      if (item is Map) {
        items.add(Map<String, dynamic>.from(item));
      } else if (item is String && item.trim().isNotEmpty) {
        items.add(<String, dynamic>{'id': item.trim()});
      }
    }
    return items;
  }

  static String? _extractRemoteModelId(Map<String, dynamic> item) {
    return _asNonEmptyString(item['id']) ?? _asNonEmptyString(item['name']);
  }

  static AIModelMetadata _parseRemoteModelMetadata(
    Map<String, dynamic> item, {
    required String? providerSlug,
    required String modelId,
  }) {
    final arch = item['architecture'] is Map
        ? Map<String, dynamic>.from(item['architecture'] as Map)
        : null;
    final topProvider = item['top_provider'] is Map
        ? Map<String, dynamic>.from(item['top_provider'] as Map)
        : null;
    final supportedParams = _asStringList(item['supported_parameters'])
        .map((p) => p.toLowerCase())
        .toSet();
    final inputModalities = _asStringList(arch?['input_modalities']);
    final outputModalities = _asStringList(arch?['output_modalities']);

    final hasReasoningParam = supportedParams.contains('reasoning') ||
        supportedParams.contains('include_reasoning') ||
        supportedParams.contains('reasoning_effort');
    final hasToolsParam = supportedParams.contains('tools');

    final contextLength = item['context_length'] is num
        ? (item['context_length'] as num).toInt()
        : (topProvider?['context_length'] is num
            ? (topProvider!['context_length'] as num).toInt()
            : null);
    final maxOutput = topProvider?['max_completion_tokens'] is num
        ? (topProvider!['max_completion_tokens'] as num).toInt()
        : null;

    return AIModelMetadata(
      modelsDevProviderId: providerSlug,
      modelsDevModelId: modelId,
      displayName: _asNonEmptyString(item['name']),
      reasoning: hasReasoningParam ? true : null,
      toolCall: hasToolsParam ? true : null,
      inputModalities: inputModalities,
      outputModalities: outputModalities,
      contextWindow: contextLength,
      maxOutputTokens: maxOutput,
    );
  }

  static AIModelMetadata _mergeMetadata({
    required AIModelMetadata remote,
    required AIModelMetadata? catalog,
    required String modelId,
    required String? providerSlug,
  }) {
    if (catalog == null) return remote;
    return catalog.copyWith(
      modelsDevProviderId: catalog.modelsDevProviderId ?? providerSlug,
      modelsDevModelId: modelId,
      displayName: catalog.displayName ?? remote.displayName,
      reasoning: remote.reasoning ?? catalog.reasoning,
      toolCall: remote.toolCall ?? catalog.toolCall,
      inputModalities: remote.inputModalities.isNotEmpty
          ? remote.inputModalities
          : catalog.inputModalities,
      outputModalities: remote.outputModalities.isNotEmpty
          ? remote.outputModalities
          : catalog.outputModalities,
      contextWindow: remote.contextWindow ?? catalog.contextWindow,
      maxOutputTokens: remote.maxOutputTokens ?? catalog.maxOutputTokens,
    );
  }

  static int _compareCatalogModels(
    AICatalogModelEntry a,
    AICatalogModelEntry b,
  ) {
    if (a.isDeprecated != b.isDeprecated) {
      return a.isDeprecated ? 1 : -1;
    }
    if (a.isSuggested != b.isSuggested) {
      return a.isSuggested ? -1 : 1;
    }
    if (a.isFromRemoteModels != b.isFromRemoteModels) {
      return a.isFromRemoteModels ? -1 : 1;
    }
    return a.id.toLowerCase().compareTo(b.id.toLowerCase());
  }

  Future<Object?> _fetchJsonWithCache({
    required Uri uri,
    required String cacheKey,
    required bool forceRefresh,
    required Duration timeout,
    required bool Function(Object? decoded) validator,
  }) async {
    final cached = await _readDiskCache(cacheKey);
    final now = _clock();
    if (!forceRefresh &&
        cached != null &&
        now.difference(cached.fetchedAt) < cacheTtl) {
      return cached.decoded;
    }

    final client = _httpClientFactory();
    try {
      final headers = <String, String>{
        'Accept': 'application/json',
        if (cached?.etag != null && cached!.etag!.isNotEmpty)
          'If-None-Match': cached.etag!,
      };
      final response = await client.get(uri, headers: headers).timeout(timeout);
      if (response.statusCode == 304 && cached != null) {
        await _writeDiskCacheMeta(
          cacheKey,
          etag: response.headers['etag'] ?? cached.etag,
          fetchedAt: now,
        );
        return cached.decoded;
      }
      if (response.statusCode >= 200 && response.statusCode < 300) {
        final rawBody = utf8.decode(response.bodyBytes, allowMalformed: true);
        final decoded = jsonDecode(rawBody);
        if (!validator(decoded)) {
          logDebug(
            '[AIModelCatalogService] GET $uri returned unexpected JSON shape, keeping cache fallback',
          );
          return cached?.decoded;
        }
        await _writeDiskCache(
          cacheKey,
          rawJson: rawBody,
          etag: response.headers['etag'],
          fetchedAt: now,
        );
        return decoded;
      }
      logDebug(
        '[AIModelCatalogService] GET $uri returned HTTP ${response.statusCode}, using cache fallback',
      );
      return cached?.decoded;
    } catch (e) {
      logDebug('[AIModelCatalogService] GET $uri failed ($e), using cache');
      return cached?.decoded;
    } finally {
      client.close();
    }
  }

  Future<Directory?> _resolveCacheDir() async {
    try {
      if (_cacheDirProvider != null) {
        final dir = await _cacheDirProvider();
        if (dir != null && !await dir.exists()) {
          await dir.create(recursive: true);
        }
        return dir;
      }
      final supportDir = await getApplicationSupportDirectory();
      final catalogDir = Directory(p.join(supportDir.path, 'ai_catalog'));
      if (!await catalogDir.exists()) {
        await catalogDir.create(recursive: true);
      }
      return catalogDir;
    } catch (e) {
      logDebug('[AIModelCatalogService] Cache directory unavailable: $e');
      return null;
    }
  }

  Future<_CachedJson?> _readDiskCache(String cacheKey) async {
    final dir = await _resolveCacheDir();
    if (dir == null) return null;
    final dataFile = File(p.join(dir.path, '$cacheKey.json'));
    final metaFile = File(p.join(dir.path, '$cacheKey.meta.json'));
    if (!await dataFile.exists()) return null;
    try {
      final rawData = await dataFile.readAsString();
      final decoded = jsonDecode(rawData);
      String? etag;
      DateTime fetchedAt = DateTime.fromMillisecondsSinceEpoch(0);
      if (await metaFile.exists()) {
        final metaRaw = jsonDecode(await metaFile.readAsString());
        if (metaRaw is Map) {
          etag = _asNonEmptyString(metaRaw['etag']);
          final ts = metaRaw['fetchedAtMs'];
          if (ts is num) {
            fetchedAt = DateTime.fromMillisecondsSinceEpoch(ts.toInt());
          }
        }
      }
      return _CachedJson(decoded: decoded, etag: etag, fetchedAt: fetchedAt);
    } catch (e) {
      logDebug('[AIModelCatalogService] Failed reading cache $cacheKey: $e');
      return null;
    }
  }

  Future<void> _writeDiskCache(
    String cacheKey, {
    required String rawJson,
    required String? etag,
    required DateTime fetchedAt,
  }) async {
    final dir = await _resolveCacheDir();
    if (dir == null) return;
    try {
      final dataFile = File(p.join(dir.path, '$cacheKey.json'));
      await dataFile.writeAsString(rawJson);
      await _writeDiskCacheMeta(cacheKey, etag: etag, fetchedAt: fetchedAt);
    } catch (e) {
      logDebug('[AIModelCatalogService] Failed writing cache $cacheKey: $e');
    }
  }

  Future<void> _writeDiskCacheMeta(
    String cacheKey, {
    required String? etag,
    required DateTime fetchedAt,
  }) async {
    final dir = await _resolveCacheDir();
    if (dir == null) return;
    try {
      final metaFile = File(p.join(dir.path, '$cacheKey.meta.json'));
      await metaFile.writeAsString(
        jsonEncode(<String, dynamic>{
          if (etag != null) 'etag': etag,
          'fetchedAtMs': fetchedAt.millisecondsSinceEpoch,
        }),
      );
    } catch (e) {
      logDebug(
        '[AIModelCatalogService] Failed writing cache meta $cacheKey: $e',
      );
    }
  }

  /// 冲突安全的缓存文件名编码（将非 `[a-zA-Z0-9-]` 字符转义为 `_<hex>_`，避免 `a.b` 与 `a_b` 碰撞）。
  static String _encodeCacheKey(String raw) {
    final buf = StringBuffer();
    for (final unit in raw.codeUnits) {
      final isSafe = (unit >= 0x30 && unit <= 0x39) ||
          (unit >= 0x41 && unit <= 0x5A) ||
          (unit >= 0x61 && unit <= 0x7A) ||
          unit == 0x2D;
      if (isSafe) {
        buf.writeCharCode(unit);
      } else {
        buf.write('_${unit.toRadixString(16).padLeft(2, '0')}_');
      }
    }
    return buf.toString();
  }

  static String? _asNonEmptyString(Object? value) {
    if (value is! String) return null;
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static List<String> _asStringList(Object? value) {
    if (value is! List) return const <String>[];
    return value
        .whereType<String>()
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
  }
}

class _CachedJson {
  const _CachedJson({
    required this.decoded,
    required this.etag,
    required this.fetchedAt,
  });

  final Object? decoded;
  final String? etag;
  final DateTime fetchedAt;
}
