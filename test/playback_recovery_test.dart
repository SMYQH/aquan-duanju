import 'package:flutter_test/flutter_test.dart';
import 'package:aquan_duanju/core/aqua_error.dart';
import 'package:aquan_duanju/core/playback_failure.dart';
import 'package:aquan_duanju/core/playback_recovery.dart';

AquaException _error(String code, {int retryAfterMs = 0}) => AquaException(
  code: code,
  message: code,
  retryable: false,
  retryAfterMs: retryAfterMs,
);

void main() {
  test('仅明确的本机档案缺失触发档案恢复', () {
    final missing = _error(AquaCode.profileNotFound);
    expect(playbackNeedsLocalProfile(missing), isTrue);
    expect(playbackStopsLookup(missing), isTrue);
    expect(playbackNeedsAccess(missing), isFalse);

    for (final code in [
      AquaCode.anonymousLimited,
      AquaCode.rateLimited,
      AquaCode.deviceRejected,
      AquaCode.challengeRequired,
      AquaCode.webLoginRequired,
      AquaCode.authenticationRequired,
      AquaCode.sourceBlocked,
      AquaCode.playbackUnavailable,
      AquaCode.transport,
    ]) {
      expect(playbackNeedsLocalProfile(_error(code)), isFalse, reason: code);
    }
  });

  test('访问限制停止取址，网络抖动和无播放模型允许重试', () {
    for (final code in [
      AquaCode.anonymousLimited,
      AquaCode.deviceRejected,
      AquaCode.challengeRequired,
      AquaCode.webLoginRequired,
      AquaCode.authenticationRequired,
    ]) {
      final failure = _error(code);
      expect(playbackNeedsAccess(failure), isTrue, reason: code);
      expect(playbackStopsLookup(failure), isTrue, reason: code);
    }
    expect(playbackStopsLookup(_error(AquaCode.sourceBlocked)), isTrue);
    expect(playbackStopsLookup(_error(AquaCode.transport)), isFalse);
    expect(playbackStopsLookup(_error(AquaCode.playbackUnavailable)), isFalse);
  });

  test('限流等待使用服务端给出的时长', () {
    expect(
      playbackRetryDelay(_error(AquaCode.rateLimited, retryAfterMs: 9000)),
      const Duration(seconds: 9),
    );
    expect(
      playbackRetryDelay(_error(AquaCode.rateLimited)),
      const Duration(seconds: 3),
    );
    expect(playbackRetryDelay(_error(AquaCode.transport)), Duration.zero);
  });

  group('decideRecovery', () {
    test('晚期错误一律不自动换线（无论类型与预算）', () {
      for (final kind in PlaybackFailureKind.values) {
        expect(
          decideRecovery(
            kind: kind,
            playedAheadOfAttempt: true,
            hasCandidates: true,
            budgetExhausted: false,
          ),
          RecoveryAction.none,
          reason: '$kind 晚期错误应只提示',
        );
      }
    });

    test('永久性错误：预算内立即换线', () {
      expect(
        decideRecovery(
          kind: PlaybackFailureKind.permanent,
          playedAheadOfAttempt: false,
          hasCandidates: true,
          budgetExhausted: false,
        ),
        RecoveryAction.immediateFallback,
      );
    });

    test('瞬时与未知错误：预算内保留防抖', () {
      for (final kind in [
        PlaybackFailureKind.transient,
        PlaybackFailureKind.unknown,
      ]) {
        expect(
          decideRecovery(
            kind: kind,
            playedAheadOfAttempt: false,
            hasCandidates: true,
            budgetExhausted: false,
          ),
          RecoveryAction.debounceFallback,
          reason: '$kind 应走防抖',
        );
      }
    });

    test('候选耗尽 → 收尾（过期重解析路径）', () {
      for (final kind in PlaybackFailureKind.values) {
        expect(
          decideRecovery(
            kind: kind,
            playedAheadOfAttempt: false,
            hasCandidates: false,
            budgetExhausted: false,
          ),
          RecoveryAction.finalize,
          reason: '$kind 无候选应收尾',
        );
      }
    });

    test('预算耗尽 → 收尾（即使还有候选）', () {
      for (final kind in PlaybackFailureKind.values) {
        expect(
          decideRecovery(
            kind: kind,
            playedAheadOfAttempt: false,
            hasCandidates: true,
            budgetExhausted: true,
          ),
          RecoveryAction.finalize,
          reason: '$kind 预算耗尽应停止自动换线',
        );
      }
    });
  });

  group('PlaybackRecoveryBudget', () {
    test('默认预算 6 次，计满即耗尽', () {
      final budget = PlaybackRecoveryBudget();
      expect(budget.exhausted, isFalse);
      for (var i = 0; i < PlaybackRecoveryBudget.defaultMaxAttempts; i++) {
        expect(budget.exhausted, isFalse, reason: '第 ${i + 1} 次前不应耗尽');
        budget.recordAttempt();
      }
      expect(budget.exhausted, isTrue);
    });

    test('非法上限回退默认值', () {
      expect(
        PlaybackRecoveryBudget(maxAttempts: 0).maxAttempts,
        PlaybackRecoveryBudget.defaultMaxAttempts,
      );
      expect(
        PlaybackRecoveryBudget(maxAttempts: -3).maxAttempts,
        PlaybackRecoveryBudget.defaultMaxAttempts,
      );
    });
  });
}
