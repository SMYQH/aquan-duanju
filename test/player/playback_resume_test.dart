import 'package:flutter_test/flutter_test.dart';

import 'package:aquan_duanju/core/player/playback_resume.dart';

void main() {
  const startAt = Duration(seconds: 20);

  test('慢流就绪前忽略旧进度和零点，原生首帧到断点时直接确认', () {
    var now = DateTime(2026);
    final resume = PlaybackResume(clock: () => now)..prepare(startAt);

    expect(
      resume.onPosition(const Duration(seconds: 30)),
      PlaybackResumeAction.wait,
    );
    resume.opened();
    now = now.add(const Duration(seconds: 30));
    expect(resume.onPosition(Duration.zero), PlaybackResumeAction.wait);
    expect(resume.target, startAt);
    expect(resume.onPosition(startAt), PlaybackResumeAction.accept);
    expect(resume.target, isNull);
  });

  test('低于断点的有效进度只触发一次补救，之后会确认到位', () {
    final resume = PlaybackResume()
      ..prepare(startAt)
      ..opened();
    const tooEarly = Duration(seconds: 18);

    expect(resume.onPosition(tooEarly), PlaybackResumeAction.retry);
    expect(resume.onPosition(tooEarly), PlaybackResumeAction.wait);
    expect(
      resume.onPosition(const Duration(milliseconds: 19100)),
      PlaybackResumeAction.accept,
    );
    expect(resume.target, isNull);
  });

  test('补救后仍不到位时释放保护并接收实际进度', () {
    var now = DateTime(2026);
    final resume = PlaybackResume(clock: () => now)
      ..prepare(startAt)
      ..opened();
    expect(
      resume.onPosition(const Duration(seconds: 1)),
      PlaybackResumeAction.retry,
    );

    now = now.add(const Duration(seconds: 7));
    expect(resume.onPosition(Duration.zero), PlaybackResumeAction.wait);
    now = now.add(const Duration(seconds: 1));
    expect(resume.onPosition(Duration.zero), PlaybackResumeAction.giveUp);
    expect(resume.target, isNull);
  });

  test('用户主动跳转或从头开播时丢弃之前的断点', () {
    final resume = PlaybackResume()
      ..prepare(startAt)
      ..opened();
    resume.clear();
    expect(resume.onPosition(Duration.zero), PlaybackResumeAction.accept);

    resume.prepare(startAt);
    resume.prepare(Duration.zero);
    resume.opened();
    expect(resume.target, isNull);
    expect(resume.onPosition(Duration.zero), PlaybackResumeAction.accept);
  });
}
