import 'dart:io';
import 'dart:math';

import 'package:omi/services/brainbase_ingest/brainbase_offline_sync.dart';
import 'package:omi/services/wals/wal.dart';
import 'package:omi/utils/debug_log_manager.dart';

/// Recovers legacy Cloudflare batch boundaries when a new recording could shift
/// a member of an interrupted batch into the next 5-file window.
///
/// Only an exact v1 content hash in the offline sync journal can prove the
/// original group membership.
Future<void> restoreBrainbaseOfflineGroups({
  required BrainbaseOfflineSync? client,
  required List<Wal> pending,
  required int batchLimit,
  required String? Function(Wal wal) locationKeyOf,
}) async {
  if (client == null || pending.length < 2) return;
  final groups = <(String?, String?), List<Wal>>{};
  for (final wal in pending) {
    if (wal.offlineBatchHash != null) continue;
    (groups[(wal.conversationId, locationKeyOf(wal))] ??= []).add(wal);
  }
  for (final group in groups.values) {
    group.sort((a, b) => b.timerStart.compareTo(a.timerStart));
    final files = <File?>[];
    final empty = <int>[];
    for (final wal in group) {
      final path = await Wal.getFilePath(wal.filePath);
      final file = path == null ? null : File(path);
      final stat = await file?.stat();
      if (stat?.type == FileSystemEntityType.file && stat?.size == 0) empty.add(files.length);
      files.add(stat?.type == FileSystemEntityType.file ? file : null);
    }
    for (final index in empty) {
      if (group[index].offlineBatchHash != null) continue;
      search:
      for (var start = max(0, index - batchLimit + 1); start < index; start++) {
        for (var end = min(start + batchLimit, group.length); end > index; end--) {
          final members = group.sublist(start, end);
          if (members.any((wal) => wal.offlineBatchHash != null)) continue;
          final window = files.sublist(start, end).whereType<File>().toList();
          if (window.length != members.length) continue;
          final hash = await client.journalKeyFor(window, members.first.conversationId);
          if (hash == null) continue;
          for (final wal in members) {
            wal.offlineBatchHash = hash;
          }
          break search;
        }
      }
    }
  }
}

/// Records the sanitized failure reason and preserves the exact batch grouping
/// of a failed Cloudflare session when its WALs revert from `uploaded` to
/// `miss`, so newly captured recordings cannot split the failed group before it
/// rotates to a fresh upload session.
Future<void> finalizeFailedBrainbaseReconcile({
  required BrainbaseOfflineSync? client,
  required List<Wal> members,
  required String? Function(Wal wal) locationKeyOf,
}) async {
  for (final wal in members) {
    wal.syncFailureReason =
        wal.retryCount >= walMaxAutoRetries ? brainbaseFailedLimitReachedReason : brainbaseFailedReason;
  }
  if (client == null || members.isEmpty) return;
  if (members.any((wal) => wal.offlineBatchHash != null)) return;
  final conversationId = members.first.conversationId;
  final locationKey = locationKeyOf(members.first);
  if (members.any((wal) => wal.conversationId != conversationId || locationKeyOf(wal) != locationKey)) {
    return;
  }
  final ordered = List<Wal>.from(members)..sort((a, b) => b.timerStart.compareTo(a.timerStart));
  final files = <File>[];
  for (final wal in ordered) {
    final path = await Wal.getFilePath(wal.filePath);
    if (path == null) return;
    final file = File(path);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) return;
    files.add(file);
  }
  final hash = await client.batchKey(files, conversationId);
  for (final wal in ordered) {
    wal.offlineBatchHash = hash;
  }
}

/// Validates that a resumed Cloudflare batch still matches its persisted hash.
Future<void> assertBrainbaseBatchUnchanged({
  required BrainbaseOfflineSync? client,
  required String? expectedHash,
  required List<File> files,
  required String? conversationId,
}) async {
  if (client != null && expectedHash != null && await client.batchKey(files, conversationId) != expectedHash) {
    throw StateError('Cloudflare resume upload session failed (WAL group changed)');
  }
}

/// Applies per-file validation rejections from Cloudflare offline upload onto
/// the matching WAL records, stamping [batchHash] on surviving siblings.
void applyBrainbaseRejectedWals({
  required List<Wal> members,
  required List<File> files,
  required Map<String, String> rejected,
  required String batchHash,
}) {
  for (var i = 0; i < members.length; i++) {
    final reason = rejected[files[i].path];
    if (reason == null) {
      members[i].offlineBatchHash = batchHash;
    } else {
      members[i].markCorrupted(reason: reason);
      DebugLogManager.logWarning('validate audio WAL failed', {'reason': reason});
    }
  }
}

/// Marks a batch whose automatic Cloudflare resync budget is exhausted,
/// preserving local audio files while surfacing a bounded diagnostic reason.
void applyBrainbaseResyncLimitExceeded({
  required List<Wal> batchWals,
  required String reason,
  required int nowSeconds,
}) {
  for (final wal in batchWals) {
    wal.markAutoResyncExhausted(reason: reason, nowSeconds: nowSeconds);
  }
  DebugLogManager.logWarning('local_upload_resync_limit_exceeded', {
    'reason': reason,
    'walCount': batchWals.length,
  });
}

/// Resets automatic retry counters for every pending WAL in [batchHash] when
/// the user initiates a deliberate manual retry.
void resetBrainbaseManualRetryBatch(List<Wal> wals, String batchHash) {
  for (final member in wals) {
    if (member.status == WalStatus.miss && member.offlineBatchHash == batchHash) {
      member.retryCount = 0;
      member.syncFailureReason = null;
    }
  }
}
