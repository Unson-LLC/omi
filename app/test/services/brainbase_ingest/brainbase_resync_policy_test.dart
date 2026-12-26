import 'package:flutter_test/flutter_test.dart';
import 'package:omi/services/brainbase_ingest/brainbase_resync_policy.dart';

void main() {
  final baseCreated = DateTime.utc(2026, 12, 26, 13, 34, 0);

  group('isBrainbaseOpenSessionExpired', () {
    test('returns false just below the 22h safety margin and true at/past 22h and 24h', () {
      expect(
        isBrainbaseOpenSessionExpired(
          serverCreatedAt: baseCreated,
          serverTime: baseCreated.add(const Duration(hours: 21, minutes: 59, seconds: 59)),
          localCreatedAt: null,
          localNow: baseCreated,
        ),
        isFalse,
      );
      expect(
        isBrainbaseOpenSessionExpired(
          serverCreatedAt: baseCreated,
          serverTime: baseCreated.add(const Duration(hours: 22)),
          localCreatedAt: null,
          localNow: baseCreated,
        ),
        isTrue,
      );
      expect(
        isBrainbaseOpenSessionExpired(
          serverCreatedAt: baseCreated,
          serverTime: baseCreated.add(const Duration(hours: 24, seconds: 1)),
          localCreatedAt: null,
          localNow: baseCreated,
        ),
        isTrue,
      );
    });

    test('prefers serverTime over skewed local clock when serverCreatedAt is present', () {
      // Device clock is 12h behind UTC, but server Date header shows 23h elapsed.
      expect(
        isBrainbaseOpenSessionExpired(
          serverCreatedAt: baseCreated,
          serverTime: baseCreated.add(const Duration(hours: 23)),
          localCreatedAt: null,
          localNow: baseCreated.add(const Duration(hours: 11)),
        ),
        isTrue,
      );
      // Device clock is 12h ahead of UTC, but server Date header shows only 1h elapsed.
      expect(
        isBrainbaseOpenSessionExpired(
          serverCreatedAt: baseCreated,
          serverTime: baseCreated.add(const Duration(hours: 1)),
          localCreatedAt: null,
          localNow: baseCreated.add(const Duration(hours: 25)),
        ),
        isFalse,
      );
    });

    test('falls back to localNow when serverTime is absent, then localCreatedAt, then false', () {
      expect(
        isBrainbaseOpenSessionExpired(
          serverCreatedAt: baseCreated,
          serverTime: null,
          localCreatedAt: null,
          localNow: baseCreated.add(const Duration(hours: 22)),
        ),
        isTrue,
      );
      expect(
        isBrainbaseOpenSessionExpired(
          serverCreatedAt: null,
          serverTime: null,
          localCreatedAt: baseCreated,
          localNow: baseCreated.add(const Duration(hours: 22)),
        ),
        isTrue,
      );
      expect(
        isBrainbaseOpenSessionExpired(
          serverCreatedAt: null,
          serverTime: null,
          localCreatedAt: null,
          localNow: baseCreated.add(const Duration(hours: 48)),
        ),
        isFalse,
      );
    });
  });

  group('decideBrainbaseSessionAction', () {
    test('never re-uploads transcribed, queued, or transcribing sessions', () {
      final transcribed = decideBrainbaseSessionAction(
        serverStatus: 'transcribed',
        serverCreatedAt: baseCreated,
        serverTime: baseCreated.add(const Duration(hours: 48)),
        localCreatedAt: baseCreated,
        localNow: baseCreated.add(const Duration(hours: 48)),
        resyncCount: 0,
      );
      expect(transcribed.action, BrainbaseSessionAction.alreadyTranscribed);

      for (final status in ['queued', 'transcribing']) {
        final inProgress = decideBrainbaseSessionAction(
          serverStatus: status,
          serverCreatedAt: baseCreated,
          serverTime: baseCreated.add(const Duration(hours: 48)),
          localCreatedAt: baseCreated,
          localNow: baseCreated.add(const Duration(hours: 48)),
          resyncCount: 0,
        );
        expect(inProgress.action, BrainbaseSessionAction.waitInProgress, reason: status);
      }
    });

    test('rotates failed and expired open sessions until cap, then exhausts with safe reason', () {
      final rotateFailed = decideBrainbaseSessionAction(
        serverStatus: 'failed',
        serverCreatedAt: baseCreated,
        serverTime: baseCreated.add(const Duration(hours: 1)),
        localCreatedAt: null,
        localNow: baseCreated.add(const Duration(hours: 1)),
        resyncCount: brainbaseMaxAutoResyncAttempts - 1,
      );
      expect(rotateFailed.action, BrainbaseSessionAction.rotateNewSession);
      expect(rotateFailed.trigger, BrainbaseRotationTrigger.serverFailed);

      final exhaustedFailed = decideBrainbaseSessionAction(
        serverStatus: 'failed',
        serverCreatedAt: baseCreated,
        serverTime: baseCreated.add(const Duration(hours: 1)),
        localCreatedAt: null,
        localNow: baseCreated.add(const Duration(hours: 1)),
        resyncCount: brainbaseMaxAutoResyncAttempts,
      );
      expect(exhaustedFailed.action, BrainbaseSessionAction.exhausted);
      expect(exhaustedFailed.reason, brainbaseFailedLimitReachedReason);

      final exhaustedExpired = decideBrainbaseSessionAction(
        serverStatus: 'open',
        serverCreatedAt: baseCreated,
        serverTime: baseCreated.add(const Duration(hours: 23)),
        localCreatedAt: null,
        localNow: baseCreated.add(const Duration(hours: 23)),
        resyncCount: brainbaseMaxAutoResyncAttempts,
      );
      expect(exhaustedExpired.action, BrainbaseSessionAction.exhausted);
      expect(exhaustedExpired.reason, brainbaseExpiredLimitReachedReason);

      final manualReset = decideBrainbaseSessionAction(
        serverStatus: 'failed',
        serverCreatedAt: baseCreated,
        serverTime: baseCreated.add(const Duration(hours: 1)),
        localCreatedAt: null,
        localNow: baseCreated.add(const Duration(hours: 1)),
        resyncCount: brainbaseMaxAutoResyncAttempts,
        allowExhaustedReset: true,
      );
      expect(manualReset.action, BrainbaseSessionAction.rotateNewSession);
    });

    test('fails closed on unknown server states without rotating', () {
      for (final status in ['unknown', 'completed', 'cancelled']) {
        final decision = decideBrainbaseSessionAction(
          serverStatus: status,
          serverCreatedAt: baseCreated,
          serverTime: baseCreated.add(const Duration(hours: 30)),
          localCreatedAt: baseCreated,
          localNow: baseCreated.add(const Duration(hours: 30)),
          resyncCount: 0,
        );
        expect(decision.action, BrainbaseSessionAction.unknownState, reason: status);
      }
    });
  });
}
