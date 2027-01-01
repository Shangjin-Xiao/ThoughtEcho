import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../constants/ai_provider_presets.dart';
import '../gen_l10n/app_localizations.dart';
import '../models/ai_model_metadata.dart';
import '../models/ai_provider_settings.dart';
import '../models/ai_settings.dart';
import '../services/agent_service.dart';
import '../services/ai_model_catalog_service.dart';
import '../services/api_key_manager.dart';
import '../services/openai_stream_service.dart';
import '../services/settings_service.dart';
import '../theme/theme_style.dart';
import '../utils/ai_connection_tester.dart';
import '../utils/ai_endpoint_security.dart';
import '../utils/app_logger.dart';
import '../utils/aptabase_helper.dart';
import '../widgets/ai/ai_catalog_picker_sheets.dart';
import '../widgets/app_snackbar.dart';

enum _TriStateOverride {
  auto,
  supported,
  unsupported;

  bool? toBoolOverride() {
    return switch (this) {
      _TriStateOverride.auto => null,
      _TriStateOverride.supported => true,
      _TriStateOverride.unsupported => false,
    };
  }

  static _TriStateOverride fromBool(bool? value) {
    return switch (value) {
      true => _TriStateOverride.supported,
      false => _TriStateOverride.unsupported,
      null => _TriStateOverride.auto,
    };
  }
}

/// 新建或编辑一个 AI 服务配置。
///
/// [provider] 为 null 表示新建；不为 null 表示编辑该条配置。
/// [cloneFromProvider] 不为 null 时表示复用已有服务商的地址与密钥快速新增同服务商的其它模型。
///
/// 保存成功后 pop 出保存好的 [AIProviderSettings]，调用方据此刷新列表。
class AIProviderEditPage extends StatefulWidget {
  const AIProviderEditPage({
    super.key,
    this.provider,
    this.initialPreset,
    this.cloneFromProvider,
    this.catalogService,
  });

  final AIProviderSettings? provider;

  /// 新建时预选的服务商模板（例如从「一键添加 Ollama 云端」进来）。
  final AIProviderPreset? initialPreset;

  /// 复用同一服务商 URL / 密钥 / Host 覆写来快速新增另一个模型配置。
  final AIProviderSettings? cloneFromProvider;

  /// 可注入的目录服务（便于单测与离线调试）。
  final AIModelCatalogService? catalogService;

  bool get isEditing => provider != null;

  @override
  State<AIProviderEditPage> createState() => _AIProviderEditPageState();
}

class _AIProviderEditPageState extends State<AIProviderEditPage> {
  final _formKey = GlobalKey<FormState>();
  final _nameController = TextEditingController();
  final _apiUrlController = TextEditingController();
  final _apiKeyController = TextEditingController();
  final _modelController = TextEditingController();
  final _hostOverrideController = TextEditingController();

  late final AIModelCatalogService _catalogService;

  AIProviderPreset? _preset;
  String? _catalogProviderSlug;
  String? _catalogProviderName;
  String? _catalogDocUrl;
  bool? _catalogRequiresApiKey;
  AIProtocolType? _catalogProtocol;
  bool _userSelectedPreset = false;

  AIModelMetadata? _selectedModelMetadata;
  AIThinkingLevel _thinkingLevel = AIThinkingLevel.auto;
  bool? _supportsThinkingOverride;
  bool? _supportsVisionOverride;

  /// 保护程序化写入 `_modelController` / `_nameController` 不触发嵌套监听器。
  bool _suppressModelListener = false;
  bool _suppressNameListener = false;
  bool _nameEditedByUser = false;
  bool _didInitPresetFromDependencies = false;

  /// 进入页面时安全存储里已有的 Key，用来判断保存时到底动没动过密钥。
  String _storedApiKey = '';
  bool _obscureApiKey = true;
  bool _isLoadingApiKey = false;
  bool _isTesting = false;
  bool _isSaving = false;

  @override
  void initState() {
    super.initState();
    _catalogService = widget.catalogService ?? AIModelCatalogService.instance;

    final provider = widget.provider;
    final cloneSource = widget.cloneFromProvider;
    if (provider != null) {
      _nameController.text = provider.name;
      _nameEditedByUser = true;
      _apiUrlController.text = provider.apiUrl;
      _modelController.text = provider.model;
      _hostOverrideController.text = provider.hostOverride ?? '';
      _selectedModelMetadata = provider.modelMetadata;
      _thinkingLevel = provider.effectiveThinkingLevel;
      _supportsThinkingOverride = provider.supportsThinkingOverride;
      _supportsVisionOverride = provider.supportsVisionOverride;
      _initPresetFromProvider(provider);
      _clampThinkingLevelToAvailable();
      _isLoadingApiKey = true;
      _loadStoredApiKey(provider.id, isClone: false);
    } else if (cloneSource != null) {
      _apiUrlController.text = cloneSource.apiUrl;
      _hostOverrideController.text = cloneSource.hostOverride ?? '';
      _initPresetFromProvider(cloneSource);
      _isLoadingApiKey = true;
      _loadStoredApiKey(cloneSource.id, isClone: true);
    } else {
      _preset = widget.initialPreset;
      _catalogProviderSlug = _preset?.modelsDevProviderId ?? _preset?.id;
    }

    _modelController.addListener(_handleModelTextChanged);
    _nameController.addListener(_handleNameTextChanged);
  }

  void _initPresetFromProvider(AIProviderSettings source) {
    final resolvedPreset = AIProviderPresets.bySlugOrId(source.providerSlug) ??
        AIProviderPresets.matchApiUrl(source.apiUrl) ??
        AIProviderPresets.bySlugOrId(source.id);
    if (resolvedPreset != null && resolvedPreset.kind != AIPresetKind.custom) {
      _preset = resolvedPreset;
      _catalogProviderSlug =
          resolvedPreset.modelsDevProviderId ?? resolvedPreset.id;
      _catalogRequiresApiKey =
          source.requiresApiKey ?? resolvedPreset.requiresApiKey;
    } else {
      _preset = null;
      _catalogProviderSlug = _canonicalProviderSlug(source.providerSlug);
      _catalogProtocol = source.protocol;
      _catalogRequiresApiKey = source.requiresApiKey;
      final slug = _catalogProviderSlug;
      if (slug != null && slug.isNotEmpty) {
        unawaited(_hydrateCatalogProviderDetails(slug));
      }
    }
  }

  Future<void> _hydrateCatalogProviderDetails(String slug) async {
    final shard = await _catalogService.loadProviderShard(slug);
    if (!mounted || shard == null) return;
    if (_preset != null || _catalogProviderSlug != slug) return;
    setState(() {
      _catalogProviderName ??= shard.name;
      _catalogDocUrl ??= shard.docUrl;
      _catalogRequiresApiKey ??= shard.requiresApiKey;
      _catalogProtocol ??= shard.protocol;
    });
  }

  @override
  void dispose() {
    _modelController.removeListener(_handleModelTextChanged);
    _nameController.removeListener(_handleNameTextChanged);
    _nameController.dispose();
    _apiUrlController.dispose();
    _apiKeyController.dispose();
    _modelController.dispose();
    _hostOverrideController.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 模板的展示名依赖 l10n，首次拿到 context 时直接初始化（避免在 didChangeDependencies 内调 setState）。
    if (!_didInitPresetFromDependencies) {
      _didInitPresetFromDependencies = true;
      if (!widget.isEditing &&
          widget.cloneFromProvider == null &&
          _preset != null &&
          _nameController.text.isEmpty) {
        _applyPresetFields(_preset!, AppLocalizations.of(context));
      }
    }
  }

  void _setModelTextProgrammatically(String value) {
    _suppressModelListener = true;
    try {
      _modelController.text = value;
    } finally {
      _suppressModelListener = false;
    }
  }

  void _setNameTextProgrammatically(String value) {
    _suppressNameListener = true;
    try {
      _nameController.text = value;
    } finally {
      _suppressNameListener = false;
    }
  }

  void _handleNameTextChanged() {
    if (_suppressNameListener) return;
    _nameEditedByUser = _nameController.text.trim().isNotEmpty;
  }

  void _handleModelTextChanged() {
    if (_suppressModelListener) return;
    final currentModel = _modelController.text.trim();
    final metaModel = _selectedModelMetadata?.modelsDevModelId?.trim();
    final metadataMatches = metaModel != null &&
        metaModel.isNotEmpty &&
        metaModel.toLowerCase() == currentModel.toLowerCase();

    final nextMetadata = metadataMatches
        ? _selectedModelMetadata
        : (currentModel.isEmpty
            ? null
            : _catalogService.lookupCachedMetadata(
                currentModel,
                providerSlug: _effectiveProviderSlug,
              ));

    final cloneSource = widget.cloneFromProvider;
    if (!widget.isEditing &&
        cloneSource != null &&
        !_nameEditedByUser &&
        currentModel.isNotEmpty) {
      _setNameTextProgrammatically('${cloneSource.name} · $currentModel');
    }

    setState(() {
      _selectedModelMetadata = nextMetadata;
      _clampThinkingLevelToAvailable();
    });
  }

  String? get _effectiveProviderSlug {
    if (_preset != null && _preset!.kind != AIPresetKind.custom) {
      return _preset!.modelsDevProviderId ?? _preset!.id;
    }
    return _catalogProviderSlug;
  }

  void _applyPresetFields(AIProviderPreset preset, AppLocalizations l10n) {
    final previousPresetName = _preset?.nameOf(l10n) ?? _catalogProviderName;
    final nameIsUntouched = !_nameEditedByUser ||
        _nameController.text.trim().isEmpty ||
        _nameController.text.trim() == previousPresetName;

    _preset = preset;
    _catalogProviderSlug = preset.kind == AIPresetKind.custom
        ? null
        : (preset.modelsDevProviderId ?? preset.id);
    _catalogProviderName = null;
    _catalogDocUrl = null;
    _catalogRequiresApiKey = preset.requiresApiKey;
    _catalogProtocol = preset.protocol;
    _apiUrlController.text = preset.apiUrl;
    _setModelTextProgrammatically(preset.defaultModel);
    _selectedModelMetadata = preset.defaultModel.isNotEmpty
        ? _catalogService.lookupCachedMetadata(
            preset.defaultModel,
            providerSlug: _catalogProviderSlug,
          )
        : null;
    if (nameIsUntouched) {
      _setNameTextProgrammatically(preset.nameOf(l10n));
      _nameEditedByUser = false;
    }
    _clampThinkingLevelToAvailable();
  }

  /// 把内置模板填进表单。名称只在用户没自定义过时才覆盖。
  void _applyPreset(AIProviderPreset preset) {
    final l10n = AppLocalizations.of(context);
    setState(() {
      _applyPresetFields(preset, l10n);
    });
  }

  void _applyCatalogSelection(
    AICatalogProviderEntry entry,
    AICatalogProviderShard? shard,
  ) {
    final l10n = AppLocalizations.of(context);
    if (shard != null && !shard.protocol.isSupportedRuntime) {
      AppSnackBar.error(context, l10n.aiCatalogUnsupportedProtocol);
      return;
    }
    final previousName = _preset?.nameOf(l10n) ?? _catalogProviderName;
    final nameIsUntouched = !_nameEditedByUser ||
        _nameController.text.trim().isEmpty ||
        _nameController.text.trim() == previousName;
    final firstModel =
        shard != null && shard.models.isNotEmpty ? shard.models.first : null;
    final nextName = shard?.name ?? entry.name;

    setState(() {
      _preset = null;
      _catalogProviderSlug = entry.id;
      _catalogProviderName = nextName;
      _catalogDocUrl = shard?.docUrl ?? entry.docUrl;
      _catalogRequiresApiKey = shard?.requiresApiKey ?? entry.requiresApiKey;
      _catalogProtocol = shard?.protocol ?? AIProtocolType.openAICompatible;
      // 若所选目录服务商未给出默认 URL（或离线未加载分片），主动清空旧预设地址避免误匹配回旧模板
      _apiUrlController.text = shard?.apiUrl ?? '';
      if (firstModel != null) {
        _setModelTextProgrammatically(firstModel.id);
        _selectedModelMetadata = firstModel.metadata;
      } else {
        _setModelTextProgrammatically('');
        _selectedModelMetadata = null;
      }
      if (nameIsUntouched) {
        _setNameTextProgrammatically(nextName);
        _nameEditedByUser = false;
      }
      _clampThinkingLevelToAvailable();
    });
  }

  void _applyCatalogModel(AICatalogModelEntry entry) {
    final cloneSource = widget.cloneFromProvider;
    setState(() {
      _setModelTextProgrammatically(entry.id);
      _selectedModelMetadata = entry.metadata;
      if (!widget.isEditing && cloneSource != null && !_nameEditedByUser) {
        _setNameTextProgrammatically('${cloneSource.name} · ${entry.name}');
      }
      _clampThinkingLevelToAvailable();
    });
  }

  void _applySuggestedModel(String model) {
    final cloneSource = widget.cloneFromProvider;
    final lookedUp = _catalogService.lookupCachedMetadata(
      model,
      providerSlug: _effectiveProviderSlug,
    );
    setState(() {
      _setModelTextProgrammatically(model);
      _selectedModelMetadata = lookedUp;
      if (!widget.isEditing && cloneSource != null && !_nameEditedByUser) {
        _setNameTextProgrammatically('${cloneSource.name} · $model');
      }
      _clampThinkingLevelToAvailable();
    });
  }

  void _clampThinkingLevelToAvailable() {
    final available = _buildDraftProvider().availableThinkingLevels;
    if (!available.contains(_thinkingLevel)) {
      _thinkingLevel = AIThinkingLevel.auto;
    }
  }

  Future<void> _loadStoredApiKey(
    String providerId, {
    required bool isClone,
  }) async {
    try {
      final apiKey = await APIKeyManager().getProviderApiKey(providerId);
      if (!mounted) return;
      setState(() {
        // 复用模式属于新建配置：保存时必须将密钥写入新 providerId，所以 _storedApiKey 保持空串
        _storedApiKey = isClone ? '' : apiKey;
        if (_apiKeyController.text.isEmpty) {
          _apiKeyController.text = apiKey;
        }
        _isLoadingApiKey = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isLoadingApiKey = false;
      });
    }
  }

  // --- 校验 ---

  String? _validateUrl(String? value) {
    final l10n = AppLocalizations.of(context);
    if (value == null || value.trim().isEmpty) return l10n.apiUrlRequired;
    final uri = Uri.tryParse(value.trim());
    if (uri == null || !uri.hasScheme || !isSecureAiEndpoint(uri)) {
      return l10n.invalidUrl;
    }
    return null;
  }

  String? _validateRequired(String? value) {
    if (value == null || value.trim().isEmpty) {
      return AppLocalizations.of(context).fieldRequired;
    }
    return null;
  }

  // --- 动作 ---

  static String? _canonicalProviderSlug(String? slug) {
    final trimmed = slug?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    final preset = AIProviderPresets.bySlugOrId(trimmed);
    if (preset != null && preset.kind != AIPresetKind.custom) {
      return preset.modelsDevProviderId ?? preset.id;
    }
    return trimmed.toLowerCase();
  }

  static AIProtocolType _baselineProtocol(AIProviderSettings existing) {
    final lowerUrl = existing.apiUrl.trim().toLowerCase();
    if (lowerUrl.contains('/chat/completions') ||
        AIProviderSettings.isSharedAnthropicOpenAIBaseUrl(existing.apiUrl)) {
      return AIProtocolType.openAICompatible;
    }
    if (AIProviderSettings.isAnthropicOfficialHost(existing.apiUrl) &&
        AIProviderSettings.hasAnthropicMessagesEndpoint(existing.apiUrl)) {
      return AIProtocolType.anthropicMessages;
    }
    if (existing.protocol != null) {
      return existing.protocol!;
    }
    if (existing.isAnthropicMessagesApi) {
      return AIProtocolType.anthropicMessages;
    }
    final preset = AIProviderPresets.bySlugOrId(existing.providerSlug) ??
        AIProviderPresets.matchApiUrl(existing.apiUrl) ??
        AIProviderPresets.bySlugOrId(existing.id);
    if (preset != null && preset.kind != AIPresetKind.custom) {
      return preset.protocol;
    }
    return AIProtocolType.openAICompatible;
  }

  static String _normalizeEffectiveEndpointUrl(
    String rawUrl, {
    required AIProtocolType protocol,
  }) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return '';
    if (protocol == AIProtocolType.anthropicMessages) {
      final probe = AIProviderSettings(
        id: '_probe',
        name: '_probe',
        apiUrl: trimmed,
        model: '_probe',
        protocol: AIProtocolType.anthropicMessages,
      );
      final resolved = probe.resolveRequestUrl(trimmed);
      final uri = Uri.tryParse(resolved);
      if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
        return resolved;
      }
      final port = uri.hasPort && uri.port != 0 ? ':${uri.port}' : '';
      return '${uri.scheme}://${uri.host}$port${uri.path}';
    }
    String streamNormalized;
    try {
      streamNormalized = OpenAIStreamService.normalizeOpenAIBaseUrl(trimmed);
    } on FormatException {
      streamNormalized = trimmed;
    }
    String agentNormalized;
    try {
      agentNormalized = AgentService.normalizeOpenAIBaseUrl(trimmed);
    } on FormatException {
      agentNormalized = trimmed;
    }
    return '$streamNormalized|$agentNormalized';
  }

  ({
    AIProviderPreset? matchedPreset,
    String? providerSlug,
    AIProtocolType protocol,
  }) _resolveEndpointMetadata(String apiUrl, AIProviderSettings? existing) {
    final trimmedUrl = apiUrl.trim();
    final lowerUrl = trimmedUrl.toLowerCase();
    final urlMatched = AIProviderPresets.matchApiUrl(trimmedUrl);
    final activePreset = urlMatched ??
        (_preset != null && _preset!.kind != AIPresetKind.custom
            ? _preset
            : null);

    if (AIProviderSettings.isAnthropicOfficialHost(trimmedUrl)) {
      final isNativeMessages = !lowerUrl.contains('/chat/completions') &&
          AIProviderSettings.hasAnthropicMessagesEndpoint(trimmedUrl);
      return (
        matchedPreset: urlMatched,
        providerSlug: 'anthropic',
        protocol: isNativeMessages
            ? AIProtocolType.anthropicMessages
            : AIProtocolType.openAICompatible,
      );
    }

    if (existing != null && !_userSelectedPreset) {
      final baselineProtocol = _baselineProtocol(existing);
      final droppedExplicitMessagesPath =
          AIProviderSettings.hasAnthropicMessagesEndpoint(existing.apiUrl) &&
              !AIProviderSettings.hasAnthropicMessagesEndpoint(trimmedUrl);
      final canPreserveExistingProtocol =
          !(baselineProtocol == AIProtocolType.anthropicMessages &&
              (lowerUrl.contains('/chat/completions') ||
                  droppedExplicitMessagesPath));
      if (canPreserveExistingProtocol) {
        final sameEndpointAsExisting = _normalizeEffectiveEndpointUrl(
              trimmedUrl,
              protocol: baselineProtocol,
            ) ==
            _normalizeEffectiveEndpointUrl(
              existing.apiUrl,
              protocol: baselineProtocol,
            );
        if (sameEndpointAsExisting) {
          final baselineSlug = _baselineProviderSlug(existing);
          final baselinePreset = urlMatched ??
              (baselineSlug != null
                  ? AIProviderPresets.bySlugOrId(baselineSlug)
                  : null);
          return (
            matchedPreset: baselinePreset != null &&
                    baselinePreset.kind != AIPresetKind.custom
                ? baselinePreset
                : null,
            providerSlug: baselineSlug,
            protocol: baselineProtocol,
          );
        }
      }
    }

    final hasExplicitNativeEndpoint = !lowerUrl.contains('/chat/completions') &&
        AIProviderSettings.hasAnthropicMessagesEndpoint(trimmedUrl);
    if (hasExplicitNativeEndpoint) {
      final nativePreset =
          urlMatched != null && urlMatched.kind != AIPresetKind.custom
              ? urlMatched
              : (activePreset != null &&
                      activePreset.protocol == AIProtocolType.anthropicMessages
                  ? activePreset
                  : null);
      return (
        matchedPreset: nativePreset,
        providerSlug: nativePreset != null
            ? (nativePreset.modelsDevProviderId ?? nativePreset.id)
            : null,
        protocol: AIProtocolType.anthropicMessages,
      );
    }

    if (activePreset != null) {
      return (
        matchedPreset: activePreset,
        providerSlug: activePreset.modelsDevProviderId ?? activePreset.id,
        protocol: activePreset.protocol,
      );
    }

    if (_catalogProviderSlug != null && _catalogProviderSlug!.isNotEmpty) {
      return (
        matchedPreset: null,
        providerSlug: _catalogProviderSlug,
        protocol: _catalogProtocol ?? AIProtocolType.openAICompatible,
      );
    }

    return (
      matchedPreset: null,
      providerSlug: null,
      protocol: AIProtocolType.openAICompatible,
    );
  }

  String? _baselineProviderSlug(AIProviderSettings existing) {
    final canonicalExplicit = _canonicalProviderSlug(existing.providerSlug);
    if (canonicalExplicit != null) {
      return canonicalExplicit;
    }

    if (existing.id.trim().toLowerCase() == 'anthropic') {
      return 'anthropic';
    }

    final trimmedUrl = existing.apiUrl.trim();
    final matched = AIProviderPresets.matchApiUrl(trimmedUrl) ??
        AIProviderPresets.bySlugOrId(existing.id);
    final nonCustomPreset =
        matched != null && matched.kind != AIPresetKind.custom ? matched : null;

    if (AIProviderSettings.isAnthropicOfficialHost(trimmedUrl)) {
      return nonCustomPreset != null
          ? (nonCustomPreset.modelsDevProviderId ?? nonCustomPreset.id)
          : 'anthropic';
    }
    if (nonCustomPreset != null) {
      return nonCustomPreset.modelsDevProviderId ?? nonCustomPreset.id;
    }
    return null;
  }

  /// 优先采用用户在目录弹窗选中的最新元数据；若未新选且模型/端点未变则保留原有元数据。
  AIModelMetadata? _resolvePreservedModelMetadata({
    required AIProviderSettings? existing,
    required String apiUrl,
    required String model,
    required String? resolvedProviderSlug,
    required AIProtocolType resolvedProtocol,
  }) {
    final selected = _selectedModelMetadata;
    final trimmedModel = model.trim();
    if (selected != null) {
      final selectedId = selected.modelsDevModelId?.trim();
      final matchesCurrentModel = selectedId == null ||
          selectedId.isEmpty ||
          selectedId.toLowerCase() == trimmedModel.toLowerCase();
      if (matchesCurrentModel &&
          (existing == null ||
              selected != existing.modelMetadata ||
              _isSameEndpointAsExisting(
                existing: existing,
                apiUrl: apiUrl,
                model: trimmedModel,
                resolvedProviderSlug: resolvedProviderSlug,
                resolvedProtocol: resolvedProtocol,
              ))) {
        return selected;
      }
    }
    if (existing == null) return null;
    if (_isSameEndpointAsExisting(
      existing: existing,
      apiUrl: apiUrl,
      model: trimmedModel,
      resolvedProviderSlug: resolvedProviderSlug,
      resolvedProtocol: resolvedProtocol,
    )) {
      return existing.modelMetadata;
    }
    return null;
  }

  bool _isSameEndpointAsExisting({
    required AIProviderSettings existing,
    required String apiUrl,
    required String model,
    required String? resolvedProviderSlug,
    required AIProtocolType resolvedProtocol,
  }) {
    if (model.trim() != existing.model.trim()) return false;
    final baselineProtocol = _baselineProtocol(existing);
    if (resolvedProtocol != baselineProtocol) return false;
    final nextNormalizedUrl = _normalizeEffectiveEndpointUrl(
      apiUrl,
      protocol: resolvedProtocol,
    );
    final existingNormalizedUrl = _normalizeEffectiveEndpointUrl(
      existing.apiUrl,
      protocol: baselineProtocol,
    );
    if (nextNormalizedUrl != existingNormalizedUrl) return false;
    if (_canonicalProviderSlug(resolvedProviderSlug) !=
        _baselineProviderSlug(existing)) {
      return false;
    }
    return true;
  }

  bool? _legacyEnableThinkingFor(AIThinkingLevel level) {
    return switch (level) {
      AIThinkingLevel.auto => null,
      AIThinkingLevel.off => false,
      AIThinkingLevel.low ||
      AIThinkingLevel.medium ||
      AIThinkingLevel.high ||
      AIThinkingLevel.max =>
        true,
    };
  }

  /// 用表单当前内容拼一个临时配置，供「测试连接」、能力标签预览和 `/v1/models` 拉取共用。
  AIProviderSettings _buildDraftProvider() {
    final base = widget.provider;
    final trimmedUrl = _apiUrlController.text.trim();
    final trimmedModel = _modelController.text.trim();
    final resolved = _resolveEndpointMetadata(trimmedUrl, base);
    final resolvedRequiresApiKey =
        resolved.matchedPreset?.requiresApiKey ?? _catalogRequiresApiKey;
    return AIProviderSettings(
      id: base?.id ?? 'draft_provider',
      name: _nameController.text.trim(),
      apiKey: _apiKeyController.text.trim(),
      apiUrl: trimmedUrl,
      model: trimmedModel,
      temperature: base?.temperature ?? 0.7,
      maxTokens: base?.maxTokens ?? 32000,
      hostOverride: _hostOverrideController.text.trim().isEmpty
          ? null
          : _hostOverrideController.text.trim(),
      enableThinking: _legacyEnableThinkingFor(_thinkingLevel),
      thinkingLevel:
          _thinkingLevel == AIThinkingLevel.auto ? null : _thinkingLevel,
      supportsThinkingOverride: _supportsThinkingOverride,
      supportsVisionOverride: _supportsVisionOverride,
      requiresApiKey: resolvedRequiresApiKey,
      providerSlug: resolved.providerSlug,
      protocol: resolved.protocol,
      modelMetadata: _resolvePreservedModelMetadata(
        existing: base,
        apiUrl: trimmedUrl,
        model: trimmedModel,
        resolvedProviderSlug: resolved.providerSlug,
        resolvedProtocol: resolved.protocol,
      ),
    );
  }

  Future<void> _testConnection() async {
    final l10n = AppLocalizations.of(context);
    if (!_formKey.currentState!.validate()) {
      AppSnackBar.error(context, l10n.fixFormErrors);
      return;
    }

    final draft = _buildDraftProvider();
    setState(() => _isTesting = true);
    try {
      await AIConnectionTester.test(
        provider: draft,
        systemPrompt: l10n.connectionTestSystemMessage,
        userMessage: l10n.connectionTestUserMessage,
      );
      AptabaseHelper.trackEvent('feature_used', {
        'action': 'ai_test_connection',
        'provider_preset':
            AIProviderPresets.matchApiUrl(draft.apiUrl)?.id ?? 'custom',
      });

      if (!mounted) return;
      AppSnackBar.success(context, l10n.connectionTestSuccess);
    } catch (e) {
      if (!mounted) return;
      AppSnackBar.error(
        context,
        l10n.connectionTestFailed(AIConnectionTester.formatError(e, l10n)),
      );
    } finally {
      if (mounted) setState(() => _isTesting = false);
    }
  }

  Future<void> _save() async {
    final l10n = AppLocalizations.of(context);
    if (!_formKey.currentState!.validate()) {
      AppSnackBar.error(context, l10n.fixFormErrors);
      return;
    }

    setState(() => _isSaving = true);
    final settingsService = context.read<SettingsService>();
    final navigator = Navigator.of(context);

    try {
      final existing = widget.provider;
      final providerId =
          existing?.id ?? 'provider_${DateTime.now().millisecondsSinceEpoch}';
      final enteredApiKey = _apiKeyController.text.trim();

      if (enteredApiKey != _storedApiKey) {
        final apiKeyManager = APIKeyManager();
        if (enteredApiKey.isNotEmpty) {
          await apiKeyManager.saveProviderApiKey(providerId, enteredApiKey);
        } else {
          await apiKeyManager.removeProviderApiKey(providerId);
        }
        _storedApiKey = enteredApiKey;
      }

      final trimmedUrl = _apiUrlController.text.trim();
      final trimmedModel = _modelController.text.trim();
      final resolved = _resolveEndpointMetadata(trimmedUrl, existing);
      final persistedRequiresApiKey =
          resolved.matchedPreset?.requiresApiKey ?? _catalogRequiresApiKey;
      final requiresApiKey = persistedRequiresApiKey ?? true;
      final saved = AIProviderSettings(
        id: providerId,
        name: _nameController.text.trim(),
        apiUrl: trimmedUrl,
        model: trimmedModel,
        temperature: existing?.temperature ?? 0.7,
        maxTokens: existing?.maxTokens ?? 32000,
        hostOverride: _hostOverrideController.text.trim().isEmpty
            ? null
            : _hostOverrideController.text.trim(),
        isEnabled: enteredApiKey.isNotEmpty || !requiresApiKey,
        enableThinking: _legacyEnableThinkingFor(_thinkingLevel),
        thinkingLevel:
            _thinkingLevel == AIThinkingLevel.auto ? null : _thinkingLevel,
        supportsThinkingOverride: _supportsThinkingOverride,
        supportsVisionOverride: _supportsVisionOverride,
        requiresApiKey: persistedRequiresApiKey,
        providerSlug: resolved.providerSlug,
        protocol: resolved.protocol,
        modelMetadata: _resolvePreservedModelMetadata(
          existing: existing,
          apiUrl: trimmedUrl,
          model: trimmedModel,
          resolvedProviderSlug: resolved.providerSlug,
          resolvedProtocol: resolved.protocol,
        ),
      );

      final multiSettings = settingsService.multiAISettings;
      final providers = existing == null
          ? [...multiSettings.providers, saved]
          : multiSettings.providers
              .map((p) => p.id == saved.id ? saved : p)
              .toList(growable: false);
      final nextCurrentProviderId =
          existing == null || multiSettings.currentProvider == null
              ? saved.id
              : multiSettings.currentProviderId;
      final nextMultiSettings = multiSettings.copyWith(
        providers: providers,
        currentProviderId: nextCurrentProviderId,
      );

      await settingsService.saveMultiAISettings(nextMultiSettings);

      final legacySyncTarget = nextMultiSettings.currentProvider ?? saved;
      await settingsService.updateAISettings(
        AISettings(
          model: legacySyncTarget.model,
          apiUrl: legacySyncTarget.apiUrl,
          apiKey: '',
          maxTokens: legacySyncTarget.maxTokens,
          hostOverride: legacySyncTarget.hostOverride,
        ),
      );

      AptabaseHelper.trackEvent('feature_used', {
        'action': 'ai_provider_save',
        'is_new': existing == null,
        'provider_preset':
            AIProviderPresets.matchApiUrl(saved.apiUrl)?.id ?? 'custom',
        'thinking_level': saved.effectiveThinkingLevel.storageKey,
      });

      if (!mounted) return;
      navigator.pop(saved);
    } catch (e) {
      logError(
        '保存 AI 服务配置失败: $e',
        error: e,
        source: 'AIProviderEditPage._save',
      );
      if (!mounted) return;
      setState(() => _isSaving = false);
      AppSnackBar.error(context, l10n.saveSettingsError(e.toString()));
    }
  }

  Future<void> _openConsole(String url) async {
    final l10n = AppLocalizations.of(context);
    final sanitized = AIModelCatalogService.sanitizeExternalHttpUrl(url);
    final uri = sanitized != null ? Uri.tryParse(sanitized) : null;
    var opened = false;
    if (uri != null) {
      opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
    if (!opened && mounted) {
      AppSnackBar.error(context, l10n.openLinkFailed);
    }
  }

  Future<void> _pickPreset() async {
    final selected = await showModalBottomSheet<AIProviderPickerSelection>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => AIProviderCatalogPickerSheet(
        selectedPresetId: _preset?.id,
        selectedProviderSlug: _catalogProviderSlug,
        catalogService: _catalogService,
      ),
    );
    if (selected == null || !mounted) return;
    _userSelectedPreset = true;
    if (selected.preset != null) {
      _applyPreset(selected.preset!);
    } else if (selected.catalogProvider != null) {
      _applyCatalogSelection(
        selected.catalogProvider!,
        selected.catalogShard,
      );
    }
  }

  Future<void> _pickModel() async {
    final draft = _buildDraftProvider();
    final selected = await showModalBottomSheet<AICatalogModelEntry>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => AIModelCatalogPickerSheet(
        draftProvider: draft,
        preset: _preset,
        providerSlug: _effectiveProviderSlug,
        selectedModelId: _modelController.text.trim(),
        catalogService: _catalogService,
      ),
    );
    if (selected == null || !mounted) return;
    _applyCatalogModel(selected);
  }

  // --- UI ---

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final busy = _isSaving || _isTesting || _isLoadingApiKey;
    final draft = _buildDraftProvider();

    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.isEditing ? l10n.editAiServiceTitle : l10n.newAiServiceTitle,
        ),
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
          children: [
            if (widget.cloneFromProvider != null) ...[
              _buildCloneNoticeBanner(context, widget.cloneFromProvider!),
              const SizedBox(height: 12),
            ],
            _buildPresetCard(context, draft),
            const SizedBox(height: 12),
            _buildConnectionCard(context, draft),
            const SizedBox(height: 12),
            _buildAdvancedCard(context),
            const SizedBox(height: 8),
            Text(
              l10n.testBeforeSaveHint,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: busy ? null : _testConnection,
                  icon: _isTesting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.network_check),
                  label: Text(l10n.testConnectionButton),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton.icon(
                  onPressed: busy ? null : _save,
                  icon: const Icon(Icons.save_outlined),
                  label: Text(l10n.save),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCloneNoticeBanner(
    BuildContext context,
    AIProviderSettings source,
  ) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final shape = AppShapeTokens.of(context);

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(shape.cardRadius),
      ),
      child: Row(
        children: [
          Icon(
            Icons.copy_all_outlined,
            size: 18,
            color: theme.colorScheme.onSecondaryContainer,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              l10n.aiClonedFromProviderHint(source.name),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSecondaryContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPresetCard(BuildContext context, AIProviderSettings draft) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final preset = _preset;
    final hasCatalogSelection = preset == null && _catalogProviderSlug != null;
    final title = preset?.nameOf(l10n) ??
        _catalogProviderName ??
        _catalogProviderSlug ??
        l10n.selectProviderTemplate;
    final subtitle = preset != null
        ? preset.descriptionOf(l10n)
        : (hasCatalogSelection && !draft.isAnthropicMessagesApi
            ? l10n.aiProviderSelectedCatalogDesc
            : null);

    return Card(
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        leading: Icon(
          preset != null
              ? _iconForKind(preset.kind)
              : (hasCatalogSelection ? Icons.hub_outlined : Icons.help_outline),
          color: theme.colorScheme.primary,
        ),
        title: Text(title, style: theme.textTheme.titleMedium),
        subtitle: subtitle == null
            ? null
            : Text(subtitle, maxLines: 2, overflow: TextOverflow.ellipsis),
        trailing: TextButton(
          onPressed: _pickPreset,
          child: Text(
            preset == null && !hasCatalogSelection
                ? l10n.selectProviderTemplate
                : l10n.changeProviderTemplate,
          ),
        ),
        onTap: _pickPreset,
      ),
    );
  }

  Widget _buildConnectionCard(BuildContext context, AIProviderSettings draft) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final preset = _preset;
    final consoleUrl = AIModelCatalogService.sanitizeExternalHttpUrl(
      preset?.consoleUrl ?? _catalogDocUrl,
    );
    final requiresApiKey =
        preset?.requiresApiKey ?? _catalogRequiresApiKey ?? true;
    final border = OutlineInputBorder(
      borderRadius:
          BorderRadius.circular(AppShapeTokens.of(context).inputRadius),
    );
    final availableLevels = draft.availableThinkingLevels;
    final contextLabel =
        formatModelContextWindow(draft.modelMetadata?.contextWindow);

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextFormField(
              controller: _nameController,
              decoration: InputDecoration(
                labelText: l10n.configNameField,
                border: border,
                prefixIcon: const Icon(Icons.badge_outlined),
              ),
              validator: _validateRequired,
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _apiUrlController,
              decoration: InputDecoration(
                labelText: l10n.apiUrlField,
                hintText: l10n.apiUrlHint,
                helperText: l10n.apiUrlHelper,
                helperMaxLines: 2,
                border: border,
                prefixIcon: const Icon(Icons.link),
              ),
              keyboardType: TextInputType.url,
              validator: _validateUrl,
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _apiKeyController,
              enabled: !_isLoadingApiKey,
              obscureText: _obscureApiKey,
              decoration: InputDecoration(
                labelText: l10n.apiKeyField,
                hintText: l10n.apiKeyHint,
                helperText: !requiresApiKey ? l10n.apiKeyNotNeededHint : null,
                helperMaxLines: 2,
                border: border,
                prefixIcon: const Icon(Icons.key),
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscureApiKey ? Icons.visibility_off : Icons.visibility,
                  ),
                  onPressed: () =>
                      setState(() => _obscureApiKey = !_obscureApiKey),
                  tooltip: _obscureApiKey ? l10n.show : l10n.hide,
                ),
              ),
            ),
            if (consoleUrl != null) ...[
              const SizedBox(height: 4),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  onPressed: () => _openConsole(consoleUrl),
                  icon: const Icon(Icons.open_in_new, size: 16),
                  label: Text(l10n.getApiKeyLink),
                ),
              ),
            ],
            const SizedBox(height: 16),
            TextFormField(
              controller: _modelController,
              decoration: InputDecoration(
                labelText: l10n.modelNameField,
                border: border,
                prefixIcon: const Icon(Icons.psychology),
              ),
              validator: _validateRequired,
            ),
            const SizedBox(height: 8),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: FilledButton.tonalIcon(
                key: const ValueKey('ai_choose_model_button'),
                onPressed: _pickModel,
                icon: const Icon(Icons.list_alt_outlined, size: 18),
                label: Text(l10n.aiSelectModelButton),
              ),
            ),
            if (draft.model.trim().isNotEmpty) ...[
              const SizedBox(height: 10),
              Wrap(
                key: const ValueKey('ai_model_capability_badges'),
                spacing: 6,
                runSpacing: 6,
                children: [
                  if (draft.supportsThinking)
                    _CapabilityBadge(
                      label: l10n.aiCapabilityThinkingBadge,
                      icon: Icons.auto_awesome_outlined,
                      background: theme.colorScheme.secondaryContainer,
                      foreground: theme.colorScheme.onSecondaryContainer,
                    ),
                  if (draft.supportsVision)
                    _CapabilityBadge(
                      label: l10n.aiCapabilityVisionBadge,
                      icon: Icons.image_outlined,
                      background: theme.colorScheme.tertiaryContainer,
                      foreground: theme.colorScheme.onTertiaryContainer,
                    ),
                  if (draft.modelMetadata?.toolCall == true)
                    _CapabilityBadge(
                      label: l10n.aiCapabilityToolsBadge,
                      icon: Icons.build_outlined,
                      background: theme.colorScheme.surfaceContainerHighest,
                      foreground: theme.colorScheme.onSurfaceVariant,
                    ),
                  if (contextLabel != null)
                    _CapabilityBadge(
                      label: l10n.aiModelContextBadge(contextLabel),
                      icon: Icons.memory_outlined,
                      background: theme.colorScheme.surfaceContainerHighest,
                      foreground: theme.colorScheme.onSurfaceVariant,
                    ),
                ],
              ),
            ],
            if (preset != null && preset.suggestedModels.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                l10n.suggestedModelsLabel,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: preset.suggestedModels.map((model) {
                  return ActionChip(
                    label: Text(model),
                    onPressed: () => _applySuggestedModel(model),
                  );
                }).toList(),
              ),
            ],
            const SizedBox(height: 16),
            Text(
              l10n.aiThinkingLevelLabel,
              style: theme.textTheme.labelLarge,
            ),
            const SizedBox(height: 8),
            Wrap(
              key: const ValueKey('ai_thinking_level_selector'),
              spacing: 8,
              runSpacing: 8,
              children: availableLevels.map((level) {
                return ChoiceChip(
                  key: ValueKey('ai_thinking_level_${level.storageKey}'),
                  label: Text(_thinkingLevelLabel(l10n, level)),
                  selected: _thinkingLevel == level,
                  onSelected: (_) {
                    setState(() => _thinkingLevel = level);
                  },
                );
              }).toList(growable: false),
            ),
            const SizedBox(height: 6),
            Text(
              draft.supportsThinking
                  ? l10n.aiThinkingLevelHelperAuto
                  : l10n.aiThinkingLevelHelperNonReasoning,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAdvancedCard(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);

    return Card(
      clipBehavior: Clip.antiAlias,
      child: ExpansionTile(
        key: const ValueKey('ai_capabilities_advanced_tile'),
        title: Text(l10n.aiCapabilitiesAndAdvancedTitle),
        leading: const Icon(Icons.tune),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        children: [
          _buildTriStateOverrideRow(
            context: context,
            segmentedKey: const ValueKey('ai_thinking_override_segmented'),
            title: l10n.aiCapabilityThinkingOverrideTitle,
            subtitle: l10n.aiCapabilityThinkingOverrideSubtitle,
            value: _supportsThinkingOverride,
            onChanged: (next) {
              setState(() {
                _supportsThinkingOverride = next;
                _clampThinkingLevelToAvailable();
              });
            },
          ),
          const SizedBox(height: 16),
          _buildTriStateOverrideRow(
            context: context,
            segmentedKey: const ValueKey('ai_vision_override_segmented'),
            title: l10n.aiCapabilityVisionOverrideTitle,
            subtitle: l10n.aiCapabilityVisionOverrideSubtitle,
            value: _supportsVisionOverride,
            onChanged: (next) {
              setState(() => _supportsVisionOverride = next);
            },
          ),
          const Divider(height: 28),
          TextField(
            controller: _hostOverrideController,
            decoration: InputDecoration(
              labelText: l10n.hostOverrideField,
              hintText: l10n.hostOverrideHint,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(
                  AppShapeTokens.of(context).inputRadius,
                ),
              ),
              prefixIcon: Icon(
                Icons.dns,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTriStateOverrideRow({
    required BuildContext context,
    required Key segmentedKey,
    required String title,
    required String subtitle,
    required bool? value,
    required ValueChanged<bool?> onChanged,
  }) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: theme.textTheme.titleSmall),
        const SizedBox(height: 2),
        Text(
          subtitle,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 8),
        SegmentedButton<_TriStateOverride>(
          key: segmentedKey,
          showSelectedIcon: false,
          segments: [
            ButtonSegment<_TriStateOverride>(
              value: _TriStateOverride.auto,
              label: Text(l10n.aiOverrideAuto),
            ),
            ButtonSegment<_TriStateOverride>(
              value: _TriStateOverride.supported,
              label: Text(l10n.aiOverrideSupported),
            ),
            ButtonSegment<_TriStateOverride>(
              value: _TriStateOverride.unsupported,
              label: Text(l10n.aiOverrideUnsupported),
            ),
          ],
          selected: {_TriStateOverride.fromBool(value)},
          onSelectionChanged: (selection) {
            if (selection.isNotEmpty) {
              onChanged(selection.first.toBoolOverride());
            }
          },
        ),
      ],
    );
  }

  String _thinkingLevelLabel(AppLocalizations l10n, AIThinkingLevel level) {
    return switch (level) {
      AIThinkingLevel.auto => l10n.aiThinkingLevelAuto,
      AIThinkingLevel.off => l10n.aiThinkingLevelOff,
      AIThinkingLevel.low => l10n.aiThinkingLevelLow,
      AIThinkingLevel.medium => l10n.aiThinkingLevelMedium,
      AIThinkingLevel.high => l10n.aiThinkingLevelHigh,
      AIThinkingLevel.max => l10n.aiThinkingLevelMax,
    };
  }
}

IconData _iconForKind(AIPresetKind kind) {
  switch (kind) {
    case AIPresetKind.cloud:
      return Icons.cloud_outlined;
    case AIPresetKind.local:
      return Icons.computer_outlined;
    case AIPresetKind.custom:
      return Icons.tune;
  }
}

class _CapabilityBadge extends StatelessWidget {
  const _CapabilityBadge({
    required this.label,
    required this.icon,
    required this.background,
    required this.foreground,
  });

  final String label;
  final IconData icon;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: background,
        borderRadius:
            BorderRadius.circular(AppShapeTokens.of(context).buttonRadius),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: foreground),
          const SizedBox(width: 4),
          Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(color: foreground),
          ),
        ],
      ),
    );
  }
}
