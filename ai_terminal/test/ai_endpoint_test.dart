import 'package:flutter_test/flutter_test.dart';
import 'package:ai_terminal/models/ai_endpoint.dart';
import 'package:ai_terminal/models/ai_model_config.dart';

void main() {
  const endpoint = AIEndpoint(
    id: 'ep-1',
    providerId: 'custom',
    name: 'ai_gateway',
    baseUrl: 'http://localhost:1994/v1',
    protocol: 'openai',
    apiKey: 'sk-test',
    models: [],
    createdAt: 1,
  );

  const model = AIEndpointModel(
    id: 'm-1',
    name: 'Agnes',
    modelName: 'agnes-3.0-flash',
    contextWindow: 200000,
    maxTokens: 32000,
    supportsFunctionCalling: true,
    reasoningEnabled: true,
  );

  group('AIEndpoint JSON', () {
    test('端点与模型目录可往返序列化', () {
      final source = endpoint.copyWith(models: [model]);
      final restored = AIEndpoint.fromJson(source.toJson());

      expect(restored.id, 'ep-1');
      expect(restored.providerId, 'custom');
      expect(restored.name, 'ai_gateway');
      expect(restored.baseUrl, 'http://localhost:1994/v1');
      expect(restored.protocol, 'openai');
      expect(restored.apiKey, isEmpty, reason: 'apiKey 不落 JSON/DB');
      expect(restored.models.single.modelName, 'agnes-3.0-flash');
      expect(restored.models.single.contextWindow, 200000);
      expect(restored.models.single.reasoningEnabled, isTrue);
    });

    test('模型档位往返序列化（含自定义档位）', () {
      final withTier = model.copyWith(reasoningTiers: [
        const AIReasoningTier(level: 'off', apiValue: ''),
        const AIReasoningTier(level: 'turbo', apiValue: 'max'),
      ]);
      final restored = AIEndpointModel.fromJson(withTier.toJson());
      expect(restored.reasoningTiers, hasLength(2));
      expect(restored.reasoningTiers[1].level, 'turbo');
      expect(restored.reasoningTiers[1].apiValue, 'max');
      expect(restored.reasoningTiers[1].label, 'Turbo');
    });
  });

  group('档位解析', () {
    test('未启用推理时返回 null', () {
      expect(
          model.copyWith(reasoningEnabled: false).resolveReasoningTier('high'),
          isNull);
    });

    test('启用但未配置档位时回退内置档位（off→max 全档）', () {
      final tiers = model.activeReasoningTiers;
      expect(tiers.map((t) => t.level),
          ['off', 'low', 'medium', 'high', 'xhigh', 'max']);
      // off 档不发参数，其余档位按同名发送
      expect(tiers.first.sendsParameter, isFalse);
      expect(tiers.last.apiValue, 'max');
      expect(tiers.last.label, 'Max');
    });

    test('没有保存值时默认 medium', () {
      expect(model.resolveReasoningTier()?.level, 'medium');
    });

    test('保存值存在时优先使用保存值', () {
      expect(model.resolveReasoningTier('high')?.level, 'high');
      expect(model.resolveReasoningTier('off')?.level, 'off');
    });

    test('保存值已不存在时回退 medium', () {
      expect(model.resolveReasoningTier('deleted-level')?.level, 'medium');
    });

    test('自定义档位列表没有 medium 时取第一个有 API 值的档位', () {
      final custom = model.copyWith(reasoningTiers: [
        const AIReasoningTier(level: 'off', apiValue: ''),
        const AIReasoningTier(level: 'turbo', apiValue: 'max'),
      ]);
      expect(custom.resolveReasoningTier()?.level, 'turbo');
    });
  });

  group('运行时配置拍平', () {
    test('推理档位非空时写入 reasoningEffort 与 label', () {
      final config = AIModelConfig.fromEndpoint(
        endpoint: endpoint,
        model: model,
        tier: const AIReasoningTier(level: 'high', apiValue: 'high'),
      );
      expect(config.id, 'm-1');
      expect(config.endpointId, 'ep-1');
      expect(config.endpointName, 'ai_gateway');
      expect(config.provider, 'openai');
      expect(config.baseUrl, 'http://localhost:1994/v1');
      expect(config.apiKey, 'sk-test');
      expect(config.modelName, 'agnes-3.0-flash');
      expect(config.maxTokens, 32000);
      expect(config.contextWindow, 200000);
      expect(config.supportsFunctionCalling, isTrue);
      expect(config.reasoningEffort, 'high');
      expect(config.reasoningLabel, 'High');
    });

    test('off 档（空 API 值）不发送参数', () {
      final config = AIModelConfig.fromEndpoint(
        endpoint: endpoint,
        model: model,
        tier: const AIReasoningTier(level: 'off', apiValue: ''),
      );
      expect(config.reasoningEffort, isNull);
      expect(config.reasoningLabel, 'Off');
    });

    test('maxTokens=0 时回退 32768；contextWindow=0 时 effective 回退 262144', () {
      final config = AIModelConfig.fromEndpoint(
        endpoint: endpoint,
        model: model.copyWith(maxTokens: 0, contextWindow: 0),
      );
      expect(config.maxTokens, 32768);
      expect(config.effectiveContextWindow, 262144);
    });

    test('新模型默认：256K 上下文 / 32K 输出 / 推理与 FC 开启', () {
      const fresh = AIEndpointModel(
        id: 'm-new',
        name: 'New',
        modelName: 'new-model',
      );
      expect(fresh.maxTokens, kDefaultMaxOutputTokens);
      expect(fresh.maxTokens, 32768);
      // 新建即写入真实窗口值，配置页显示的就是实际生效值
      expect(fresh.contextWindow, kDefaultContextWindow);
      expect(fresh.contextWindow, 262144);
      expect(fresh.reasoningEnabled, isTrue);
      expect(fresh.supportsFunctionCalling, isTrue);
      // 档位表为空时由 activeReasoningTiers 兜底铺满 off→max
      expect(fresh.reasoningTiers, isEmpty);
      expect(fresh.activeReasoningTiers.map((t) => t.level).toList(),
          kDefaultReasoningTiers.map((t) => t.level).toList());
      final config = AIModelConfig.fromEndpoint(
        endpoint: endpoint,
        model: fresh,
        tier: fresh.resolveReasoningTier(),
      );
      expect(config.effectiveContextWindow, 262144);
      expect(config.contextWindow, 262144);
      expect(config.supportsFunctionCalling, isTrue);
      expect(config.reasoningEffort, 'medium');
    });

    test('显式关掉推理/FC 的模型不会被默认值翻回来', () {
      const off = AIEndpointModel(
        id: 'm-off',
        name: 'Local',
        modelName: 'llama-local',
        reasoningEnabled: false,
        supportsFunctionCalling: false,
        contextWindow: 0,
      );
      final config = AIModelConfig.fromEndpoint(
        endpoint: endpoint,
        model: off,
        tier: off.resolveReasoningTier(),
      );
      expect(config.reasoningEffort, isNull);
      expect(config.supportsFunctionCalling, isFalse);
      // 窗口 0（旧数据/手填清空）仍由 effectiveContextWindow 兜底
      expect(config.contextWindow, 0);
      expect(config.effectiveContextWindow, 262144);
    });

    test('旧库行缺新字段时按旧行为还原，不被新默认值打开推理/FC', () {
      // v1.5.8 及更早落库的行没有这三个字段。fromJson 必须用 ?? 0 / ?? false
      // 还原，改成 ?? kDefault* 会让老用户的模型突然开始发 reasoning_effort，
      // 不支持该参数的网关直接 400（R9：契约变更不能顺带改写已有数据）。
      final legacy = AIEndpointModel.fromJson(const {
        'id': 'old-1',
        'name': 'Old',
        'modelName': 'old-model',
        'temperature': 0.3,
        'maxTokens': 8192,
        'reasoningTiers': <dynamic>[],
      });
      expect(legacy.reasoningEnabled, isFalse);
      expect(legacy.supportsFunctionCalling, isFalse);
      expect(legacy.contextWindow, 0);
      expect(legacy.resolveReasoningTier(), isNull);

      final config = AIModelConfig.fromEndpoint(
        endpoint: endpoint,
        model: legacy,
        tier: legacy.resolveReasoningTier(),
      );
      expect(config.reasoningEffort, isNull);
      expect(config.supportsFunctionCalling, isFalse);
      expect(config.effectiveContextWindow, 262144, reason: '窗口仍按 256K 兜底');
    });
  });
}
