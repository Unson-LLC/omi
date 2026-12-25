import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'package:omi/utils/debug_log_manager.dart';
import 'package:omi/utils/logger.dart';
import 'package:path_provider/path_provider.dart';

import 'package:omi/backend/schema/bt_device/bt_device.dart';
import 'package:omi/backend/schema/conversation.dart';
import 'package:omi/models/sync_state.dart';
import 'package:omi/services/devices/connectors/device_connection.dart';
import 'package:omi/services/devices/ring_protocol.dart';
import 'package:omi/services/services.dart';
import 'package:omi/services/wals/wal.dart';
import 'package:omi/services/wals/wal_interfaces.dart';

class _BufferedRingRecord {
  final int timestamp;
  final List<List<int>> frames;

  const _BufferedRingRecord({required this.timestamp, required this.frames});
}

class _RingBatchResult {
  final bool reachedDone;
  final bool doneOk;
  final int batchStartSeq;
  final int? beginPacketCount;
  final int? doneNextSeq;
  final int pendingBytes;
  final List<_BufferedRingRecord> records;

  const _RingBatchResult({
    required this.reachedDone,
    required this.doneOk,
    required this.batchStartSeq,
    required this.beginPacketCount,
    required this.doneNextSeq,
    required this.pendingBytes,
    required this.records,
  });
}

/// Ring-buffer storage sync for firmware 3.0.20+ (omi PR #7216).
///
/// Wire layout (per record, packet_size = 444 bytes):
///   [timestamp:4 BE][audio_payload:440]
/// The 440-byte payload uses the same packed [size:1][frame:size]... framing
/// as the multi-file protocol, so the audio parser is reused unchanged.
///
/// Notifications on the control characteristic carry an opcode byte:
///   0x01 ACK             [0x01][status]
///   0x02 INFO            [0x02][read:u64 BE][write:u64 BE][cap:u32 BE][dropped:u64 BE][pkt_size:u16 BE]
///   0x03 DATA            [0x03][raw_bytes...]   <-- not aligned to record boundaries
///   0x04 DONE            [0x04][status][next_seq:u64 BE]
///   0x05 READ_BEGIN      [0x05][transfer_start_seq:u64 BE][packet_count:u32 BE]
///
/// Chunked sync & data-safety invariant:
/// Unread ring records are fetched in bounded batches via CMD_RING_READ with
/// an explicit packetCount so large backlogs make durable forward progress
/// within slow BLE sessions. For each batch, CMD_RING_ADVANCE(done.nextSeq) is
/// sent ONLY after NOTIFY_DONE(ok) arrives with all expected records intact,
/// every frame in that batch has been flushed to disk and registered with
/// LocalWalSync without error, and the sync was not cancelled. On any failure
/// (cancel, BLE drop, timeout, NOTIFY_DONE error status, truncated stream, or
/// flush error), the failed batch is NOT advanced while prior completed batches
/// keep their committed progress for the next sync session. The complete
/// records an interrupted batch did receive are still saved and registered
/// (never advanced), because firmware auto-advances past sent data.
class RingStorageSyncImpl implements RingStorageSync {
  /// Default packets requested per CMD_RING_READ batch.
  ///
  /// 3,600 records * 444B = 1,598,400B (~1.52 MiB) = 100 * firmware
  /// STORAGE_CHUNK_COUNT (36). For standard Opus (100 fps, 80B/frame, 5
  /// frames/record), 3,600 records equals 18,000 frames (180s = 1x
  /// [sdcardChunkSizeSecs]), completing in ~32s at 50 KB/s or ~80s at 20 KB/s.
  static const int defaultBatchPacketCount = 3600;

  /// Minimum leftover tail duration (seconds) to emit as a separate WAL chunk
  /// when splitting a batch that already produced a full chunk. Smaller tails
  /// are absorbed into the preceding chunk to avoid sub-10s fragment WALs.
  static const int minTailChunkSeconds = 10;

  static const Duration defaultFirstDataTimeout = Duration(seconds: 5);
  static const Duration defaultInactivityTimeout = Duration(seconds: 30);
  static const Duration defaultBatchTimeout = Duration(minutes: 5);
  static const Duration defaultOverallTimeout = Duration(minutes: 30);

  final int _batchPacketCount;
  final Duration _firstDataTimeout;
  final Duration _inactivityTimeout;
  final Duration _batchTimeout;
  final Duration _overallTimeout;
  final DateTime Function() _now;

  List<Wal> _wals = [];
  BtDevice? _device;

  StreamSubscription? _notifyStream;
  Completer<bool>? _activeBatchCompleter;
  String? _activeSyncDeviceId;
  bool _firmwareStopRequested = false;

  IWalSyncListener listener;
  LocalWalSync? _localSync;

  bool _isCancelled = false;
  bool _isSyncing = false;
  @override
  bool get isSyncing => _isSyncing;

  int _totalBytesDownloaded = 0;
  DateTime? _downloadStartTime;
  double _currentSpeedKBps = 0.0;
  @override
  double get currentSpeedKBps => _currentSpeedKBps;

  RingStorageSyncImpl(
    this.listener, {
    int batchPacketCount = defaultBatchPacketCount,
    Duration firstDataTimeout = defaultFirstDataTimeout,
    Duration inactivityTimeout = defaultInactivityTimeout,
    Duration batchTimeout = defaultBatchTimeout,
    Duration overallTimeout = defaultOverallTimeout,
    DateTime Function()? now,
  })  : assert(batchPacketCount > 0, 'batchPacketCount must be positive'),
        _batchPacketCount = batchPacketCount,
        _firstDataTimeout = firstDataTimeout,
        _inactivityTimeout = inactivityTimeout,
        _batchTimeout = batchTimeout,
        _overallTimeout = overallTimeout,
        _now = now ?? DateTime.now;

  @visibleForTesting
  set testWals(List<Wal> wals) => _wals = wals;

  @visibleForTesting
  bool get testHasActiveBatchCompleter => _activeBatchCompleter != null;

  @visibleForTesting
  bool get testHasNotifyStream => _notifyStream != null;

  DeviceConnection? _testConnection;

  @visibleForTesting
  set testConnection(DeviceConnection? connection) => _testConnection = connection;

  Future<DeviceConnection?> _ensureConnection(String deviceId) async {
    if (_testConnection != null) return _testConnection;
    return ServiceManager.instance().device.ensureConnection(deviceId);
  }

  @override
  void setLocalSync(LocalWalSync localSync) {
    _localSync = localSync;
  }

  @override
  void setDevice(BtDevice? device) {
    _device = device;
  }

  @override
  void cancelSync() {
    if (!_isSyncing) return;
    _isCancelled = true;
    Logger.debug('RingStorageSync: Cancel requested');

    final completer = _activeBatchCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete(false);
    }
    final sub = _notifyStream;
    if (sub != null) {
      unawaited(sub.cancel());
    }
    unawaited(_requestFirmwareStopSync());
  }

  Future<void> _requestFirmwareStopSync() async {
    if (_firmwareStopRequested) return;
    _firmwareStopRequested = true;

    final deviceId = _activeSyncDeviceId ?? _device?.id;
    if (deviceId == null || deviceId.isEmpty) return;

    try {
      final connection = await _ensureConnection(deviceId);
      if (connection == null) return;
      // CMD_STOP_SYNC (0x03) — stops in-flight streaming without advancing.
      await connection.stopStorageSync();
      Logger.debug('RingStorageSync: STOP command sent');
    } catch (e) {
      Logger.debug('RingStorageSync: Failed to send STOP: $e');
    }
  }

  void _resetSyncState() {
    _isCancelled = false;
    _isSyncing = false;
    _activeBatchCompleter = null;
    _activeSyncDeviceId = null;
    _firmwareStopRequested = false;
    _totalBytesDownloaded = 0;
    _downloadStartTime = null;
    _currentSpeedKBps = 0.0;
  }

  void _updateSpeed(int newBytes) {
    _totalBytesDownloaded += newBytes;
    if (_downloadStartTime != null) {
      final elapsedSeconds = _now().difference(_downloadStartTime!).inMilliseconds / 1000.0;
      if (elapsedSeconds > 0.5) {
        _currentSpeedKBps = (_totalBytesDownloaded / 1024.0) / elapsedSeconds;
      }
    }
  }

  /// Returns true if the device has unread packets in the ring.
  /// Returns false for devices on older firmware (status read returns null).
  @override
  Future<bool> hasFilesToSync() async {
    if (_device == null) return false;
    try {
      final connection = await _ensureConnection(_device!.id);
      if (connection == null) return false;
      final status = await connection.getRingStatus();
      final result = status != null && status.unreadPackets > 0;
      Logger.debug('RingStorageSync.hasFilesToSync: status=$status result=$result');
      return result;
    } catch (e) {
      Logger.debug('RingStorageSync.hasFilesToSync: error: $e');
      return false;
    }
  }

  /// Returns the cached virtual WAL representing the unread ring range.
  /// Safe to call during sync — never touches BLE.
  @override
  Future<List<Wal>> getMissingWals() async {
    return _wals.where((w) => w.status == WalStatus.miss && w.storage == WalStorage.sdcard).toList();
  }

  /// Discover unread ring data via BLE. Must be called BEFORE syncAll().
  /// Constructs ONE virtual Wal covering the entire unread range (the ring is
  /// a single logical stream, not a list of files).
  @override
  Future<void> refreshWalsFromDevice() async {
    if (_device == null) return;
    if (_isSyncing) {
      Logger.debug('RingStorageSync.refreshWalsFromDevice: skipping — sync in progress');
      return;
    }

    try {
      final connection = await _ensureConnection(_device!.id);
      if (connection == null) return;

      final status = await connection.getRingStatus();
      Logger.debug('RingStorageSync.refreshWalsFromDevice: status=$status');
      if (status == null || status.unreadPackets <= 0) {
        _wals = [];
        return;
      }

      // Stop any in-flight transfer before discovery (mirrors PR #5905 pattern).
      await connection.stopStorageSync();
      await Future.delayed(const Duration(milliseconds: 500));

      final codec = await connection.getAudioCodec();
      final pd = await _device!.getDeviceInfo(connection);
      final deviceModel = pd.modelNumber.isNotEmpty ? pd.modelNumber : 'Omi';

      final fps = codec.getFramesPerSecond();
      final frameLen = codec.getFramesLengthInBytes();
      // Estimate seconds: each 440B audio payload holds ~ floor(440 / (frameLen + 1)) frames
      // (size byte + frame). framesPerRecord rounded down for a conservative duration.
      final framesPerRecord = frameLen > 0 ? RingProtocol.audioPayloadBytes ~/ (frameLen + 1) : 0;
      final estimatedFrames = framesPerRecord * status.unreadPackets;
      final estimatedSecs = fps > 0 ? estimatedFrames ~/ fps : 0;

      // Skip very small rings (<10s of audio) — same threshold as the file-based path.
      if (estimatedSecs < 10) {
        Logger.debug('RingStorageSync.refreshWalsFromDevice: ring too small ($estimatedSecs s), skipping');
        _wals = [];
        return;
      }

      final displayTimerStart = _now().millisecondsSinceEpoch ~/ 1000 - estimatedSecs;
      _wals = [
        Wal(
          codec: codec,
          timerStart: displayTimerStart,
          status: WalStatus.miss,
          storage: WalStorage.sdcard,
          seconds: estimatedSecs,
          storageOffset: 0,
          storageTotalBytes: status.unreadPackets * RingProtocol.recordSize,
          fileNum: -1,
          device: _device!.id,
          deviceModel: deviceModel,
          totalFrames: estimatedFrames,
          syncedFrameOffset: 0,
        ),
      ];
      Logger.debug(
        'RingStorageSync.refreshWalsFromDevice: 1 virtual WAL (${status.unreadPackets} pkts, ~${estimatedSecs}s)',
      );
    } catch (e) {
      Logger.debug('RingStorageSync.refreshWalsFromDevice: error: $e');
    }
  }

  /// Delete a wal. WalSyncs.deleteWal cascades to every sub-sync regardless
  /// of which one owns the wal, so we MUST verify membership before touching
  /// the device — clearing the ring on an unrelated phone/sdcard delete would
  /// wipe data the user didn't intend to delete.
  ///
  /// The ring is a single logical stream; deleting our virtual wal maps to
  /// clearing the entire ring on the device. The wal is removed only after
  /// the device confirms the clear — an unconfirmed clear keeps the wal so
  /// the audio cannot resurrect as a "new" recording on the next sync.
  @override
  Future deleteWal(Wal wal) async {
    if (!_wals.any((w) => w.id == wal.id)) return;
    if (_isSyncing) {
      Logger.debug('RingStorageSync.deleteWal: skipping — sync in progress');
      return;
    }
    final cleared = await _clearRingOnDevice();
    if (!cleared) {
      Logger.debug('RingStorageSync.deleteWal: ring clear not confirmed, keeping WAL');
      return;
    }
    _wals = _wals.where((w) => w.id != wal.id).toList();
    listener.onWalUpdated();
  }

  @override
  Future<void> deleteAllSyncedWals() async {
    _wals = _wals.where((w) => w.status != WalStatus.synced).toList();
    listener.onWalUpdated();
  }

  /// Cascades from WalSyncs.deleteAllPendingWals across every sub-sync.
  /// Only clear the ring when WE actually own pending wals — otherwise this
  /// runs as a no-op for users with phone/sdcard pending wals only.
  @override
  Future<void> deleteAllPendingWals() async {
    if (!_wals.any((w) => w.status == WalStatus.miss)) return;
    if (_isSyncing) {
      Logger.debug('RingStorageSync.deleteAllPendingWals: skipping — sync in progress');
      return;
    }
    final cleared = await _clearRingOnDevice();
    if (!cleared) {
      Logger.debug('RingStorageSync.deleteAllPendingWals: ring clear not confirmed, keeping WALs');
      return;
    }
    _wals = _wals.where((w) => w.status != WalStatus.miss).toList();
    listener.onWalUpdated();
  }

  /// Clear the ring on the device. Returns true only when the device
  /// confirmed the clear; absent device, missing connection, BLE errors, and
  /// a rejected command all return false (fail-closed).
  Future<bool> _clearRingOnDevice() async {
    if (_device == null) return false;
    try {
      final connection = await _ensureConnection(_device!.id);
      if (connection == null) return false;
      final ok = await connection.clearRing();
      Logger.debug('RingStorageSync._clearRingOnDevice: ok=$ok');
      return ok;
    } catch (e) {
      Logger.debug('RingStorageSync._clearRingOnDevice: error: $e');
      return false;
    }
  }

  @override
  void start() {}

  @override
  Future stop() async {
    cancelSync();
    await _notifyStream?.cancel();
  }

  @override
  Future<SyncLocalFilesResponse?> syncAll({IWalSyncProgressListener? progress}) async {
    if (_device == null) {
      Logger.debug('RingStorageSync.syncAll: _device is null');
      return null;
    }

    final wals = _wals.where((w) => w.status == WalStatus.miss && w.storage == WalStorage.sdcard).toList();
    if (wals.isEmpty) return null;

    _resetSyncState();
    _isSyncing = true;
    DebugLogManager.logInfo('RingStorageSync: Starting sync');

    final resp = SyncLocalFilesResponse(newConversationIds: [], updatedConversationIds: []);
    bool allComplete = true;

    try {
      for (final wal in wals) {
        if (_isCancelled) {
          allComplete = false;
          break;
        }
        final complete = await _syncRing(wal, progress: progress);
        if (!complete) {
          allComplete = false;
          // Leave wal.status as miss so the next sync session resumes from the
          // last advanced read_seq. Prior completed batches keep their progress.
          Logger.debug(
            'RingStorageSync: Ring transfer incomplete; completed batches were advanced, '
            'remaining unread data will resume next sync',
          );
          listener.onWalUpdated();
          break;
        }
        wal.status = WalStatus.synced;
        listener.onWalUpdated();
      }
    } catch (e) {
      allComplete = false;
      Logger.debug('RingStorageSync.syncAll: error: $e');
      DebugLogManager.logError(e, null, 'RingStorageSync failed', {'device': _device?.id});
    } finally {
      _isSyncing = false;
    }

    if (allComplete) {
      progress?.onWalSyncedProgress(1.0, speedKBps: _currentSpeedKBps, phase: SyncPhase.downloadingFromDevice);
    }
    return resp;
  }

  @override
  Future<SyncLocalFilesResponse?> syncWal({required Wal wal, IWalSyncProgressListener? progress}) async {
    _resetSyncState();
    _isSyncing = true;
    try {
      progress?.onWalSyncedProgress(0.0, phase: SyncPhase.downloadingFromDevice);
      final complete = await _syncRing(wal, progress: progress);
      if (complete) {
        wal.status = WalStatus.synced;
        progress?.onWalSyncedProgress(1.0, speedKBps: _currentSpeedKBps, phase: SyncPhase.downloadingFromDevice);
      }
      listener.onWalUpdated();
    } catch (e) {
      Logger.debug('RingStorageSync.syncWal: error: $e');
    } finally {
      _isSyncing = false;
    }
    return SyncLocalFilesResponse(newConversationIds: [], updatedConversationIds: []);
  }

  /// Pull the unread ring contents in bounded packetCount batches, flush and
  /// register each completed batch with LocalWalSync, and advance the ring
  /// after every batch that persists cleanly.
  /// Returns true iff the entire unread snapshot completed cleanly.
  Future<bool> _syncRing(Wal wal, {IWalSyncProgressListener? progress}) async {
    if (_device == null) return false;
    // Every persisted chunk must land in LocalWalSync before the ring may be
    // advanced. Without a LocalWalSync the chunks would be written to disk but
    // never indexed or uploaded, so refuse the whole pass up front (before any
    // BLE read) and leave the ring untouched for a later sync.
    final localSync = _localSync;
    if (localSync == null) {
      Logger.debug('RingStorageSync._syncRing: LocalWalSync not set; refusing sync without advancing');
      DebugLogManager.logWarning('RingStorageSync: LocalWalSync not set, sync refused', {'device': _device?.id});
      return false;
    }
    final admittedGeneration = localSync.sessionGeneration;
    final connection = await _ensureConnection(_device!.id);
    if (connection == null) throw Exception('Device not connected');

    _activeSyncDeviceId = _device!.id;
    _downloadStartTime = _now();
    _totalBytesDownloaded = 0;
    final overallDeadline = _downloadStartTime!.add(_overallTimeout);

    // Snapshot ring state so we know the unread range for this sync pass.
    final ringInfo = await connection.getRingInfo();
    if (ringInfo == null) {
      Logger.debug('RingStorageSync._syncRing: getRingInfo returned null');
      return false;
    }
    if (ringInfo.unreadPackets <= 0) {
      Logger.debug('RingStorageSync._syncRing: nothing to read');
      return true;
    }
    if (ringInfo.droppedPackets > 0) {
      DebugLogManager.logWarning('RingStorageSync: ring overwrote ${ringInfo.droppedPackets} packets before sync', {
        'ringInfo': ringInfo.toString(),
      });
    }
    final status = await connection.getRingStatus();
    final rtcValid = status?.isRtcValid ?? false;

    final int targetWriteSeq = ringInfo.writeSeq;
    int currentSeq = ringInfo.readSeq;
    final int totalTargetBytes = ringInfo.unreadPackets * RingProtocol.recordSize;
    final int progressTotalBytes = totalTargetBytes > 0 ? totalTargetBytes : wal.storageTotalBytes;

    final int fps = wal.codec.getFramesPerSecond();
    final int effectiveFps = fps > 0 ? fps : 1;
    final int chunkFrames = sdcardChunkSizeSecs * effectiveFps;
    final int minTailFrames = min(minTailChunkSeconds * effectiveFps, chunkFrames ~/ 2);

    int totalRecordsConsumed = 0;
    double lastReportedProgress = 0.0;
    int? chunkTimerStart;
    int batchNumber = 0;
    DateTime lastProgressUpdate = _now();
    const progressInterval = Duration(milliseconds: 200);

    void reportProgress({bool force = false}) {
      if (progressTotalBytes <= 0) return;
      final now = _now();
      if (!force && now.difference(lastProgressUpdate) < progressInterval) return;
      lastProgressUpdate = now;
      final consumedBytes = totalRecordsConsumed * RingProtocol.recordSize;
      final pct = (consumedBytes / progressTotalBytes).clamp(0.0, 1.0);
      if (pct > lastReportedProgress) {
        lastReportedProgress = pct;
      }
      progress?.onWalSyncedProgress(
        lastReportedProgress,
        speedKBps: _currentSpeedKBps,
        phase: SyncPhase.downloadingFromDevice,
      );
    }

    Future<void> emitChunk(List<List<int>> chunk, int? firstTs) async {
      final int ts;
      final currentTs = chunkTimerStart;
      if (currentTs == null) {
        if (rtcValid && firstTs != null && firstTs > 0) {
          ts = firstTs;
        } else {
          final frameLen = wal.codec.getFramesLengthInBytes();
          final framesPerRecord = frameLen > 0 ? RingProtocol.audioPayloadBytes ~/ (frameLen + 1) : 0;
          final fallbackFrames = wal.totalFrames > 0 ? wal.totalFrames : framesPerRecord * ringInfo.unreadPackets;
          final estSecs = fallbackFrames ~/ effectiveFps;
          ts = _now().millisecondsSinceEpoch ~/ 1000 - estSecs;
        }
      } else {
        ts = (rtcValid && firstTs != null && firstTs > currentTs) ? firstTs : currentTs;
      }

      // A device that does not auto-advance re-sends a range whose complete
      // records an interrupted batch already saved, while an auto-advancing
      // one continues with NEW audio that may start in the same second (the
      // timerStart, and so the WAL id, is second-resolution). The id alone
      // cannot tell the two apart, so compare the frame bytes: only a chunk
      // head identical to the registered frames is a re-send and is dropped;
      // anything else is new audio and is saved under the next free id.
      var saveFrames = chunk;
      var saveTs = ts;
      final registered = await localSync.getAllWals();
      final documentsDir = (await getApplicationDocumentsDirectory()).path;
      while (saveFrames.isNotEmpty) {
        final id = '${wal.device}_$saveTs';
        final sameId = registered.where((w) => w.id == id).toList();
        if (sameId.isEmpty) break;
        var resentFrames = 0; // longest registered frame run that heads saveFrames
        var occupiedFrames = 0;
        for (final w in sameId) {
          occupiedFrames = max(occupiedFrames, w.totalFrames);
          final stored = await _readWalFrames(File('$documentsDir/${w.filePath}'));
          if (stored == null || stored.isEmpty) continue;
          final common = _commonPrefixFrames(stored, saveFrames);
          if (common == stored.length || common == saveFrames.length) {
            resentFrames = max(resentFrames, common);
          }
        }
        if (resentFrames > 0) {
          saveFrames = saveFrames.sublist(resentFrames);
          saveTs += max(1, resentFrames ~/ effectiveFps);
        } else {
          // Same id, different audio: keep it all, one second after the occupant.
          saveTs += max(1, occupiedFrames ~/ effectiveFps);
        }
      }
      if (saveFrames.isNotEmpty) {
        final file = await _flushToDisk(wal, saveFrames, saveTs);
        await _registerWithLocalSync(localSync, wal, file, saveTs, saveFrames.length, admittedGeneration);
      } else {
        Logger.debug('RingStorageSync: chunk ts=$ts already registered in full; skipping re-received frames');
      }

      final durationSecs = chunk.length ~/ effectiveFps;
      chunkTimerStart = ts + (durationSecs > 0 ? durationSecs : 1);
    }

    Future<void> persistBatchRecords(List<_BufferedRingRecord> records) async {
      int remainingBatchFrames = 0;
      for (final record in records) {
        remainingBatchFrames += record.frames.length;
      }
      if (remainingBatchFrames == 0) return;

      final List<List<int>> pendingFrames = [];
      int? currentChunkFirstTs;

      for (final record in records) {
        if (record.frames.isEmpty) continue;
        if (pendingFrames.isEmpty) {
          currentChunkFirstTs = record.timestamp;
        }
        pendingFrames.addAll(record.frames);
        remainingBatchFrames -= record.frames.length;

        while (pendingFrames.length >= chunkFrames) {
          final leftoverAfterCut = (pendingFrames.length - chunkFrames) + remainingBatchFrames;
          if (leftoverAfterCut > 0 && leftoverAfterCut < minTailFrames) {
            // Keep a small (< minTailChunkSeconds) tail attached to this chunk
            // rather than emitting a tiny fragment WAL at the batch boundary.
            break;
          }
          final chunk = pendingFrames.sublist(0, chunkFrames);
          pendingFrames.removeRange(0, chunkFrames);
          await emitChunk(chunk, currentChunkFirstTs);
          currentChunkFirstTs = pendingFrames.isNotEmpty ? record.timestamp : null;
        }
      }

      if (pendingFrames.isNotEmpty) {
        await emitChunk(pendingFrames, currentChunkFirstTs);
      }
    }

    Logger.debug(
      'RingStorageSync: starting chunked sync from seq=$currentSeq to write=$targetWriteSeq '
      '(unread=${ringInfo.unreadPackets}, batchPacketCount=$_batchPacketCount)',
    );

    while (currentSeq < targetWriteSeq && !_isCancelled) {
      final remainingOverall = overallDeadline.difference(_now());
      if (remainingOverall <= Duration.zero) {
        Logger.debug(
          'RingStorageSync: overall transfer budget (${_overallTimeout.inMinutes}m) exhausted '
          'after $batchNumber batches (advanced to seq=$currentSeq, remaining=${targetWriteSeq - currentSeq})',
        );
        return false;
      }

      final effectiveBatchTimeout = remainingOverall < _batchTimeout ? remainingOverall : _batchTimeout;
      final remainingPackets = targetWriteSeq - currentSeq;
      final requestCount = min(_batchPacketCount, remainingPackets);
      batchNumber += 1;

      final batch = await _receiveBatch(
        connection: connection,
        startSeq: currentSeq,
        packetCount: requestCount,
        batchNumber: batchNumber,
        batchTimeout: effectiveBatchTimeout,
        onRecordsDrained: (count) {
          totalRecordsConsumed += count;
          reportProgress();
        },
      );
      if (batch == null) {
        return false;
      }

      final int? nextSeq = batch.doneNextSeq;
      final int expectedBatchRecords = nextSeq != null ? nextSeq - batch.batchStartSeq : -1;
      if (!batch.reachedDone ||
          !batch.doneOk ||
          _isCancelled ||
          nextSeq == null ||
          batch.batchStartSeq != currentSeq ||
          nextSeq < currentSeq ||
          batch.pendingBytes != 0 ||
          batch.records.length != expectedBatchRecords) {
        Logger.debug(
          'RingStorageSync: batch $batchNumber incomplete; skipping advance '
          '(reachedDone=${batch.reachedDone} doneOk=${batch.doneOk} cancelled=$_isCancelled '
          'startSeq=${batch.batchStartSeq} currentSeq=$currentSeq nextSeq=$nextSeq '
          'records=${batch.records.length} expected=$expectedBatchRecords pendingBytes=${batch.pendingBytes})',
        );
        // The firmware moves its own read position to what it has sent (every
        // ~2s while streaming and on disconnect) and rejects re-reads of that
        // range, so complete records received before the interruption may be
        // readable nowhere else. Save and register them, but still do NOT
        // advance: a device that does not auto-advance re-sends the range and
        // emitChunk skips frames already registered.
        try {
          await persistBatchRecords(batch.records);
        } catch (e) {
          Logger.debug('RingStorageSync: batch $batchNumber partial persist error (no advance): $e');
        }
        return false;
      }

      if (expectedBatchRecords == 0) {
        Logger.debug('RingStorageSync: batch $batchNumber returned 0 records (EOF at seq=$currentSeq)');
        return true;
      }

      try {
        await persistBatchRecords(batch.records);
      } catch (e) {
        Logger.debug('RingStorageSync: batch $batchNumber persist error (skipping advance): $e');
        return false;
      }

      if (_isCancelled) {
        Logger.debug('RingStorageSync: cancelled after batch $batchNumber persist; skipping advance');
        return false;
      }

      bool advanceOk = false;
      try {
        advanceOk = await connection.advanceRing(nextSeq);
      } catch (e) {
        Logger.debug('RingStorageSync: batch $batchNumber advance(seq=$nextSeq) error: $e');
        advanceOk = false;
      }

      Logger.debug(
        'RingStorageSync: batch $batchNumber advance(seq=$nextSeq) -> $advanceOk '
        '(batchRecords=${batch.records.length}, totalRecords=$totalRecordsConsumed)',
      );
      DebugLogManager.logEvent('ring_sync_advanced', {
        'batch': batchNumber,
        'records': batch.records.length,
        'total_records': totalRecordsConsumed,
        'next_seq': nextSeq,
        'advance_ok': advanceOk,
      });

      if (!advanceOk) {
        return false;
      }

      currentSeq = nextSeq;
      wal.storageOffset = totalRecordsConsumed * RingProtocol.recordSize;
      reportProgress(force: true);

      final beginPacketCount = batch.beginPacketCount;
      if (beginPacketCount != null && beginPacketCount < requestCount) {
        Logger.debug(
          'RingStorageSync: device reported $beginPacketCount < requested $requestCount packets; '
          'transfer complete at seq=$currentSeq',
        );
        return true;
      }
    }

    return !_isCancelled && currentSeq >= targetWriteSeq;
  }

  /// Receive a single CMD_RING_READ batch over BLE until NOTIFY_DONE, error,
  /// cancel, or timeout. Always cancels the notification subscription before
  /// returning so subsequent CMD_RING_ADVANCE calls do not contend on it.
  Future<_RingBatchResult?> _receiveBatch({
    required DeviceConnection connection,
    required int startSeq,
    required int packetCount,
    required int batchNumber,
    required Duration batchTimeout,
    required void Function(int drainedCount) onRecordsDrained,
  }) async {
    final completer = Completer<bool>();
    final reassembler = RingRecordReassembler();
    final List<_BufferedRingRecord> records = [];
    int batchStartSeq = startSeq;
    int? beginPacketCount;
    int? doneNextSeq;
    bool doneOk = false;
    bool firstDataReceived = false;
    bool batchTimedOut = false;
    Timer? firstDataTimer;
    Timer? inactivityTimer;

    void resetInactivityTimer() {
      inactivityTimer?.cancel();
      inactivityTimer = Timer(_inactivityTimeout, () {
        if (!completer.isCompleted) {
          batchTimedOut = true;
          Logger.debug(
            'RingStorageSync: batch $batchNumber stalled for ${_inactivityTimeout.inSeconds}s',
          );
          completer.completeError(TimeoutException('Ring batch stalled'));
        }
      });
    }

    await _notifyStream?.cancel();
    _notifyStream = null;
    _activeBatchCompleter = completer;

    _notifyStream = await connection.getBleStorageBytesListener(
      onStorageBytesReceived: (List<int> value) {
        if (completer.isCompleted) return;
        if (_isCancelled) {
          completer.complete(false);
          return;
        }
        if (value.isEmpty) return;

        final opcode = value[0];
        if (opcode == RingProtocol.notifyAck) {
          // A non-zero ACK before READ_BEGIN/DATA means the firmware rejected
          // CMD_RING_READ (e.g. SEQ_OUT_OF_RANGE, STORAGE_NOT_READY).
          if (!firstDataReceived && value.length >= 2 && value[1] != 0) {
            Logger.debug('RingStorageSync: batch $batchNumber CMD_RING_READ rejected (ack status=${value[1]})');
            completer.complete(false);
          }
          return;
        }
        if (opcode == RingProtocol.notifyInfo) {
          // Late INFO response; we already have ringInfo. Ignore.
          return;
        }
        if (opcode == RingProtocol.notifyReadBegin) {
          final begin = RingProtocol.parseReadBeginNotification(value);
          if (begin != null) {
            batchStartSeq = begin.transferStartSeq;
            beginPacketCount = begin.packetCount;
            Logger.debug(
              'RingStorageSync: batch $batchNumber NOTIFY_READ_BEGIN '
              'start=${begin.transferStartSeq} count=${begin.packetCount}',
            );
            if (!firstDataReceived) {
              firstDataReceived = true;
              firstDataTimer?.cancel();
            }
            resetInactivityTimer();
          }
          return;
        }
        if (opcode == RingProtocol.notifyDone) {
          final done = RingProtocol.parseDoneNotification(value);
          if (!firstDataReceived) {
            firstDataReceived = true;
            firstDataTimer?.cancel();
          }
          inactivityTimer?.cancel();
          if (done == null) {
            Logger.debug('RingStorageSync: batch $batchNumber NOTIFY_DONE truncated (${value.length} bytes)');
            completer.complete(false);
            return;
          }
          doneNextSeq = done.nextSeq;
          doneOk = done.isOk;
          Logger.debug(
            'RingStorageSync: batch $batchNumber NOTIFY_DONE status=${done.status} next_seq=$doneNextSeq',
          );
          completer.complete(true);
          return;
        }
        if (opcode != RingProtocol.notifyData) {
          Logger.debug('RingStorageSync: unknown notification opcode 0x${opcode.toRadixString(16)}');
          return;
        }

        // NOTIFY_DATA: append payload (skip the leading opcode byte) to the
        // reassembler. The firmware does NOT align chunks to record boundaries.
        final payload = value.sublist(1);
        if (!firstDataReceived) {
          firstDataReceived = true;
          firstDataTimer?.cancel();
        }
        resetInactivityTimer();
        reassembler.append(payload);
        _updateSpeed(payload.length);

        final drained = reassembler.drainRecords();
        if (drained.isNotEmpty) {
          for (final record in drained) {
            final ts = RingProtocol.readRecordTimestamp(record);
            final audio = record.sublist(RingProtocol.timestampBytes);
            final frames = RingProtocol.parseAudioPayload(audio);
            records.add(_BufferedRingRecord(timestamp: ts, frames: frames));
          }
          onRecordsDrained(drained.length);
        }
      },
    );

    if (_notifyStream == null) {
      _activeBatchCompleter = null;
      throw Exception('Failed to set up storage listener');
    }
    _notifyStream!.onDone(() {
      if (!completer.isCompleted) {
        Logger.debug('RingStorageSync: batch $batchNumber BLE stream closed mid-transfer');
        completer.complete(false);
      }
    });

    firstDataTimer = Timer(_firstDataTimeout, () {
      if (!firstDataReceived && !completer.isCompleted) {
        batchTimedOut = true;
        Logger.debug('RingStorageSync: batch $batchNumber no data within ${_firstDataTimeout.inSeconds}s');
        completer.completeError(TimeoutException('No data from device'));
      }
    });

    bool readOk;
    try {
      readOk = await connection.readRingFromSeq(startSeq, packetCount: packetCount);
    } catch (e) {
      // Same teardown as a rejected CMD_RING_READ, so no timer can fire into a
      // completer nobody awaits and the next batch/sync starts from a clean slate.
      firstDataTimer.cancel();
      inactivityTimer?.cancel();
      if (!completer.isCompleted) {
        completer.complete(false);
      }
      _activeBatchCompleter = null;
      await _notifyStream?.cancel();
      _notifyStream = null;
      Logger.debug('RingStorageSync: batch $batchNumber CMD_RING_READ threw: $e');
      rethrow;
    }
    if (!readOk) {
      firstDataTimer.cancel();
      inactivityTimer?.cancel();
      _activeBatchCompleter = null;
      await _notifyStream?.cancel();
      _notifyStream = null;
      Logger.debug('RingStorageSync: batch $batchNumber failed to send CMD_RING_READ');
      return null;
    }

    Logger.debug(
      'RingStorageSync: batch $batchNumber reading from seq=$startSeq (packetCount=$packetCount)',
    );

    bool reachedDone = false;
    try {
      reachedDone = await completer.future.timeout(batchTimeout);
    } on TimeoutException {
      batchTimedOut = true;
      Logger.debug('RingStorageSync: batch $batchNumber transfer timeout (${batchTimeout.inSeconds}s)');
    } catch (e) {
      Logger.debug('RingStorageSync: batch $batchNumber transfer error: $e');
    } finally {
      firstDataTimer.cancel();
      inactivityTimer?.cancel();
      _activeBatchCompleter = null;
      if (_isCancelled || batchTimedOut) {
        await _requestFirmwareStopSync();
      }
      await _notifyStream?.cancel();
      _notifyStream = null;
    }

    return _RingBatchResult(
      reachedDone: reachedDone,
      doneOk: doneOk,
      batchStartSeq: batchStartSeq,
      beginPacketCount: beginPacketCount,
      doneNextSeq: doneNextSeq,
      pendingBytes: reassembler.pendingBytes,
      records: records,
    );
  }

  /// Reads a WAL file ([len_u32_le][frame]...). Null when missing or malformed.
  Future<List<List<int>>?> _readWalFrames(File file) async {
    try {
      if (!await file.exists()) return null;
      final bytes = await file.readAsBytes();
      final bd = ByteData.sublistView(bytes);
      final frames = <List<int>>[];
      var offset = 0;
      while (offset + 4 <= bytes.length) {
        final len = bd.getUint32(offset, Endian.little);
        offset += 4;
        if (offset + len > bytes.length) return null;
        frames.add(bytes.sublist(offset, offset + len));
        offset += len;
      }
      return offset == bytes.length ? frames : null;
    } catch (_) {
      return null;
    }
  }

  static int _commonPrefixFrames(List<List<int>> a, List<List<int>> b) {
    final n = min(a.length, b.length);
    var i = 0;
    while (i < n && _sameFrame(a[i], b[i])) {
      i++;
    }
    return i;
  }

  static bool _sameFrame(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Write opus frames to disk in WAL format: [frame_length_u32_le][frame_data]...
  /// Identical to StorageSyncImpl._flushToDisk for downstream compatibility.
  Future<File> _flushToDisk(Wal wal, List<List<int>> frames, int timerStart) async {
    final directory = await getApplicationDocumentsDirectory();
    final filePath = '${directory.path}/${wal.getFileNameByTimeStarts(timerStart)}';

    final List<int> data = [];
    for (final frame in frames) {
      final byteFrame = ByteData(frame.length);
      for (int j = 0; j < frame.length; j++) {
        byteFrame.setUint8(j, frame[j]);
      }
      data.addAll(Uint32List.fromList([frame.length]).buffer.asUint8List());
      data.addAll(byteFrame.buffer.asUint8List());
    }

    final file = File(filePath);
    await file.writeAsBytes(data);
    Logger.debug('RingStorageSync: wrote ${data.length}B (${frames.length} frames) to $filePath');
    return file;
  }

  /// Registers a flushed chunk with [localSync]. Throws when the registration
  /// is refused so the caller treats the batch as failed and skips advance:
  /// [LocalWalSync.addExternalWal] silently drops a WAL whose admitted session
  /// generation is no longer current (logout / account switch).
  Future<void> _registerWithLocalSync(
      LocalWalSync localSync, Wal wal, File file, int timerStart, int frameCount, int admittedGeneration) async {
    if (localSync.sessionGeneration != admittedGeneration) {
      throw StateError(
        'LocalWalSync session generation changed '
        '(admitted=$admittedGeneration, current=${localSync.sessionGeneration}); chunk not registered',
      );
    }
    final fps = wal.codec.getFramesPerSecond();
    final seconds = fps > 0 ? frameCount ~/ fps : 0;

    final localWal = Wal(
      codec: wal.codec,
      channel: wal.channel,
      sampleRate: wal.sampleRate,
      timerStart: timerStart,
      filePath: file.path.split('/').last,
      storage: WalStorage.disk,
      status: WalStatus.miss,
      device: wal.device,
      deviceModel: wal.deviceModel,
      seconds: seconds,
      totalFrames: frameCount,
      syncedFrameOffset: 0,
      originalStorage: WalStorage.sdcard,
    );

    await localSync.addExternalWal(localWal, admittedGeneration: admittedGeneration);
    // A generation change while addExternalWal awaited its save may have
    // dropped the WAL from the index; fail closed (retry re-reads, no loss).
    if (localSync.sessionGeneration != admittedGeneration) {
      throw StateError(
        'LocalWalSync session generation changed during registration '
        '(admitted=$admittedGeneration, current=${localSync.sessionGeneration})',
      );
    }
    Logger.debug('RingStorageSync: registered chunk (ts=$timerStart, ${seconds}s, $frameCount frames)');
  }
}
