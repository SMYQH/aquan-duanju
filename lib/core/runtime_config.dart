import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';

/// 红果取址通道的远程运行时配置（参考 open-apex-drama）。
///
/// 服务端对播放接口的放行按通道、按时间窗切换：某轮只有 V5 可用，
/// 另一轮只有 video_tab/旧链可用。通道不该写死在客户端里。
///
/// 拉取失败、镜像全挂、配置写错时一律沿用上次缓存；没有缓存就是默认全链，
/// 绝不因为配置问题导致一集都播不了。
class RuntimeConfig {
  RuntimeConfig._();

  static const String cacheKey = 'hongguo.runtime.channel';
  static const String cachedAtKey = 'hongguo.runtime.cachedAt';
  static const Duration ttl = Duration(hours: 6);

  static const String _channelRawUrl =
      'https://raw.githubusercontent.com/wjsqqj/aquan-duanju/main/runtime.json';
  static const List<String> _mirrorPrefixes = [
    'https://cdn.jsdelivr.net/gh/wjsqqj/aquan-duanju@main/',
    'https://fastly.jsdelivr.net/gh/wjsqqj/aquan-duanju@main/',
    'https://xget.xi-xu.me/gh/wjsqqj/aquan-duanju/raw/main/',
  ];

  /// 当前生效的通道：""（全链）/ v5 / webplay / appchain。
  static String channel = '';

  static SharedPreferences? _prefs;

  /// 启动时非阻塞调用；失败静默（配置拿不到不影响启动）。
  static Future<void> load() async {
    try {
      _prefs ??= await SharedPreferences.getInstance();
      final prefs = _prefs!;
      final cachedAtMs = prefs.getInt(cachedAtKey) ?? 0;
      final age = DateTime.now().millisecondsSinceEpoch - cachedAtMs;
      channel = parse(prefs.getString(cacheKey)) ?? '';
      // 缓存未过期：不重复请求。
      if (cachedAtMs > 0 && age >= 0 && age < ttl.inMilliseconds) return;

      final value = await _fetch();
      if (value != null) {
        channel = parse(value) ?? '';
        await prefs.setString(cacheKey, channel);
        await prefs.setInt(cachedAtKey, DateTime.now().millisecondsSinceEpoch);
      }
      // 拉取失败：保留上面的缓存值（或默认 ""）。
    } catch (_) {
      // 配置不能成为启动风险；channel 保持已读到的缓存值或默认 ""。
    }
  }

  /// 解析配置值。无法识别的取值按 ""（默认全链）处理。
  static String? parse(Object? raw) {
    if (raw == null) return null;
    final s = raw.toString().trim().toLowerCase();
    switch (s) {
      case 'v5':
      case 'webplay':
      case 'appchain':
        return s;
      default:
        return '';
    }
  }

  /// 解析 runtime.json 文本，取 playback.channel。
  /// 结构：{"playback": {"channel": "v5"}}。
  static String? parseDocument(String text) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;
      final playback = decoded['playback'];
      if (playback is! Map) return null;
      return parse(playback['channel']);
    } catch (_) {
      return null;
    }
  }

  static Future<String?> _fetch() async {
    final urls = <String>[_channelRawUrl];
    for (final prefix in _mirrorPrefixes) {
      urls.add('${prefix}runtime.json');
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4);
    try {
      for (final url in urls) {
        try {
          final uri = Uri.parse(url);
          final req = await client.getUrl(uri);
          req.headers.set('Accept', 'application/json');
          final resp = await req.close().timeout(const Duration(seconds: 8));
          if (resp.statusCode != 200) {
            await resp.drain();
            continue;
          }
          final text = await utf8.decoder
              .bind(resp)
              .join()
              .timeout(const Duration(seconds: 8));
          final value = parseDocument(text);
          if (value != null) return value;
        } catch (_) {
          // 这个镜像失败，试下一个。
        }
      }
      return null;
    } finally {
      client.close();
    }
  }
}
