import 'package:flutter/material.dart';

import '../../constants/ai_provider_presets.dart';
import '../../gen_l10n/app_localizations.dart';
import '../../models/ai_provider_settings.dart';
import '../../services/ai_model_catalog_service.dart';
import '../../theme/theme_style.dart';
import '../../utils/ai_connection_tester.dart';

/// 服务商选择弹窗的返回结果：既可以是内置精选模板，也可以是来自 `models.dev` 的扩展服务商。
@immutable
class AIProviderPickerSelection {
  const AIProviderPickerSelection.preset(this.preset)
      : catalogProvider = null,
        catalogShard = null;

  const AIProviderPickerSelection.catalog({
    required this.catalogProvider,
    this.catalogShard,
  }) : preset = null;

  final AIProviderPreset? preset;
  final AICatalogProviderEntry? catalogProvider;
  final AICatalogProviderShard? catalogShard;
}

/// 分组 + 搜索展示内置精选服务商与 `models.dev` 更多 OpenAI 兼容服务商的选择面板。
class AIProviderCatalogPickerSheet extends StatefulWidget {
  const AIProviderCatalogPickerSheet({
    super.key,
    this.selectedPresetId,
    this.selectedProviderSlug,
    this.catalogService,
  });

  final String? selectedPresetId;
  final String? selectedProviderSlug;
  final AIModelCatalogService? catalogService;

  @override
  State<AIProviderCatalogPickerSheet> createState() =>
      _AIProviderCatalogPickerSheetState();
}

class _AIProviderCatalogPickerSheetState
    extends State<AIProviderCatalogPickerSheet> {
  final TextEditingController _searchController = TextEditingController();
  late final AIModelCatalogService _catalogService;

  List<AICatalogProviderEntry> _catalogProviders =
      const <AICatalogProviderEntry>[];
  bool _loadingCatalog = true;
  bool _selectingShard = false;
  String? _selectionError;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _catalogService = widget.catalogService ?? AIModelCatalogService.instance;
    _loadCatalog(forceRefresh: false);
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadCatalog({required bool forceRefresh}) async {
    if (mounted) {
      setState(() => _loadingCatalog = true);
    }
    final list = await _catalogService.loadCatalogProviders(
      forceRefresh: forceRefresh,
    );
    if (!mounted) return;
    setState(() {
      _catalogProviders = list;
      _loadingCatalog = false;
    });
  }

  Future<void> _selectCatalogProvider(AICatalogProviderEntry entry) async {
    if (_selectingShard) return;
    setState(() {
      _selectingShard = true;
      _selectionError = null;
    });
    final shard = await _catalogService.loadProviderShard(entry.id);
    if (!mounted) return;
    if (shard != null && !shard.protocol.isSupportedRuntime) {
      final l10n = AppLocalizations.of(context);
      setState(() {
        _selectingShard = false;
        _selectionError = l10n.aiCatalogUnsupportedProtocol;
      });
      return;
    }
    setState(() => _selectingShard = false);
    Navigator.of(context).pop(
      AIProviderPickerSelection.catalog(
        catalogProvider: entry,
        catalogShard: shard,
      ),
    );
  }

  bool _matchesPreset(AIProviderPreset preset, AppLocalizations l10n) {
    if (_query.isEmpty) return true;
    final name = preset.nameOf(l10n).toLowerCase();
    final desc = preset.descriptionOf(l10n).toLowerCase();
    final slug = (preset.modelsDevProviderId ?? '').toLowerCase();
    return name.contains(_query) ||
        desc.contains(_query) ||
        preset.id.toLowerCase().contains(_query) ||
        slug.contains(_query);
  }

  bool _matchesCatalogEntry(AICatalogProviderEntry entry) {
    if (_query.isEmpty) return true;
    return entry.name.toLowerCase().contains(_query) ||
        entry.id.toLowerCase().contains(_query);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final shape = AppShapeTokens.of(context);
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;

    final cloudPresets = AIProviderPresets.ofKind(AIPresetKind.cloud)
        .where((p) => _matchesPreset(p, l10n))
        .toList(growable: false);
    final localPresets = AIProviderPresets.ofKind(AIPresetKind.local)
        .where((p) => _matchesPreset(p, l10n))
        .toList(growable: false);
    final customPresets = AIProviderPresets.ofKind(AIPresetKind.custom)
        .where((p) => _matchesPreset(p, l10n))
        .toList(growable: false);
    final filteredCatalog =
        _catalogProviders.where(_matchesCatalogEntry).toList(growable: false);

    return Padding(
      padding: EdgeInsets.only(bottom: keyboardInset),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.82,
        maxChildSize: 0.94,
        builder: (context, scrollController) {
          return Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 12, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        l10n.selectProviderTemplate,
                        style: theme.textTheme.titleLarge,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      tooltip: l10n.aiProviderCatalogRefreshTooltip,
                      onPressed: _loadingCatalog
                          ? null
                          : () => _loadCatalog(forceRefresh: true),
                      icon: const Icon(Icons.refresh),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                child: TextField(
                  key: const ValueKey('ai_provider_search_field'),
                  controller: _searchController,
                  onChanged: (value) =>
                      setState(() => _query = value.trim().toLowerCase()),
                  decoration: InputDecoration(
                    hintText: l10n.aiProviderSearchHint,
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: l10n.clear,
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              _searchController.clear();
                              setState(() => _query = '');
                            },
                          ),
                    isDense: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(shape.inputRadius),
                    ),
                  ),
                ),
              ),
              if (_selectingShard) const LinearProgressIndicator(minHeight: 2),
              if (_selectionError != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                  child: Row(
                    children: [
                      Icon(
                        Icons.error_outline,
                        size: 16,
                        color: theme.colorScheme.error,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _selectionError!,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.error,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: ListView(
                  controller: scrollController,
                  padding: const EdgeInsets.only(bottom: 24),
                  children: [
                    if (cloudPresets.isNotEmpty) ...[
                      _buildGroupHeader(context, l10n.providerGroupCloud),
                      for (final preset in cloudPresets)
                        _buildPresetTile(context, preset),
                    ],
                    if (localPresets.isNotEmpty) ...[
                      _buildGroupHeader(context, l10n.providerGroupLocal),
                      for (final preset in localPresets)
                        _buildPresetTile(context, preset),
                    ],
                    _buildGroupHeader(
                      context,
                      l10n.aiProviderMoreFromCatalogGroup,
                    ),
                    if (_loadingCatalog && _catalogProviders.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 20,
                          vertical: 12,
                        ),
                        child: Row(
                          children: [
                            const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                l10n.aiProviderCatalogLoading,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ),
                      )
                    else if (filteredCatalog.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 20,
                          vertical: 8,
                        ),
                        child: Text(
                          l10n.aiProviderCatalogEmpty,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      )
                    else
                      for (final entry in filteredCatalog)
                        _buildCatalogTile(context, entry),
                    if (customPresets.isNotEmpty) ...[
                      _buildGroupHeader(context, l10n.providerGroupCustom),
                      for (final preset in customPresets)
                        _buildPresetTile(context, preset),
                    ],
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildGroupHeader(BuildContext context, String label) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 14, 20, 4),
      child: Text(
        label,
        style: theme.textTheme.labelLarge?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }

  Widget _buildPresetTile(BuildContext context, AIProviderPreset preset) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final isSelected = preset.id == widget.selectedPresetId;

    return ListTile(
      leading: Icon(
        _iconForPresetKind(preset.kind),
        color: isSelected ? theme.colorScheme.primary : null,
      ),
      title: Row(
        children: [
          Flexible(child: Text(preset.nameOf(l10n))),
          if (preset.recommended) ...[
            const SizedBox(width: 8),
            _SheetBadge(
              label: l10n.recommendedBadge,
              background: theme.colorScheme.primaryContainer,
              foreground: theme.colorScheme.onPrimaryContainer,
            ),
          ],
        ],
      ),
      subtitle: Text(preset.descriptionOf(l10n)),
      trailing: isSelected
          ? Icon(Icons.check, color: theme.colorScheme.primary)
          : null,
      onTap: () => Navigator.of(context).pop(
        AIProviderPickerSelection.preset(preset),
      ),
    );
  }

  Widget _buildCatalogTile(BuildContext context, AICatalogProviderEntry entry) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final isSelected = widget.selectedPresetId == null &&
        widget.selectedProviderSlug?.toLowerCase() == entry.id.toLowerCase();

    return ListTile(
      key: ValueKey('ai_catalog_provider_${entry.id}'),
      leading: Icon(
        Icons.hub_outlined,
        color: isSelected ? theme.colorScheme.primary : null,
      ),
      title: Text(entry.name),
      subtitle: Text(
        '${entry.id} · ${l10n.aiProviderCatalogModelCount(entry.modelCount)}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: isSelected
          ? Icon(Icons.check, color: theme.colorScheme.primary)
          : null,
      onTap: () => _selectCatalogProvider(entry),
    );
  }
}

enum _ModelCapabilityFilter { all, thinking, vision }

/// 模型选择弹窗：合并 `models.dev` 分片目录、服务商实时 `/v1/models` 与离线预设兜底。
class AIModelCatalogPickerSheet extends StatefulWidget {
  const AIModelCatalogPickerSheet({
    super.key,
    required this.draftProvider,
    this.preset,
    this.providerSlug,
    this.selectedModelId,
    this.catalogService,
  });

  final AIProviderSettings draftProvider;
  final AIProviderPreset? preset;
  final String? providerSlug;
  final String? selectedModelId;
  final AIModelCatalogService? catalogService;

  @override
  State<AIModelCatalogPickerSheet> createState() =>
      _AIModelCatalogPickerSheetState();
}

class _AIModelCatalogPickerSheetState extends State<AIModelCatalogPickerSheet> {
  final TextEditingController _searchController = TextEditingController();
  late final AIModelCatalogService _catalogService;

  List<AICatalogModelEntry> _catalogModels = const <AICatalogModelEntry>[];
  List<AICatalogModelEntry> _remoteModels = const <AICatalogModelEntry>[];
  AICatalogProviderShard? _loadedShard;
  bool _loadingCatalog = true;
  bool _fetchingRemote = false;
  String? _statusMessage;
  bool _statusIsError = false;
  String _query = '';
  _ModelCapabilityFilter _filter = _ModelCapabilityFilter.all;

  @override
  void initState() {
    super.initState();
    _catalogService = widget.catalogService ?? AIModelCatalogService.instance;
    _loadCatalogModels(forceRefresh: false);
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  String? get _effectiveModelsDevSlug {
    final presetSlug = widget.preset?.modelsDevProviderId;
    if (presetSlug != null && presetSlug.isNotEmpty) return presetSlug;
    final explicit = widget.providerSlug?.trim();
    if (explicit != null && explicit.isNotEmpty) {
      final matched = AIProviderPresets.bySlugOrId(explicit);
      if (matched?.modelsDevProviderId != null) {
        return matched!.modelsDevProviderId;
      }
      return explicit;
    }
    return null;
  }

  Future<void> _loadCatalogModels({required bool forceRefresh}) async {
    if (mounted) {
      setState(() => _loadingCatalog = true);
    }

    final slug = _effectiveModelsDevSlug;
    AICatalogProviderShard? shard;
    if (slug != null && slug.isNotEmpty) {
      shard = await _catalogService.loadProviderShard(
        slug,
        forceRefresh: forceRefresh,
      );
    }

    final fallback =
        AIModelCatalogService.buildPresetFallbackModels(widget.preset);
    final merged = <String, AICatalogModelEntry>{};
    if (shard != null) {
      for (final m in shard.models) {
        merged[m.id.toLowerCase()] = m;
      }
    }
    for (final m in fallback) {
      merged.putIfAbsent(m.id.toLowerCase(), () => m);
    }

    if (!mounted) return;
    setState(() {
      _loadedShard = shard;
      _catalogModels = merged.values.toList(growable: false);
      _loadingCatalog = false;
    });
  }

  String _formatFetchError(Object error, AppLocalizations l10n) {
    if (error is AICatalogFetchException) {
      return switch (error.kind) {
        AICatalogFetchErrorKind.insecureUrl => l10n.invalidUrl,
        AICatalogFetchErrorKind.httpStatus => 'HTTP ${error.statusCode ?? 0}',
        AICatalogFetchErrorKind.apiError =>
          error.detail ?? l10n.operationFailedSimple,
        AICatalogFetchErrorKind.invalidPayload =>
          l10n.aiModelFetchRemoteInvalidPayload,
      };
    }
    return AIConnectionTester.formatError(error, l10n);
  }

  Future<void> _fetchRemoteModels() async {
    final l10n = AppLocalizations.of(context);
    final url = widget.draftProvider.apiUrl.trim();
    if (url.isEmpty) {
      setState(() {
        _statusMessage = l10n.aiModelFetchRemoteNeedUrl;
        _statusIsError = true;
      });
      return;
    }
    setState(() {
      _fetchingRemote = true;
      _statusMessage = null;
      _statusIsError = false;
    });
    try {
      final baseModels = await _catalogService.loadBaseModelsIndex();
      final fetched = await _catalogService.fetchRemoteProviderModels(
        widget.draftProvider,
        providerShard: _loadedShard,
        baseModels: baseModels,
      );
      if (!mounted) return;
      setState(() {
        _remoteModels = fetched;
        _fetchingRemote = false;
        _statusMessage = l10n.aiModelFetchRemoteSuccess(fetched.length);
        _statusIsError = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _fetchingRemote = false;
        _statusMessage =
            l10n.aiModelFetchRemoteFailed(_formatFetchError(e, l10n));
        _statusIsError = true;
      });
    }
  }

  List<AICatalogModelEntry> get _combinedModels {
    final byId = <String, AICatalogModelEntry>{};
    for (final m in _remoteModels) {
      byId[m.id.toLowerCase()] = m;
    }
    for (final m in _catalogModels) {
      byId.putIfAbsent(m.id.toLowerCase(), () => m);
    }
    return byId.values.where((entry) {
      if (_filter == _ModelCapabilityFilter.thinking &&
          !entry.supportsThinking) {
        return false;
      }
      if (_filter == _ModelCapabilityFilter.vision && !entry.supportsVision) {
        return false;
      }
      if (_query.isEmpty) return true;
      return entry.id.toLowerCase().contains(_query) ||
          entry.name.toLowerCase().contains(_query);
    }).toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final shape = AppShapeTokens.of(context);
    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final models = _combinedModels;

    return Padding(
      padding: EdgeInsets.only(bottom: keyboardInset),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.84,
        maxChildSize: 0.94,
        builder: (context, scrollController) {
          return Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 12, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        l10n.aiModelPickerTitle,
                        style: theme.textTheme.titleLarge,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      tooltip: l10n.aiProviderCatalogRefreshTooltip,
                      onPressed: _loadingCatalog
                          ? null
                          : () => _loadCatalogModels(forceRefresh: true),
                      icon: const Icon(Icons.refresh),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: TextField(
                  key: const ValueKey('ai_model_search_field'),
                  controller: _searchController,
                  onChanged: (value) =>
                      setState(() => _query = value.trim().toLowerCase()),
                  decoration: InputDecoration(
                    hintText: l10n.aiModelSearchHint,
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: l10n.clear,
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              _searchController.clear();
                              setState(() => _query = '');
                            },
                          ),
                    isDense: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(shape.inputRadius),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      ChoiceChip(
                        label: Text(l10n.aiModelFilterAll),
                        selected: _filter == _ModelCapabilityFilter.all,
                        onSelected: (_) => setState(
                          () => _filter = _ModelCapabilityFilter.all,
                        ),
                      ),
                      ChoiceChip(
                        key: const ValueKey('ai_model_filter_thinking'),
                        label: Text(l10n.aiModelFilterThinking),
                        selected: _filter == _ModelCapabilityFilter.thinking,
                        onSelected: (_) => setState(
                          () => _filter = _ModelCapabilityFilter.thinking,
                        ),
                      ),
                      ChoiceChip(
                        key: const ValueKey('ai_model_filter_vision'),
                        label: Text(l10n.aiModelFilterVision),
                        selected: _filter == _ModelCapabilityFilter.vision,
                        onSelected: (_) => setState(
                          () => _filter = _ModelCapabilityFilter.vision,
                        ),
                      ),
                      ActionChip(
                        key: const ValueKey('ai_fetch_remote_models_button'),
                        avatar: _fetchingRemote
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(
                                Icons.cloud_download_outlined,
                                size: 16,
                              ),
                        label: Text(l10n.aiModelFetchRemoteButton),
                        onPressed: _fetchingRemote ? null : _fetchRemoteModels,
                      ),
                    ],
                  ),
                ),
              ),
              if (_statusMessage != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                  child: Container(
                    key: const ValueKey('ai_model_picker_status_banner'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: _statusIsError
                          ? theme.colorScheme.errorContainer
                          : theme.colorScheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(shape.cardRadius),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          _statusIsError
                              ? Icons.error_outline
                              : Icons.check_circle_outline,
                          size: 16,
                          color: _statusIsError
                              ? theme.colorScheme.onErrorContainer
                              : theme.colorScheme.onSecondaryContainer,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _statusMessage!,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: _statusIsError
                                  ? theme.colorScheme.onErrorContainer
                                  : theme.colorScheme.onSecondaryContainer,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: l10n.close,
                          visualDensity: VisualDensity.compact,
                          iconSize: 16,
                          onPressed: () =>
                              setState(() => _statusMessage = null),
                          icon: Icon(
                            Icons.close,
                            color: _statusIsError
                                ? theme.colorScheme.onErrorContainer
                                : theme.colorScheme.onSecondaryContainer,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              if (_loadingCatalog || _fetchingRemote)
                const LinearProgressIndicator(minHeight: 2),
              Expanded(
                child: models.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: (_loadingCatalog || _fetchingRemote)
                              ? Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const SizedBox(
                                      width: 24,
                                      height: 24,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    Text(
                                      _fetchingRemote
                                          ? l10n.aiModelFetchingRemote
                                          : l10n.aiProviderCatalogLoading,
                                      textAlign: TextAlign.center,
                                      style:
                                          theme.textTheme.bodyMedium?.copyWith(
                                        color:
                                            theme.colorScheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                )
                              : Text(
                                  l10n.aiModelPickerEmpty,
                                  textAlign: TextAlign.center,
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                        ),
                      )
                    : ListView.separated(
                        controller: scrollController,
                        padding: const EdgeInsets.only(bottom: 24),
                        itemCount: models.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (context, index) =>
                            _buildModelTile(context, models[index]),
                      ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildModelTile(BuildContext context, AICatalogModelEntry entry) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final isSelected =
        widget.selectedModelId?.trim().toLowerCase() == entry.id.toLowerCase();
    final contextLabel = formatModelContextWindow(entry.metadata.contextWindow);

    return ListTile(
      key: ValueKey('ai_catalog_model_${entry.id}'),
      title: Text(
        entry.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (entry.name != entry.id)
            Text(
              entry.id,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              if (entry.isFromRemoteModels)
                _SheetBadge(
                  label: l10n.aiModelSourceRemoteBadge,
                  background: theme.colorScheme.primaryContainer,
                  foreground: theme.colorScheme.onPrimaryContainer,
                ),
              if (entry.supportsThinking)
                _SheetBadge(
                  label: l10n.aiCapabilityThinkingBadge,
                  background: theme.colorScheme.secondaryContainer,
                  foreground: theme.colorScheme.onSecondaryContainer,
                ),
              if (entry.supportsVision)
                _SheetBadge(
                  label: l10n.aiCapabilityVisionBadge,
                  background: theme.colorScheme.tertiaryContainer,
                  foreground: theme.colorScheme.onTertiaryContainer,
                ),
              if (entry.supportsTools)
                _SheetBadge(
                  label: l10n.aiCapabilityToolsBadge,
                  background: theme.colorScheme.surfaceContainerHighest,
                  foreground: theme.colorScheme.onSurfaceVariant,
                ),
              if (contextLabel != null)
                _SheetBadge(
                  label: l10n.aiModelContextBadge(contextLabel),
                  background: theme.colorScheme.surfaceContainerHighest,
                  foreground: theme.colorScheme.onSurfaceVariant,
                ),
              if (entry.isDeprecated)
                _SheetBadge(
                  label: l10n.aiModelDeprecatedBadge,
                  background: theme.colorScheme.errorContainer,
                  foreground: theme.colorScheme.onErrorContainer,
                ),
            ],
          ),
        ],
      ),
      trailing: isSelected
          ? Icon(Icons.check, color: theme.colorScheme.primary)
          : null,
      onTap: () => Navigator.of(context).pop(entry),
    );
  }
}

/// 将上下文 token 窗口格式化为简洁标签（例如 `128K`、`1M`）。
String? formatModelContextWindow(int? tokens) {
  if (tokens == null || tokens <= 0) return null;
  if (tokens >= 1000000) {
    final millions = tokens / 1000000;
    final formatted = millions == millions.roundToDouble()
        ? millions.toInt().toString()
        : millions.toStringAsFixed(1);
    return '${formatted}M';
  }
  if (tokens >= 1000) {
    final k = (tokens / 1000).round();
    return '${k}K';
  }
  return '$tokens';
}

IconData _iconForPresetKind(AIPresetKind kind) {
  switch (kind) {
    case AIPresetKind.cloud:
      return Icons.cloud_outlined;
    case AIPresetKind.local:
      return Icons.computer_outlined;
    case AIPresetKind.custom:
      return Icons.tune;
  }
}

class _SheetBadge extends StatelessWidget {
  const _SheetBadge({
    required this.label,
    required this.background,
    required this.foreground,
  });

  final String label;
  final Color background;
  final Color foreground;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: background,
        borderRadius:
            BorderRadius.circular(AppShapeTokens.of(context).buttonRadius),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(color: foreground),
      ),
    );
  }
}
