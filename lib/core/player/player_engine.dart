import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodChannel;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../error_log.dart';
import 'seek_gate.dart';

/// 播放引擎抽象。
///
/// 播放器页只依赖这一层：创建 / 销毁、打开媒体、播放控制、属性读写都在
/// 引擎内完成。当前实现是 media_kit（libmpv），未来替换内核或做假引擎
/// 单测时不需要改播放器页。
abstract class PlayerEngine {
  PlayerStream get stream;
  PlayerState get state;
  VideoController get videoController;

  Future<void> initialize();
  Future<void> open(Media media, {bool play = true});
  Future<void> play();
  Future<void> pause();
  Future<void> playOrPause();
  Future<void> stop();

  /// 跳转播放位置。
  ///
  /// media_kit 实现里经由 [SeekGate]：未打开媒体时忽略、密集连发合并成
  /// 最新目标、异常不外抛（只进 ErrorLog breadcrumb——安卓拖进度条崩溃
  /// 的证据先行防御）。详见 [SeekGate]。
  Future<void> seek(Duration position);

  Future<void> setVolume(double volume);
  Future<void> setRate(double rate);
  Future<void> setAudioTrack(AudioTrack track);
  Future<void> setSubtitleTrack(SubtitleTrack track);

  /// 写入 mpv 属性（非原生引擎 / 属性不可用时静默忽略）。
  Future<void> setProperty(String name, String value);

  /// 执行 mpv input command（`change-list` 等属性 API 表达不了的操作）。
  ///
  /// 默认实现是静默 no-op：假引擎/非原生平台（测试桩、Cast 等抽象实现）
  /// 无 mpv 可言；真实行为只在 [MpvPlayerEngine] 里走 `mpv_command`。
  Future<void> command(List<String> args) async {}

  /// 读取 mpv 属性；不可用时返回 null。
  Future<String?> getProperty(String name);

  /// 截取当前画面；不可用时返回 null。
  Future<Uint8List?> screenshot({
    String format = 'image/png',
    bool includeLibassSubtitles = true,
  });

  Future<void> dispose();
}

/// media_kit（libmpv）实现。
class MpvPlayerEngine implements PlayerEngine {
  MpvPlayerEngine({PlayerConfiguration? configuration})
    : _player = Player(
        configuration:
            configuration ??
            const PlayerConfiguration(logLevel: MPVLogLevel.warn),
      ) {
    videoController = VideoController(_player);
    _seekGate = SeekGate(run: _player.seek, onEvent: _onSeekEvent);
  }

  final Player _player;
  Future<void>? _closing;
  int _operation = 0;
  bool _androidFallbackConfigured = false;
  static const _videoChannel = MethodChannel(
    'com.alexmercerind/media_kit_video',
  );

  /// The number of Windows texture frames submitted by this player.
  Future<int?> textureFrameCount() async {
    if (!Platform.isWindows || _closing != null) return null;
    try {
      final count = await _videoChannel.invokeMethod<int>(
        'VideoOutputManager.FrameCount',
        {'handle': (await _player.handle).toString()},
      );
      return count != null && count >= 0 ? count : null;
    } catch (_) {
      return null;
    }
  }

  /// Waits until this player has presented a new Windows texture frame.
  /// [baseline] is the [textureFrameCount] future captured before open.
  Future<void> recordNextTextureFrame({
    required Future<int?> baseline,
    required Stopwatch watch,
    required bool Function() cancelled,
    required void Function(int elapsedMs) onPresented,
  }) async {
    if (!Platform.isWindows) return;
    final previous = await baseline ?? 0;
    while (!cancelled() && watch.elapsed < const Duration(seconds: 20)) {
      final frames = await textureFrameCount();
      if (cancelled()) return;
      if (frames != null && frames > previous && (state.width ?? 0) > 0) {
        onPresented(watch.elapsedMilliseconds);
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  @override
  late final VideoController videoController;

  /// seek 防御闸门（安卓拖进度条崩溃的 Dart 层防御 + breadcrumb）。
  late final SeekGate _seekGate;

  /// breadcrumb 节流：发起/完成 800ms 内只记一条（拖动几十连发不刷屏），
  /// 异常/忽略不节流。
  void _onSeekEvent(
    SeekGateEvent event,
    Duration position,
    Object? error,
    StackTrace? stack,
  ) {
    final ms = position.inMilliseconds;
    switch (event) {
      case SeekGateEvent.dispatch:
        ErrorLog.instance.record('播放', 'seek 发起 → ${ms}ms');
      case SeekGateEvent.applied:
        ErrorLog.instance.record('播放', 'seek 调用返回 → ${ms}ms');
      case SeekGateEvent.ignored:
        // 未就绪被忽略：通常是换源/关闭后残存的进度条事件。
        ErrorLog.instance.record('播放', 'seek 忽略（播放器未就绪）→ ${ms}ms');
      case SeekGateEvent.error:
        ErrorLog.instance.record('播放', 'seek 失败（$ms ms）：$error', stack);
    }
  }

  @override
  PlayerStream get stream => _player.stream;

  @override
  PlayerState get state => _player.state;

  @override
  Future<void> initialize() async {
    MediaKit.ensureInitialized();
  }

  @override
  Future<void> open(Media media, {bool play = true}) async {
    if (_closing != null) return;
    final operation = ++_operation;
    _seekGate.close();
    if (Platform.isAndroid && !_androidFallbackConfigured) {
      // libmpv can switch from MediaCodec to its software decoder in place.
      try {
        await setProperty('hwdec-software-fallback', 'yes');
        _androidFallbackConfigured = true;
      } catch (_) {
        // Keep playback available on builds without this option.
      }
    }
    if (_closing != null || operation != _operation) return;
    await _player.open(media, play: play);
    if (_closing == null && operation == _operation) _seekGate.open();
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> playOrPause() => _player.playOrPause();

  @override
  Future<void> stop() async {
    if (_closing != null) return;
    _operation++;
    _seekGate.close();
    await _player.stop();
  }

  @override
  Future<void> seek(Duration position) => _seekGate.seek(position);

  @override
  Future<void> setVolume(double volume) => _player.setVolume(volume);

  @override
  Future<void> setRate(double rate) => _player.setRate(rate);

  @override
  Future<void> setAudioTrack(AudioTrack track) => _player.setAudioTrack(track);

  @override
  Future<void> setSubtitleTrack(SubtitleTrack track) =>
      _player.setSubtitleTrack(track);

  @override
  Future<void> setProperty(String name, String value) async {
    final platform = _player.platform;
    if (platform is NativePlayer) {
      await platform.setProperty(name, value);
    }
  }

  @override
  Future<void> command(List<String> args) async {
    final platform = _player.platform;
    if (platform is NativePlayer) {
      await platform.command(args);
    }
  }

  @override
  Future<String?> getProperty(String name) async {
    final platform = _player.platform;
    if (platform is NativePlayer) {
      try {
        return await platform.getProperty(name);
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  @override
  Future<Uint8List?> screenshot({
    String format = 'image/png',
    bool includeLibassSubtitles = true,
  }) => _player.screenshot(
    format: format,
    includeLibassSubtitles: includeLibassSubtitles,
  );

  @override
  Future<void> dispose() {
    _operation++;
    _seekGate.close();
    return _closing ??= _player.dispose();
  }
}
