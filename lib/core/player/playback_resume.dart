enum PlaybackResumeAction { wait, retry, giveUp, accept }

/// 确认原生起播位置。只有新媒体真正开始推进后才允许补救一次。
class PlaybackResume {
  PlaybackResume({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  Duration? _target;
  DateTime? _retriedAt;
  bool _opening = false;

  /// 传给 Media.start 的断点，位置到位、放弃或用户主动跳转时清除。
  Duration? get target => _target;

  void prepare(Duration startAt) {
    clear();
    if (startAt <= Duration.zero) return;
    _target = startAt;
    _opening = true;
  }

  void opened() => _opening = false;

  void clear() {
    _target = null;
    _retriedAt = null;
    _opening = false;
  }

  PlaybackResumeAction onPosition(Duration position) {
    final target = _target;
    if (target == null) return PlaybackResumeAction.accept;
    if (_opening) return PlaybackResumeAction.wait;

    if (position > Duration.zero &&
        position >= target - const Duration(seconds: 1)) {
      clear();
      return PlaybackResumeAction.accept;
    }

    final retriedAt = _retriedAt;
    if (retriedAt != null) {
      if (_clock().difference(retriedAt) < const Duration(seconds: 8)) {
        return PlaybackResumeAction.wait;
      }
      clear();
      return PlaybackResumeAction.giveUp;
    }
    if (position <= Duration.zero) return PlaybackResumeAction.wait;
    _retriedAt = _clock();
    return PlaybackResumeAction.retry;
  }
}
