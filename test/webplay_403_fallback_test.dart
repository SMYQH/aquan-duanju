import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final source = File('lib/screens/player_screen.dart').readAsStringSync();

  test('显式访问限制直接呈现，普通取址失败仍可回退', () {
    final start = source.indexOf('Future<void> _openEpisode(');
    final end = source.indexOf('Future<void> _playStream(', start);
    final body = source.substring(start, end);
    expect(body, contains('if (playbackStopsLookup(e)) rethrow;'));
    expect(
      body.indexOf('if (playbackStopsLookup(e)) rethrow;'),
      lessThan(body.indexOf('await api.resolvePlayback(ep.id)')),
    );
  });

  test('两种错误面板共用重试入口，并在重新打开前使预取失效', () {
    final start = source.indexOf('Future<void> _retryCurrentEpisode()');
    final end = source.indexOf('Widget _buildLoadError(', start);
    final body = source.substring(start, end);
    expect(body, contains('error == null && _playbackFailure == null'));
    expect(body, contains('playbackNeedsAccess(error)'));
    expect(body, contains('manual: true, retry: true'));
    expect(source, contains('onPressed: _retryCurrentEpisode'));
    expect(source, contains('onRetry: _retryCurrentEpisode'));
    final open = source.substring(
      source.indexOf('Future<void> _openEpisode('),
      start,
    );
    expect(
      open.indexOf('_prefetchGeneration++'),
      lessThan(open.indexOf('await')),
    );
    expect(open, contains('await api.restoreMissingPlaybackProfile();'));
  });

  test('解析链失败日志带上诊断附注（v5 失败原因不再丢失）', () {
    // 11-26：整条链都失败时 Go 侧把 v5 原因挂在异常的 diagnostic 上；日志若仍
    // 写 `$e`，原因到不了日志，事后只剩 webplay 的 403。
    final start = source.indexOf('Future<void> _openEpisode(');
    final end = source.indexOf('Future<void> _playStream(', start);
    final body = source.substring(start, end);
    expect(
      body,
      contains('回落旧接口: \${errorLogText(e)}'),
      reason: 'webplay 取流失败日志必须带上诊断附注',
    );
    expect(body, isNot(contains(r'回落旧接口: $e')), reason: '不得再直接写 \$e（会丢诊断）');

    final feed = File('lib/screens/random_feed_screen.dart').readAsStringSync();
    expect(
      feed,
      contains('回落旧接口：\${errorLogText(e)}'),
      reason: '随机播放的取流失败日志同样要带上诊断附注',
    );
  });
}
