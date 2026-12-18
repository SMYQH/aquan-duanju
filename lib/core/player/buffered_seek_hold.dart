enum SeekHoldDecision { idle, hold, retry, landed, giveUp }

/// 拖到尚未缓冲的位置时记住目标。进度条不被旧位置拉回去，缓冲结束后再跳一次。
class BufferedSeekHold {
  BufferedSeekHold({
    this.tolerance = const Duration(seconds: 1),
    this.retryAfter = const Duration(milliseconds: 800),
    this.giveUpAfter = const Duration(seconds: 12),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Duration tolerance;
  final Duration retryAfter;
  final Duration giveUpAfter;
  final DateTime Function() _clock;

  Duration? _target;
  DateTime? _armedAt;
  int _retries = 0;
  bool _sawBuffering = false;

  Duration? get target => _target;

  bool get holding => _target != null;

  void arm(Duration target) {
    _target = target;
    _armedAt = _clock();
    _retries = 0;
    _sawBuffering = false;
  }

  void clear() {
    _target = null;
    _armedAt = null;
    _retries = 0;
    _sawBuffering = false;
  }

  SeekHoldDecision observe({
    required Duration position,
    required bool buffering,
  }) {
    final wanted = _target;
    if (wanted == null) return SeekHoldDecision.idle;
    final gap = position - wanted;
    if (gap.abs() <= tolerance) {
      clear();
      return SeekHoldDecision.landed;
    }
    if (buffering) _sawBuffering = true;
    final age = _clock().difference(_armedAt ?? _clock());
    if (age >= giveUpAfter) {
      clear();
      return SeekHoldDecision.giveUp;
    }
    final bufferReady = _sawBuffering && !buffering;
    final ignored = !_sawBuffering && !buffering && age >= retryAfter;
    if ((bufferReady || ignored) && _retries < 1) {
      _retries = 1;
      return SeekHoldDecision.retry;
    }
    return SeekHoldDecision.hold;
  }
}
