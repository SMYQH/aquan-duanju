import 'package:aquan_duanju/core/player/adjacent_episode_warmup.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final start = DateTime(2026, 12, 18, 12);

  test('只跟踪紧邻下一集，换集后丢掉上一轮', () {
    final warmup = AdjacentEpisodeWarmup(clock: () => start);
    warmup.focus(2);
    expect(warmup.beginUrl(start), isTrue);
    warmup.urlSucceeded();
    warmup.focus(2);
    expect(warmup.urlReady, isTrue);
    warmup.focus(3);
    expect(warmup.urlReady, isFalse);
    expect(warmup.beginUrl(start), isTrue);
  });

  test('取址失败 15 秒内不再请求，到点可以再试', () {
    var now = start;
    final warmup = AdjacentEpisodeWarmup(clock: () => now);
    warmup.focus(1);
    expect(warmup.beginUrl(now), isTrue);
    warmup.urlFailed(now);
    expect(warmup.beginUrl(now.add(const Duration(seconds: 14))), isFalse);
    now = start.add(const Duration(seconds: 15));
    expect(warmup.beginUrl(now), isTrue);
  });

  test('媒体预读失败会退避，让出带宽后稳定播放可以马上再试', () {
    final warmup = AdjacentEpisodeWarmup(clock: () => start);
    warmup.focus(4);
    warmup.urlSucceeded();
    expect(warmup.beginMedia(start), isTrue);
    warmup.mediaFailed(start);
    expect(warmup.beginMedia(start.add(const Duration(seconds: 1))), isFalse);

    warmup.yieldBandwidth();
    expect(warmup.beginMedia(start.add(const Duration(seconds: 1))), isFalse);

    final yielded = AdjacentEpisodeWarmup(clock: () => start);
    yielded.focus(4);
    yielded.urlSucceeded();
    expect(yielded.beginMedia(start), isTrue);
    yielded.yieldBandwidth();
    expect(yielded.beginMedia(start), isTrue);
  });

  test('不能预读的流不再重复尝试', () {
    final warmup = AdjacentEpisodeWarmup(clock: () => start);
    warmup.focus(1);
    warmup.urlSucceeded();
    warmup.mediaBlocked();
    expect(warmup.beginMedia(start.add(const Duration(minutes: 1))), isFalse);
  });
}
