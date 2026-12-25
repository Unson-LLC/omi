import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:omi/backend/preferences.dart';
import 'package:omi/backend/schema/bt_device/bt_device.dart';
import 'package:omi/backend/schema/conversation.dart';
import 'package:omi/models/sync_state.dart';
import 'package:omi/services/devices/connectors/device_connection.dart';
import 'package:omi/services/devices/ring_protocol.dart';
import 'package:omi/services/wals/ring_storage_sync.dart';
import 'package:omi/services/wals/wal.dart';
import 'package:omi/services/wals/wal_interfaces.dart';

class _RecordingListener implements IWalSyncListener {
  int walUpdatedCount = 0;

  @override
  void onWalUpdated() {
    walUpdatedCount++;
  }

  @override
  void onWalSynced(Wal wal, {ServerConversation? conversation}) {}
}

class _ProgressEvent {
  final double percentage;
  final SyncPhase? phase;

  const _ProgressEvent(this.percentage, this.phase);
}

class _RecordingProgressListener implements IWalSyncProgressListener {
  final events = <_ProgressEvent>[];

  @override
  void onWalSyncedProgress(
    double percentage, {
    double? speedKBps,
    SyncPhase? phase,
    int? currentFile,
    int? totalFiles,
    int? uploadedBytes,
    int? totalBytesToUpload,
  }) {
    events.add(_ProgressEvent(percentage, phase));
  }
}

class _ReadCall {
  final int startSeq;
  final int? packetCount;

  const _ReadCall(this.startSeq, this.packetCount);
}

class _FakeLocalSync implements LocalWalSync {
  _FakeLocalSync({required this.tempDirPath, this.failOnCall, this.onAdd});

  final String tempDirPath;
  final int? failOnCall;
  final void Function(Wal wal, int callNumber)? onAdd;

  final List<Wal> wals = [];
  int addCalls = 0;
  int duplicateSkips = 0;

  @override
  int get sessionGeneration => 7;

  @override
  Future<void> addExternalWal(Wal wal, {required int admittedGeneration}) async {
    addCalls++;
    expect(admittedGeneration, sessionGeneration);
    // Verify the file was already flushed to disk before LocalWalSync registration.
    final filePath = '$tempDirPath/${wal.filePath}';
    expect(File(filePath).existsSync(), isTrue, reason: 'WAL file must exist on disk before registration');
    onAdd?.call(wal, addCalls);
    if (failOnCall == addCalls) {
      throw const FileSystemException('Simulated disk full during registration');
    }
    if (wals.any((existing) => existing.id == wal.id)) {
      duplicateSkips++;
      return;
    }
    wals.add(wal);
  }

  @override
  Future<List<Wal>> getAllWals() async => List<Wal>.from(wals);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Builds a 444-byte ring record: [ts:4 BE][packed frames:440].
Uint8List _buildRingRecord({required int timestamp, required List<List<int>> frames}) {
  final record = Uint8List(RingProtocol.recordSize);
  final bd = ByteData.sublistView(record);
  bd.setUint32(0, timestamp, Endian.big);

  int offset = RingProtocol.timestampBytes;
  for (final frame in frames) {
    // Keep strictly within the 440B payload boundary (< audioPayloadBytes).
    if (offset + 1 + frame.length >= RingProtocol.recordSize) break;
    record[offset] = frame.length;
    record.setRange(offset + 1, offset + 1 + frame.length, frame);
    offset += 1 + frame.length;
  }
  return record;
}

Uint8List _encodeReadBegin(int startSeq, int packetCount) {
  final bd = ByteData(13)
    ..setUint8(0, RingProtocol.notifyReadBegin)
    ..setUint64(1, startSeq, Endian.big)
    ..setUint32(9, packetCount, Endian.big);
  return bd.buffer.asUint8List();
}

Uint8List _encodeDone(int status, int nextSeq) {
  final bd = ByteData(10)
    ..setUint8(0, RingProtocol.notifyDone)
    ..setUint8(1, status)
    ..setUint64(2, nextSeq, Endian.big);
  return bd.buffer.asUint8List();
}

Uint8List _encodeDataChunk(List<int> payload) {
  return Uint8List.fromList([RingProtocol.notifyData, ...payload]);
}

/// Decodes frames from a flushed WAL binary file: [len:u32 LE][frame]...
List<List<int>> _decodeWalFile(File file) {
  final bytes = file.readAsBytesSync();
  final bd = ByteData.sublistView(bytes);
  final frames = <List<int>>[];
  int offset = 0;
  while (offset + 4 <= bytes.length) {
    final len = bd.getUint32(offset, Endian.little);
    offset += 4;
    expect(offset + len <= bytes.length, isTrue);
    frames.add(bytes.sublist(offset, offset + len));
    offset += len;
  }
  expect(offset, bytes.length);
  return frames;
}

typedef _BatchDriver = Future<void> Function(
  int batchIndex,
  int startSeq,
  int? packetCount,
  StreamController<List<int>> controller,
);

/// Stateful fake ring-buffer device connection simulating fw 3.0.20+ BLE ring
/// storage protocol, including unaligned NOTIFY_DATA fragmentation, READ_BEGIN,
/// DONE, ADVANCE persistence, and injectable per-batch faults.
class _FakeRingConnection implements DeviceConnection {
  _FakeRingConnection({
    required this.readSeq,
    required this.recordsBySeq,
    this.bleChunkSize = 180,
    this.batchDriver,
    this.advanceHandler,
    this.onEvent,
    this.firmwareAutoAdvance = false,
  }) : writeSeq = readSeq + recordsBySeq.length;

  int readSeq;
  final int writeSeq;
  final Map<int, Uint8List> recordsBySeq;
  final int bleChunkSize;
  final _BatchDriver? batchDriver;
  final Future<bool> Function(int newReadSeq, int advanceCall)? advanceHandler;
  final void Function(String event)? onEvent;

  /// Models firmware storage.c (27492ba70f): the device moves its own read
  /// position to the last BLE-sent record every 2s while streaming and on
  /// disconnect, and then rejects any re-read of that range with
  /// SEQ_OUT_OF_RANGE (ACK status 10). Tests call [autoAdvanceToSent] where the
  /// real device's 2s tick / disconnect handler would run.
  final bool firmwareAutoAdvance;
  int sentSeq = 0;
  int outOfRangeRejects = 0;

  final List<_ReadCall> readCalls = [];
  final List<int> advanceCalls = [];
  int stopCalls = 0;

  StreamController<List<int>>? _activeController;

  @override
  Future<RingInfo?> getRingInfo() async {
    return RingInfo(
      readSeq: readSeq,
      writeSeq: writeSeq,
      capacityPackets: 100000,
      droppedPackets: 0,
      packetSize: RingProtocol.recordSize,
    );
  }

  @override
  Future<RingStatus?> getRingStatus() async {
    final unread = writeSeq - readSeq;
    return RingStatus(
      usedBytes: unread * RingProtocol.recordSize,
      unreadPackets: unread,
      freeBytes: (100000 - unread) * RingProtocol.recordSize,
      rtcValid: 1,
    );
  }

  @override
  Future<StreamSubscription?> getBleStorageBytesListener({
    required void Function(List<int>) onStorageBytesReceived,
  }) async {
    await _activeController?.close();
    final controller = StreamController<List<int>>();
    _activeController = controller;
    return controller.stream.listen(onStorageBytesReceived);
  }

  @override
  Future<bool> readRingFromSeq(int startSeq, {int? packetCount}) async {
    final batchIndex = readCalls.length + 1;
    readCalls.add(_ReadCall(startSeq, packetCount));
    onEvent?.call('read:$startSeq:${packetCount ?? "all"}');

    final controller = _activeController!;
    if (firmwareAutoAdvance && startSeq < readSeq) {
      outOfRangeRejects++;
      unawaited(Future<void>.delayed(Duration.zero).then((_) {
        if (!controller.isClosed) controller.add(Uint8List.fromList([RingProtocol.notifyAck, 10]));
      }));
      return true;
    }
    final driver = batchDriver;
    if (driver != null) {
      unawaited(driver(batchIndex, startSeq, packetCount, controller));
      return true;
    }

    unawaited(_streamDefaultBatch(startSeq, packetCount, controller));
    return true;
  }

  Future<void> _streamDefaultBatch(int startSeq, int? packetCount, StreamController<List<int>> controller) async {
    await Future<void>.delayed(Duration.zero);
    if (controller.isClosed) return;

    final available = writeSeq - startSeq;
    final count = (packetCount == null || packetCount <= 0 || packetCount > available) ? available : packetCount;

    controller.add(_encodeReadBegin(startSeq, count));

    final allBytes = BytesBuilder(copy: false);
    for (int i = 0; i < count; i++) {
      allBytes.add(recordsBySeq[startSeq + i]!);
    }
    final raw = allBytes.takeBytes();
    for (int offset = 0; offset < raw.length; offset += bleChunkSize) {
      if (controller.isClosed) return;
      final end = (offset + bleChunkSize < raw.length) ? offset + bleChunkSize : raw.length;
      controller.add(_encodeDataChunk(raw.sublist(offset, end)));
      await Future<void>.delayed(Duration.zero);
    }

    sentSeq = startSeq + count;
    if (!controller.isClosed) {
      controller.add(_encodeDone(0, startSeq + count));
    }
  }

  /// Streams READ_BEGIN plus the first [sendRecords] records of a batch (no
  /// DONE), as if the link dropped / stalled / was cancelled afterwards.
  Future<void> streamPartial(int startSeq, int packetCount, int sendRecords, StreamController<List<int>> c) async {
    await Future<void>.delayed(Duration.zero);
    c.add(_encodeReadBegin(startSeq, packetCount));
    final raw = BytesBuilder(copy: false);
    for (int i = 0; i < sendRecords; i++) {
      raw.add(recordsBySeq[startSeq + i]!);
    }
    final bytes = raw.takeBytes();
    for (int o = 0; o < bytes.length; o += bleChunkSize) {
      final end = (o + bleChunkSize < bytes.length) ? o + bleChunkSize : bytes.length;
      c.add(_encodeDataChunk(bytes.sublist(o, end)));
      await Future<void>.delayed(Duration.zero);
    }
    sentSeq = startSeq + sendRecords;
  }

  /// The firmware's own read-position advance (2s tick or disconnect).
  void autoAdvanceToSent() {
    if (firmwareAutoAdvance && sentSeq > readSeq) readSeq = sentSeq;
  }

  @override
  Future<bool> advanceRing(int newReadSeq) async {
    final callNum = advanceCalls.length + 1;
    advanceCalls.add(newReadSeq);
    onEvent?.call('advance:$newReadSeq');
    final handler = advanceHandler;
    if (handler != null) {
      final ok = await handler(newReadSeq, callNum);
      if (ok && newReadSeq >= readSeq && newReadSeq <= writeSeq) {
        readSeq = newReadSeq;
      }
      return ok;
    }
    if (newReadSeq < readSeq || newReadSeq > writeSeq) {
      return false;
    }
    readSeq = newReadSeq;
    return true;
  }

  @override
  Future<bool> stopStorageSync() async {
    stopCalls++;
    autoAdvanceToSent();
    onEvent?.call('stop');
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// LocalWalSync fake whose session generation can change mid-sync, mirroring
/// LocalWalSyncImpl.addExternalWal: a stale admittedGeneration is dropped
/// silently (no throw), exactly like a logout / account switch.
class _GenerationLocalSync implements LocalWalSync {
  _GenerationLocalSync({this.generation = 7});

  int generation;

  final List<Wal> wals = [];
  int addCalls = 0;
  int staleDrops = 0;

  @override
  int get sessionGeneration => generation;

  @override
  Future<void> addExternalWal(Wal wal, {required int admittedGeneration}) async {
    addCalls++;
    if (admittedGeneration != generation) {
      staleDrops++;
      return;
    }
    if (wals.any((existing) => existing.id == wal.id)) return;
    wals.add(wal);
  }

  @override
  Future<List<Wal>> getAllWals() async => List<Wal>.from(wals);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Ring connection whose readRingFromSeq throws (e.g. a GATT write error) for
/// the first [throwCount] calls, then behaves like the default fake.
class _ThrowingReadConnection extends _FakeRingConnection {
  _ThrowingReadConnection({
    required super.readSeq,
    required super.recordsBySeq,
    required this.throwCount,
  });

  int throwCount;
  int thrownCalls = 0;
  StreamController<List<int>>? controllerAtThrow;

  @override
  Future<bool> readRingFromSeq(int startSeq, {int? packetCount}) async {
    if (throwCount > 0) {
      throwCount--;
      thrownCalls++;
      readCalls.add(_ReadCall(startSeq, packetCount));
      controllerAtThrow = _activeController;
      throw Exception('Simulated GATT write failure');
    }
    return super.readRingFromSeq(startSeq, packetCount: packetCount);
  }
}

final _device = BtDevice(id: 'omi-ring-1', name: 'Omi', type: DeviceType.omi, rssi: -45);

Map<int, Uint8List> _makeRecords({
  required int startSeq,
  required int count,
  required int framesPerRecord,
  int frameLength = 20,
  int timestampStep = 1,
}) {
  const baseTimestamp = 1700000000;
  final map = <int, Uint8List>{};
  for (int i = 0; i < count; i++) {
    final seq = startSeq + i;
    final frames = List<List<int>>.generate(framesPerRecord, (f) {
      // Tag each frame with (seq, f) so tests can verify exact frame content.
      final frame = List<int>.filled(frameLength, (seq + f) & 0xFF);
      frame[0] = (seq >> 8) & 0xFF;
      frame[1] = seq & 0xFF;
      frame[2] = f & 0xFF;
      return frame;
    });
    map[seq] = _buildRingRecord(timestamp: baseTimestamp + i * timestampStep, frames: frames);
  }
  return map;
}

Wal _makeRingWal({required int unreadPackets}) {
  const fps = 100;
  const framesPerRecord = 5;
  final totalFrames = unreadPackets * framesPerRecord;
  return Wal(
    timerStart: 1700000000,
    codec: BleAudioCodec.opus,
    seconds: totalFrames ~/ fps,
    status: WalStatus.miss,
    storage: WalStorage.sdcard,
    storageOffset: 0,
    storageTotalBytes: unreadPackets * RingProtocol.recordSize,
    fileNum: -1,
    device: _device.id,
    deviceModel: 'Omi',
    totalFrames: totalFrames,
    syncedFrameOffset: 0,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SharedPreferencesUtil.init();
    tempDir = await Directory.systemTemp.createTemp('ring_storage_sync_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async {
        if (methodCall.method == 'getApplicationDocumentsDirectory') {
          return tempDir.path;
        }
        return null;
      },
    );
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('RingStorageSyncImpl chunked packetCount sync', () {
    test('default batchPacketCount aligns with firmware chunking and WAL chunk size', () {
      expect(RingStorageSyncImpl.defaultBatchPacketCount, 3600);
      expect(RingStorageSyncImpl.defaultBatchPacketCount % 36, 0);
      // 3600 * 444B = 1,598,400B (~1.52 MiB, ~80s at 20 KB/s, ~32s at 50 KB/s).
      expect(RingStorageSyncImpl.defaultBatchPacketCount * RingProtocol.recordSize, 1598400);
    });

    test('splits unread ring into packetCount batches and advances after persisting each batch', () async {
      const startSeq = 100;
      const totalRecords = 25;
      const batchSize = 10;
      final events = <String>[];
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);

      final local = _FakeLocalSync(
        tempDirPath: tempDir.path,
        onAdd: (wal, callNum) => events.add('register:$callNum:${wal.totalFrames}'),
      );
      final connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        bleChunkSize: 137, // unaligned BLE MTU chunking
        onEvent: events.add,
      );
      final progress = _RecordingProgressListener();
      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: batchSize)
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll(progress: progress);

      // 25 records split into 10 + 10 + 5.
      expect(connection.readCalls.map((c) => [c.startSeq, c.packetCount]).toList(), [
        [100, 10],
        [110, 10],
        [120, 5],
      ]);
      expect(connection.advanceCalls, [110, 120, 125]);
      expect(connection.readSeq, 125);
      expect(wal.status, WalStatus.synced);

      // Exact safety order: every batch is registered on disk BEFORE advanceRing.
      expect(events, [
        'read:100:10',
        'register:1:50',
        'advance:110',
        'read:110:10',
        'register:2:50',
        'advance:120',
        'read:120:5',
        'register:3:25',
        'advance:125',
      ]);

      // All 125 frames preserved identically on disk with distinct WAL IDs.
      expect(local.wals, hasLength(3));
      expect(local.wals.map((w) => w.id).toSet(), hasLength(3));
      final decodedFrames = <List<int>>[];
      for (final savedWal in local.wals) {
        decodedFrames.addAll(_decodeWalFile(File('${tempDir.path}/${savedWal.filePath}')));
      }
      expect(decodedFrames, hasLength(totalRecords * 5));
      for (int i = 0; i < totalRecords; i++) {
        final seq = startSeq + i;
        for (int f = 0; f < 5; f++) {
          final frame = decodedFrames[i * 5 + f];
          expect(frame[0], (seq >> 8) & 0xFF);
          expect(frame[1], seq & 0xFF);
          expect(frame[2], f);
        }
      }

      // Progress increases monotonically across batches without resetting to 0%.
      final downloadEvents = progress.events.where((e) => e.phase == SyncPhase.downloadingFromDevice);
      final downloadPercentages = downloadEvents.map((e) => e.percentage).toList();
      expect(downloadPercentages, isNotEmpty);
      expect(downloadPercentages.last, 1.0);
      for (int i = 1; i < downloadPercentages.length; i++) {
        expect(downloadPercentages[i], greaterThanOrEqualTo(downloadPercentages[i - 1]));
      }
    });

    test('timeout on batch 2 preserves batch 1 advance and next sync resumes from batch 2', () async {
      const startSeq = 500;
      const totalRecords = 20;
      const batchSize = 10;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);
      bool failBatchTwo = true;

      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      late _FakeRingConnection connection;
      connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        batchDriver: (batchIndex, seq, packetCount, controller) async {
          if (failBatchTwo && seq == 510) {
            // Simulate silent BLE stall on batch 2 (triggers firstDataTimeout).
            return;
          }
          await connection._streamDefaultBatch(seq, packetCount, controller);
        },
      );

      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(
        _RecordingListener(),
        batchPacketCount: batchSize,
        firstDataTimeout: const Duration(milliseconds: 80),
        batchTimeout: const Duration(seconds: 2),
      );
      sync
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll();

      // Batch 1 succeeded & advanced to 510; batch 2 timed out without advancing.
      expect(connection.advanceCalls, [510]);
      expect(connection.readSeq, 510);
      expect(connection.stopCalls, greaterThanOrEqualTo(1));
      expect(local.wals, hasLength(1));
      expect(wal.status, WalStatus.miss);

      // Next sync session resumes directly from seq 510 (no re-read of 500..509).
      failBatchTwo = false;
      await sync.syncAll();

      expect(connection.readCalls.last.startSeq, 510);
      expect(connection.readCalls.last.packetCount, 10);
      expect(connection.advanceCalls, [510, 520]);
      expect(connection.readSeq, 520);
      expect(local.wals, hasLength(2));
      expect(wal.status, WalStatus.synced);
    });

    test('regression: overall budget expiry mid-backlog keeps prior batch advances instead of zero progress', () async {
      const startSeq = 0;
      const totalRecords = 30;
      const batchSize = 10;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);

      DateTime fakeClock = DateTime.utc(2026, 1, 1, 12, 0, 0);
      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      late _FakeRingConnection connection;
      connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        batchDriver: (batchIndex, seq, packetCount, controller) async {
          await connection._streamDefaultBatch(seq, packetCount, controller);
          // Simulate each batch consuming 20 minutes on a multi-GB slow BLE backlog.
          // With a 30-minute overall budget, batch 1 completes & advances, then
          // batch 2 starts with 10m left and advances past 40m -> budget exhausted
          // before batch 3, proving forward progress instead of 0-byte loop.
          fakeClock = fakeClock.add(const Duration(minutes: 20));
        },
      );

      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(
        _RecordingListener(),
        batchPacketCount: batchSize,
        overallTimeout: const Duration(minutes: 30),
        now: () => fakeClock,
      );
      sync
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll();

      // Batches 1 and 2 committed and advanced (20 of 30 records freed on device).
      expect(connection.advanceCalls, [10, 20]);
      expect(connection.readSeq, 20);
      expect(local.wals, hasLength(2));
      expect(wal.status, WalStatus.miss);

      // Next sync picks up at seq 20 and drains the final 10 records.
      await sync.syncAll();
      expect(connection.advanceCalls, [10, 20, 30]);
      expect(connection.readSeq, 30);
      expect(local.wals, hasLength(3));
      expect(wal.status, WalStatus.synced);
    });

    test('cancelSync mid-batch 2 unblocks immediately, keeps batch 1 advance, and skips batch 2 advance', () async {
      const startSeq = 200;
      const totalRecords = 20;
      const batchSize = 10;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);

      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      late RingStorageSyncImpl sync;
      late _FakeRingConnection connection;
      connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        batchDriver: (batchIndex, seq, packetCount, controller) async {
          if (batchIndex == 1) {
            await connection._streamDefaultBatch(seq, packetCount, controller);
            return;
          }
          // Batch 2 sends READ_BEGIN and partial data, then user cancels.
          await Future<void>.delayed(Duration.zero);
          controller.add(_encodeReadBegin(seq, packetCount!));
          controller.add(_encodeDataChunk(records[seq]!));
          await Future<void>.delayed(Duration.zero);
          sync.cancelSync();
        },
      );

      final wal = _makeRingWal(unreadPackets: totalRecords);
      sync = RingStorageSyncImpl(
        _RecordingListener(),
        batchPacketCount: batchSize,
        batchTimeout: const Duration(minutes: 5),
      );
      sync
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      // Must return promptly on cancelSync() instead of hanging until batchTimeout.
      await sync.syncAll().timeout(const Duration(seconds: 2));

      expect(connection.advanceCalls, [210]);
      expect(connection.readSeq, 210);
      expect(connection.stopCalls, greaterThanOrEqualTo(1));
      // Batch 1 plus the one complete record batch 2 delivered before the interruption.
      expect(local.wals, hasLength(2));
      expect(wal.status, WalStatus.miss);
    });

    test('BLE disconnect or DONE error status on batch 2 keeps batch 1 advance and skips batch 2 advance', () async {
      const startSeq = 300;
      const totalRecords = 20;
      const batchSize = 10;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);

      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      late _FakeRingConnection connection;
      connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        batchDriver: (batchIndex, seq, packetCount, controller) async {
          if (batchIndex == 1) {
            await connection._streamDefaultBatch(seq, packetCount, controller);
            return;
          }
          // Batch 2 emits non-zero DONE status (firmware read error).
          await Future<void>.delayed(Duration.zero);
          controller.add(_encodeReadBegin(seq, packetCount!));
          controller.add(_encodeDataChunk(records[seq]!));
          controller.add(_encodeDone(9, seq + 1)); // STORAGE_NOT_READY
        },
      );

      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: batchSize)
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll();

      expect(connection.advanceCalls, [310]);
      expect(connection.readSeq, 310);
      // Batch 1 plus the one complete record batch 2 delivered before the interruption.
      expect(local.wals, hasLength(2));
      expect(wal.status, WalStatus.miss);
    });

    test('BLE stream disconnect mid-batch 2 keeps batch 1 advance and skips batch 2 advance', () async {
      const startSeq = 350;
      const totalRecords = 20;
      const batchSize = 10;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);

      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      late _FakeRingConnection connection;
      connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        batchDriver: (batchIndex, seq, packetCount, controller) async {
          if (batchIndex == 1) {
            await connection._streamDefaultBatch(seq, packetCount, controller);
            return;
          }
          // Batch 2 closes the BLE stream halfway without NOTIFY_DONE.
          await Future<void>.delayed(Duration.zero);
          controller.add(_encodeReadBegin(seq, packetCount!));
          controller.add(_encodeDataChunk(records[seq]!));
          await controller.close();
        },
      );

      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: batchSize)
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll();

      expect(connection.advanceCalls, [360]);
      expect(connection.readSeq, 360);
      // Batch 1 plus the one complete record batch 2 delivered before the interruption.
      expect(local.wals, hasLength(2));
      expect(wal.status, WalStatus.miss);
    });

    test('mid-batch inactivity stall triggers inactivityTimeout without advancing stalled batch', () async {
      const startSeq = 380;
      const totalRecords = 20;
      const batchSize = 10;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);

      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      late _FakeRingConnection connection;
      connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        batchDriver: (batchIndex, seq, packetCount, controller) async {
          if (batchIndex == 1) {
            await connection._streamDefaultBatch(seq, packetCount, controller);
            return;
          }
          // Batch 2 starts streaming 1 record, then stalls indefinitely.
          await Future<void>.delayed(Duration.zero);
          controller.add(_encodeReadBegin(seq, packetCount!));
          controller.add(_encodeDataChunk(records[seq]!));
        },
      );

      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(
        _RecordingListener(),
        batchPacketCount: batchSize,
        firstDataTimeout: const Duration(seconds: 5),
        inactivityTimeout: const Duration(milliseconds: 80),
        batchTimeout: const Duration(seconds: 10),
      );
      sync
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll().timeout(const Duration(seconds: 2));

      expect(connection.advanceCalls, [390]);
      expect(connection.readSeq, 390);
      expect(connection.stopCalls, greaterThanOrEqualTo(1));
      // Batch 1 plus the one complete record batch 2 delivered before the interruption.
      expect(local.wals, hasLength(2));
      expect(wal.status, WalStatus.miss);
    });

    test('LocalWalSync registration failure on batch 2 does not advance batch 2', () async {
      const startSeq = 400;
      const totalRecords = 20;
      const batchSize = 10;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);

      final local = _FakeLocalSync(tempDirPath: tempDir.path, failOnCall: 2);
      final connection = _FakeRingConnection(readSeq: startSeq, recordsBySeq: records);
      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: batchSize)
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll();

      expect(connection.advanceCalls, [410]);
      expect(connection.readSeq, 410);
      expect(local.wals, hasLength(1));
      expect(wal.status, WalStatus.miss);
    });

    test('advanceRing failure stops sync and retry deduplicates already-registered WAL', () async {
      const startSeq = 600;
      const totalRecords = 20;
      const batchSize = 10;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);
      bool rejectFirstAdvance = true;

      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      final connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        advanceHandler: (newReadSeq, callNum) async {
          if (rejectFirstAdvance) {
            rejectFirstAdvance = false;
            return false;
          }
          return true;
        },
      );

      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: batchSize)
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      // First attempt: batch 1 registers WAL, advanceRing returns false -> stops before batch 2.
      await sync.syncAll();
      expect(connection.readCalls, hasLength(1));
      expect(connection.advanceCalls, [610]);
      expect(connection.readSeq, 600);
      expect(local.wals, hasLength(1));
      expect(wal.status, WalStatus.miss);

      // Second attempt: re-reads batch 1, LocalWalSync deduplicates by Wal.id, advances both batches.
      await sync.syncAll();
      // The re-received chunk is recognised by the app (getAllWals) before LocalWalSync is asked again.
      expect(local.duplicateSkips, 0);
      expect(local.addCalls, 2);
      expect(local.wals, hasLength(2));
      expect(connection.advanceCalls, [610, 610, 620]);
      expect(connection.readSeq, 620);
      expect(wal.status, WalStatus.synced);
    });

    test('absorbs sub-10s tail into preceding 180s chunk instead of emitting a tiny fragment WAL', () async {
      // 3,600 records * 5 frames = 18,000 frames (180s). Add 10 records (50 frames = 0.5s).
      const startSeq = 1000;
      const totalRecords = 3610;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5, frameLength: 10);

      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      final connection = _FakeRingConnection(readSeq: startSeq, recordsBySeq: records, bleChunkSize: 44400);
      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: totalRecords)
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll();

      // Tail of 50 frames (0.5s < 10s) is absorbed into the 180s chunk -> 1 WAL with all 18,050 frames.
      expect(local.wals, hasLength(1));
      expect(local.wals.first.totalFrames, totalRecords * 5);
      expect(connection.advanceCalls, [startSeq + totalRecords]);
      expect(wal.status, WalStatus.synced);
    });

    test('handles small single-batch data cleanly', () async {
      const startSeq = 42;
      const totalRecords = 4;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);

      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      final connection = _FakeRingConnection(readSeq: startSeq, recordsBySeq: records);
      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: 100)
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll();

      expect(connection.readCalls, hasLength(1));
      expect(connection.readCalls.first.startSeq, 42);
      expect(connection.readCalls.first.packetCount, 4);
      expect(connection.advanceCalls, [46]);
      expect(local.wals, hasLength(1));
      expect(local.wals.first.totalFrames, 20);
      expect(wal.status, WalStatus.synced);
    });

    test('handles empty ring (unread == 0) without calling read or advance', () async {
      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      final connection = _FakeRingConnection(readSeq: 77, recordsBySeq: {});
      final wal = _makeRingWal(unreadPackets: 10);
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: 10)
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll();

      expect(connection.readCalls, isEmpty);
      expect(connection.advanceCalls, isEmpty);
      expect(local.wals, isEmpty);
      expect(wal.status, WalStatus.synced);
    });

    test('refuses to persist or advance on missing records or trailing partial bytes', () async {
      const startSeq = 800;
      const totalRecords = 5;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);

      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      final connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        batchDriver: (batchIndex, seq, packetCount, controller) async {
          await Future<void>.delayed(Duration.zero);
          controller.add(_encodeReadBegin(seq, 5));
          // Send only 4 records + 100 trailing bytes, then falsely claim nextSeq = seq + 5.
          for (int i = 0; i < 4; i++) {
            controller.add(_encodeDataChunk(records[seq + i]!));
          }
          controller.add(_encodeDataChunk(records[seq + 4]!.sublist(0, 100)));
          controller.add(_encodeDone(0, seq + 5));
        },
      );
      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: 5)
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll();

      expect(connection.advanceCalls, isEmpty);
      // The 4 complete records are kept; the trailing 100 bytes are not a record.
      expect(local.wals, hasLength(1));
      expect(local.wals.single.totalFrames, 20);
      expect(wal.status, WalStatus.miss);
    });

    test('aborts promptly when firmware rejects CMD_RING_READ with non-zero NOTIFY_ACK', () async {
      const startSeq = 900;
      const totalRecords = 5;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);

      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      final connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        batchDriver: (batchIndex, seq, packetCount, controller) async {
          await Future<void>.delayed(Duration.zero);
          // SEQ_OUT_OF_RANGE (10)
          controller.add(Uint8List.fromList([RingProtocol.notifyAck, 10]));
        },
      );
      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(
        _RecordingListener(),
        batchPacketCount: 5,
        firstDataTimeout: const Duration(seconds: 10),
      );
      sync
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      // Must abort immediately on non-zero ACK rather than waiting 10s for firstDataTimeout.
      await sync.syncAll().timeout(const Duration(seconds: 2));

      expect(connection.advanceCalls, isEmpty);
      expect(local.wals, isEmpty);
      expect(wal.status, WalStatus.miss);
    });
  });

  group('RingStorageSyncImpl registration refusal and read exception (omi #19 P2-1 / P2-3)', () {
    test('P2-1: missing LocalWalSync refuses sync before any read or advance, then retry succeeds', () async {
      const startSeq = 1000;
      const totalRecords = 10;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);

      final connection = _FakeRingConnection(readSeq: startSeq, recordsBySeq: records);
      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: 5)
        ..setDevice(_device)
        ..testConnection = connection
        ..testWals = [wal];

      // No setLocalSync(): chunks could never be indexed/uploaded.
      await sync.syncAll();

      expect(connection.readCalls, isEmpty);
      expect(connection.advanceCalls, isEmpty);
      expect(connection.readSeq, startSeq);
      expect(wal.status, WalStatus.miss);
      expect(tempDir.listSync(), isEmpty, reason: 'no orphan WAL file may be written');

      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      sync.setLocalSync(local);
      await sync.syncAll();

      expect(connection.advanceCalls, [1005, 1010]);
      expect(connection.readSeq, 1010);
      expect(local.wals, hasLength(2));
      expect(wal.status, WalStatus.synced);
    });

    test('P2-1: session generation change rejects registration and skips advance for that batch', () async {
      const startSeq = 1100;
      const totalRecords = 20;
      const batchSize = 10;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);

      late _FakeRingConnection connection;
      final local = _GenerationLocalSync(generation: 7);
      connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        onEvent: (event) {
          // Logout / account switch while batch 2 is being read.
          if (event == 'read:1110:10' && local.generation == 7) {
            local.generation = 8;
          }
        },
      );
      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: batchSize)
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll();

      // Batch 1 registered under generation 7 and advanced; batch 2 was refused
      // and must NOT advance (its chunk is not in the WAL index).
      expect(connection.advanceCalls, [1110]);
      expect(connection.readSeq, 1110);
      expect(local.wals, hasLength(1));
      expect(local.staleDrops, 0, reason: 'stale registration is rejected before LocalWalSync drops it silently');
      expect(wal.status, WalStatus.miss);
      expect(sync.isSyncing, isFalse);

      // The next sync admits the new generation and resumes from seq 1110.
      await sync.syncAll();

      expect(connection.readCalls.last.startSeq, 1110);
      expect(connection.advanceCalls, [1110, 1120]);
      expect(connection.readSeq, 1120);
      expect(local.wals, hasLength(2));
      expect(wal.status, WalStatus.synced);
    });

    test('P2-3: readRingFromSeq exception cleans up timers, subscription and completer; retry succeeds', () async {
      const startSeq = 1200;
      const totalRecords = 10;
      const firstDataTimeout = Duration(milliseconds: 50);
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);

      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      final connection = _ThrowingReadConnection(readSeq: startSeq, recordsBySeq: records, throwCount: 1);
      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(
        _RecordingListener(),
        batchPacketCount: 5,
        firstDataTimeout: firstDataTimeout,
        inactivityTimeout: const Duration(milliseconds: 50),
      );
      sync
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll();

      expect(connection.thrownCalls, 1);
      expect(connection.advanceCalls, isEmpty);
      expect(wal.status, WalStatus.miss);
      expect(sync.isSyncing, isFalse);
      expect(sync.testHasActiveBatchCompleter, isFalse);
      expect(sync.testHasNotifyStream, isFalse);
      expect(connection.controllerAtThrow, isNotNull);
      expect(connection.controllerAtThrow!.hasListener, isFalse, reason: 'notify subscription must be cancelled');

      // Outlive firstDataTimeout: a leaked timer would completeError into a
      // completer nobody awaits and surface as an uncaught async error.
      await Future<void>.delayed(firstDataTimeout * 4);

      await sync.syncAll();

      expect(connection.readCalls.map((c) => [c.startSeq, c.packetCount]).toList(), [
        [1200, 5],
        [1200, 5],
        [1205, 5],
      ]);
      expect(connection.advanceCalls, [1205, 1210]);
      expect(connection.readSeq, 1210);
      expect(local.wals, hasLength(2));
      expect(wal.status, WalStatus.synced);
      expect(sync.testHasActiveBatchCompleter, isFalse);
      expect(sync.testHasNotifyStream, isFalse);
    });
  });

  group('RingStorageSyncImpl interrupted batch keeps received records (firmware auto-advance)', () {
    // Every frame carries (seq, frameIndex) in its first 3 bytes (see _makeRecords).
    List<String> frameTags(Iterable<Wal> wals) {
      final tags = <String>[];
      for (final w in wals) {
        for (final f in _decodeWalFile(File('${tempDir.path}/${w.filePath}'))) {
          tags.add('${(f[0] << 8) | f[1]}:${f[2]}');
        }
      }
      return tags;
    }

    List<String> expectedTags(int fromSeq, int toSeqExclusive) => [
          for (int seq = fromSeq; seq < toSeqExclusive; seq++)
            for (int f = 0; f < 5; f++) '$seq:$f',
        ];

    // Batch 1 completes normally (advance 1 -> 210). Batch 2 delivers 6 complete
    // records, the device auto-advances to its sent position, then the link ends
    // in the given way. The 6 records are readable from nowhere but the phone.
    Future<void> runInterrupted(String mode) async {
      const startSeq = 200;
      const totalRecords = 20;
      const batchSize = 10;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);
      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      late RingStorageSyncImpl sync;
      late _FakeRingConnection connection;
      connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        firmwareAutoAdvance: true,
        batchDriver: (batchIndex, seq, packetCount, controller) async {
          if (batchIndex == 1) {
            await connection._streamDefaultBatch(seq, packetCount, controller);
            return;
          }
          if (batchIndex > 2) {
            await connection._streamDefaultBatch(seq, packetCount, controller);
            return;
          }
          await connection.streamPartial(seq, packetCount!, 6, controller);
          connection.autoAdvanceToSent(); // firmware 2s tick / disconnect handler
          if (mode == 'disconnect') {
            await controller.close();
          } else if (mode == 'cancel') {
            sync.cancelSync();
          } // 'timeout': stay silent until the inactivity timer fires
        },
      );
      final wal = _makeRingWal(unreadPackets: totalRecords);
      sync = RingStorageSyncImpl(
        _RecordingListener(),
        batchPacketCount: batchSize,
        inactivityTimeout: const Duration(milliseconds: 80),
        batchTimeout: const Duration(seconds: 10),
      );
      sync
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll().timeout(const Duration(seconds: 3));

      // Safety invariant of #19 is unchanged: the interrupted batch is not advanced by the app.
      expect(connection.advanceCalls, [210]);
      // The firmware moved itself past the 6 received records, so they cannot be re-read.
      expect(connection.readSeq, 216);
      expect(wal.status, WalStatus.miss);
      expect(sync.isSyncing, isFalse);
      expect(sync.testHasActiveBatchCompleter, isFalse);
      expect(sync.testHasNotifyStream, isFalse);

      // Data-loss check: the 6 received records must be saved and registered now.
      expect(frameTags(local.wals), expectedTags(200, 216),
          reason: 'records 210..215 were received, never re-readable');

      // Next session resumes from the firmware position and ends up with every record exactly once.
      await sync.syncAll();
      expect(connection.outOfRangeRejects, 0);
      expect(connection.readCalls.last.startSeq, 216);
      expect(wal.status, WalStatus.synced);
      expect(frameTags(local.wals), expectedTags(200, 220));
    }

    test('mid-batch disconnect: received complete records are saved and registered, not advanced', () async {
      await runInterrupted('disconnect');
    });

    test('mid-batch inactivity timeout: received complete records are saved and registered, not advanced', () async {
      await runInterrupted('timeout');
    });

    test('mid-batch cancel: received complete records are saved and registered, not advanced', () async {
      await runInterrupted('cancel');
    });

    test('firmware fake rejects re-read of the auto-advanced range with SEQ_OUT_OF_RANGE', () async {
      final records = _makeRecords(startSeq: 0, count: 10, framesPerRecord: 5);
      final connection = _FakeRingConnection(readSeq: 0, recordsBySeq: records, firmwareAutoAdvance: true);
      final acks = <List<int>>[];
      await connection.getBleStorageBytesListener(onStorageBytesReceived: acks.add);
      connection.sentSeq = 4;
      connection.autoAdvanceToSent();
      expect(connection.readSeq, 4);
      await connection.readRingFromSeq(0, packetCount: 10);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(connection.outOfRangeRejects, 1);
      expect(acks, [
        [RingProtocol.notifyAck, 10],
      ]);
    });

    test('non-auto-advance device: re-received range replaces nothing, drops nothing, duplicates nothing', () async {
      const startSeq = 200;
      const totalRecords = 20;
      const batchSize = 10;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);
      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      late _FakeRingConnection connection;
      bool interrupt = true;
      connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        batchDriver: (batchIndex, seq, packetCount, controller) async {
          if (interrupt && seq == 210) {
            await connection.streamPartial(seq, packetCount!, 6, controller);
            await controller.close();
            return;
          }
          await connection._streamDefaultBatch(seq, packetCount, controller);
        },
      );
      final wal = _makeRingWal(unreadPackets: totalRecords);
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: batchSize)
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll();
      expect(connection.advanceCalls, [210]);
      expect(connection.readSeq, 210, reason: 'device does not auto-advance, so the range is re-sent');
      expect(frameTags(local.wals), expectedTags(200, 216));
      final shortWal = local.wals.last;
      final shortFile = File('${tempDir.path}/${shortWal.filePath}');
      final shortBytes = shortFile.readAsBytesSync();

      interrupt = false;
      await sync.syncAll();

      expect(connection.readCalls.last.startSeq, 210);
      expect(connection.advanceCalls, [210, 220]);
      expect(wal.status, WalStatus.synced);
      // Same first-record timestamp => same WAL id as the short WAL. The short
      // WAL's file/index entry is kept intact and only the new tail is added.
      expect(local.wals.where((w) => w.id == shortWal.id), hasLength(1));
      expect(shortFile.readAsBytesSync(), shortBytes, reason: 'short WAL file must not be overwritten');
      expect(frameTags(local.wals), expectedTags(200, 220), reason: 'no loss, no duplicate frames');
      expect(local.duplicateSkips, 0);
    });

    test('identical short re-receive after a second interruption adds nothing', () async {
      const startSeq = 200;
      const totalRecords = 20;
      final records = _makeRecords(startSeq: startSeq, count: totalRecords, framesPerRecord: 5);
      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      late _FakeRingConnection connection;
      connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        batchDriver: (batchIndex, seq, packetCount, controller) async {
          if (seq == 210) {
            await connection.streamPartial(seq, packetCount!, 6, controller);
            await controller.close();
            return;
          }
          await connection._streamDefaultBatch(seq, packetCount, controller);
        },
      );
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: 10)
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [_makeRingWal(unreadPackets: totalRecords)];

      await sync.syncAll();
      final afterFirst = local.wals.length;
      await sync.syncAll();
      expect(local.wals.length, afterFirst);
      expect(frameTags(local.wals), expectedTags(200, 216));
    });

    test('#20 safety: partial save refused by a session change is not indexed and does not advance', () async {
      const startSeq = 200;
      final records = _makeRecords(startSeq: startSeq, count: 20, framesPerRecord: 5);
      late _FakeRingConnection connection;
      final local = _GenerationLocalSync(generation: 7);
      connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        batchDriver: (batchIndex, seq, packetCount, controller) async {
          if (seq == 210) {
            await connection.streamPartial(seq, packetCount!, 6, controller);
            local.generation = 8; // logout while the link drops
            await controller.close();
            return;
          }
          await connection._streamDefaultBatch(seq, packetCount, controller);
        },
      );
      final wal = _makeRingWal(unreadPackets: 20);
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: 10)
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll();

      expect(connection.advanceCalls, [210]);
      expect(local.wals, hasLength(1), reason: 'refused partial chunk must not enter the index');
      expect(local.staleDrops, 0);
      expect(wal.status, WalStatus.miss);
      expect(sync.isSyncing, isFalse);
      expect(sync.testHasActiveBatchCompleter, isFalse);
      expect(sync.testHasNotifyStream, isFalse);
    });
  });

  group('RingStorageSyncImpl sub-second interruption keeps new audio of the same second (omi #23 review)', () {
    // All records share one second-resolution timestamp (5 frames = 50ms each at 100fps),
    // so every WAL of this ring starts at the same timerStart => the same WAL id.
    List<String> tagsOf(Iterable<Wal> wals) => [
          for (final w in wals)
            for (final f in _decodeWalFile(File('${tempDir.path}/${w.filePath}'))) '${(f[0] << 8) | f[1]}:${f[2]}',
        ];
    List<String> expected(int from, int toExclusive) => [
          for (int seq = from; seq < toExclusive; seq++)
            for (int f = 0; f < 5; f++) '$seq:$f',
        ];
    List<String> sorted(List<String> tags) => List<String>.of(tags)..sort();

    Future<void> run({required bool autoAdvance, required int firstSendRecords}) async {
      const startSeq = 200;
      const total = 20;
      final records = _makeRecords(startSeq: startSeq, count: total, framesPerRecord: 5, timestampStep: 0);
      final local = _FakeLocalSync(tempDirPath: tempDir.path);
      late _FakeRingConnection connection;
      bool interrupt = true;
      connection = _FakeRingConnection(
        readSeq: startSeq,
        recordsBySeq: records,
        firmwareAutoAdvance: autoAdvance,
        batchDriver: (batchIndex, seq, packetCount, controller) async {
          if (interrupt) {
            interrupt = false;
            await connection.streamPartial(seq, packetCount!, firstSendRecords, controller);
            connection.autoAdvanceToSent();
            await controller.close();
            return;
          }
          await connection._streamDefaultBatch(seq, packetCount, controller);
        },
      );
      final wal = _makeRingWal(unreadPackets: total);
      final sync = RingStorageSyncImpl(_RecordingListener(), batchPacketCount: 10)
        ..setDevice(_device)
        ..setLocalSync(local)
        ..testConnection = connection
        ..testWals = [wal];

      await sync.syncAll();
      expect(connection.advanceCalls, isEmpty);
      expect(tagsOf(local.wals), expected(startSeq, startSeq + firstSendRecords));
      final firstSessionFiles = {
        for (final w in local.wals) w.id: File('${tempDir.path}/${w.filePath}').readAsBytesSync(),
      };

      await sync.syncAll();
      expect(connection.outOfRangeRejects, 0);
      expect(wal.status, WalStatus.synced);
      // Every frame exactly once: no frame of the continuation dropped, none duplicated.
      expect(sorted(tagsOf(local.wals)), sorted(expected(startSeq, startSeq + total)));
      // Files registered by the interrupted session are never overwritten.
      for (final e in firstSessionFiles.entries) {
        final w = local.wals.firstWhere((w) => w.id == e.key);
        expect(File('${tempDir.path}/${w.filePath}').readAsBytesSync(), e.value);
      }
      expect(local.duplicateSkips, 0);
    }

    test('auto-advance: 1 record (<1s) received, continuation of the same second keeps its head', () async {
      await run(autoAdvance: true, firstSendRecords: 1);
    });

    test('auto-advance: 9 records (<1s) received, continuation of the same second keeps its head', () async {
      await run(autoAdvance: true, firstSendRecords: 9);
    });

    test('no auto-advance: same sub-second range is re-sent and only the new tail is added', () async {
      await run(autoAdvance: false, firstSendRecords: 1);
    });
  });
}
