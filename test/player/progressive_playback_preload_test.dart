import 'dart:async';
import 'dart:io';

import 'package:aquan_duanju/core/player/progressive_playback_preload.dart';
import 'package:aquan_duanju/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final bytes = List<int>.generate(96, (i) => i);
  const prefixSize = 32;
  late HttpServer origin;
  late Uri url;
  late ProgressivePlaybackPreload preload;
  late HttpClient http;
  late List<String?> ranges;
  late List<String?> validators;
  late List<int> content;
  late String etag;
  late bool forbidden;
  late bool noStore;
  late Completer<void> requested;
  Completer<void>? blockResponse;

  setUp(() async {
    preload = ProgressivePlaybackPreload(prefixLimit: prefixSize);
    http = HttpClient();
    ranges = [];
    validators = [];
    content = bytes;
    etag = '"one"';
    forbidden = false;
    noStore = false;
    requested = Completer<void>();
    blockResponse = null;
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    url = Uri.parse('http://127.0.0.1:${origin.port}/clip.mp4');
    origin.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final ifRange = request.headers.value('if-range');
      ranges.add(range);
      validators.add(ifRange);
      if (!requested.isCompleted) requested.complete();
      final block = blockResponse;
      if (block != null) await block.future;
      final response = request.response;
      if (forbidden) {
        response.statusCode = HttpStatus.forbidden;
        await response.close();
        return;
      }
      response.headers.set('etag', etag);
      response.headers.contentType = ContentType('video', 'mp4');
      if (noStore) response.headers.set('cache-control', 'no-store');
      final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range ?? '');
      if (match == null || (ifRange != null && ifRange != etag)) {
        response.contentLength = content.length;
        response.add(content);
      } else {
        final start = int.parse(match[1]!);
        final end = int.tryParse(match[2]!) ?? content.length - 1;
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          'content-range',
          'bytes $start-$end/${content.length}',
        );
        response.contentLength = end - start + 1;
        response.add(content.sublist(start, end + 1));
      }
      await response.close();
    });
  });

  tearDown(() async {
    http.close(force: true);
    await preload.dispose();
    await origin.close(force: true);
  });

  Future<(int, List<int>, String?)> read(
    String location, {
    String? range,
    String? ifRange,
  }) async {
    final request = await http.getUrl(Uri.parse(location));
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    if (ifRange != null) request.headers.set('if-range', ifRange);
    final response = await request.close();
    final contentRange = response.headers.value('content-range');
    final status = response.statusCode;
    final body = await response.expand((chunk) => chunk).toList();
    return (status, body, contentRange);
  }

  test('only clear progressive HTTP media can enter the preloader', () {
    const clear = VideoStream(url: 'https://example.test/clip.mp4');
    const result = PlaybackResult(playback: Playback());
    expect(canPreloadProgressive(result, clear), isTrue);
    expect(
      canPreloadProgressive(
        result,
        const VideoStream(
          url: 'https://example.test/clip.mp4',
          protected: true,
        ),
      ),
      isFalse,
    );
    expect(
      canPreloadProgressive(
        result,
        const VideoStream(url: 'https://example.test/clip.m3u8', hls: true),
      ),
      isFalse,
    );
    expect(
      canPreloadProgressive(
        const PlaybackResult(playback: Playback(audioUrl: 'audio.m4a')),
        clear,
      ),
      isFalse,
    );
  });

  test('prefix is reused and normal seek ranges are passed through', () async {
    expect(await preload.prepare(url), isTrue);
    final playback = preload.openUrl(url.toString());
    expect(playback, isNot(url.toString()));
    final first = await read(playback);
    expect(first.$1, HttpStatus.ok);
    expect(first.$2, bytes);
    expect(first.$3, isNull);
    expect(ranges, ['bytes=0-31', 'bytes=32-95']);
    expect(validators, [null, '"one"']);
    final seek = await read(playback, range: 'bytes=45-48');
    expect(seek.$1, HttpStatus.partialContent);
    expect(seek.$2, bytes.sublist(45, 49));
    expect(seek.$3, 'bytes 45-48/96');
    expect(ranges.last, 'bytes=45-48');
  });

  test(
    'a client validator is passed through without combining old bytes',
    () async {
      expect(await preload.prepare(url), isTrue);
      final playback = preload.openUrl(url.toString());
      final response = await read(
        playback,
        range: 'bytes=0-',
        ifRange: '"older"',
      );
      expect(response.$1, HttpStatus.ok);
      expect(response.$2, bytes);
      expect(validators.last, '"older"');
      expect(ranges.last, 'bytes=0-');
    },
  );

  test('origin rejection never releases the cached prefix', () async {
    expect(await preload.prepare(url), isTrue);
    final playback = preload.openUrl(url.toString());
    forbidden = true;
    final response = await read(playback);
    expect(response.$1, HttpStatus.forbidden);
    expect(response.$2, isEmpty);
  });

  test('a different entity is streamed as a complete replacement', () async {
    expect(await preload.prepare(url), isTrue);
    final playback = preload.openUrl(url.toString());
    etag = '"two"';
    content = bytes.reversed.toList();
    final response = await read(playback);
    expect(response.$1, HttpStatus.ok);
    expect(response.$2, content);
    expect(response.$3, isNull);
    expect(validators.last, '"one"');
  });

  test(
    'cancellation drops the request and stale data cannot be consumed',
    () async {
      final block = blockResponse = Completer<void>();
      final outstanding = preload.prepare(url);
      await requested.future;
      preload.reset();
      expect(await outstanding, isFalse);
      expect(preload.openUrl(url.toString()), url.toString());
      block.complete();
    },
  );

  test('no-store media stays on the direct URL', () async {
    noStore = true;
    expect(await preload.prepare(url), isFalse);
    expect(await preload.prepare(url), isFalse);
    expect(preload.openUrl(url.toString()), url.toString());
  });

  test('yielding an in-flight prefix allows the same URL again', () async {
    final block = blockResponse = Completer<void>();
    final outstanding = preload.prepare(url);
    await requested.future;
    preload.cancelPending();
    expect(preload.isPending, isFalse);
    expect(await outstanding, isFalse);
    expect(preload.hasReady, isFalse);
    block.complete();
    expect(await preload.prepare(url), isTrue);
    expect(preload.hasReady, isTrue);
    expect(preload.openUrl(url.toString()), isNot(url.toString()));
  });
}
