import 'dart:async';
import 'dart:io' show HttpClient;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../theme/app_metrics.dart';
import '../theme/player_overlay_theme.dart';
import '../core/player/player_engine.dart';
import '../core/player/mpv_headers.dart';
import '../core/player/mpv_list_encoding.dart';
import '../core/player/playback_failure_gate.dart';
import '../core/player/buffered_seek_hold.dart';
import '../core/player/playback_resume.dart';
import '../core/cast/cast_controller.dart';
import '../core/cast/cast_media_fallback.dart';
import '../core/cast/cast_relay_probe.dart';
import '../core/aqua_api.dart';
import '../core/bili/api.dart';
import '../core/error_log.dart';
import '../core/player/track_preference.dart';
import '../core/sources/episode_locator.dart';
import '../core/sources/media_proxy.dart';
import '../core/sources/resolved_playback.dart';
import '../core/sources/parse_engine.dart';
import '../core/sources/source_adapter.dart';
import '../core/sources/source_import.dart';
import '../store/stores.dart';
import '../widgets/ui/app_gap.dart';
import '../widgets/ui/app_icons.dart';
import '../widgets/glass/glass_overlay.dart';
import '../widgets/cast_panel.dart';
import '../widgets/player_track_sheet.dart';
import '../widgets/common.dart';
import '../widgets/danmaku_overlay.dart';
import '../widgets/danmaku_settings_sheet.dart';
import '../widgets/loading.dart';

/// 分集播放地址解析钩子：bili:// 协议等需要播放时现解析的源提供。
class ResolvedPlay {
  const ResolvedPlay({required this.videoUrl, this.audioUrl, this.notice});
  final String videoUrl;
  final String? audioUrl;
  final String? notice;
}

typedef EpisodePlayResolver = Future<ResolvedPlay> Function(
  UnifiedEpisode episode,
);

/// 第三方源轻量播放器：mpv 直链播放（Media httpHeaders 支持 Referer/UA），
/// 每 5 秒回写历史（sourceKey 区分来源），失败自动换线（先线路后源由上层处理）。
/// [resolvePlay] 提供时支持 DASH 音视频双轨（mpv audio-files，BiliSail 同方案）
/// 与弹幕（[loadDanmaku]）。
class SourcePlayerScreen extends StatefulWidget {
  const SourcePlayerScreen({
    super.key,
    required this.source,
    required this.series,
    required this.line,
    required this.startIndex,
    required this.adapter,
    this.resolvePlay,
    this.loadDanmaku,
    this.onSendDanmaku,
  });

  final SourceConfig source;
  final UnifiedSeries series;
  final PlayLine line;
  final int startIndex;
  final SourceAdapter adapter;
  final EpisodePlayResolver? resolvePlay;
  final Future<List<DanmakuItem>> Function(UnifiedEpisode episode)? loadDanmaku;

  /// 发送弹幕钩子（B 站源提供；null = 不显示发送入口）。返回当前分集 URL。
  final Future<void> Function(UnifiedEpisode episode, String msg)?
  onSendDanmaku;

  @override
  State<SourcePlayerScreen> createState() => _SourcePlayerScreenState();
}

class _SourcePlayerScreenState extends State<SourcePlayerScreen> {
  late final PlayerEngine _engine;
  int _index = 0;

  /// 当前线路（失败自动换线：先线路后交还上层换源）。
  int _lineIndex = 0;
  int _autoSwitchCount = 0;
  bool _proxyUsed = false;
  bool _directRetried = false;
  String? _error;

  /// 解析接口的提示（如「高清需登录」）：只做轻提示，复用失败面板会误报。
  String? _notice;
  bool _loading = true;

  /// 本次播放请求代号：切集/换线后，旧请求的 await 结果一律丢弃。
  int _openEpoch = 0;

  /// 是否持有 MediaProxy 引用；成对 acquire/release，最多持有 1 份。
  bool _proxyRef = false;

  /// 换线时用播放器的实际位置确认断点。
  final PlaybackResume _resume = PlaybackResume();
  final _seekHold = BufferedSeekHold();
  Duration _reportedPosition = Duration.zero;
  Stopwatch? _startupWatch;

  /// 用户主动拖动进度条后允许一次历史回退写盘。
  bool _allowHistoryRewind = false;

  /// dispose 里不能再查 context，store 引用在首次使用时缓存。
  late final HistoryStore _history = AppScope.read(context).history;
  late final SourceHealthStore _health = AppScope.read(context).sourceHealth;

  PlayLine get _line {
    final lines = widget.series.lines;
    return lines[_lineIndex.clamp(0, lines.length - 1)];
  }

  /// 换线后线路长度可能不同：所有取集的地方一律走这里，避免用已过期的
  /// `widget.line.episodes.length` 造成 RangeError。
  UnifiedEpisode get _episode {
    final eps = _line.episodes;
    if (eps.isEmpty) return UnifiedEpisode(title: '', url: '', index: 0);
    return eps[_index.clamp(0, eps.length - 1)];
  }

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  List<DanmakuItem> _danmaku = const [];
  bool _playing = false;
  bool _buffering = false;
  bool _showControls = true;
  Timer? _hideTimer;
  Timer? _historyTimer;

  /// 字幕时差（秒）。按剧记忆（historyKey），面板调整后持久化。
  double _subDelay = 0;

  /// 音轨/字幕选择按剧记忆（面板展示序；字幕 -1=关闭）。
  int? _prefAudioIndex;
  int? _prefSubtitleIndex;
  String? _prefAudioKey;
  String? _prefSubtitleKey;
  bool _trackPrefApplied = false;
  StreamSubscription? _tracksSub;

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<bool>? _playingSub;
  StreamSubscription<bool>? _completedSub;
  StreamSubscription<bool>? _bufferingSub;

  /// mpv 的 403 / 404 / 协议不支持 / 解码失败不会让 `open()` 抛异常，只走
  /// error stream。不订阅就会「黑屏转圈但 UI 显示播放中」，失败链永不触发。
  StreamSubscription<String>? _errorSub;

  /// 当前一次打开尝试的上下文：error stream 回调靠它复用同一条失败链。
  ResolvedPlayback? _attemptPlayback;
  bool _attemptForceDirect = false;
  String _attemptStage = '';
  bool _playingConfirmed = false;

  /// 本次打开是否已经记过「时长就绪」。直链源（西饭/CMS）原来在日志里只有
  /// 一行「打开」，看不出到底出没出画；时长一到位补一行真值便于对账。
  bool _durationLogged = false;

  /// 同一 epoch 只处理一次失败（catch 与 error stream 可能同时到达）。
  int _failureHandledEpoch = -1;

  /// mpv 在开播阶段常先报一条非致命错误（某个分片 / 音轨 / 广告段失败后
  /// 回退），主画面随后仍能出画。给一个宽限期，期间出画就撤销失败判定，
  /// 避免「正在正常播放却弹播放失败」。
  Timer? _errorGraceTimer;

  /// 是否已经有可见播放进度：区分「真的打不开」与「运行期非致命错误」。
  bool get _isVisiblyPlaying => hasVisiblePlayback(
    playingConfirmed: _playingConfirmed,
    playing: _playing,
    position: _position,
    buffering: _buffering,
  );

  @override
  void initState() {
    super.initState();
    _lineIndex = widget.series.lines.indexOf(widget.line);
    if (_lineIndex < 0) _lineIndex = 0;
    _index = widget.startIndex.clamp(0, _line.episodes.length - 1);
    _engine = MpvPlayerEngine();
    // 字幕时差按剧记忆：开播即注入（面板调整会实时覆盖）。
    _subDelay =
        (_history.entries
                .where((h) => h.seriesId == widget.series.historyKey)
                .firstOrNull
                ?.subtitleDelayMs ??
            0) /
        1000.0;
    if (_subDelay != 0) {
      // ignore: discarded_futures
      _engine.setProperty('sub-delay', '$_subDelay');
    }
    // 轨道偏好：读记忆 + 就绪事件驱动应用。
    final histEntry = _history.entries
        .where((h) => h.seriesId == widget.series.historyKey)
        .firstOrNull;
    _prefAudioIndex = histEntry?.audioTrackIndex;
    _prefSubtitleIndex = histEntry?.subtitleTrackIndex;
    _prefAudioKey = (histEntry?.audioTrackKey ?? '').isEmpty
        ? null
        : histEntry!.audioTrackKey;
    _prefSubtitleKey = (histEntry?.subtitleTrackKey ?? '').isEmpty
        ? null
        : histEntry!.subtitleTrackKey;
    _tracksSub = _engine.stream.tracks.listen((_) => _applyTrackPreference());
    _errorSub = _engine.stream.error.listen((message) {
      if (message.isEmpty) return;
      final playback = _attemptPlayback;
      if (playback == null || !_isCurrentOpen(_openEpoch)) return;
      // 已经出画 / 有播放进度 / 正在缓冲 → 只是运行期非致命错误（分片、
      // 字幕、音轨回退等），只留痕，绝不弹失败面板、绝不换线。
      if (_isVisiblyPlaying) {
        ErrorLog.instance.record(
          '源播放运行期错误(${_diagLabel(playback, '运行期')})',
          message,
          StackTrace.current,
        );
        _errorGraceTimer?.cancel();
        _errorGraceTimer = null;
        return;
      }
      // 开播阶段：mpv 可能先报错再自行回退成功。延迟判定，期间出画即撤销。
      final epoch = _openEpoch;
      final forceDirect = _attemptForceDirect;
      final stage = _attemptStage;
      _errorGraceTimer?.cancel();
      _errorGraceTimer = Timer(playbackErrorGrace, () {
        if (!mounted || !_isCurrentOpen(epoch)) return;
        if (_isVisiblyPlaying) return;
        unawaited(
          _handleFailure(
            message,
            StackTrace.current,
            epoch: epoch,
            playback: playback,
            forceDirect: forceDirect,
            stage: stage,
          ),
        );
      });
    });
    castController.bindPlaybackCallbacks(
      this,
      remoteStopped: (device, position) {
        if (!mounted) return;
        final behavior = AppScope.read(context).settings.castDisconnectBehavior;
        if (behavior != 'resumeLocal') return;
        if (position > Duration.zero) {
          _resume.clear();
          _engine.seek(position);
        }
        _engine.play();
        setState(() {});
      },
      autoReconnected: () {
        if (!mounted) return;
        if (context.mounted) {
          showGlassToast(context, '已自动恢复投屏');
        }
      },
      sessionLost: (device) {
        if (!mounted) return;
        if (context.mounted) {
          showGlassToast(context, '投屏连接已断开');
        }
      },
    );
    _open();
    _historyTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => _recordHistory(finished: false),
    );
  }

  @override
  void dispose() {
    castController.unbindPlaybackCallbacks(this);
    _openEpoch++;
    _recordHistory(finished: false);
    _stopCastRelay();
    unawaited(_releaseProxy());
    _historyTimer?.cancel();
    _hideTimer?.cancel();
    _tracksSub?.cancel();
    _errorSub?.cancel();
    _errorGraceTimer?.cancel();
    _posSub?.cancel();
    _durSub?.cancel();
    _playingSub?.cancel();
    _completedSub?.cancel();
    _bufferingSub?.cancel();
    _engine.dispose();
    super.dispose();
  }

  /// 这次打开是否仍然有效：页面还在，且没有被更晚的打开顶掉。
  bool _isCurrentOpen(int epoch) => mounted && epoch == _openEpoch;

  /// 本地播放与投屏共用同一份解析结果，杜绝「APP 内 403、投屏却能播」的
  /// 链路分叉。两条路径都必须从这里取 url 与 headers。
  ResolvedPlayback _playback(
    UnifiedEpisode ep, {
    required bool adFilterEnabled,
  }) => resolvePlayback(
    rawUrl: ep.url,
    sourceHeaders: widget.source.headers,
    adFilterEnabled: adFilterEnabled,
    baseUrl: widget.source.api,
  );

  /// 去广告代理启用前的轻量探测：只取前 16 字节，任何失败都直接走直链。
  /// 探测本身绝不能阻断播放。
  Future<bool> _probeProxy(ResolvedPlayback playback) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final req = await client.getUrl(Uri.parse(playback.url));
      playback.headers.forEach((k, v) => req.headers.set(k, v));
      req.headers.set('Range', 'bytes=0-16');
      final res = await req.close().timeout(const Duration(seconds: 3));
      await res.drain();
      return res.statusCode >= 200 && res.statusCode < 400;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// [fresh] = 一次全新的播放请求（换集 / 重试 / 用户主动换线路）。
  /// 递归回退（代理→直链、换线）必须传 false，否则会把回退额度重置成死循环。
  ///
  /// [resumeAt] 是换线时沿用的断点，到位前暂停回写进度。
  Future<void> _open({
    bool forceDirect = false,
    bool fresh = true,
    Duration resumeAt = Duration.zero,
  }) async {
    if (fresh) {
      // 旧实现从不复位这三个状态：第一集代理失败后，后续每集仍走代理却
      // 不再回退直链，换线额度耗尽后任何失败直接终态 —— 表现为「第一集能播，
      // 之后全播不出来」。
      _directRetried = false;
      _autoSwitchCount = 0;
      _proxyUsed = false;
      _failureHandledEpoch = -1;
    }
    _resume.prepare(resumeAt);
    _seekHold.clear();
    _errorGraceTimer?.cancel();
    _errorGraceTimer = null;
    final epoch = ++_openEpoch;
    _playingConfirmed = false;
    _attemptForceDirect = forceDirect;
    _attemptStage = '探测';
    final ep = _episode;
    if (ep.url.trim().isEmpty) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '该分集没有播放地址，请换线路或换源';
        });
      }
      return;
    }
    // async 间隙不再读 context：开头一次性取好。
    final scope = AppScope.read(context);
    final jxParses = scope.marketSites.parses;
    final playback = _playback(
      ep,
      adFilterEnabled: scope.settings.sourcesAdFilter,
    );
    _attemptPlayback = playback;
    // 默认路径 = 直链 + mpv 双保险头注入。去广告代理只在「用户开启 + 是 HLS
    // + 上游探测通过 + 本集还没试过直链回退」时启用。
    var wantProxy =
        !forceDirect &&
        !_directRetried &&
        widget.resolvePlay == null &&
        widget.source.kind != SourceKind.spider &&
        playback.needsProxy;
    if (wantProxy && !await _probeProxy(playback)) wantProxy = false;
    if (!_isCurrentOpen(epoch)) return;
    if (!wantProxy) {
      _proxyUsed = false;
      await _releaseProxy();
    }
    setState(() {
      _loading = true;
      _error = null;
      _notice = null;
    });
    try {
      var url = ep.url;
      String? audioUrl;
      List<DanmakuItem> danmaku = const [];
      // 播放时解析钩子（B 站等 DASH 双轨源）。
      if (widget.resolvePlay != null) {
        final resolved = await widget.resolvePlay!(ep);
        if (!_isCurrentOpen(epoch)) return;
        // resolved 携带的提示只进状态条，无需 context。
        url = resolved.videoUrl;
        audioUrl = resolved.audioUrl;
        if (resolved.notice != null) {
          // 解析提示（如「高清需登录」）不是播放失败，只走轻提示条。
          setState(() => _notice = resolved.notice);
        }
        if (widget.loadDanmaku != null) {
          try {
            danmaku = await widget.loadDanmaku!(ep);
          } catch (_) {
            danmaku = const [];
          }
          if (!_isCurrentOpen(epoch)) return;
        }
      }
      if (wantProxy) {
        _attemptStage = '代理';
        // 必须先 acquire 才能 wrap：wrap 直接读已监听端口的 server.port。
        await _acquireProxy();
        if (!_isCurrentOpen(epoch)) return;
        url = MediaProxy.instance.wrap(url, headers: playback.headers);
        _proxyUsed = true;
      }
      // 音轨分离：mpv audio-files 选项在 loadfile 前设置才生效。
      _attemptStage = '初始化';
      await _engine.initialize();
      if (!_isCurrentOpen(epoch)) return;
      // Media(httpHeaders:) 在部分平台不落到 libmpv 请求上（防盗链源全 403），
      // 补 http-header-fields / user-agent 原生属性做双保险。
      _attemptStage = '头注入';
      await MpvHeaders.install(_engine, playback.headers);
      if (!_isCurrentOpen(epoch)) return;
      // audio-files 是路径列表：URL 经 mpvListEntry 转义（Android 的 ':' 分隔符
      // 会把 'https://...' 切碎，11-20 取证）。audioUrl 为空（含 null）时用
      // change-list clr 清残留——setProperty 传空串会被 parse_str_list 先放入
      // 一条空条目去打开（「Failed to open .」被判 permanent 假失败）；同一
      // 屏的多次尝试可能前一带音轨、后一带不动，不清会错挂上一轨。
      if (audioUrl != null && audioUrl.isNotEmpty) {
        await _engine.setProperty('audio-files', mpvListEntry(audioUrl));
      } else {
        await _engine.command(mpvClearPathListCommand('audio-files'));
      }
      if (!_isCurrentOpen(epoch)) return;
      // jx：非直链地址先走解析接口（配置里的 type=1 parse）。
      if (!ParseEngine.isDirectMedia(url)) {
        _attemptStage = '解析';
        if (jxParses.isEmpty) {
          ErrorLog.instance.record(
            _diagLabel(playback, '无解析接口'),
            '该地址不是媒体直链且没有配置 jx 解析接口，请到源市场扫描或粘贴带 parses 的配置',
            StackTrace.current,
          );
        } else {
          final parsed = await ParseEngine().resolve(url, parses: jxParses);
          if (!_isCurrentOpen(epoch)) return;
          if (parsed != null) {
            url = parsed.url;
          } else {
            ErrorLog.instance.record(
              _diagLabel(playback, '解析失败'),
              '全部 ${jxParses.length} 个解析接口均失败，仍尝试原地址',
              StackTrace.current,
            );
          }
        }
      }
      _attemptStage = '打开';
      final watch = _startupWatch = Stopwatch()..start();
      final engine = _engine;
      final baseline = engine is MpvPlayerEngine
          ? engine.textureFrameCount()
          : null;
      await engine.open(
        Media(url, httpHeaders: playback.headers, start: _resume.target),
      );
      if (!_isCurrentOpen(epoch)) return;
      _resume.opened();
      if (engine is MpvPlayerEngine && baseline != null) {
        unawaited(
          engine.recordNextTextureFrame(
            baseline: baseline,
            watch: watch,
            cancelled: () =>
                !mounted ||
                !_isCurrentOpen(epoch) ||
                !identical(_startupWatch, watch),
            onPresented: (ms) {
              ErrorLog.instance.record('源播放', '首帧提交 · ${ms}ms');
            },
          ),
        );
      }
      _subscribe();
      _danmaku = danmaku;
      ErrorLog.instance.record(
        '源播放',
        '打开 ${widget.source.name}/${_line.name}/${ep.title}'
            '${resumeAt > Duration.zero ? ' resumeAt=${resumeAt.inSeconds}s' : ''}'
            ' · ${_proxyUsed ? 'proxy' : 'direct'}',
      );
      setState(() {
        _loading = false;
        _error = null;
      });
      _armHideTimer();
      _recordHistory(finished: false);
    } catch (e, stack) {
      await _handleFailure(
        e,
        stack,
        epoch: epoch,
        playback: playback,
        forceDirect: forceDirect,
        stage: _attemptStage,
      );
    }
  }

  /// 播放失败的单一入口：catch 与 mpv error stream 共用，保证任何失败都会
  /// 走「代理→直链→换线→终态」的完整恢复链并落盘诊断。
  Future<void> _handleFailure(
    Object error,
    StackTrace stack, {
    required int epoch,
    required ResolvedPlayback playback,
    required bool forceDirect,
    required String stage,
  }) async {
    if (!_isCurrentOpen(epoch)) return;
    if (_failureHandledEpoch == epoch) return;
    _failureHandledEpoch = epoch;
    ErrorLog.instance.record(_diagLabel(playback, stage), error, stack);
    // 已经在出画（有进度 / playing / 缓冲中）：把画面换成失败面板是错的，
    // 这类错误只留日志。真正的「打不开」在宽限期结束时仍无进度才走到这里。
    if (_isVisiblyPlaying) return;
    // 代理路径失败：回退直链重试一次；必须显式绕过代理，否则会再炸一次。
    if (_proxyUsed && !_directRetried) {
      _directRetried = true;
      _proxyUsed = false;
      await _releaseProxy();
      await _open(forceDirect: true, fresh: false);
      return;
    }
    // 自动换线：同源还有下一条线路就切过去重试。
    // 必须保留当前集与位置：旧实现写死 `_index = 0`，换线即回第 1 集且从头播，
    // 是用户反馈「切换资源后跳回开头」的直接来源。
    final lines = widget.series.lines;
    if (_autoSwitchCount < lines.length - 1 && _lineIndex + 1 < lines.length) {
      _autoSwitchCount++;
      final fromEpisodes = _line.episodes;
      final fromIndex = _index;
      final nextLine = lines[_lineIndex + 1];
      final nextIndex = matchEpisodeIndex(
        from: fromEpisodes,
        fromIndex: fromIndex,
        to: nextLine.episodes,
      );
      final resumeAt = _position;
      ErrorLog.instance.record(
        '源播放',
        '自动换线 ${_line.name} → ${nextLine.name}'
            ' · 第 ${fromIndex + 1}/${fromEpisodes.length} 集'
            ' → 第 ${nextIndex + 1}/${nextLine.episodes.length} 集'
            ' · resumeAt=${resumeAt.inSeconds}s',
      );
      setState(() {
        _lineIndex++;
        _index = nextIndex;
      });
      await _open(forceDirect: forceDirect, fresh: false, resumeAt: resumeAt);
      return;
    }
    // 终态失败才写健康分：换线优先级与冷却都依赖失败计数。
    await _health.recordFailure(widget.source.id, '$error', playFailure: true);
    if (!mounted) return;
    setState(() {
      _loading = false;
      _playing = false;
      _error =
          '播放失败（$stage）。可点「重试」或「换线路」；'
          '若仍失败请到「我的 → 关于」复制错误日志';
      _notice = null;
    });
  }

  /// 出画后撤销宽限期内的待定失败，并清掉可能已显示的误报面板。
  void _clearPendingFailure() {
    _errorGraceTimer?.cancel();
    _errorGraceTimer = null;
    if (_error != null && mounted) {
      setState(() => _error = null);
    }
  }

  String _diagLabel(ResolvedPlayback playback, String stage) =>
      '源播放[${widget.source.name}/${widget.series.title}/${_line.name}/'
      '${_episode.title}/$stage/${playback.diagnostic}/'
      '${_proxyUsed ? 'proxy' : 'direct'}]';

  Future<void> _acquireProxy() async {
    if (_proxyRef) return;
    await MediaProxy.instance.acquire();
    _proxyRef = true;
  }

  Future<void> _releaseProxy() async {
    if (!_proxyRef) return;
    _proxyRef = false;
    await MediaProxy.instance.release();
  }

  /// B 站等 resolvePlay 分支仍用源级头（不经过 resolvePlayback 的 HLS 判定）。
  Map<String, String> _headers() {
    final h = Map.of(widget.source.headers);
    if (headerOf(h, 'user-agent') == null) {
      h['User-Agent'] = SourceImporter.defaultUa;
    }
    return h;
  }

  /// 投屏用的「防盗链信号头」：与本地播放共用同一份 [ResolvedPlayback]。
  Map<String, String> _castHeaders(ResolvedPlayback playback) =>
      castHeadersOf(playback);

  /// 应用按剧轨道偏好（stream.tracks 驱动，每集一次；序号越界保持默认）。
  void _applyTrackPreference() {
    if (_trackPrefApplied || !mounted) return;
    final tracks = _engine.state.tracks;
    final audio = tracks.audio
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();
    final subs = tracks.subtitle
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();
    if (_prefAudioIndex == null &&
        _prefSubtitleIndex == null &&
        (_prefAudioKey ?? '').isEmpty &&
        (_prefSubtitleKey ?? '').isEmpty) {
      _trackPrefApplied = true;
      return;
    }
    if (audio.isEmpty && subs.isEmpty) return; // 轨道事件未到
    _trackPrefApplied = true;
    final audioTarget = _resolveTrackTarget(
      _prefAudioIndex,
      _prefAudioKey,
      audio,
      (t) =>
          TrackPreference.stableTrackKey(language: t.language, title: t.title),
    );
    final subTarget = _resolveTrackTarget(
      _prefSubtitleIndex,
      _prefSubtitleKey,
      subs,
      (t) =>
          TrackPreference.stableTrackKey(language: t.language, title: t.title),
    );
    if (audioTarget != null) {
      unawaited(_engine.setAudioTrack(audio[audioTarget]));
    }
    if (_prefSubtitleIndex == TrackPreference.subtitleOff) {
      unawaited(_engine.setSubtitleTrack(SubtitleTrack.no()));
    } else if (subTarget != null) {
      unawaited(_engine.setSubtitleTrack(subs[subTarget]));
    }
  }

  /// 轨道目标解析（Pathfin 语义）：稳定身份键**唯一命中**优先——命中多条
  /// 宁可保持默认（不错配语言）；键缺失/失配时序号在界内兜底。
  static int? _resolveTrackTarget(
    int? index,
    String? key,
    List<dynamic> tracks,
    String? Function(dynamic track) keyOf,
  ) {
    final keys = [for (final t in tracks) keyOf(t)];
    if (key != null && key.isNotEmpty) {
      final unique = TrackPreference.uniqueMatchIndex(key, keys);
      if (unique != null) return unique;
    }
    if (index != null && index >= 0 && index < tracks.length) return index;
    return null;
  }

  void _subscribe() {
    _trackPrefApplied = false;
    _durationLogged = false;
    _posSub?.cancel();
    _durSub?.cancel();
    _playingSub?.cancel();
    _completedSub?.cancel();
    _bufferingSub?.cancel();
    _posSub = _engine.stream.position.listen((p) {
      _reportedPosition = p;
      if (!mounted) return;
      final resume = _resume.target;
      if (resume != null) {
        switch (_resume.onPosition(p)) {
          case PlaybackResumeAction.wait:
            return;
          case PlaybackResumeAction.retry:
            ErrorLog.instance.record(
              '源播放',
              '续播未到位：期望 ${resume.inSeconds}s，实际 ${p.inSeconds}s → 补救 seek',
            );
            unawaited(_engine.seek(resume));
            return;
          case PlaybackResumeAction.giveUp:
            ErrorLog.instance.record(
              '源播放',
              '续播放弃保护：期望 ${resume.inSeconds}s，实际 ${p.inSeconds}s',
            );
          case PlaybackResumeAction.accept:
            ErrorLog.instance.record(
              '源播放',
              '续播到位：期望 ${resume.inSeconds}s，实际 ${p.inSeconds}s',
            );
        }
      }
      _followHeldSeek(p, buffering: _buffering);
      if (_seekHold.holding) return;
      setState(() => _position = p);
      // 有播放进度 = 已经出画：撤销待定的失败判定与已误报的面板。
      if (p > Duration.zero) _clearPendingFailure();
    });
    _durSub = _engine.stream.duration.listen((d) {
      if (!mounted) return;
      setState(() => _duration = d);
      if (d > Duration.zero && !_durationLogged) {
        _durationLogged = true;
        ErrorLog.instance.record(
          '源播放',
          '时长就绪 ${widget.source.name}/${widget.line.name}'
              ' 第${_episode.index}集 · dur=${_format(d)}',
        );
      }
    });
    _playingSub = _engine.stream.playing.listen((v) {
      if (!mounted) return;
      setState(() {
        _playing = v;
        if (v) {
          _loading = false;
          // 出画即撤销失败面板（非致命错误曾被误报成「播放失败」）。
          _error = null;
        }
      });
      if (v) _clearPendingFailure();
      if (v && !_playingConfirmed) {
        _playingConfirmed = true;
        // 真正出画才记成功，对冲终态 recordFailure 造成的健康分单调下降。
        unawaited(
          _health.recordSuccess(widget.source.id, 0).catchError((_) {}),
        );
      }
    });
    _bufferingSub = _engine.stream.buffering.listen((v) {
      if (!mounted) return;
      _followHeldSeek(_reportedPosition, buffering: v);
      setState(() => _buffering = v);
    });
    _completedSub = _engine.stream.completed.listen((completed) {
      if (!mounted || !completed) return;
      _recordHistory(finished: true);
      if (_index < _line.episodes.length - 1) {
        setState(() {
          _index++;
          _position = Duration.zero;
        });
        _open();
      }
    });
  }

  Future<void> _recordHistory({required bool finished}) async {
    final ep = _episode;
    final seconds = _position.inMilliseconds / 1000.0;
    if (!finished) {
      // 换线后等断点得到确认再回写进度。
      if (_resume.target != null) return;
      // 同集回退保护：自动换线/重载把位置打回 0 时，不覆盖断点。
      if (_allowHistoryRewind) {
        _allowHistoryRewind = false;
      } else {
        final existing = _history.get(widget.series.historyKey);
        if (existing != null &&
            existing.episode == ep.index &&
            existing.position > seconds + 10) {
          ErrorLog.instance.record(
            '源播放',
            '历史回退被拒：第${ep.index}集'
                ' 存量 ${existing.position}s > 新 ${seconds}s',
          );
          return;
        }
      }
    }
    await _history.record(
      seriesId: widget.series.historyKey,
      title: widget.series.title,
      coverUrl: widget.series.coverUrl,
      episode: ep.index,
      episodes: _line.episodes.length,
      episodeId: ep.url,
      // HistoryStore 的 position 单位是秒（resumable 阈值 15），不是毫秒。
      position: seconds,
      finished: finished,
      sourceKey: widget.source.id,
      // 详情接口挂掉时的兜底直链（spider 源这里是令牌，仍按原样存）。
      playUrl: ep.url,
    );
  }

  /// 弹幕开关读全局设置（与红果播放器同一份，持久化）。
  bool get _danmakuEnabled => AppScope.read(context).settings.danmakuEnabled;

  /// 弹幕显示设置（与红果播放器共用同一份全局设置）。
  Future<void> _showDanmakuSettings() async {
    await showDanmakuSettingsSheet(context);
    if (mounted) setState(() {});
  }

  Future<void> _showDanmakuSender(UnifiedEpisode ep) async {
    final controller = TextEditingController();
    final sent = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('发弹幕 · ${ep.title}'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 100,
          decoration: const InputDecoration(
            hintText: '说点什么…',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (v) => Navigator.pop(context, v.trim().isNotEmpty),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(context, controller.text.trim().isNotEmpty),
            child: const Text('发送'),
          ),
        ],
      ),
    );
    if (sent != true || !mounted) return;
    try {
      await widget.onSendDanmaku!(ep, controller.text.trim());
      if (!mounted) return;
      setState(() => _osdMessage('弹幕已发送'));
    } catch (e) {
      if (!mounted) return;
      setState(() => _osdMessage('发送失败：$e'));
    }
  }

  void _osdMessage(String text) {
    setState(() => _error = null);
    if (context.mounted) {
      showGlassToast(context, text);
    }
  }

  void _armHideTimer() {
    _hideTimer?.cancel();
    // 与红果播放器一致：4 秒。3 秒常在用户找按钮的半路把控制栏藏掉。
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) setState(() => _showControls = false);
    });
  }

  // ---------- 投屏（DLNA 发送端） ----------

  /// 投屏中继会话（B 站等 DASH 双轨源：castrelay 合流音视频转 HLS）。
  /// [_castRelayApi] 随会话存引用：dispose 里读不到 context 也能回收。
  String? _castRelaySession;
  AquaApi? _castRelayApi;

  /// 解析某一集的可投媒体：resolvePlay 源（B 站 DASH 双轨）→ castRelay 合流
  /// （ffmpeg 带 Referer/UA），中继失败回退直投原始 URL（M1-6 / AC-21，
  /// 不再让「该集没有可投的流」终结投屏）；普通源直链（防盗链信号头经手机代理）。
  /// [scope] 由调用方捕获（闭包异步内不摸 context）。
  Future<CastMedia?> _resolveCastMedia(
    UnifiedEpisode ep,
    int index,
    AppScope scope,
  ) async {
    final title = '${widget.series.title} · ${ep.title}';
    if (widget.resolvePlay != null) {
      final ResolvedPlay resolved;
      try {
        resolved = await widget.resolvePlay!(ep);
      } on Exception {
        return null; // 解析失败：没有可直投的地址（本轮连投终止）。
      }
      if (resolved.videoUrl.isEmpty) return null;
      final h = _headers();
      // 换集连投：停旧中继再起新中继。
      final oldSession = _castRelaySession;
      _castRelaySession = null;
      if (oldSession != null) {
        try {
          await scope.api.castRelayStop(oldSession);
        } catch (_) {}
      }
      final result = await castMediaViaRelayOrDirect(
        title: title,
        directUrl: resolved.videoUrl,
        startRelay: () async {
          final relay = await scope.api.castRelayStart(
            url: resolved.videoUrl,
            audioUrl: resolved.audioUrl ?? '',
            userAgent: headerOf(h, 'user-agent') ?? '',
            referer: headerOf(h, 'referer') ?? '',
            // R2：画质三档随设置透传（Go 侧空/未知值缺省回 balanced）。
            quality: scope.settings.castRelayQuality,
            // 11-09 二期：预起中继用最近一次投屏设备作 hostHint，避免产物
            // URL 在多网卡下落到 127.0.0.1。
            hostHint: castController.lastTargetHost,
          );
          _castRelayApi = scope.api;
          _castRelaySession = relay['session'] as String?;
          // M0-5：跟随中继取流日志进诊断（探针在会话回收时自停）。
          final session = _castRelaySession;
          if (session != null) {
            CastRelayProbe.instance.watch(scope.api.castRelayStatus, session);
          }
          return relay['url'] as String?;
        },
        episodeIndex: ep.index,
        episodeCount: _line.episodes.length,
        // 播放器手里有时长才传真实值（AC-27）；换集连投拿不到下一集时长。
        duration: index == _index && _duration > Duration.zero
            ? _duration
            : null,
        // 剧集级封面随中继/直投两条路径一起透传（DIDL albumArtURI）。
        coverUrl: widget.series.coverUrl,
        onRelayError: (e, st) => ErrorLog.instance.record('投屏中继回退直投', e, st),
        // 诊断按中继会话隔离（11-09 二期）。
        relaySessionOf: () => _castRelaySession ?? '',
      );
      if (result == null) return null;
      final (media, viaRelay) = result;
      if (!viaRelay && mounted) {
        _osdMessage('已改为直投，部分格式电视可能不支持');
      }
      return media;
    }
    // 与 _open 共用同一份解析结果：URL 与 headers 口径完全一致。
    final playback = _playback(
      ep,
      adFilterEnabled: scope.settings.sourcesAdFilter,
    );
    return CastMedia(
      url: playback.url,
      title: title,
      // 剧集级封面投 DIDL albumArtURI（CMS vod_pic；缺失空串即不出标签）。
      coverUrl: widget.series.coverUrl,
      position: index == _index ? _position : Duration.zero,
      episodeIndex: ep.index,
      episodeCount: _line.episodes.length,
      headers: _castHeaders(playback),
      mimeHint: playback.mimeType,
      duration: index == _index && _duration > Duration.zero ? _duration : null,
      // M5-2 字幕接线点：CMS/spider 源目前不提供外挂字幕 URL，源无字幕就
      // 不传（DIDL 不写字幕标签、不制造噪声）；源补齐外挂字幕数据后在此
      // 传入 CastMedia.subtitleUrl 即全链路生效。
    );
  }

  void _stopCastRelay() {
    final session = _castRelaySession;
    _castRelaySession = null;
    CastRelayProbe.instance.unwatch();
    final api = _castRelayApi;
    if (session != null && api != null) {
      api.castRelayStop(session).catchError((_) {});
    }
  }

  Future<void> _openCastSheet() async {
    final ep = _episode;
    final scope = AppScope.read(context);
    // M4-1（安卓低风险确定项）：发起投屏前先暂停本地解码——resolvePlay 源
    // 在下方就会 castRelayStart（ffmpeg 起解），libmpv 不再同时解码同一路流，
    // 避免双解码叠加内存峰值。原实现是投屏成功（面板 'started'）后才 pause。
    // 解析失败或用户取消投屏时在下方恢复播放。
    _engine.pause();
    final media = await _resolveCastMedia(ep, _index, scope);
    if (media == null || !mounted) {
      if (mounted && media == null) {
        // 没有进入投屏面板：恢复发起前暂停的本地播放（M4-1）。
        await _engine.play();
        if (mounted) setState(() {});
      }
      if (mounted) {
        if (context.mounted) {
          showGlassToast(context, '该集没有可投屏的流（解析失败）');
        }
      }
      return;
    }
    // 连播：电视端播完自动投下一集（捕获发起时的集数下标）。
    final castIndex = _index;
    // M5-0：兼容模式选路的本机转码执行体（Go castRelayStart 适配器）。
    // 中继会话沿用 _castRelaySession 生命周期（停旧 → 起新 → 断开回收）。
    // R2/R3：选路决定的输出档位（hls/ts）与已登记的会话字幕一起透传。
    castController.transcodeResolver =
        (m, {relayFormat, relaySubtitleUrl, relayHostHint = ''}) async {
          final oldSession = _castRelaySession;
          _castRelaySession = null;
          if (oldSession != null) {
            try {
              await scope.api.castRelayStop(oldSession);
            } catch (_) {}
          }
          final relay = await scope.api.castRelayStart(
            url: m.url,
            userAgent: headerOf(m.headers, 'user-agent') ?? '',
            referer: headerOf(m.headers, 'referer') ?? '',
            format: relayFormat ?? '',
            subtitleUrl: relaySubtitleUrl?.toString() ?? '',
            quality: scope.settings.castRelayQuality,
            // 11-09：按目标设备路由源 IP 生成产物 URL（否则多网卡下是 127.0.0.1）；
            // 编码提示让 ts 档对 HEVC/AV1 源重编码（多数电视不认 HEVC over TS）。
            hostHint: relayHostHint,
            codecHint: m.codecHint,
          );
          _castRelayApi = scope.api;
          _castRelaySession = relay['session'] as String?;
          // M0-5：跟随中继取流日志进诊断（探针在会话回收时自停）。
          final session = _castRelaySession;
          if (session != null) {
            CastRelayProbe.instance.watch(scope.api.castRelayStatus, session);
          }
          return relay['url'] as String?;
        };
    // 中继完成度快照（11-09 连播修复）：本集是否播完不依赖电视上报的
    // TrackDuration（实时 event HLS 多数报 0），改读产物进度。
    castController.relaySnapshotReader = () => CastRelayProbe.instance.snapshot;
    // 连播/跳集基准 = 会话当前集（episodeIndex = ep.index 为 0-based，
    // 下一集 = 该值 + 1）；捕获的 castIndex 仅作会话无媒体时的回退——
    // 恢复投送后本地行索引与会话集数错位会跳集（player_screen 同病）。
    int nextEpisodeBase() => castController.currentMedia == null
        ? castIndex + 1
        : castController.currentMedia!.episodeIndex + 1;
    castController.onNextEpisode = () async {
      final n = nextEpisodeBase();
      if (n >= _line.episodes.length) return null;
      return _resolveCastMedia(_line.episodes[n], n, scope);
    };
    // 遥控器上一集/手动跳集（delta 语义；0 与越界返回 null）。
    castController.onEpisodeJump = (delta) async {
      if (delta == 0) return null;
      final n = nextEpisodeBase() - 1 + delta;
      if (n < 0 || n >= _line.episodes.length) return null;
      return _resolveCastMedia(_line.episodes[n], n, scope);
    };
    final result = await showCastSheet(
      context,
      media: media,
      onLocalPause: () => _engine.pause(),
    );
    if (!mounted || result == null) {
      // 发起前暂停了本地解码（M4-1）：取消投屏即恢复本地播放。
      if (mounted && result == null) {
        await _engine.play();
        if (mounted) setState(() {});
      }
      return;
    }
    if (result == 'disconnect') {
      final position = await castController.disconnect();
      _stopCastRelay();
      if (!mounted) return;
      final behavior = AppScope.read(context).settings.castDisconnectBehavior;
      if (behavior == 'resumeLocal' && position > Duration.zero) {
        _resume.clear();
        await _engine.seek(position);
        await _engine.play();
        if (mounted) setState(() {});
      }
    }
  }

  void _followHeldSeek(Duration reported, {required bool buffering}) {
    final decision = _seekHold.observe(
      position: reported,
      buffering: buffering,
    );
    if (decision == SeekHoldDecision.retry) {
      final wanted = _seekHold.target;
      if (wanted == null) return;
      ErrorLog.instance.record(
        '源播放',
        '拖动未到位：期望 ${wanted.inSeconds}s，实际 ${reported.inSeconds}s → 缓冲后补跳',
      );
      unawaited(_engine.seek(wanted));
    } else if (decision == SeekHoldDecision.giveUp && mounted) {
      setState(() => _position = reported);
    }
  }

  void _toggleControls() {
    final bool next = !_showControls;
    // 留一条痕：控制栏显隐只能靠点击，用户反馈「点了没反应」时这条日志能区分
    // 「点击没进来」与「进来后又自动隐藏」（4 秒计时）。
    ErrorLog.instance.record('源播放', '控制栏 ${next ? '唤出' : '收起'}（点击画面）');
    setState(() => _showControls = next);
    if (next) _armHideTimer();
  }

  Future<void> _switchEpisode(int index) async {
    final eps = _line.episodes;
    final maxIndex = eps.isEmpty ? 0 : eps.length - 1;
    setState(() {
      _index = index.clamp(0, maxIndex);
      // 换集从 0 开始：旧集的 _position 不能带进新集（否则 5s 定时器把
      // 新集的进度写成旧集的位置）。
      _position = Duration.zero;
    });
    await _open();
  }

  /// 选集面板：长剧不用退回详情页翻找（与红果播放器「选集」一致）。
  ///
  /// 用列表下标传值：`UnifiedEpisode.index` 是集号，锁定集被排除后会与下标
  /// 错位（西饭/带收费集的 CMS 源都可能出现空格）。
  Future<void> _openEpisodePicker() async {
    final eps = _line.episodes;
    if (eps.isEmpty) return;
    final int? picked = await showModalBottomSheet<int>(
      context: context,
      // 播放页统一用实色底：浅色主题的白底面板在播放器上刺眼。
      backgroundColor: PlayerOverlayTokens.panelFill,
      isScrollControlled: true,
      builder: (sheetContext) {
        final ThemeData theme = Theme.of(sheetContext);
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.s16,
              AppSpacing.s12,
              AppSpacing.s16,
              AppSpacing.s12,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '选集（共 ${eps.length} 集）',
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: PlayerOverlayTokens.textPrimary,
                  ),
                ),
                AppGap.v(AppGapSize.s12),
                Flexible(
                  child: GridView.builder(
                    shrinkWrap: true,
                    gridDelegate:
                        const SliverGridDelegateWithMaxCrossAxisExtent(
                          maxCrossAxisExtent: 84,
                          mainAxisSpacing: 8,
                          crossAxisSpacing: 8,
                          childAspectRatio: 1.7,
                        ),
                    itemCount: eps.length,
                    itemBuilder: (context, i) {
                      final bool selected = i == _index;
                      return Material(
                        key: ValueKey<String>('src-ep-$i'),
                        color: selected
                            ? theme.colorScheme.primaryContainer
                            : theme.colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(
                          AppSpacing.radiusSm,
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: () => Navigator.of(sheetContext).pop(i),
                          child: Center(
                            child: Text(
                              '${eps[i].index}',
                              style: theme.textTheme.titleSmall?.copyWith(
                                color: selected
                                    ? theme.colorScheme.onPrimaryContainer
                                    : PlayerOverlayTokens.textPrimary,
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (picked != null && picked != _index) {
      await _switchEpisode(picked);
    }
  }

  /// 用户主动换线路：不占用自动换线额度，且按 fresh 复位所有回退状态。
  ///
  /// 与自动换线同样保留当前集与位置（换线路不是「从头看」的同义词）。
  Future<void> _retryNextLine() async {
    final lines = widget.series.lines;
    if (lines.isEmpty) return;
    final fromEpisodes = _line.episodes;
    final fromIndex = _index;
    final nextLineIndex = (_lineIndex + 1) % lines.length;
    final nextLine = lines[nextLineIndex];
    final nextIndex = matchEpisodeIndex(
      from: fromEpisodes,
      fromIndex: fromIndex,
      to: nextLine.episodes,
    );
    final resumeAt = _position;
    ErrorLog.instance.record(
      '源播放',
      '手动换线路 ${_line.name} → ${nextLine.name}'
          ' · 保留第 ${fromIndex + 1} 集 → 第 ${nextIndex + 1} 集'
          ' · resumeAt=${resumeAt.inSeconds}s',
    );
    setState(() {
      _lineIndex = nextLineIndex;
      _index = nextIndex;
    });
    await _open(resumeAt: resumeAt);
  }

  @override
  Widget build(BuildContext context) {
    final ep = _episode;
    // 桌面端 Esc/Backspace 返回：AppBar 只在控件条显示时可见，
    // 没有键盘出口的话全屏播 B 站视频就"退不出来"。
    return Focus(
      autofocus: true,
      onKeyEvent: (node, event) {
        if (event is KeyDownEvent &&
            (event.logicalKey == LogicalKeyboardKey.escape ||
                event.logicalKey == LogicalKeyboardKey.backspace)) {
          Navigator.maybePop(context);
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Scaffold(
        backgroundColor: PlayerOverlayTokens.videoBlack,
        appBar: _showControls
            ? AppBar(
                backgroundColor: PlayerOverlayTokens.hudFill,
                foregroundColor: PlayerOverlayTokens.textPrimary,
                title: Text(
                  '${widget.series.title} · ${ep.title}',
                  style: const TextStyle(fontSize: 16),
                ),
                actions: [
                  IconButton(
                    tooltip: '音轨 / 字幕',
                    icon: const Icon(AppIcons.subtitle),
                    onPressed: () {
                      showPlayerTracksSheet(
                        context,
                        _engine,
                        initialSubtitleDelay: _subDelay,
                        onAudioTrackSelected: (idx, key) async {
                          setState(() {
                            _prefAudioIndex = idx;
                            _prefAudioKey = key.isEmpty ? null : key;
                          });
                          try {
                            await _history.setPlaybackPrefs(
                              seriesId: widget.series.historyKey,
                              audioTrackIndex: idx,
                              audioTrackKey: key,
                            );
                          } catch (_) {}
                        },
                        onSubtitleTrackSelected: (idx, key) async {
                          setState(() {
                            _prefSubtitleIndex = idx;
                            _prefSubtitleKey = key.isEmpty ? null : key;
                          });
                          try {
                            await _history.setPlaybackPrefs(
                              seriesId: widget.series.historyKey,
                              subtitleTrackIndex: idx,
                              subtitleTrackKey: key,
                            );
                          } catch (_) {}
                        },
                        onSubtitleDelayChanged: (delayMs) async {
                          setState(() => _subDelay = delayMs / 1000.0);
                          try {
                            await _history.setPlaybackPrefs(
                              seriesId: widget.series.historyKey,
                              subtitleDelayMs: delayMs.round(),
                            );
                          } catch (_) {}
                        },
                      );
                    },
                  ),
                  ListenableBuilder(
                    listenable: castController,
                    builder: (context, _) => IconButton(
                      tooltip: '投屏',
                      icon: Icon(
                        castController.isCasting
                            ? AppIcons.castConnected
                            : AppIcons.cast,
                      ),
                      onPressed: _openCastSheet,
                    ),
                  ),
                ],
              )
            : null,
        body: GestureDetector(
          // 必须 opaque：默认 `deferToChild` 时，画面空白处（Video 是 Texture、
          // 弹幕层已 IgnorePointer）没有任何子节点命中的前提下，这个 GestureDetector
          // 自己也不参与命中 → 控制栏隐藏后点画面完全无反应（用户实测两次）。
          behavior: HitTestBehavior.opaque,
          onTap: _toggleControls,
          child: Stack(
            children: [
              Center(child: Video(controller: _engine.videoController)),
              // 弹幕层必须 IgnorePointer：CustomPaint 默认 hitTest 为真，铺满全屏
              // 会把画面点击吃成「点弹幕」（红果播放器同一处分层）。
              // 注意它**不能**替代外层 `behavior: opaque`：弹幕关闭时这一层是
              // SizedBox.shrink，点击仍然会落到空处。
              Positioned.fill(
                child: IgnorePointer(
                  child: DanmakuOverlay(
                    items: _danmaku,
                    position: _position,
                    enabled: _danmakuEnabled,
                    // 暂停时冻结在原地，只停 ticker（与红果播放器一致）。
                    animating: _playing,
                    blockWords: AppScope.read(context)
                        .settings
                        .biliDanmakuBlockWords,
                    rows: AppScope.read(context).settings.danmakuRows,
                    scrollDuration: Duration(
                      milliseconds: AppScope.read(context)
                          .settings
                          .danmakuSpeedMs,
                    ),
                    textSize: AppScope.read(context).settings.danmakuFontSize
                        .toDouble(),
                    opacity:
                        AppScope.read(context).settings.danmakuOpacity / 100,
                    stroke: AppScope.read(context).settings.danmakuStroke,
                    mergeSame: AppScope.read(context).settings.danmakuMergeSame,
                  ),
                ),
              ),
              // 常驻悬浮返回：AppBar 只在控件条显示时出现，控件条 4 秒自动隐藏
              // 后用户找不到返回（B站播放退不出的主诉）。这个按钮不随控件隐藏。
              Positioned(
                top: 10,
                left: 10,
                child: Material(
                  color: PlayerOverlayTokens.hudFill,
                  shape: const CircleBorder(),
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: () => Navigator.of(context).maybePop(),
                    child: const Padding(
                      padding: EdgeInsets.fromLTRB(
                        AppSpacing.s8,
                        AppSpacing.s8,
                        AppSpacing.s8,
                        AppSpacing.s8,
                      ),
                      child: Icon(
                        AppIcons.back,
                        color: PlayerOverlayTokens.textPrimary,
                        size: 22,
                      ),
                    ),
                  ),
                ),
              ),
              // 常驻悬浮投屏：控件条隐藏后顶栏的投屏按钮会一起消失（实测主诉），
              // 这里补一个不随控件隐藏的入口；控件显示时由顶栏那个负责，不重复。
              if (!_showControls)
                Positioned(
                  top: 10,
                  right: 10,
                  child: CastFabButton(onPressed: _openCastSheet),
                ),
              if (_loading) const Center(child: AppLoading()),
              // 解析提示只是信息条，不用失败面板；可手动关闭。
              if (_notice != null)
                Positioned(
                  top: 56,
                  left: 16,
                  right: 16,
                  child: SafeArea(
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(
                        AppSpacing.s12,
                        AppSpacing.s8,
                        AppSpacing.s12,
                        AppSpacing.s8,
                      ),
                      decoration: BoxDecoration(
                        color: PlayerOverlayTokens.hudFill,
                        borderRadius: BorderRadius.all(
                          Radius.circular(AppSpacing.radiusSm),
                        ),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              _notice!,
                              style: const TextStyle(
                                color: PlayerOverlayTokens.textSecondary,
                                fontSize: 12,
                              ),
                            ),
                          ),
                          InkWell(
                            onTap: () => setState(() => _notice = null),
                            child: const Icon(
                              AppIcons.close,
                              size: 16,
                              color: PlayerOverlayTokens.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              // 双保险：只要已经出画，就不再把失败面板盖到画面上。
              if (_error != null && !_isVisiblyPlaying)
                Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(_error!, style: PlayerOverlayTokens.styleSecondary),
                      AppGap.v(AppGapSize.s12),
                      Wrap(
                        spacing: 8,
                        alignment: WrapAlignment.center,
                        children: [
                          FilledButton.tonal(
                            onPressed: _open,
                            child: const Text('重试'),
                          ),
                          OutlinedButton(
                            onPressed: _retryNextLine,
                            child: const Text('换线路'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              if (_showControls) ...[
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: MouseRegion(
                    // 鼠标在控制栏上移动就顺延隐藏计时（红果 PlayerControlsSurface
                    // 同款）：用户正在找按钮时控制栏不该自己消失。
                    onHover: (_) {
                      if (_showControls) _armHideTimer();
                    },
                    child: Container(
                      color: PlayerOverlayTokens.hudFill,
                      padding: const EdgeInsets.fromLTRB(
                        AppSpacing.s12,
                        AppSpacing.s8,
                        AppSpacing.s12,
                        AppSpacing.s8,
                      ),
                      child: SafeArea(
                        top: false,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              children: [
                                // 与红果播放器一致的左下角组：上一集 / 播放 / 下一集 / 选集。
                                IconButton(
                                  tooltip: '上一集',
                                  icon: const Icon(
                                    AppIcons.prev,
                                    color: PlayerOverlayTokens.textPrimary,
                                  ),
                                  onPressed: _index > 0
                                      ? () => _switchEpisode(_index - 1)
                                      : null,
                                ),
                                IconButton(
                                  icon: Icon(
                                    _playing ? AppIcons.pause : AppIcons.play,
                                  ),
                                  color: PlayerOverlayTokens.textPrimary,
                                  tooltip: _playing ? '暂停' : '播放',
                                  onPressed: () => _engine.playOrPause(),
                                ),
                                IconButton(
                                  tooltip: '下一集',
                                  icon: const Icon(
                                    AppIcons.next,
                                    color: PlayerOverlayTokens.textPrimary,
                                  ),
                                  onPressed: _index < _line.episodes.length - 1
                                      ? () => _switchEpisode(_index + 1)
                                      : null,
                                ),
                                IconButton(
                                  tooltip: '选集',
                                  icon: const Icon(
                                    Icons.format_list_numbered,
                                    color: PlayerOverlayTokens.textPrimary,
                                  ),
                                  onPressed: _openEpisodePicker,
                                ),
                                Text(
                                  '${_format(_position)} / ${_format(_duration)}',
                                  style: const TextStyle(
                                    color: PlayerOverlayTokens.textSecondary,
                                    fontSize: 12,
                                  ),
                                ),
                                const Spacer(),
                                if (_buffering) const AppLoading.inline(),
                                if (widget.onSendDanmaku != null)
                                  IconButton(
                                    tooltip: '发弹幕',
                                    icon: const Icon(
                                      AppIcons.editNote,
                                      color: PlayerOverlayTokens.textPrimary,
                                    ),
                                    onPressed: () => _showDanmakuSender(ep),
                                  ),
                                // 该来源没有弹幕数据（如西饭）时不显示开关：
                                // 否则用户点开「弹幕开」却永远看不到任何弹幕。
                                if (widget.loadDanmaku != null)
                                  GestureDetector(
                                    // 长按进「弹幕设置」（内含屏蔽词入口）。
                                    onLongPress: _showDanmakuSettings,
                                    child: ListenableBuilder(
                                      // 弹幕开关读全局设置：设置变化（含设置页/其他
                                      // 播放器改动）也要即时反映到图标颜色。
                                      listenable: Listenable.merge([
                                        castController,
                                        AppScope.read(context).settings,
                                      ]),
                                      builder: (context, _) => IconButton(
                                        tooltip: '关闭/开启弹幕（长按设置屏蔽词）',
                                        icon: Icon(
                                          AppIcons.subtitle,
                                          color: _danmakuEnabled
                                              ? PlayerOverlayTokens.textPrimary
                                              : PlayerOverlayTokens
                                                    .textTertiary,
                                        ),
                                        onPressed: () {
                                          final settings = AppScope.read(
                                            context,
                                          ).settings;
                                          settings.danmakuEnabled =
                                              !settings.danmakuEnabled;
                                        },
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            SizedBox(
                              height: 28,
                              child: SliderTheme(
                                data: SliderTheme.of(context).copyWith(
                                  trackHeight: 3,
                                  thumbShape: const RoundSliderThumbShape(
                                    enabledThumbRadius: 6,
                                  ),
                                ),
                                child: Slider(
                                  value: _duration.inMilliseconds <= 0
                                      ? 0
                                      : _position.inMilliseconds
                                            .clamp(0, _duration.inMilliseconds)
                                            .toDouble(),
                                  max: _duration.inMilliseconds
                                      .toDouble()
                                      .clamp(1, double.maxFinite),
                                  onChanged: (v) {
                                    // 用户主动回拖：清掉换线保护并允许一次回退写盘。
                                    _allowHistoryRewind = true;
                                    _resume.clear();
                                    final target = Duration(
                                      milliseconds: v.toInt(),
                                    );
                                    _seekHold.arm(target);
                                    setState(() => _position = target);
                                    _engine.seek(target);
                                  },
                                ),
                              ),
                            ),
                            SizedBox(
                              height: 36,
                              child: ListView(
                                scrollDirection: Axis.horizontal,
                                children: [
                                  // 用列表下标切集：`e.index` 是集号，锁定集被排除后
                                  // 与下标会错位（点第 3 集却播第 4 集）。
                                  for (final (i, e) in _line.episodes.indexed)
                                    Padding(
                                      padding: const EdgeInsets.only(right: 6),
                                      child: i == _index
                                          ? FilledButton.tonal(
                                              onPressed: () {},
                                              child: Text(
                                                e.title,
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                ),
                                              ),
                                            )
                                          : OutlinedButton(
                                              onPressed: () =>
                                                  _switchEpisode(i),
                                              child: Text(
                                                e.title,
                                                style: const TextStyle(
                                                  fontSize: 12,
                                                  color: PlayerOverlayTokens
                                                      .textSecondary,
                                                ),
                                              ),
                                            ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  String _format(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    final h = d.inHours;
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }
}
