/// 只预热紧邻的下一集。失败后隔一段时间再试，一次失败不会把整部剧锁死。
class AdjacentEpisodeWarmup {
  AdjacentEpisodeWarmup({
    this.backoff = const Duration(seconds: 15),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Duration backoff;
  final DateTime Function() _clock;

  int? index;
  bool urlInFlight = false;
  bool urlReady = false;
  DateTime? urlRetryAt;
  bool mediaInFlight = false;
  bool mediaReady = false;
  bool mediaUnsupported = false;
  DateTime? mediaRetryAt;

  /// 换到另一集的下一集时丢掉上一轮状态。同一集重复调用不重置退避。
  void focus(int next) {
    if (index == next) return;
    index = next;
    urlInFlight = false;
    urlReady = false;
    urlRetryAt = null;
    mediaInFlight = false;
    mediaReady = false;
    mediaUnsupported = false;
    mediaRetryAt = null;
  }

  /// 换集后在途请求作废，允许新的下一集立刻再取。
  void abandonInFlight() {
    urlInFlight = false;
    mediaInFlight = false;
  }

  bool beginUrl(DateTime now) {
    if (urlReady || urlInFlight) return false;
    final at = urlRetryAt;
    if (at != null && now.isBefore(at)) return false;
    urlInFlight = true;
    return true;
  }

  void urlSucceeded() {
    urlInFlight = false;
    urlReady = true;
    urlRetryAt = null;
  }

  void urlFailed(DateTime now) {
    urlInFlight = false;
    urlReady = false;
    urlRetryAt = now.add(backoff);
  }

  bool beginMedia(DateTime now) {
    if (!urlReady || mediaReady || mediaUnsupported || mediaInFlight) {
      return false;
    }
    final at = mediaRetryAt;
    if (at != null && now.isBefore(at)) return false;
    mediaInFlight = true;
    return true;
  }

  void mediaSucceeded() {
    mediaInFlight = false;
    mediaReady = true;
    mediaRetryAt = null;
  }

  void mediaFailed(DateTime now) {
    mediaInFlight = false;
    mediaReady = false;
    mediaRetryAt = now.add(backoff);
  }

  /// 加密、HLS 或没有地址：不再对这一集重复尝试媒体预读。
  void mediaBlocked() {
    mediaInFlight = false;
    mediaUnsupported = true;
  }

  /// 当前集要带宽时取消在途预读，稳定后可以马上再试。
  /// 已经失败的退避不提前解除，已完成的前缀保留。
  void yieldBandwidth() {
    final wasInFlight = mediaInFlight;
    mediaInFlight = false;
    if (wasInFlight && !mediaReady) mediaRetryAt = null;
  }

  DateTime now() => _clock();
}
