import 'package:aquan_duanju/core/player/buffered_seek_hold.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('缓冲没到目标时记住选择，缓冲结束后只补跳一次', () {
    var now = DateTime(2026, 12, 18, 12);
    final hold = BufferedSeekHold(clock: () => now);
    hold.arm(const Duration(seconds: 40));

    expect(
      hold.observe(position: const Duration(seconds: 8), buffering: true),
      SeekHoldDecision.hold,
    );
    expect(hold.target, const Duration(seconds: 40));

    expect(
      hold.observe(position: const Duration(seconds: 8), buffering: false),
      SeekHoldDecision.retry,
    );
    expect(
      hold.observe(position: const Duration(seconds: 9), buffering: false),
      SeekHoldDecision.hold,
    );
    expect(
      hold.observe(position: const Duration(seconds: 40), buffering: false),
      SeekHoldDecision.landed,
    );
    expect(hold.holding, isFalse);
  });

  test('seek 被忽略时过一会儿补一次，超时后接受实际位置', () {
    var now = DateTime(2026, 12, 18, 12);
    final hold = BufferedSeekHold(clock: () => now);
    hold.arm(const Duration(seconds: 20));
    expect(
      hold.observe(position: Duration.zero, buffering: false),
      SeekHoldDecision.hold,
    );
    now = now.add(const Duration(milliseconds: 800));
    expect(
      hold.observe(position: Duration.zero, buffering: false),
      SeekHoldDecision.retry,
    );
    now = now.add(const Duration(seconds: 12));
    expect(
      hold.observe(position: const Duration(seconds: 2), buffering: false),
      SeekHoldDecision.giveUp,
    );
    expect(hold.holding, isFalse);
  });

  test('新的拖动替换旧目标', () {
    final hold = BufferedSeekHold();
    hold.arm(const Duration(seconds: 10));
    hold.arm(const Duration(seconds: 30));
    expect(hold.target, const Duration(seconds: 30));
  });
}
