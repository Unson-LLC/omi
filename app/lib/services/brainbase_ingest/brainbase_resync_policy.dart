// Pure statechart and expiry policy for Cloudflare offline WAL resync.
//
// Keeping all lifecycle transitions and R2-retention expiry math in one
// side-effect-free module makes every state transition deterministic,
// auditable, and testable without wall-clock or network dependencies.

/// Retention window of raw audio objects in Cloudflare R2 (`brainbase-omi-audio`).
const Duration brainbaseR2RetentionWindow = Duration(hours: 24);

/// Safety margin subtracted from [brainbaseR2RetentionWindow] so an `open`
/// session that is approaching R2 deletion is rotated into a fresh upload
/// session instead of finalized into a job whose audio may vanish mid-queue.
const Duration brainbaseOpenSessionSafetyMargin = Duration(hours: 2);

/// Effective maximum age of an `open` upload session that may still be resumed
/// and finalized (24h R2 retention minus 2h safety margin = 22h).
const Duration brainbaseMaxOpenSessionAge = Duration(hours: 22);

/// Maximum automatic session rotations allowed for one batch before recordings
/// are isolated in the failed state with a sanitized reason.
const int brainbaseMaxAutoResyncAttempts = 3;

/// Bounded machine-readable reason code emitted when a Cloudflare upload
/// session reaches server status `failed`.
const String brainbaseSessionFailedReasonCode = 'cloudflare_session_failed';

/// Sanitized, non-sensitive diagnostic reasons recorded on failed WALs.
/// Never include signed URLs, HTTP response bodies, credentials, or audio.
const String brainbaseFailedReason = 'Cloudflare transcription failed';
const String brainbaseFailedLimitReachedReason = 'Cloudflare transcription failed (automatic resync limit reached)';
const String brainbaseExpiredLimitReachedReason = 'Cloudflare upload session expired (automatic resync limit reached)';

enum BrainbaseSessionAction {
  /// Server already completed transcription. Never create another session.
  alreadyTranscribed,

  /// Server is actively processing (`queued` / `transcribing`). Wait safely.
  waitInProgress,

  /// `open` session is within the safe R2 window. Resume remaining chunks.
  resumeOpen,

  /// `failed` or expired/near-expiry `open` session. Rotate to a new session.
  rotateNewSession,

  /// Automatic resync budget is exhausted. Isolate without deleting local audio.
  exhausted,

  /// Unrecognized server state. Fail closed without creating a duplicate session.
  unknownState,
}

enum BrainbaseRotationTrigger {
  serverFailed,
  openSessionExpired,
}

class BrainbaseSessionDecision {
  const BrainbaseSessionDecision({
    required this.action,
    this.trigger,
    this.reason,
  });

  final BrainbaseSessionAction action;
  final BrainbaseRotationTrigger? trigger;
  final String? reason;
}

/// Evaluates whether an `open` Cloudflare upload session has reached or entered
/// the expiry safety margin of R2's 24-hour raw-audio retention window.
///
/// Time-source precedence:
/// 1. Server authoritative: `serverCreatedAt` (from `GET /v1/transcript-sessions/:id`)
///    compared against `serverTime` (HTTP `Date` header) when present, eliminating
///    device clock skew; falls back to `localNow` when `serverTime` is absent.
/// 2. Local fallback: `localCreatedAt` (persisted in `journal.json`) compared
///    against `localNow` when `serverCreatedAt` is absent.
/// 3. Unknown age (legacy mocks/journals with neither timestamp): returns `false`
///    so existing open sessions resume normally; if R2 already evicted audio, the
///    server transitions to `failed` and the failed-session recovery path handles it.
bool isBrainbaseOpenSessionExpired({
  required DateTime? serverCreatedAt,
  required DateTime? serverTime,
  required DateTime? localCreatedAt,
  required DateTime localNow,
  Duration maxOpenSessionAge = brainbaseMaxOpenSessionAge,
}) {
  if (serverCreatedAt != null) {
    final referenceNow = (serverTime ?? localNow).toUtc();
    return referenceNow.difference(serverCreatedAt.toUtc()) >= maxOpenSessionAge;
  }
  if (localCreatedAt != null) {
    return localNow.toUtc().difference(localCreatedAt.toUtc()) >= maxOpenSessionAge;
  }
  return false;
}

/// Decides how `BrainbaseOfflineSync.upload` handles an existing journaled
/// upload session after reading its live server state.
BrainbaseSessionDecision decideBrainbaseSessionAction({
  required String serverStatus,
  required DateTime? serverCreatedAt,
  required DateTime? serverTime,
  required DateTime? localCreatedAt,
  required DateTime localNow,
  required int resyncCount,
  Duration maxOpenSessionAge = brainbaseMaxOpenSessionAge,
  int maxAutoResyncAttempts = brainbaseMaxAutoResyncAttempts,
  bool allowExhaustedReset = false,
}) {
  final normalized = serverStatus.trim().toLowerCase();

  if (normalized == 'transcribed') {
    return const BrainbaseSessionDecision(action: BrainbaseSessionAction.alreadyTranscribed);
  }

  if (normalized == 'queued' || normalized == 'transcribing') {
    return const BrainbaseSessionDecision(action: BrainbaseSessionAction.waitInProgress);
  }

  if (normalized == 'failed') {
    if (!allowExhaustedReset && resyncCount >= maxAutoResyncAttempts) {
      return const BrainbaseSessionDecision(
        action: BrainbaseSessionAction.exhausted,
        trigger: BrainbaseRotationTrigger.serverFailed,
        reason: brainbaseFailedLimitReachedReason,
      );
    }
    return const BrainbaseSessionDecision(
      action: BrainbaseSessionAction.rotateNewSession,
      trigger: BrainbaseRotationTrigger.serverFailed,
    );
  }

  if (normalized == 'open') {
    final expired = isBrainbaseOpenSessionExpired(
      serverCreatedAt: serverCreatedAt,
      serverTime: serverTime,
      localCreatedAt: localCreatedAt,
      localNow: localNow,
      maxOpenSessionAge: maxOpenSessionAge,
    );
    if (!expired) {
      return const BrainbaseSessionDecision(action: BrainbaseSessionAction.resumeOpen);
    }
    if (!allowExhaustedReset && resyncCount >= maxAutoResyncAttempts) {
      return const BrainbaseSessionDecision(
        action: BrainbaseSessionAction.exhausted,
        trigger: BrainbaseRotationTrigger.openSessionExpired,
        reason: brainbaseExpiredLimitReachedReason,
      );
    }
    return const BrainbaseSessionDecision(
      action: BrainbaseSessionAction.rotateNewSession,
      trigger: BrainbaseRotationTrigger.openSessionExpired,
    );
  }

  return const BrainbaseSessionDecision(
    action: BrainbaseSessionAction.unknownState,
    reason: 'cannot resume session in unknown state',
  );
}
