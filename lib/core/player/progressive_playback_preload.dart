import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../../models/models.dart';

/// Only prefetch a selected, already resolved, clear progressive video.
bool canPreloadProgressive(PlaybackResult result, VideoStream stream) {
  final uri = Uri.tryParse(stream.url);
  return uri != null &&
      (uri.isScheme('https') || uri.isScheme('http')) &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      result.contentKey == null &&
      result.contentKeyError == null &&
      !result.playback.protected &&
      result.playback.audioUrl.isEmpty &&
      !stream.protected &&
      stream.encryption.isEmpty &&
      !stream.hls &&
      !stream.dash;
}

/// Keeps one ready prefix and one prefix in use by the current player.
/// The suffix request must validate the same strong ETag before bytes are joined.
class ProgressivePlaybackPreload {
  ProgressivePlaybackPreload({this.prefixLimit = 512 * 1024});

  final int prefixLimit;
  HttpClient? _pending;
  HttpClient? _relay;
  Future<HttpServer>? _binding;
  HttpServer? _server;
  _Prefix? _ready;
  _Prefix? _active;
  String? _path;
  Uri? _attempted;
  bool _closed = false;

  bool get hasReady => _ready != null;

  bool get isPending => _pending != null;

  static const _warmupTimeout = Duration(seconds: 4);
  static final _contentRange = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');
  static final _zeroRange = RegExp(r'^bytes=0-(\d*)$');

  Future<bool> prepare(Uri url) async {
    if (_closed || _attempted == url || _pending != null) return false;
    _attempted = url;
    _ready = null;
    final client = _newClient(_warmupTimeout);
    _pending = client;
    try {
      final prefix = await _readPrefix(client, url).timeout(_warmupTimeout);
      if (prefix == null || _pending != client || _closed) return false;
      await (_binding ??= _bind());
      if (_pending != client || _closed) return false;
      _ready = prefix;
      return true;
    } catch (_) {
      return false;
    } finally {
      if (_pending == client) _pending = null;
      client.close(force: true);
    }
  }

  /// Drops an in-flight prefix so the current episode can use the bandwidth.
  /// A completed prefix is kept. The same URL can be prepared again afterwards.
  void cancelPending() {
    final client = _pending;
    if (client == null) return;
    _pending = null;
    client.close(force: true);
    if (_ready == null) _attempted = null;
  }

  void reset({bool keepReady = false}) {
    cancelPending();
    _attempted = null;
    if (!keepReady) _ready = null;
  }

  /// Called when replacing an episode. A miss leaves the URL untouched.
  String openUrl(String original, {bool useReady = true}) {
    retire();
    final ready = _ready;
    _ready = null;
    if (!useReady ||
        ready == null ||
        ready.url.toString() != original ||
        ready.age.elapsed > const Duration(seconds: 45) ||
        _server == null) {
      return original;
    }

    _active = ready;
    _relay = _newClient(const Duration(seconds: 20));
    final random = Random.secure();
    final token = List.generate(
      20,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    _path = '/$token/video.mp4';
    return 'http://127.0.0.1:${_server!.port}$_path';
  }

  void retire() {
    _active = null;
    _path = null;
    _relay?.close(force: true);
    _relay = null;
  }

  Future<void> dispose() async {
    _closed = true;
    reset();
    retire();
    await _server?.close(force: true);
  }

  Future<HttpServer> _bind() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed) {
      await server.close(force: true);
      return server;
    }
    _server = server;
    server.listen(_serve);
    return server;
  }

  static HttpClient _newClient(Duration timeout) => HttpClient()
    ..connectionTimeout = timeout
    ..autoUncompress = false;

  Future<_Prefix?> _readPrefix(HttpClient client, Uri url) async {
    final response = await _request(
      client,
      'GET',
      url,
      range: 'bytes=0-${prefixLimit - 1}',
    );
    final range = _contentRange.firstMatch(
      response.headers.value('content-range') ?? '',
    );
    final etag = response.headers.value(HttpHeaders.etagHeader);
    final mime = response.headers.contentType?.mimeType;
    final cacheControl = response.headers.value(HttpHeaders.cacheControlHeader);
    if (response.statusCode != HttpStatus.partialContent ||
        range == null ||
        range[1] != '0' ||
        etag == null ||
        !etag.startsWith('"') ||
        !etag.endsWith('"') ||
        (mime != 'video/mp4' && mime != 'application/mp4') ||
        (cacheControl?.toLowerCase().contains('no-store') ?? false) ||
        response.headers.value(HttpHeaders.contentEncodingHeader) != null) {
      return null;
    }

    final total = int.parse(range[3]!);
    if (int.parse(range[2]!) + 1 != prefixLimit || total <= prefixLimit) {
      return null;
    }
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (buffer.length + chunk.length > prefixLimit) return null;
      buffer.add(chunk);
    }
    if (buffer.length != prefixLimit) return null;
    return _Prefix(url, etag, total, buffer.takeBytes());
  }

  Future<void> _serve(HttpRequest request) async {
    final prefix = _active;
    final client = _relay;
    final output = request.response;
    if (prefix == null || client == null || request.uri.path != _path) {
      output.statusCode = HttpStatus.notFound;
      await output.close();
      return;
    }

    final method = request.method;
    if (method != 'GET' && method != 'HEAD') {
      output.statusCode = HttpStatus.methodNotAllowed;
      await output.close();
      return;
    }

    try {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final ifRange = request.headers.value('if-range');
      final match = range == null ? null : _zeroRange.firstMatch(range);
      final parsedEnd = int.tryParse(match?[1] ?? '');
      final end = min(parsedEnd ?? prefix.total - 1, prefix.total - 1);
      final usePrefix =
          method == 'GET' &&
          (range == null || match != null) &&
          (ifRange == null || ifRange == prefix.etag) &&
          end >= prefix.bytes.length;

      if (usePrefix) {
        final suffix = await _request(
          client,
          method,
          prefix.url,
          range: 'bytes=${prefix.bytes.length}-$end',
          ifRange: prefix.etag,
        );
        if (suffix.statusCode != HttpStatus.partialContent) {
          await _forward(suffix, output);
          return;
        }
        final expected = 'bytes ${prefix.bytes.length}-$end/${prefix.total}';
        if (suffix.headers.value('content-range') == expected &&
            suffix.headers.value(HttpHeaders.etagHeader) == prefix.etag &&
            suffix.headers.value(HttpHeaders.contentEncodingHeader) == null) {
          _copyHeaders(suffix, output);
          output.statusCode = range == null
              ? HttpStatus.ok
              : HttpStatus.partialContent;
          if (range != null) {
            output.headers.set('content-range', 'bytes 0-$end/${prefix.total}');
          }
          output.contentLength = end + 1;
          output.add(prefix.bytes);
          await output.addStream(suffix);
          await output.close();
          return;
        }
        await suffix.listen(null).cancel();
      }

      final upstream = await _request(
        client,
        method,
        prefix.url,
        range: range,
        ifRange: ifRange,
      );
      await _forward(upstream, output);
    } catch (_) {
      try {
        output.statusCode = HttpStatus.badGateway;
        await output.close();
      } catch (_) {
        try {
          final socket = await output.detachSocket(writeHeaders: false);
          socket.destroy();
        } catch (_) {}
      }
    }
  }

  static Future<HttpClientResponse> _request(
    HttpClient client,
    String method,
    Uri url, {
    String? range,
    String? ifRange,
  }) async {
    final request = await client.openUrl(method, url);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    if (ifRange != null) request.headers.set('if-range', ifRange);
    return request.close();
  }

  static void _copyHeaders(HttpClientResponse source, HttpResponse target) {
    for (final key in [
      'content-type',
      'content-encoding',
      'accept-ranges',
      'etag',
      'location',
    ]) {
      final value = source.headers.value(key);
      if (value != null) target.headers.set(key, value);
    }
    target.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
  }

  static Future<void> _forward(
    HttpClientResponse source,
    HttpResponse target,
  ) async {
    _copyHeaders(source, target);
    final range = source.headers.value('content-range');
    if (range != null) target.headers.set('content-range', range);
    target.statusCode = source.statusCode;
    target.contentLength = source.contentLength;
    await target.addStream(source);
    await target.close();
  }
}

class _Prefix {
  _Prefix(this.url, this.etag, this.total, this.bytes);

  final Uri url;
  final String etag;
  final int total;
  final Uint8List bytes;
  final Stopwatch age = Stopwatch()..start();
}
