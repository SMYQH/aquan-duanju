import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final source = File('lib/screens/player_screen.dart').readAsStringSync();

  test('主播放、预取和重解析统一使用当前配置的通道', () {
    final start = source.indexOf('Future<void> _openEpisode(');
    final end = source.indexOf('Future<void> _playStream(', start);
    final body = source.substring(start, end);
    expect(body, contains('if (playbackStopsLookup(e)) rethrow;'));
    expect(body, contains('await api.resolvePlaybackWeb('));
    expect(body, isNot(contains('await api.resolvePlayback(')));

    final prefetchStart = source.indexOf('Future<void> _prefetchEpisode(');
    final prefetchEnd = source.indexOf(
      'void _prefetchNextDanmaku(',
      prefetchStart,
    );
    expect(
      source.substring(prefetchStart, prefetchEnd),
      isNot(contains('api.resolvePlayback(')),
    );
    final retryStart = source.indexOf('Future<bool> _tryReResolve()');
    final retryEnd = source.indexOf(
      'void _cancelQualityUpgradeProbe()',
      retryStart,
    );
    expect(
      source.substring(retryStart, retryEnd),
      isNot(contains('api.resolvePlayback(')),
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

  test('取流失败保留诊断，随机播放和下载沿用同一通道', () {
    expect(source, contains(r'${errorLogText(e)}'));

    final feed = File('lib/screens/random_feed_screen.dart').readAsStringSync();
    expect(feed, contains(r'取流失败：${errorLogText(e)}'));
    expect(feed, isNot(contains('api.resolvePlayback(episodeId)')));

    final download = File('lib/core/download_service.dart').readAsStringSync();
    expect(download, contains('api.resolvePlaybackWeb('));
    expect(download, isNot(contains('api.resolvePlayback(ep.id)')));
  });
}
