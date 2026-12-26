import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:thoughtecho/models/ai_model_metadata.dart';
import 'package:thoughtecho/models/ai_provider_settings.dart';
import 'package:thoughtecho/services/ai_model_catalog_service.dart';
import 'package:thoughtecho/services/openai_stream_service.dart';

void main() {
  late Directory tempCacheDir;

  setUp(() async {
    tempCacheDir = await Directory.systemTemp.createTemp('ai_catalog_test_');
  });

  tearDown(() async {
    if (await tempCacheDir.exists()) {
      await tempCacheDir.delete(recursive: true);
    }
  });

  group('AIModelCatalogService.loadCatalogProviders', () {
    test(
        'parses v2 index.json, excludes featured presets, non-OpenAI native, non-chat, and zero-model providers, and sorts deterministically',
        () async {
      final requestedUris = <Uri>[];
      final indexPayload = <String, dynamic>{
        'providers': <String, dynamic>{
          // Featured presets — must be excluded
          'openai': <String, dynamic>{
            'name': 'OpenAI',
            'model_count': 40,
            'types': ['chat'],
            'env': ['OPENAI_API_KEY'],
          },
          'openrouter': <String, dynamic>{
            'name': 'OpenRouter',
            'model_count': 300,
            'types': ['chat'],
            'env': ['OPENROUTER_API_KEY'],
          },
          'google': <String, dynamic>{
            'name': 'Google',
            'model_count': 20,
            'types': ['chat'],
            'env': ['GEMINI_API_KEY'],
          },
          'alibaba-cn': <String, dynamic>{
            'name': 'Alibaba Cloud',
            'model_count': 50,
            'types': ['chat'],
            'env': ['DASHSCOPE_API_KEY'],
          },
          // Excluded non-OpenAI native / OAuth providers
          'anthropic': <String, dynamic>{
            'name': 'Anthropic',
            'model_count': 15,
            'types': ['chat'],
            'env': ['ANTHROPIC_API_KEY'],
          },
          'amazon-bedrock': <String, dynamic>{
            'name': 'Amazon Bedrock',
            'model_count': 80,
            'types': ['chat'],
            'env': ['AWS_ACCESS_KEY_ID'],
          },
          'azure': <String, dynamic>{
            'name': 'Azure OpenAI',
            'model_count': 45,
            'types': ['chat'],
            'env': ['AZURE_API_KEY'],
          },
          'github-copilot': <String, dynamic>{
            'name': 'GitHub Copilot',
            'model_count': 12,
            'types': ['chat'],
          },
          // Pure non-chat provider — must be excluded
          'voyage-embed': <String, dynamic>{
            'name': 'Voyage Embed',
            'model_count': 6,
            'types': ['embedding', 'reranking'],
            'env': ['VOYAGE_API_KEY'],
          },
          // Zero models — must be excluded
          'empty-provider': <String, dynamic>{
            'name': 'Empty Provider',
            'model_count': 0,
            'types': ['chat'],
          },
          // Valid OpenAI-compatible catalog providers
          'groq': <String, dynamic>{
            'name': 'Groq',
            'doc': 'https://console.groq.com/docs',
            'hash': 'hash-groq',
            'model_count': 25,
            'types': ['chat', 'audio'],
            'env': ['GROQ_API_KEY'],
          },
          'togetherai': <String, dynamic>{
            'name': 'Together AI',
            'doc': 'https://docs.together.ai',
            'hash': 'hash-together',
            'model_count': 60,
            'types': ['chat', 'embedding'],
            'env': ['TOGETHER_API_KEY'],
          },
          'local-open-gw': <String, dynamic>{
            'name': 'Alpha Local Gateway',
            'model_count': 25,
            'types': ['chat'],
            'env': <String>[],
          },
        },
      };

      final service = AIModelCatalogService(
        httpClientFactory: () => MockClient((request) async {
          requestedUris.add(request.url);
          return http.Response(
            jsonEncode(indexPayload),
            200,
            headers: {'content-type': 'application/json', 'etag': '"idx-v1"'},
          );
        }),
        cacheDirProvider: () async => tempCacheDir,
      );

      final providers = await service.loadCatalogProviders();

      expect(requestedUris, [AIModelCatalogService.v2IndexUri]);
      expect(
        providers.map((p) => p.id).toList(),
        // Sorted by modelCount DESC, then name ASC (Alpha Local Gateway < Groq)
        ['togetherai', 'local-open-gw', 'groq'],
      );
      expect(providers[0].name, 'Together AI');
      expect(providers[0].docUrl, 'https://docs.together.ai');
      expect(providers[0].hash, 'hash-together');
      expect(providers[0].modelCount, 60);
      expect(providers[0].requiresApiKey, isTrue);

      expect(providers[1].requiresApiKey, isFalse);
      expect(providers[1].envKeys, isEmpty);
      expect(providers[2].types, ['chat', 'audio']);
    });

    test('hits disk cache within TTL without making an HTTP request', () async {
      var now = DateTime.utc(2026, 8, 1, 10, 0);
      var httpCalls = 0;

      AIModelCatalogService buildService() => AIModelCatalogService(
            httpClientFactory: () => MockClient((request) async {
              httpCalls++;
              return http.Response(
                jsonEncode({
                  'providers': {
                    'groq': {
                      'name': 'Groq',
                      'model_count': 18,
                      'types': ['chat'],
                      'env': ['GROQ_API_KEY'],
                    },
                  },
                }),
                200,
                headers: {'etag': '"etag-1"'},
              );
            }),
            cacheDirProvider: () async => tempCacheDir,
            clock: () => now,
            cacheTtl: const Duration(hours: 24),
          );

      final firstService = buildService();
      final first = await firstService.loadCatalogProviders();
      expect(first, hasLength(1));
      expect(first.single.id, 'groq');
      expect(httpCalls, 1);

      // Fresh instance (empty memory cache) 6 hours later -> disk TTL hit, 0 HTTP calls.
      now = now.add(const Duration(hours: 6));
      final secondService = buildService();
      final second = await secondService.loadCatalogProviders();
      expect(second, hasLength(1));
      expect(second.single.id, 'groq');
      expect(httpCalls, 1);
    });

    test(
        'sends If-None-Match after TTL expiry and refreshes TTL on HTTP 304 Not Modified',
        () async {
      var now = DateTime.utc(2026, 8, 1, 10, 0);
      var httpCalls = 0;
      final capturedIfNoneMatch = <String?>[];

      AIModelCatalogService buildService() => AIModelCatalogService(
            httpClientFactory: () => MockClient((request) async {
              httpCalls++;
              capturedIfNoneMatch.add(request.headers['If-None-Match']);
              if (httpCalls == 1) {
                return http.Response(
                  jsonEncode({
                    'providers': {
                      'mistral': {
                        'name': 'Mistral',
                        'model_count': 14,
                        'types': ['chat'],
                        'env': ['MISTRAL_API_KEY'],
                      },
                    },
                  }),
                  200,
                  headers: {'etag': '"v2-etag-abc"'},
                );
              }
              return http.Response(
                '',
                304,
                headers: {'etag': '"v2-etag-def"'},
              );
            }),
            cacheDirProvider: () async => tempCacheDir,
            clock: () => now,
            cacheTtl: const Duration(hours: 12),
          );

      final service = buildService();
      final initial = await service.loadCatalogProviders();
      expect(initial.single.id, 'mistral');
      expect(capturedIfNoneMatch, [null]);

      // Expire TTL and clear memory cache to force conditional disk revalidation.
      now = now.add(const Duration(hours: 13));
      service.clearMemoryCache();

      final revalidated = await service.loadCatalogProviders();
      expect(revalidated.single.id, 'mistral');
      expect(httpCalls, 2);
      expect(capturedIfNoneMatch, [null, '"v2-etag-abc"']);

      // 304 refreshed fetchedAt -> 1 hour later a new instance hits disk cache without HTTP.
      now = now.add(const Duration(hours: 1));
      final thirdService = buildService();
      final cachedAgain = await thirdService.loadCatalogProviders();
      expect(cachedAgain.single.id, 'mistral');
      expect(httpCalls, 2);

      // Force refresh sends the updated ETag returned by the 304 response.
      await thirdService.loadCatalogProviders(forceRefresh: true);
      expect(httpCalls, 3);
      expect(capturedIfNoneMatch.last, '"v2-etag-def"');
    });

    test('falls back to stale disk cache on HTTP 500 or transport exception',
        () async {
      var now = DateTime.utc(2026, 8, 1, 10, 0);
      var mode = 'ok';

      AIModelCatalogService buildService() => AIModelCatalogService(
            httpClientFactory: () => MockClient((request) async {
              if (mode == 'ok') {
                return http.Response(
                  jsonEncode({
                    'providers': {
                      'fireworks-ai': {
                        'name': 'Fireworks AI',
                        'model_count': 33,
                        'types': ['chat'],
                        'env': ['FIREWORKS_API_KEY'],
                      },
                    },
                  }),
                  200,
                  headers: {'etag': '"fw-1"'},
                );
              }
              if (mode == '500') {
                return http.Response('Internal Server Error', 500);
              }
              throw http.ClientException('Network unreachable');
            }),
            cacheDirProvider: () async => tempCacheDir,
            clock: () => now,
            cacheTtl: const Duration(hours: 1),
          );

      final seeded = await buildService().loadCatalogProviders();
      expect(seeded.single.id, 'fireworks-ai');

      // Advance past TTL and simulate HTTP 500 -> returns stale cached data.
      now = now.add(const Duration(hours: 2));
      mode = '500';
      final on500 = await buildService().loadCatalogProviders();
      expect(on500.single.id, 'fireworks-ai');

      // Simulate offline exception -> still returns stale cached data.
      mode = 'throw';
      final onOffline = await buildService().loadCatalogProviders();
      expect(onOffline.single.id, 'fireworks-ai');
    });
  });

  group('AIModelCatalogService.loadProviderShard', () {
    test(
        'parses v2 provider shard reasoning effort/toggle, MIME vision modalities, filters non-chat models, and sorts active before deprecated',
        () async {
      final shardPayload = <String, dynamic>{
        'id': 'acme-ai',
        'name': 'Acme AI',
        'api': 'https://api.acme.example/v1',
        'doc': 'https://docs.acme.example',
        'npm': '@ai-sdk/openai-compatible',
        'env': ['ACME_API_KEY'],
        'models': <String, dynamic>{
          'acme-reasoner-pro': <String, dynamic>{
            'name': 'Acme Reasoner Pro',
            'type': 'chat',
            'capabilities': <String, dynamic>{
              'reasoning': <String, dynamic>{
                'supported': true,
                'effort': ['low', 'medium', 'high', 'max'],
                'toggle': false,
              },
              'tools': <String, dynamic>{'supported': true},
              'temperature': false,
            },
            'modalities': <String, dynamic>{
              'input': ['text', 'image/png', 'image/jpeg'],
              'output': ['text'],
            },
            'limit': <String, dynamic>{
              'context': 256000,
              'output': 32768,
            },
            'cost': <String, dynamic>{
              'text': <String, dynamic>{
                'input': <String, dynamic>{
                  'price': 2.5,
                  'cache': <String, dynamic>{'read': 0.5},
                },
                'output': <String, dynamic>{'price': 10.0},
              },
            },
            'api': <String, dynamic>{
              'chat-completions': <String, dynamic>{
                'compatibility': <String, dynamic>{
                  'reasoning_field': 'reasoning_content',
                },
              },
            },
          },
          'acme-legacy-chat': <String, dynamic>{
            'name': 'Acme Legacy Chat',
            'status': 'deprecated',
            'capabilities': <String, dynamic>{
              'reasoning': <String, dynamic>{
                'supported': true,
                'toggle': true,
              },
            },
            'modalities': <String, dynamic>{
              'input': ['text'],
              'output': ['text'],
            },
          },
          'acme-fast-chat': <String, dynamic>{
            'name': 'Acme Fast Chat',
            'capabilities': <String, dynamic>{
              'reasoning': false,
              'tools': true,
            },
            'modalities': <String, dynamic>{
              'input': ['text'],
              'output': ['text'],
            },
          },
          // Filtered out by explicit v2 non-chat type
          'acme-embed-v2': <String, dynamic>{
            'name': 'Acme Embed v2',
            'type': 'embedding',
          },
          'acme-tts-v1': <String, dynamic>{
            'name': 'Acme TTS',
            'type': 'audio',
          },
          // Filtered out by model ID non-chat heuristic even without type field
          'text-embedding-3-large': <String, dynamic>{
            'name': 'Text Embedding 3 Large',
          },
          'whisper-1': <String, dynamic>{
            'name': 'Whisper',
          },
        },
      };

      final requestedUris = <Uri>[];
      final service = AIModelCatalogService(
        httpClientFactory: () => MockClient((request) async {
          requestedUris.add(request.url);
          return http.Response(jsonEncode(shardPayload), 200);
        }),
        cacheDirProvider: () async => tempCacheDir,
      );

      final shard = await service.loadProviderShard('acme-ai');

      expect(
          requestedUris, [AIModelCatalogService.providerShardUri('acme-ai')]);
      expect(shard, isNotNull);
      expect(shard!.id, 'acme-ai');
      expect(shard.apiUrl, 'https://api.acme.example/v1');
      expect(shard.protocol, AIProtocolType.openAICompatible);
      expect(shard.requiresApiKey, isTrue);

      // Non-chat models excluded; active sorted alphabetically before deprecated.
      expect(
        shard.models.map((m) => m.id).toList(),
        ['acme-fast-chat', 'acme-reasoner-pro', 'acme-legacy-chat'],
      );

      final reasoner = shard.models[1];
      expect(reasoner.supportsThinking, isTrue);
      expect(reasoner.supportsVision, isTrue);
      expect(reasoner.supportsTools, isTrue);
      expect(reasoner.isDeprecated, isFalse);
      expect(
          reasoner.metadata.reasoningEfforts, ['low', 'medium', 'high', 'max']);
      expect(reasoner.metadata.reasoningToggle, isFalse);
      expect(reasoner.metadata.supportsDisablingThinking, isFalse);
      expect(
        reasoner.metadata.supportedThinkingLevels,
        [
          AIThinkingLevel.auto,
          AIThinkingLevel.low,
          AIThinkingLevel.medium,
          AIThinkingLevel.high,
          AIThinkingLevel.max,
        ],
      );
      expect(reasoner.metadata.temperature, isFalse);
      expect(reasoner.metadata.reasoningField, 'reasoning_content');
      expect(reasoner.metadata.contextWindow, 256000);
      expect(reasoner.metadata.maxOutputTokens, 32768);
      expect(reasoner.metadata.inputCostPerMillion, 2.5);
      expect(reasoner.metadata.outputCostPerMillion, 10.0);
      expect(reasoner.metadata.cacheReadCostPerMillion, 0.5);

      final fast = shard.models[0];
      expect(fast.supportsThinking, isFalse);
      expect(fast.supportsVision, isFalse);

      final deprecated = shard.models[2];
      expect(deprecated.isDeprecated, isTrue);
      expect(deprecated.metadata.reasoningToggle, isTrue);
      expect(deprecated.metadata.supportsDisablingThinking, isTrue);
    });

    test('marks preset suggested models first ahead of other active models',
        () {
      final shard = AIModelCatalogService.parseProviderShardJson(
        <String, dynamic>{
          'id': 'deepseek',
          'name': 'DeepSeek',
          'models': <String, dynamic>{
            'deepseek-alpha': <String, dynamic>{'name': 'DeepSeek Alpha'},
            'deepseek-reasoner': <String, dynamic>{
              'name': 'DeepSeek Reasoner',
              'reasoning': true,
            },
            'deepseek-old': <String, dynamic>{
              'name': 'DeepSeek Old',
              'status': 'deprecated',
            },
          },
        },
        fallbackProviderId: 'deepseek',
      );

      expect(
        shard.models.map((m) => m.id).toList(),
        ['deepseek-reasoner', 'deepseek-alpha', 'deepseek-old'],
      );
      expect(shard.models.first.isSuggested, isTrue);
      expect(shard.apiUrl, 'https://api.deepseek.com/v1');
    });
  });

  group('AIModelCatalogService.loadBaseModelsIndex & normalizeModelLookupKey',
      () {
    test('normalizeModelLookupKey strips provider namespace and colon tags',
        () {
      expect(
        AIModelCatalogService.normalizeModelLookupKey('openai/gpt-5'),
        'gpt-5',
      );
      expect(
        AIModelCatalogService.normalizeModelLookupKey(
          'openrouter/anthropic/claude-sonnet-4.5:free',
        ),
        'claude-sonnet-4.5',
      );
      expect(
        AIModelCatalogService.normalizeModelLookupKey('  Qwen3:8b  '),
        'qwen3',
      );
      expect(AIModelCatalogService.normalizeModelLookupKey('   '), '');
    });

    test(
        'normalized leaf fallback strips aggressive reasoningEfforts and reasoningToggle while keeping read-only capabilities',
        () async {
      final basePayload = <String, dynamic>{
        'openai/o3-mini': <String, dynamic>{
          'name': 'o3-mini',
          'capabilities': <String, dynamic>{
            'reasoning': <String, dynamic>{
              'supported': true,
              'effort': ['low', 'medium', 'high', 'xhigh'],
              'toggle': false,
            },
            'tools': true,
          },
          'modalities': <String, dynamic>{
            'input': ['text', 'image/png'],
            'output': ['text'],
          },
          'limit': <String, dynamic>{'context': 200000, 'output': 100000},
        },
      };

      final service = AIModelCatalogService(
        httpClientFactory: () => MockClient((request) async {
          expect(request.url, AIModelCatalogService.baseModelsUri);
          return http.Response(jsonEncode(basePayload), 200);
        }),
        cacheDirProvider: () async => tempCacheDir,
      );

      final index = await service.loadBaseModelsIndex();

      // Exact key preserves full metadata including provider-specific efforts & toggle.
      final exact = index['openai/o3-mini'];
      expect(exact, isNotNull);
      expect(exact!.reasoning, isTrue);
      expect(exact.reasoningEfforts, ['low', 'medium', 'high', 'xhigh']);
      expect(exact.reasoningToggle, isFalse);

      // Normalized leaf key strips aggressive reasoningEfforts & reasoningToggle.
      final leaf = index['o3-mini'];
      expect(leaf, isNotNull);
      expect(leaf!.reasoning, isTrue);
      expect(leaf.supportsVision, isTrue);
      expect(leaf.toolCall, isTrue);
      expect(leaf.contextWindow, 200000);
      expect(leaf.reasoningEfforts, isEmpty);
      expect(leaf.reasoningToggle, isNull);

      // lookupCachedMetadata resolves custom relay/tag ID via normalized leaf.
      final relayLookup = service.lookupCachedMetadata('my-relay/o3-mini:beta');
      expect(relayLookup, isNotNull);
      expect(relayLookup!.reasoning, isTrue);
      expect(relayLookup.reasoningEfforts, isEmpty);
      expect(relayLookup.reasoningToggle, isNull);
    });
  });

  group('AIModelCatalogService.fetchRemoteProviderModels', () {
    test(
        'parses OpenAI and OpenRouter /v1/models payloads, merges shard & base metadata, and filters non-chat models',
        () async {
      late http.Request capturedRequest;
      final remotePayload = <String, dynamic>{
        'data': <dynamic>[
          <String, dynamic>{
            'id': 'anthropic/claude-sonnet-4.5',
            'name': 'Claude Sonnet 4.5 (Remote)',
            'context_length': 200000,
            'architecture': <String, dynamic>{
              'input_modalities': ['text', 'image'],
              'output_modalities': ['text'],
            },
            'supported_parameters': ['reasoning', 'tools', 'temperature'],
            'top_provider': <String, dynamic>{
              'context_length': 200000,
              'max_completion_tokens': 64000,
            },
          },
          // Standard minimal OpenAI entry — enriched by baseModels leaf fallback
          <String, dynamic>{
            'id': 'custom-proxy/gpt-5:free',
            'object': 'model',
          },
          // Duplicate case-insensitive ID — must be deduplicated
          <String, dynamic>{
            'id': 'ANTHROPIC/CLAUDE-SONNET-4.5',
          },
          // Non-chat models — must be filtered out
          <String, dynamic>{'id': 'openai/text-embedding-3-large'},
          <String, dynamic>{'id': 'openai/whisper-1'},
          <String, dynamic>{'id': 'baai/bge-m3'},
        ],
      };

      final providerShard = AICatalogProviderShard(
        id: 'openrouter',
        name: 'OpenRouter',
        models: [
          AICatalogModelEntry(
            id: 'anthropic/claude-sonnet-4.5',
            name: 'Claude Sonnet 4.5',
            isSuggested: true,
            metadata: const AIModelMetadata(
              modelsDevProviderId: 'openrouter',
              modelsDevModelId: 'anthropic/claude-sonnet-4.5',
              displayName: 'Claude Sonnet 4.5',
              reasoning: true,
              reasoningEfforts: ['low', 'medium', 'high'],
              reasoningToggle: true,
              temperature: true,
              contextWindow: 128000,
            ),
          ),
        ],
      );

      final baseModels = AIModelCatalogService.parseBaseModelsJson({
        'openai/gpt-5': {
          'name': 'GPT-5',
          'capabilities': {
            'reasoning': {
              'supported': true,
              'effort': ['low', 'medium', 'high', 'xhigh'],
              'toggle': false,
            },
            'tools': true,
            'temperature': false,
          },
          'modalities': {
            'input': ['text', 'image/png'],
            'output': ['text'],
          },
          'limit': {'context': 400000, 'output': 128000},
        },
      });

      final service = AIModelCatalogService(
        httpClientFactory: () => MockClient((request) async {
          capturedRequest = request;
          return http.Response(jsonEncode(remotePayload), 200);
        }),
        cacheDirProvider: () async => tempCacheDir,
      );

      const provider = AIProviderSettings(
        id: 'p_or',
        name: 'OpenRouter',
        apiKey: 'sk-or-synthetic-1234',
        apiUrl: 'https://openrouter.ai/api/v1/chat/completions',
        model: 'anthropic/claude-sonnet-4.5',
        providerSlug: 'openrouter',
      );

      final models = await service.fetchRemoteProviderModels(
        provider,
        providerShard: providerShard,
        baseModels: baseModels,
      );

      expect(capturedRequest.url.toString(),
          'https://openrouter.ai/api/v1/models');
      expect(capturedRequest.headers['Authorization'],
          'Bearer sk-or-synthetic-1234');
      expect(
          capturedRequest.headers['HTTP-Referer'], 'https://thoughtecho.app');
      expect(capturedRequest.headers['Accept'], 'application/json');

      expect(models.map((m) => m.id).toList(), [
        'anthropic/claude-sonnet-4.5', // suggested comes first
        'custom-proxy/gpt-5:free',
      ]);

      final claude = models[0];
      expect(claude.isFromRemoteModels, isTrue);
      expect(claude.isSuggested, isTrue);
      expect(claude.name, 'Claude Sonnet 4.5');
      expect(claude.supportsThinking, isTrue);
      expect(claude.supportsVision, isTrue);
      expect(claude.supportsTools, isTrue);
      // Remote context_length (200k) overrides stale shard contextWindow (128k),
      // while shard reasoningEfforts & reasoningToggle are preserved.
      expect(claude.metadata.contextWindow, 200000);
      expect(claude.metadata.maxOutputTokens, 64000);
      expect(claude.metadata.reasoningEfforts, ['low', 'medium', 'high']);
      expect(claude.metadata.reasoningToggle, isTrue);

      final relayGpt5 = models[1];
      expect(relayGpt5.isFromRemoteModels, isTrue);
      expect(relayGpt5.supportsThinking, isTrue);
      expect(relayGpt5.supportsVision, isTrue);
      expect(relayGpt5.metadata.contextWindow, 400000);
      expect(relayGpt5.metadata.temperature, isFalse);
      // Leaf fallback kept aggressive efforts stripped
      expect(relayGpt5.metadata.reasoningEfforts, isEmpty);
      expect(relayGpt5.metadata.reasoningToggle, isNull);
    });

    test(
        'rejects insecure public HTTP endpoints with AICatalogFetchException(insecureUrl) before issuing HTTP request',
        () async {
      var httpCalled = false;
      final service = AIModelCatalogService(
        httpClientFactory: () => MockClient((request) async {
          httpCalled = true;
          return http.Response('{"data": []}', 200);
        }),
        cacheDirProvider: () async => tempCacheDir,
      );

      const insecureProvider = AIProviderSettings(
        id: 'p_insecure',
        name: 'Public HTTP Relay',
        apiKey: 'sk-synthetic-1234',
        apiUrl: 'http://api.example.com/v1',
        model: 'gpt-4o',
      );

      await expectLater(
        service.fetchRemoteProviderModels(insecureProvider),
        throwsA(
          isA<AICatalogFetchException>().having(
            (e) => e.kind,
            'kind',
            AICatalogFetchErrorKind.insecureUrl,
          ),
        ),
      );
      expect(httpCalled, isFalse);
    });

    test(
        'preserves versioned /v4 and /v3 base paths without appending /v1 when fetching /models',
        () async {
      final requestedUrls = <String>[];
      final service = AIModelCatalogService(
        httpClientFactory: () => MockClient((request) async {
          requestedUrls.add(request.url.toString());
          return http.Response(
            jsonEncode({
              'data': [
                {'id': 'glm-4.5'},
              ],
            }),
            200,
          );
        }),
        cacheDirProvider: () async => tempCacheDir,
      );

      const zhipuProvider = AIProviderSettings(
        id: 'p_zhipu',
        name: 'Zhipu',
        apiKey: 'sk-zhipu-synthetic',
        apiUrl: 'https://open.bigmodel.cn/api/paas/v4',
        model: 'glm-4.5',
        providerSlug: 'zhipuai',
      );
      const versionedV3Provider = AIProviderSettings(
        id: 'p_volc',
        name: 'Versioned V3 Provider',
        apiKey: 'sk-v3-synthetic',
        apiUrl: 'https://ark.example.com/api/v3',
        model: 'doubao-pro',
        providerSlug: 'volcengine',
      );

      await service.fetchRemoteProviderModels(zhipuProvider);
      await service.fetchRemoteProviderModels(versionedV3Provider);

      expect(requestedUrls, [
        'https://open.bigmodel.cn/api/paas/v4/models',
        'https://ark.example.com/api/v3/models',
      ]);
    });

    test(
        'throws structured AICatalogFetchException for HTTP status, API error payload, and invalid payload',
        () async {
      var responseMode = 'http401';
      final service = AIModelCatalogService(
        httpClientFactory: () => MockClient((request) async {
          return switch (responseMode) {
            'http401' => http.Response('Unauthorized', 401),
            'apiError' => http.Response(
                jsonEncode({
                  'error': {'message': 'Invalid API key provided'},
                }),
                200,
              ),
            _ => http.Response(jsonEncode({'unexpected': true}), 200),
          };
        }),
        cacheDirProvider: () async => tempCacheDir,
      );

      const provider = AIProviderSettings(
        id: 'p_test',
        name: 'Test Provider',
        apiKey: 'sk-synthetic-1234',
        apiUrl: 'https://api.example.com/v1',
        model: 'gpt-4o',
      );

      await expectLater(
        service.fetchRemoteProviderModels(provider),
        throwsA(
          isA<AICatalogFetchException>()
              .having((e) => e.kind, 'kind', AICatalogFetchErrorKind.httpStatus)
              .having((e) => e.statusCode, 'statusCode', 401),
        ),
      );

      responseMode = 'apiError';
      await expectLater(
        service.fetchRemoteProviderModels(provider),
        throwsA(
          isA<AICatalogFetchException>()
              .having((e) => e.kind, 'kind', AICatalogFetchErrorKind.apiError)
              .having((e) => e.detail, 'detail', 'Invalid API key provided'),
        ),
      );

      responseMode = 'invalidPayload';
      await expectLater(
        service.fetchRemoteProviderModels(provider),
        throwsA(
          isA<AICatalogFetchException>().having(
            (e) => e.kind,
            'kind',
            AICatalogFetchErrorKind.invalidPayload,
          ),
        ),
      );
    });

    test(
        'avoids shard cache key collisions between a.b and a_b and ignores invalid HTTP 200 JSON without poisoning disk cache',
        () async {
      var now = DateTime.utc(2026, 8, 1, 10, 0);
      var returnEmptyGlitch = false;

      AIModelCatalogService buildService() => AIModelCatalogService(
            httpClientFactory: () => MockClient((request) async {
              if (returnEmptyGlitch) {
                return http.Response('{}', 200);
              }
              if (request.url.path.endsWith('/providers/a.b.json')) {
                return http.Response(
                  jsonEncode({
                    'id': 'a.b',
                    'name': 'Dot Provider',
                    'models': {
                      'dot-model': {'name': 'Dot Model'},
                    },
                  }),
                  200,
                );
              }
              return http.Response(
                jsonEncode({
                  'id': 'a_b',
                  'name': 'Underscore Provider',
                  'models': {
                    'underscore-model': {'name': 'Underscore Model'},
                  },
                }),
                200,
              );
            }),
            cacheDirProvider: () async => tempCacheDir,
            clock: () => now,
            cacheTtl: const Duration(hours: 1),
          );

      final s1 = buildService();
      final dotShard = await s1.loadProviderShard('a.b');
      final underShard = await s1.loadProviderShard('a_b');
      expect(dotShard?.models.single.id, 'dot-model');
      expect(underShard?.models.single.id, 'underscore-model');

      // Expire TTL, simulate HTTP 200 `{}` glitch -> must NOT poison disk cache.
      now = now.add(const Duration(hours: 2));
      returnEmptyGlitch = true;
      final s2 = buildService();
      final fallbackDot = await s2.loadProviderShard('a.b');
      final fallbackUnder = await s2.loadProviderShard('a_b');
      expect(fallbackDot?.models.single.id, 'dot-model');
      expect(fallbackUnder?.models.single.id, 'underscore-model');
    });

    test(
        'allows localhost HTTP without Authorization header when apiKey is empty',
        () async {
      late http.Request capturedRequest;
      final service = AIModelCatalogService(
        httpClientFactory: () => MockClient((request) async {
          capturedRequest = request;
          return http.Response(
            jsonEncode({
              'data': [
                {'id': 'qwen3:8b'},
              ],
            }),
            200,
          );
        }),
        cacheDirProvider: () async => tempCacheDir,
      );

      const localProvider = AIProviderSettings(
        id: 'ollama_local',
        name: 'Local Ollama',
        apiKey: '',
        apiUrl: 'http://localhost:11434/v1',
        model: 'qwen3:8b',
        providerSlug: 'ollama_local',
      );

      final models = await service.fetchRemoteProviderModels(localProvider);
      expect(models.map((m) => m.id).toList(), ['qwen3:8b']);
      expect(
          capturedRequest.url.toString(), 'http://localhost:11434/v1/models');
      expect(
        capturedRequest.headers.keys
            .any((k) => k.toLowerCase() == 'authorization'),
        isFalse,
      );
    });

    test(
        'throws UnsupportedAIProtocolError for Anthropic Messages API providers',
        () async {
      final service = AIModelCatalogService(
        httpClientFactory: () => MockClient((_) async {
          fail('Should not execute HTTP request for Anthropic Messages API');
        }),
        cacheDirProvider: () async => tempCacheDir,
      );

      const anthropicProvider = AIProviderSettings(
        id: 'anthropic',
        name: 'Anthropic',
        apiKey: 'sk-ant-synthetic',
        apiUrl: 'https://api.anthropic.com/v1/messages',
        model: 'claude-sonnet-4-5',
        protocol: AIProtocolType.anthropicMessages,
      );

      await expectLater(
        service.fetchRemoteProviderModels(anthropicProvider),
        throwsA(isA<UnsupportedAIProtocolError>()),
      );
    });
  });
}
