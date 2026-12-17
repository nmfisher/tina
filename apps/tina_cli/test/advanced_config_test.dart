import 'dart:io' hide HttpResponse;
import 'package:test/test.dart';
import 'package:tina_core/tina_core.dart';
import 'package:tina_llm/tina_llm.dart';
import 'package:tina_tui/tina_tui.dart';
import 'package:tina/session.dart';
import 'config_parity_test.dart' show CaptureEndpoint;

const structuredOutputFixture = JsonOutputSchema(name: 'fixture_decision', schema: {
  'type': 'object',
  'properties': {
    'decision': {
      'type': 'string',
      'enum': ['ALLOW', 'DENY']
    }
  },
  'required': ['decision'],
  'additionalProperties': false,
});

void main() {
  test('configured variants supply canvas colors and preserve overrides', () {
    for (final variant in ['dark', 'light']) {
      final config = parseTinaConfig({
        'default': {'model': 'm'},
        'theme': {
          'variant': variant,
          'canvas': {'foreground': '38;5;250'},
          'dialog': {'confirm': '1;7'}
        },
      }).config;
      final theme = resolveTheme(config.theme);
      expect(
          theme.canvas.background, variant == 'dark' ? '48;5;234' : '48;5;255');
      expect(theme.canvas.foreground, '38;5;250');
      expect(theme.dialog.confirm, '1;7');
    }
    expect(resolveTheme({}).canvas.isDefault, true);
  });
  test('reasoning and output settings reach each wire in its own vocabulary',
      () async {
    for (final (id, wire) in [
      ('a', 'anthropic'),
      ('o', 'openai'),
      ('g', 'gemini')
    ]) {
      final result = parseTinaConfig({
        'default': {
          'provider': id,
          'model': 'model',
          'max_tokens': 1000,
          'reasoning_effort': 'high'
        },
        'providers': {
          id: {
            'wire': wire,
            'base_url': 'https://example.invalid',
            'api_key': 'fixture',
            'max_output': 2500,
            if (id == 'o') 'output_token_field': 'max_completion_tokens'
          }
        }
      });
      final endpoint = CaptureEndpoint();
      final provider = configuredProvider(result.config, 'model',
          endpoint: endpoint, environment: {});
      await provider
          .send(system: 'hello', messages: [], tools: []).drain<void>();
      provider.close();
      final body = endpoint.body!;
      switch (wire) {
        case 'anthropic':
          expect(body['max_tokens'], 2500);
          expect(body['thinking'], {'type': 'adaptive'});
          expect(body['output_config'], {'effort': 'high'});
        case 'openai':
          expect(body['max_completion_tokens'], 2500);
          expect(body.containsKey('max_tokens'), false);
          expect(body['reasoning_effort'], 'high');
        case 'gemini':
          expect(body['generationConfig']['maxOutputTokens'], 2500);
          expect(body['generationConfig']['thinkingConfig'],
              {'thinkingLevel': 'HIGH'});
      }
    }
  });
  test('output precedence is provider, model, then global fallback', () {
    for (final (providerOutput, modelOutput, fallback, expected) in [
      (32768, 16384, 8192, 32768),
      (2048, 16384, 8192, 2048),
      (null, 32768, 8192, 32768),
      (null, 2048, 8192, 2048),
      (null, null, 12000, 12000),
      // Nothing derivable: null — the OpenAI wire omits the field, the
      // Anthropic wire sends its 32 000 fallback. No wire guesses 8192.
      (null, null, null, null),
      // The catalogue's number is capped: 1 048 560 (the reported model)
      // starts at 256 000.
      (null, 1048560, null, 256000),
      // An explicit provider setting is not capped.
      (400000, 1048560, null, 400000),
    ]) {
      final config = parseTinaConfig({
        'default': {
          'provider': 'fixture',
          'model': 'model',
          if (fallback != null) 'max_tokens': fallback,
        },
        'providers': {
          'fixture': {
            if (providerOutput != null) 'max_output': providerOutput,
          },
        },
      }, descriptors: [
        ProviderDescriptor(
          id: 'fixture',
          name: 'Fixture',
          wire: ProviderWire.openAiCompatible,
          baseUrl: 'https://example.invalid',
          keyEnvVar: 'FIXTURE_API_KEY',
          keyStyle: ProviderKeyStyle.bearer,
          models: {
            'model': ModelInfo(
              id: 'model',
              name: 'Model',
              contextWindow: 131072,
              supportsTools: true,
              maxOutput: modelOutput,
            ),
          },
        ),
      ]).config;
      expect(
          generationFor(config, 'fixture', 'model').maxOutputTokens, expected,
          reason:
              'provider=$providerOutput model=$modelOutput default=$fallback');
    }
  });
  test('pools resolve explicit model IDs and share configured endpoint limits',
      () {
    final config = parseTinaConfig({
      'default': {'provider': 'pool', 'model': 'default-model'},
      'providers': {
        'pool': {
          'members': ['one/org/model', 'two']
        },
        for (final id in ['one', 'two'])
          id: {
            'wire': 'openai',
            'base_url': 'https://example.invalid',
            'requests_per_minute': 60,
            'min_request_interval_ms': 50
          }
      },
      'limits': {'max_concurrent_requests': 2, 'max_session_tokens': 1000},
      'theme': {
        'variant': 'light',
        'input': {'prompt': '31'}
      }
    }).config;
    final policy = configuredPolicy(config);
    addTearDown(policy.closeSession);
    final targets = policy.targets(config.model);
    expect(targets.map((t) => t.id), ['one/org/model', 'two/default-model']);
    expect(targets.map((t) => t.minInterval.inMilliseconds), [1000, 1000]);
    expect(targets.map((t) => t.maxConcurrent), [2, 2]);
    expect(config.limits.sessionTokens, 1000);
    expect(resolveTheme(config.theme), isNotNull);
  });
  test('saving refuses incompatible generation settings without touching disk',
      () {
    final dir = Directory.systemTemp.createTempSync('config-validation-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/config');
    file.writeAsStringSync('[default]\nprovider="openai"\nmodel="model"\n');
    final original = file.readAsStringSync();
    final doc = ConfigDocument.open(file.path);
    doc.table('default')['thinking_budget'] = 1000;
    expect(doc.save, throwsFormatException);
    expect(file.readAsStringSync(), original);
  });
  test(
      'invalid pool members and negative limits fail before creating providers',
      () {
    expect(
        () => parseTinaConfig({
              'default': {'provider': 'pool', 'model': 'm'},
              'providers': {
                'pool': {
                  'members': ['missing']
                }
              }
            }),
        throwsFormatException);
    expect(
        () => parseTinaConfig({
              'default': {'model': 'm'},
              'limits': {'max_global_tokens': -1}
            }),
        throwsFormatException);
  });
  test('structured_output validates values and reaches the descriptor', () {
    Map<String, dynamic> providers(Map<String, dynamic> table) => {
          'default': {'provider': 'p', 'model': 'm'},
          'providers': {'p': table}
        };
    expect(
        () => parseTinaConfig(providers({
              'wire': 'openai',
              'base_url': 'https://example.invalid',
              'structured_output': 'strict'
            })),
        throwsFormatException);
    final pinned =
        parseTinaConfig(providers({
          'wire': 'openai',
          'base_url': 'https://example.invalid',
          'structured_output': 'json_schema'
        })).config;
    expect(pinned.providers['p']!.structuredOutput,
        OpenAiStructuredOutput.jsonSchema);
    expect(descriptorByIdFor('p', pinned.descriptors)!.structuredOutput,
        OpenAiStructuredOutput.jsonSchema);
    // Unset: null, and the verified-host default decides at construction.
    final unset = parseTinaConfig(providers({
      'wire': 'openai',
      'base_url': 'https://example.invalid',
      'api_key': 'fixture'
    })).config;
    expect(unset.providers['p']!.structuredOutput, isNull);
    expect(descriptorByIdFor('p', unset.descriptors)!.structuredOutput, isNull);
  });
  test('structured_output overrides built-in pins and inherits when unset',
      () {
    List<ProviderDescriptor> descriptorsOf(
            Map<String, dynamic> providersTable) =>
        parseTinaConfig({
          'default': {'provider': 'deepseek', 'model': 'deepseek-chat'},
          'providers': providersTable,
        }).config.descriptors;
    // Config wins over the built-in descriptor, in both directions.
    expect(
        descriptorByIdFor(
            'deepseek',
            descriptorsOf({
              'deepseek': {'structured_output': 'json_schema'}
            }))!.structuredOutput,
        OpenAiStructuredOutput.jsonSchema);
    expect(
        descriptorByIdFor(
            'openai',
            descriptorsOf({
              'openai': {'structured_output': 'json_object'}
            }))!.structuredOutput,
        OpenAiStructuredOutput.jsonObject);
    // Overrides that do not mention it leave the built-in pin in place.
    expect(
        descriptorByIdFor(
            'deepseek',
            descriptorsOf({
              'deepseek': {'base_url': 'https://api.deepseek.com/v1'}
            }))!.structuredOutput,
        OpenAiStructuredOutput.jsonObject);
  });
  test('structured_output and the host default reach the request', () async {
    Future<Map<String, dynamic>?> requestFormat(String? structured) async {
      final endpoint = CaptureEndpoint();
      final result = parseTinaConfig({
        'default': {'provider': 'p', 'model': 'model'},
        'providers': {
          'p': {
            'wire': 'openai',
            'base_url': 'https://example.invalid',
            'api_key': 'fixture',
            if (structured != null) 'structured_output': structured,
          }
        }
      });
      final provider = configuredProvider(result.config, 'model',
          environment: {}, endpoint: endpoint);
      addTearDown(provider.close);
      await (provider as StructuredOutputProvider)
          .sendStructured(
              system: '',
              messages: const [],
              output: structuredOutputFixture)
          .toList();
      return endpoint.body!['response_format'] as Map<String, dynamic>?;
    }

    // Unknown host, unset: loose default through the full config path.
    expect(await requestFormat(null), {'type': 'json_object'});
    // Pinned strict through the same path.
    expect((await requestFormat('json_schema'))!['json_schema'],
        containsPair('strict', true));
  });
  test('stall_timeout parses and bad values fall back to the default',
      () {
    Map<String, dynamic> providers(Map<String, dynamic> table) => {
          'default': {'provider': 'p', 'model': 'm'},
          'providers': {'p': table}
        };
    // A good value parses (seconds).
    final tuned = parseTinaConfig(providers({
      'wire': 'openai',
      'base_url': 'https://example.invalid',
      'stall_timeout': 90
    })).config;
    expect(tuned.providers['p']!.stallTimeoutSeconds, 90);
    // Bad values never reject the config: the watchdog falls back to
    // the provider default instead of failing the boot.
    for (final bad in ['fast', 0, -30, 12.5, null]) {
      final parsed = parseTinaConfig(providers({
        'wire': 'openai',
        'base_url': 'https://example.invalid',
        if (bad != null) 'stall_timeout': bad,
      })).config;
      expect(parsed.providers['p']!.stallTimeoutSeconds, isNull,
          reason: 'a bad stall_timeout ($bad) falls back, never throws');
    }
    // And the factory threads a tuned timeout into the provider.
    final provider = configuredProvider(tuned, 'm');
    expect((provider as OpenAiCompatibleProvider).stallTimeout,
        const Duration(seconds: 90));
    // Untuned: the 5-minute default (long silent thinks are legitimate).
    final untuned = parseTinaConfig(providers({
      'wire': 'openai',
      'base_url': 'https://example.invalid',
      'api_key': 'fixture'
    })).config;
    expect(
        (configuredProvider(untuned, 'm') as OpenAiCompatibleProvider)
            .stallTimeout,
        const Duration(seconds: 300));
  });

  test('web_search validates values and reaches the descriptor', () {
    Map<String, dynamic> providers(Map<String, dynamic> table) => {
          'default': {'provider': 'p', 'model': 'm'},
          'providers': {'p': table}
        };
    expect(
        () => parseTinaConfig(providers({
              'wire': 'openai',
              'base_url': 'https://example.invalid',
              'web_search': 'yes'
            })),
        throwsFormatException);
    // The Anthropic and Gemini wires have no web-search request field.
    expect(
        () => parseTinaConfig(providers({
              'wire': 'anthropic',
              'base_url': 'https://example.invalid',
              'web_search': true
            })),
        throwsFormatException);
    final enabled =
        parseTinaConfig(providers({
          'wire': 'openai',
          'base_url': 'https://example.invalid',
          'web_search': true
        })).config;
    expect(enabled.providers['p']!.webSearch, isTrue);
    expect(descriptorByIdFor('p', enabled.descriptors)!.supportsWebSearch,
        isTrue);
    // Unset on a custom provider: the endpoint was never claimed to
    // support it.
    final unset = parseTinaConfig(providers({
      'wire': 'openai',
      'base_url': 'https://example.invalid',
      'api_key': 'fixture'
    })).config;
    expect(unset.providers['p']!.webSearch, isNull);
    expect(descriptorByIdFor('p', unset.descriptors)!.supportsWebSearch,
        isFalse);
  });
  test('web_search overrides built-in pins and inherits when unset', () {
    List<ProviderDescriptor> descriptorsOf(
            Map<String, dynamic> providersTable) =>
        parseTinaConfig({
          'default': {'provider': 'openai', 'model': 'gpt-4o'},
          'providers': providersTable,
        }).config.descriptors;
    // Config can enable a provider the descriptors left off, and turn a
    // verified one off.
    expect(
        descriptorByIdFor('openai',
            descriptorsOf({
              'openai': {'web_search': true}
            }))!.supportsWebSearch,
        isTrue);
    expect(
        descriptorByIdFor('glm',
            descriptorsOf({
              'glm': {'web_search': false}
            }))!.supportsWebSearch,
        isFalse);
    // An override that does not mention it leaves the built-in pin.
    expect(
        descriptorByIdFor('glm',
            descriptorsOf({
              'glm': {'base_url': 'https://open.bigmodel.cn/api/paas/v4'}
            }))!.supportsWebSearch,
        isTrue);
    // A wire override to a wire without the field clears it.
    expect(
        descriptorByIdFor('glm',
            descriptorsOf({
              'glm': {
                'wire': 'anthropic',
                'base_url': 'https://open.bigmodel.cn/api/paas/v4'
              }
            }))!.supportsWebSearch,
        isFalse);
  });
  test('web_search rides the request tools on the openai wire', () async {
    final endpoint = CaptureEndpoint();
    final result = parseTinaConfig({
      'default': {'provider': 'p', 'model': 'model'},
      'providers': {
        'p': {
          'wire': 'openai',
          'base_url': 'https://example.invalid',
          'api_key': 'fixture',
          'web_search': true,
        }
      }
    });
    final provider = configuredProvider(result.config, 'model',
        environment: {}, endpoint: endpoint);
    await provider
        .send(system: '', messages: const [], tools: const [])
        .drain<void>();
    provider.close();
    final body = endpoint.body!;
    final tools = body['tools'] as List;
    expect(tools.whereType<Map>().map((t) => t['type']).single, 'web_search');
    expect(tools.whereType<Map>().single['web_search'],
        {'enable': true});
  });

  group('GLM-5.4 thinking', () {
    // https://docs.z.ai/guides/capabilities/thinking (verified 2026-11):
    // 5.4 takes only low/high/max, cannot disable thinking, and the server
    // default is max. Later 5.x inherits the same contract until its docs
    // say otherwise.
    test('offers low/high/max, like 5.3, and maps coding-plan aliases', () {
      for (final model in ['glm-5.4', 'glm-5.3', 'zai/glm-5.4', 'glm-5.5']) {
        expect(thinkingChoicesFor(model), ['auto', 'low', 'high', 'max'],
            reason: model);
      }
      // Older families keep their own contracts.
      expect(thinkingChoicesFor('glm-5.2'), ['auto', 'none', 'high', 'max']);
      expect(thinkingChoicesFor('glm-4.6'), ['auto']);

      final config = parseTinaConfig({
        'default': {'provider': 'glm', 'model': 'glm-5.4'},
      }).config;
      // Automatic leaves reasoning_effort out: the server applies its
      // own default (max for this family).
      expect(generationFor(config, 'glm', 'glm-5.4').reasoningEffort, isNull);
      String? effortFor(String effort) => generationFor(
              parseTinaConfig({
                'default': {
                  'provider': 'glm',
                  'model': 'glm-5.4',
                  'reasoning_effort': effort,
                },
              }).config,
              'glm',
              'glm-5.4')
          .reasoningEffort;
      expect(effortFor('low'), 'low');
      expect(effortFor('high'), 'high');
      expect(effortFor('max'), 'max');
      // The Coding Plan endpoint's documented mapping, applied client-side
      // so the standard endpoint accepts the request too.
      expect(effortFor('none'), 'low');
      expect(effortFor('medium'), 'high');
      expect(effortFor('xhigh'), 'max');
    });

    test('Automatic output uses the model catalogue, not the 8192 fallback',
        () {
      final config = parseTinaConfig({
        'default': {'provider': 'glm', 'model': 'glm-5.4'},
      }).config;
      expect(generationFor(config, 'glm', 'glm-5.4').maxOutputTokens, 131072);
    });

    test('glm-5.4 requests send prior reasoning back on the openai wire',
        () async {
      final endpoint = CaptureEndpoint();
      final result = parseTinaConfig({
        'default': {'provider': 'glm', 'model': 'glm-5.4'},
        'providers': {
          'glm': {
            'base_url': 'https://api.z.ai/api/coding/paas/v4',
            'api_key': 'fixture',
          }
        },
      });
      final provider = configuredProvider(result.config, 'glm-5.4',
          environment: {}, endpoint: endpoint);
      await provider
          .send(
              system: '',
              messages: [
                const Message(role: Role.user, content: [TextBlock('hi')]),
                const Message(
                    role: Role.assistant,
                    reasoning: [ReasoningBlock('thinking')],
                    content: [TextBlock('hello')]),
              ],
              tools: const [])
          .drain<void>();
      provider.close();
      final messages = (endpoint.body!['messages'] as List).cast<Map>();
      expect(messages[1]['reasoning_content'], 'thinking');
    });

    test('DeepSeek reasoning defaults follow the resolved endpoint', () {
      final config = parseTinaConfig({
        'default': {'provider': 'deepseek', 'model': 'deepseek-flash'},
      }).config;
      for (final (environment, supported) in <(Map<String, String>, bool)>[
        ({}, true),
        ({'DEEPSEEK_BASE_URL': 'https://gateway.example/v1'}, false),
      ]) {
        final provider = configuredProvider(config, 'deepseek-flash',
            environment: environment, endpoint: CaptureEndpoint())
            as OpenAiCompatibleProvider;
        addTearDown(provider.close);
        expect(provider.passesBackReasoning, supported);
        // Server-side search is explicit-only on every DeepSeek route: the
        // descriptor's claim used to fire on a gateway (a non-official base
        // URL) and put the GLM-shaped `web_search` entry on the wire — a 422
        // (`tools[i].type: unknown variant 'web_search'`).
        expect(provider.generation.webSearch, isFalse,
            reason: 'no web_search setting: nothing rides, gateway or not');
      }
      final enabled = parseTinaConfig({
        'default': {'provider': 'deepseek', 'model': 'deepseek-flash'},
        'providers': {
          'deepseek': {'web_search': true},
        },
      }).config;
      for (final environment in [<String, String>{}, {'DEEPSEEK_BASE_URL': 'https://gateway.example/v1'}]) {
        final provider = configuredProvider(enabled, 'deepseek-flash',
            environment: environment, endpoint: CaptureEndpoint())
            as OpenAiCompatibleProvider;
        addTearDown(provider.close);
        expect(provider.generation.webSearch, isTrue,
            reason: 'an explicit setting is the user\'s call, any route');
      }
    });

    test('DeepSeek Messages defers tools on the official Flash route', () {
      final config = parseTinaConfig({
        'default': {'provider': 'deepseek-messages', 'model': 'deepseek-flash'},
      }).config;
      for (final (environment, supported) in <(Map<String, String>, bool)>[
        ({'DEEPSEEK_API_KEY': 'fixture'}, true),
        (
          {'DEEPSEEK_MESSAGES_BASE_URL': 'https://gateway.example/anthropic'},
          false,
        ),
      ]) {
        final provider =
            configuredProvider(
                  config,
                  'deepseek-flash',
                  environment: environment,
                  endpoint: CaptureEndpoint(),
                )
                as AnthropicProvider;
        addTearDown(provider.close);
        expect(provider.supportsDeferredTools, supported);
      }
    });

    test('reasoning_passback overrides built-in pins and inherits when unset',
        () {
      List<ProviderDescriptor> descriptorsOf(
              Map<String, dynamic> providersTable) =>
          parseTinaConfig({
            'default': {'provider': 'glm', 'model': 'glm-5.4'},
            'providers': providersTable,
          }).config.descriptors;
      // An override that does not mention it leaves the built-in pin.
      expect(
          descriptorByIdFor('glm',
              descriptorsOf({
                'glm': {'base_url': 'https://api.z.ai/api/paas/v4'}
              }))!.passesBackReasoning,
          isTrue);
      // Config can turn a verified one off.
      expect(
          descriptorByIdFor('glm',
              descriptorsOf({
                'glm': {
                  'base_url': 'https://api.z.ai/api/paas/v4',
                  'reasoning_passback': false,
                }
              }))!.passesBackReasoning,
          isFalse);
      // A custom provider declares it; unset means off.
      final custom = parseTinaConfig({
        'default': {'provider': 'p', 'model': 'm'},
        'providers': {
          'p': {
            'wire': 'openai',
            'base_url': 'https://example.invalid',
            'reasoning_passback': true,
          }
        },
      }).config;
      expect(custom.providers['p']!.reasoningPassback, isTrue);
      expect(
          descriptorByIdFor('p', custom.descriptors)!.passesBackReasoning,
          isTrue);
      final unset = parseTinaConfig({
        'default': {'provider': 'p', 'model': 'm'},
        'providers': {
          'p': {'wire': 'openai', 'base_url': 'https://example.invalid'}
        },
      }).config;
      expect(unset.providers['p']!.reasoningPassback, isNull);
      expect(
          descriptorByIdFor('p', unset.descriptors)!.passesBackReasoning,
          isFalse);
      // Only the openai wire carries it.
      expect(
          () => descriptorsOf({
                'glm': {
                  'wire': 'anthropic',
                  'base_url': 'https://api.z.ai/api/anthropic',
                  'reasoning_passback': true,
                }
              }),
          throwsA(isA<FormatException>()));
    });
  });
}
