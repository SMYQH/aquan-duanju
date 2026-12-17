import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../models/audio.dart';
import '../models/book.dart';
import 'error_log.dart';
import '../models/manga.dart';
import '../models/models.dart';
import '../models/post.dart';
import 'aqua_client.dart';
import 'cast/local_media_server.dart';
import 'cast/relay_dirs.dart';

/// fetchImage 的最小接口，便于缓存层与测试注入假实现；[AquaApi] 实现它。
abstract class AquaImageFetcher {
  Future<AquaImage> fetchImage(String url);
}

/// 漫画页下载并解密的接口（AES-256-GCM 在 core 侧完成）。
abstract class MangaPageFetcher {
  Future<AquaImage> fetchMangaPage(String url, String key);
}

/// fetchImage 的结果：已经是 Flutter 可直接解码的字节（HEIC 已由核心转成
/// JPEG），mime 是对应类型。
class AquaImage {
  const AquaImage(this.bytes, this.mime);

  final Uint8List bytes;
  final String mime;
}

/// 类型化的 API 门面：把 AquaClient 的动态 JSON 调用包成返回模型的方法。
/// 页面只看这一层，不碰信封与 jsonDecode。
class AquaApi implements AquaImageFetcher, MangaPageFetcher {
  AquaApi(this._client);

  final AquaClient _client;

  static final Random _rng = Random();

  /// 下载一张封面图并按需转码（服务端固定返回 HEIC，见核心 image.go）。
  /// 失败抛 AquaException（403 = 签名过期，走裂图占位兜底）。
  @override
  Future<AquaImage> fetchImage(String url) async {
    final r = _map(await _client.call('fetchImage', [url]));
    final data = base64Decode(r['data'] as String? ?? '');
    return AquaImage(data, r['mime'] as String? ?? 'image/jpeg');
  }

  // ---------- 目录 ----------

  /// 发现流（书城频道）。channel 空即推荐。
  Future<AquaPage<SeriesSummary>> discover({String channel = '', String cursor = ''}) async {
    final r = await _client.call('discover', [
      {'channel': channel, 'cursor': cursor},
    ]);
    return AquaPage.fromJson<SeriesSummary>(
        _map(r), SeriesSummary.fromJson);
  }

  /// 搜索。tab 空即综合；filters 收窄综合结果（与游标要一起传）。
  Future<AquaPage<SeriesSummary>> search(
    String query, {
    String cursor = '',
    String tab = '',
    List<String> filters = const [],
    int pageSize = 0,
  }) async {
    final r = await _client.call('search', [
      query,
      {
        'cursor': cursor,
        'tab': tab,
        'filters': filters,
        if (pageSize > 0) 'pageSize': pageSize,
      },
    ]);
    return AquaPage.fromJson<SeriesSummary>(
        _map(r), SeriesSummary.fromJson);
  }

  Future<List<Suggestion>> suggest(String prefix) async {
    final r = await _client.call('suggest', [prefix]);
    return _list(r).map(Suggestion.fromJson).toList();
  }

  Future<HotSearch> hotSearch() async =>
      HotSearch.fromJson(_map(await _client.call('hotSearch')));

  // ---------- 投屏中继（castrelay.go，CENC 加密分集） ----------

  /// 启动局域网解密中继：返回 {session, token, port, url, format, ready}。
  /// [userAgent]/[referer] 透传给 ffmpeg -headers（B 站等 CDN 防盗链必需）。
  /// [format] 是输出档位（R2）：空/"hls"（默认）| "ts"——Go 侧对空/未知值
  /// 一律按 hls，旧调用方零改动。[quality] 是画质档位（R2）：high /
  /// balanced / compact——Go 侧对空/未知值缺省回 balanced（现状参数）。
  /// [subtitleUrl] 是会话字幕地址（R3）：非空时中继媒体响应带
  /// `CaptionInfo.sec` 第三通道。
  /// [workDir]/[caFile]（11-08 真机修复）：默认 null 时经 [RelayDirs] 解析——
  /// Android 进程无 TMPDIR、无默认 CA 路径，缺了会「临时目录创建失败」或
  /// https 上游证书校验失败；显式传 '' 可跳过解析（单测断言 payload 用）。
  /// [hostHint]（11-09 取流修复）：目标设备 host，Go 侧据此探路由源 IP 生成
  /// 产物 URL；空 = 回落枚举网卡（多网卡/运营商 NAT 下可能得到 127.0.0.1）。
  /// [codecHint]（11-09 ts 档修复）：`hevc`/`av1` 时 ts 档不能 `-c copy`，
  /// 必须重编码为 H.264（多数电视不认 HEVC over TS）；空 = 保持 remux。
  Future<Map<String, dynamic>> castRelayStart({
    required String url,
    String backupUrl = '',
    String decKey = '',
    String audioUrl = '',
    String userAgent = '',
    String referer = '',
    String format = '',
    String subtitleUrl = '',
    String quality = '',
    String hostHint = '',
    String codecHint = '',
    String lanIp = '',
    String? workDir,
    String? caFile,
  }) async {
    final resolvedWorkDir = workDir ?? await RelayDirs.workDir();
    final resolvedCaFile = caFile ?? await RelayDirs.caFile();
    // 产物地址（11-10）：这里集中解析本机可达地址，调用点无需各自记得传。
    // 目标未知（预起中继）时按枚举取；已知则按到设备的路由源 IP 取——Go 侧
    // 探测失败会落回 127.0.0.1，电视一律拉不到（报告 A 的根因）。
    final resolvedLanIp = lanIp.isNotEmpty
        ? lanIp
        : (await LocalMediaServer.resolveRouteSourceIp(hostHint) ?? '');
    final r = await _client.call('castRelayStart', [
      jsonEncode(castRelayStartPayload(
        url: url,
        backupUrl: backupUrl,
        decKey: decKey,
        audioUrl: audioUrl,
        userAgent: userAgent,
        referer: referer,
        format: format,
        subtitleUrl: subtitleUrl,
        quality: quality,
        hostHint: hostHint,
        codecHint: codecHint,
        lanIp: resolvedLanIp,
        workDir: resolvedWorkDir,
        caFile: resolvedCaFile,
      )),
    ]);
    return _map(r);
  }

  /// 启动桌面镜像中继（Windows；ddagrab→HLS）。返回 {session, url, ...}。
  Future<Map<String, dynamic>> castDesktopStart({int fps = 10}) async {
    final r = await _client.call('castDesktopStart', [
      jsonEncode({'fps': fps}),
    ]);
    return _map(r);
  }

  /// 停止并回收桌面镜像会话。
  Future<void> castDesktopStop(String session) async {
    await _client.call('castDesktopStop', [session]);
  }

  /// 停止并回收中继会话。
  Future<void> castRelayStop(String session) async {
    await _client.call('castRelayStop', [session]);
  }

  /// 查询中继状态（诊断用）。
  Future<Map<String, dynamic>> castRelayStatus(String session) async {
    final r = await _client.call('castRelayStatus', [session]);
    return _map(r);
  }

  /// 运行时配置远程签名服务热备（v5 取址失败时改由 signer 重签）。
  /// [url] 为空即关闭；设置后两层通道（SDK + 原生）立即生效，无需重启。
  Future<Map<String, dynamic>> configureSigner({
    required String url,
    String token = '',
  }) async {
    final r = await _client.call('configureSigner', [
      {'url': url, 'token': token},
    ]);
    return _map(r);
  }

  /// 运行时设置红果取址通道（来自远程 runtime.json）。
  /// [channel] 取 "" / v5 / webplay / appchain。
  Future<Map<String, dynamic>> configurePlaybackChannel(String channel) async {
    final r = await _client.call('configurePlaybackChannel', [
      {'channel': channel},
    ]);
    return _map(r);
  }

  /// bytevc2 本地转码：返回 {fileUrl, cached}。
  /// [decKey] 为 16 字节十六进制；失败抛 AquaException（BYTEVC2_* 可分类）。
  Future<Map<String, dynamic>> transcodeBytevc2({
    required String url,
    String backupUrl = '',
    required String decKey,
    String userAgent = '',
    String referer = '',
    required String episodeId,
    int durationSec = 0,
    String cacheDir = '',
  }) async {
    final r = await _client.call('transcodeBytevc2', [
      jsonEncode({
        'url': url,
        'backupUrl': backupUrl,
        'decKey': decKey,
        'userAgent': userAgent,
        'referer': referer,
        'episodeId': episodeId,
        'durationSec': durationSec,
        // Android 没有 TMPDIR：必须由 Dart 传 path_provider 可写目录。
        'cacheDir': cacheDir,
      }),
    ]);
    return _map(r);
  }

  /// 取消一次 bytevc2 转码（cacheKey 由 transcodeBytevc2 内部使用，
  /// 换集时可传 episodeId 派生；目前以空操作兜底）。
  Future<void> cancelBytevc2(String cacheKey) async {
    await _client.call('cancelBytevc2', [cacheKey]);
  }

  /// 转码器可用性诊断（用于设置页/日志）。
  Future<Map<String, dynamic>> bytevc2Status() async =>
      _map(await _client.call('bytevc2Status'));

  Future<List<String>> searchCues() async =>
      _list(await _client.call('searchCues')).cast<String>();

  Future<NewReleasePage> newReleases({String date = '', String cursor = ''}) async {
    final r = await _client.call('newReleases', [
      {'date': date, 'cursor': cursor},
    ]);
    return NewReleasePage.fromJson(_map(r));
  }

  // ---------- 剧集 ----------

  Future<Series> getSeries(String id) async =>
      Series.fromJson(_map(await _client.call('getSeries', [id])));

  Future<List<SeriesDetail>> getSeriesBatch(List<String> ids) async {
    final r = await _client.call('getSeriesBatch', [ids]);
    return _list(r).map(SeriesDetail.fromJson).toList();
  }

  Future<AquaPage<Episode>> listEpisodes(String seriesId, {String cursor = '', int pageSize = 0}) async {
    final r = await _client.call('listEpisodes', [
      seriesId,
      {'cursor': cursor, if (pageSize > 0) 'pageSize': pageSize},
    ]);
    return AquaPage.fromJson<Episode>(_map(r), Episode.fromJson);
  }

  Future<Album> seasons(String seriesId) async =>
      Album.fromJson(_map(await _client.call('seasons', [seriesId])));

  Future<Recommend> seriesRecommend(String seriesId) async =>
      Recommend.fromJson(_map(await _client.call('seriesRecommend', [seriesId])));

  // ---------- 播放 ----------

  /// 解析播放地址；加密剧集自动带 contentKey（解密交给播放器）。
  Future<PlaybackResult> resolvePlayback(String episodeId) async =>
      PlaybackResult.fromJson(_map(await _client.call('resolvePlayback', [episodeId])));

  /// 走官网 protected/play-info 通道解析播放地址（免 App 签名）。
  /// 旧 App 取流接口自 2026-10-15 起对第三方客户端封死时，这条是当前唯一可用通道。
  /// 返回结构与 resolvePlayback 一致；DASH 双轨的音轨地址在 playback.audioUrl。
  Future<PlaybackResult> resolvePlaybackWeb(
    String seriesId,
    String episodeId, {
    String definition = '720p',
  }) async =>
      PlaybackResult.fromJson(_map(await _client.call(
        'resolvePlaybackWeb',
        [seriesId, episodeId, definition],
      )));

  // ---------- 弹幕 ----------

  /// 拉一集弹幕的一页（服务端按播放时间划窗）。
  ///
  /// cursor 与 startMs 只能给一个：cursor 为空时从 startMs 读起（0 即开头），
  /// 否则原样带回上一页的游标。空页不等于到底——调用方必须翻到 hasMore=false。
  /// 失败上抛：弹幕是装饰性功能，调用方要静默降级，不得影响播放主链路。
  Future<DanmakuPage> listDanmaku(
    String seriesId,
    String episodeId, {
    int startMs = 0,
    String cursor = '',
    int pageSize = 0,
  }) async {
    final r = await _client.call('listDanmaku', [
      seriesId,
      episodeId,
      {'startMs': startMs, 'cursor': cursor, 'pageSize': pageSize},
    ]);
    return DanmakuPage.fromJson(_map(r));
  }

  // ---------- 榜单与筛选 ----------

  Future<ShortRanking> shortRank({String content = '', String board = '', String cursor = ''}) async {
    final r = await _client.call('shortRank', [
      {'content': content, 'board': board, 'cursor': cursor},
    ]);
    return ShortRanking.fromJson(_map(r));
  }

  Future<List<FilterRow>> shortFilterPanel(String genre) async {
    final r = await _client.call('shortFilterPanel', [genre]);
    return _list(r).map(FilterRow.fromJson).toList();
  }

  Future<ShortFilterPage> shortFilter(
    Map<String, List<String>> selections, {
    String cursor = '',
  }) async {
    final r = await _client.call('shortFilter', [
      {'selections': selections, 'cursor': cursor},
    ]);
    return ShortFilterPage.fromJson(_map(r));
  }

  Future<List<RankContent>> shortRankContents() async {
    final first = await shortRank();
    return first.contents;
  }

  Future<Ranking> ranking(String activityId, String listId) async =>
      Ranking.fromJson(_map(await _client.call('ranking', [activityId, listId])));

  Future<Ranking> rankRows(String cellId, int offset) async =>
      Ranking.fromJson(_map(await _client.call('rankRows', [cellId, offset])));

  Future<List<RankList>> rankGroups() async {
    final r = await _client.call('rankGroups');
    return _list(r).map(RankList.fromJson).toList();
  }

  // ---------- 分类 ----------

  Future<List<String>> categories(String categoryId) async {
    // categories 返回 CategoryPage（分类本身的列表）；详情页分类用的不多，
    // 这里透传 items 的标题。
    final r = await _client.call('categories', [categoryId]);
    final page = CategoryPage.fromJson(_map(r));
    return page.items.map((s) => s.title).toList();
  }

  /// 分类前页：分类瓦片 + 受众标签页（全部 / 男生 / 女生）。
  ///
  /// tab 传 '1' 男频、'0' 女频、空即全部（core 侧按 1 处理）。
  Future<CategoryPage> categoryTiles({String tab = '1'}) async {
    final r = await _client.call('categories', [tab]);
    return CategoryPage.fromJson(_map(r));
  }

  Future<CategoryPage> categoryLanding(
    String categoryId, {
    String tab = '',
    Map<String, String> filters = const {},
    String cursor = '',
  }) async {
    final r = await _client.call('categoryLanding', [
      categoryId,
      {'tab': tab, 'filters': filters, 'cursor': cursor},
    ]);
    return CategoryPage.fromJson(_map(r));
  }

  // ---------- 人物 ----------

  Future<Person> person(String userId) async =>
      Person.fromJson(_map(await _client.call('person', [userId])));

  Future<WorkPage> personWorks(String userId, {String cursor = ''}) async {
    final r = await _client.call('personWorks', [userId, cursor]);
    return WorkPage.fromJson(_map(r));
  }

  // ---------- 阅读 ----------

  /// 书籍详情（小说频道）。
  Future<BookDetail> bookDetail(String bookId) async =>
      BookDetail.fromJson(_map(await _client.call('bookDetail', [bookId])));

  /// 整本章节目录（不分页）。
  Future<BookDirectory> bookDirectory(String bookId) async =>
      BookDirectory.fromJson(_map(await _client.call('bookDirectory', [bookId])));

  /// 漫画一话的图片清单（含整话共用的解密密钥）。
  Future<MangaChapterPages> chapterPages(String itemId) async =>
      MangaChapterPages.fromJson(
          _map(await _client.call('chapterPages', [itemId])));

  /// 下载并解密一页漫画图。key 为空表示未加密。
  @override
  Future<AquaImage> fetchMangaPage(String url, String key) async {
    final r = _map(await _client.call('fetchMangaPage', [url, key]));
    final data = base64Decode(r['data'] as String? ?? '');
    return AquaImage(data, r['mime'] as String? ?? 'image/jpeg');
  }


  /// 社区帖子详情（正文块 + 互动数据）。
  Future<CommunityPost> postDetail(String postId) async =>
      CommunityPost.fromJson(_map(await _client.call('postDetail', [postId])));

  /// 一本书可用的音色（智能朗读 / 真人讲书）。
  /// 音轨类接口只对番茄书有效（bookId/itemId 必须是纯数字）。
  /// 非数字时记录**调用栈**并短路，避免把 URL 章节 id 发给 Go 侧。
  static final RegExp _numericId = RegExp(r'^\d+$');

  void _guardAudioIds(String what, String bookId, String itemId) {
    if (_numericId.hasMatch(bookId.trim()) &&
        (itemId.isEmpty || _numericId.hasMatch(itemId.trim()))) {
      return;
    }
    ErrorLog.instance.record(
      '音轨调用被拦截：$what bookId=$bookId itemId=$itemId',
      StackTrace.current,
    );
    throw const NoOfficialTrackException();
  }

  Future<AudioTones> audioTones(String bookId) async {
    _guardAudioIds('audioTones', bookId, '');
    return AudioTones.fromJson(_map(await _client.call('audioTones', [bookId])));
  }

  /// 取一条音轨的播放地址与内容密钥。
  Future<AudioTrack> audioPlay(
      String bookId, String itemId, int toneId) async {
    _guardAudioIds('audioPlay', bookId, itemId);
    return AudioTrack.fromJson(
        _map(await _client.call('audioPlay', [bookId, itemId, '$toneId'])));
  }

  /// 取音轨并落盘到本地（core 用阅读客户端请求头下载，避开 CDN 的 403）。
  Future<AudioStream> audioStream(
      String bookId, String itemId, int toneId) async {
    _guardAudioIds('audioStream', bookId, itemId);
    return AudioStream.fromJson(
        _map(await _client.call('audioStream', [bookId, itemId, '$toneId'])));
  }

  /// 音频时间点（段落 ↔ 毫秒），用于把阅读位置对齐到听书位置。
  Future<AudioTimepoints> audioTimepoints(
      String bookId, String itemId, int toneId) async {
    _guardAudioIds('audioTimepoints', bookId, itemId);
    return AudioTimepoints.fromJson(_map(
        await _client.call('audioTimepoints', [bookId, itemId, '$toneId'])));
  }

  /// 设备的内容密钥（首次调用会注册并落盘 sidecar）。
  Future<String> secretKey() async =>
      (await _client.call('secretKey')) as String? ?? '';

  /// 取一章正文并解密；书籍尚未开放或解密失败时抛 AquaException。
  Future<String> chapterText(String itemId) async {
    final r = _map(await _client.call('chapterText', [itemId]));
    return r['text'] as String? ?? '';
  }

  // ---------- 设备 ----------

  Future<void> resetDevice() => _client.call('resetDevice');

  Future<void> restoreMissingPlaybackProfile() =>
      _client.call('restoreMissingPlaybackProfile');

  /// 预热 V5 会话（匿名设备 / 官方素材 / mssdk 令牌），不请求播放模型，
  /// 因此不消耗「每台设备一次」的播放配额。
  ///
  /// 预热失败上抛：调用方（启动路径）应自行静默，不能因为预热失败打扰用户。
  Future<void> warmup() => _client.call('warmup');

  /// 随机取一部剧的 id：从发现流随机页开始翻。随机播放 feed 的候选来源之一。
  Future<List<SeriesSummary>> randomCandidates({int pages = 2}) async {
    final out = <SeriesSummary>[];
    var cursor = '';
    for (var i = 0; i < pages; i++) {
      final page = await discover(cursor: cursor);
      out.addAll(page.items);
      if (!page.hasMore || page.cursor.isEmpty) break;
      cursor = page.cursor;
    }
    out.shuffle(_rng);
    return out;
  }

  Map<String, dynamic> _map(dynamic v) =>
      v is Map<String, dynamic> ? v : <String, dynamic>{};

  List<Map<String, dynamic>> _list(dynamic v) =>
      (v as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .toList();
}

/// 一部短剧的相关推荐单元（seriesRecommend）。
class Recommend {
  const Recommend({this.cellTitle = '', this.items = const []});

  final String cellTitle;
  final List<SeriesSummary> items;

  factory Recommend.fromJson(Map<String, dynamic> json) => Recommend(
        cellTitle: json['cell_title'] as String? ?? '',
        items: (json['items'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(SeriesSummary.fromJson)
            .toList(),
      );
}

/// 非番茄书请求官方音轨（无音轨可用）。
///
/// UI 应降级为本地朗读，不要当错误弹红字；[toString] 就是给用户看的一句话。
class NoOfficialTrackException implements Exception {
  const NoOfficialTrackException();

  @override
  String toString() => '这本书没有官方音轨（非番茄书），已改用本地朗读';
}

/// castRelayStart 通道载荷（拍平的 options，与 Go `relayOptions` JSON 标签
/// 一一对应）。
///
/// 独立成纯函数：[AquaApi.castRelayStart] 只是 jsonEncode 它，单测据此
/// 断言透传字段（R2 画质档位等）而不必起 FFI。字段语义见该方法文档。
Map<String, dynamic> castRelayStartPayload({
  required String url,
  String backupUrl = '',
  String decKey = '',
  String audioUrl = '',
  String userAgent = '',
  String referer = '',
  String format = '',
  String subtitleUrl = '',
  String quality = '',
  String hostHint = '',
  String codecHint = '',
  String lanIp = '',
  String? workDir,
  String? caFile,
}) =>
    <String, dynamic>{
      'url': url,
      'backup_url': backupUrl,
      'dec_key': decKey,
      'audio_url': audioUrl,
      'user_agent': userAgent,
      'referer': referer,
      'format': format,
      'subtitle_url': subtitleUrl,
      'quality': quality,
      // 11-09 取流修复：目标设备 host（Go 侧探路由源 IP）；空值回落现状。
      'host_hint': hostHint,
      // 11-09 ts 档修复：源编码提示（hevc/av1 → 重编码，空 → remux）。
      'codec_hint': codecHint,
      // 11-10 取流修复：发送端已解析的本机地址（Go 侧优先采用；空 = 回落探测）。
      'lan_ip': lanIp,
      // 11-08 真机修复（可空：Go 侧空值回落现状，桌面/旧测试零回归）。
      'work_dir': workDir ?? '',
      'ca_file': caFile ?? '',
    };
