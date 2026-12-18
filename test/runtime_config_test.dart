import 'package:aquan_duanju/core/runtime_config.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('RuntimeConfig 通道解析', () {
    test('已知通道值原样返回', () {
      expect(RuntimeConfig.parse('v5'), 'v5');
      expect(RuntimeConfig.parse('appchain'), 'appchain');
    });

    test('已移除的 webplay 远程或缓存配置走默认通道', () {
      expect(RuntimeConfig.parse(' WEBPLAY '), '');
      expect(RuntimeConfig.parseDocument('{"playback":{"channel":"webplay"}}'),
          '');
    });

    test('空值与未知值按默认通道处理', () {
      expect(RuntimeConfig.parse(''), '');
      expect(RuntimeConfig.parse('unknown'), '');
      expect(RuntimeConfig.parse('VIDEO_TAB'), '');
      expect(RuntimeConfig.parse(null), isNull);
    });

    test('从 runtime.json 取 playback.channel', () {
      const doc = '{"playback":{"channel":"v5"}}';
      expect(RuntimeConfig.parseDocument(doc), 'v5');
    });

    test('结构缺失或损坏时返回 null（沿用缓存）', () {
      expect(RuntimeConfig.parseDocument('{}'), isNull);
      expect(RuntimeConfig.parseDocument('{"playback":{}}'), isNull); // channel 缺失 → 沿用缓存
      expect(RuntimeConfig.parseDocument('{"playback":{"channel":""}}'), '');
      expect(RuntimeConfig.parseDocument('not json'), isNull);
      expect(RuntimeConfig.parseDocument('[]'), isNull);
    });
  });
}
