import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:omi/backend/http/api/conversations.dart';
import 'package:omi/backend/preferences.dart';
import 'package:omi/backend/schema/bt_device/bt_device.dart';
import 'package:omi/backend/schema/conversation.dart';
import 'package:omi/services/brainbase_ingest/brainbase_offline_sync.dart';
import 'package:omi/services/wals/local_wal_sync.dart';
import 'package:omi/services/wals/sync_rate_limiter.dart';
import 'package:omi/services/wals/sync_upload_gate.dart';
import 'package:omi/services/wals/wal.dart';
import 'package:omi/services/wals/wal_interfaces.dart';
import 'package:omi/utils/wal_file_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _UnavailableCloudflare implements BrainbaseOfflineSync {
  _UnavailableCloudflare(this.httpStatus);
  final int httpStatus;

  @override
  Future<BrainbaseOfflineStatus> fetchStatus(String sessionId) async => throw HttpException('HTTP $httpStatus');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Listener implements IWalSyncListener {
  @override
  void onWalUpdated() {}
  @override
  void onWalSynced(Wal wal, {ServerConversation? conversation}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SharedPreferencesUtil.init();
    directory = await Directory.systemTemp.createTemp('cloudflare_wal_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (call) async => call.method == 'getApplicationDocumentsDirectory' ? directory.path : null,
    );
    await WalFileManager.init();
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    await directory.delete(recursive: true);
  });

  test('restart with 3750 indexed frames cannot write a zero-byte file or truncate surviving audio', () async {
    final originals = [
      for (final t in [1700000000, 1700000060])
        Wal(timerStart: t, codec: BleAudioCodec.pcm16, seconds: 60, totalFrames: 3750, status: WalStatus.synced, data: [
          [1, 2]
        ]),
    ];
    final surviving = File('${directory.path}/${originals.last.getFileName()}');
    await surviving.writeAsBytes([2, 0, 0, 0, 1, 2]);
    final sync = LocalWalSyncImpl(_Listener())..testWals = originals.map((w) => Wal.fromJson(w.toJson())).toList();
    await sync.syncAll();
    expect(await File('${directory.path}/${originals.first.getFileName()}').exists(), isFalse);
    expect(await surviving.readAsBytes(), [2, 0, 0, 0, 1, 2]);
    expect((await WalFileManager.loadWals()).first.corruptionReason, 'missing buffered frames');
  });

  test('shifted batches recover legacy sessions, persist rejections and retry only finalize', () async {
    final wals = <Wal>[];
    final batches = <String, dynamic>{};
    final requests = <String>[];
    for (final count in [4, 3]) {
      final input = BytesBuilder()..add(utf8.encode('conversation:\n'));
      for (var i = 0; i < 5; i++) {
        final wal = Wal(
            timerStart: 1700000000 - wals.length * 60,
            codec: BleAudioCodec.pcm16,
            seconds: 60,
            storage: WalStorage.disk,
            status: WalStatus.miss);
        wal.filePath = wal.getFileName();
        final bytes = i < count ? [2, 0, 0, 0, 1, 2] : (i == count ? <int>[] : [1, 2]);
        await File('${directory.path}/${wal.filePath}').writeAsBytes(bytes);
        input.add(utf8.encode('file:${wal.filePath}:${bytes.length}\n'));
        input.add(bytes);
        wals.add(wal);
      }
      batches[sha256.convert(input.takeBytes()).toString()] = {
        'sessionId': 'old-$count',
        'completedSequences': List.generate(count, (i) => i),
      };
    }
    final extra = Wal(
        timerStart: 1700000060,
        codec: BleAudioCodec.pcm16,
        seconds: 60,
        storage: WalStorage.disk,
        status: WalStatus.miss);
    extra.filePath = extra.getFileName();
    await File('${directory.path}/${extra.filePath}').writeAsBytes([4, 0, 0, 0, 1]);
    wals.add(extra);
    await File('${directory.path}/journal.json').writeAsString(jsonEncode({'version': 1, 'batches': batches}));
    var offline = true;
    LocalWalSyncImpl restart(List<Wal> records) {
      final client = BrainbaseOfflineSync(
        baseUrl: 'https://ingest.test',
        token: 'fixture',
        journalDirectory: directory,
        client: MockClient((request) async {
          requests.add(request.url.path);
          if (request.method == 'GET') {
            final id = request.url.pathSegments.last;
            return http.Response(
                jsonEncode({
                  'session': {'id': id, 'status': 'open', 'chunk_count': int.parse(id.split('-').last)}
                }),
                200);
          }
          return offline ? http.Response('', 503) : http.Response('{"queued":true}', 200);
        }),
      );
      return LocalWalSyncImpl(_Listener(),
          uploadGate: SyncUploadGate(
            limiter: SyncRateLimiter.instance,
            uploader: uploadLocalFilesV2,
            fairUseStatusLoader: () async => null,
            brainbaseClient: client,
          ))
        ..testWals = records;
    }

    await restart(wals).syncAll();
    final restored = await WalFileManager.loadWals();
    final rejected = restored.where((w) => w.status == WalStatus.corrupted);
    expect(rejected.map((w) => w.corruptionReason),
        ['empty audio WAL', 'empty audio WAL', 'truncated WAL frame header', 'invalid WAL frame length']);
    for (final wal in rejected) {
      expect(isAutoUploadEligible(wal), isFalse);
      expect(await File('${directory.path}/${wal.filePath}').exists(), isTrue);
    }
    offline = false;
    final sync = restart(restored);
    await sync.syncAll();
    expect(await sync.syncAll(), isNull);
    expect(requests, [
      for (var i = 0; i < 2; i++)
        for (final count in [4, 3]) ...[
          '/v1/transcript-sessions/old-$count',
          '/v1/upload-sessions/old-$count/finalize'
        ],
    ]);
    for (final count in [4, 3]) {
      expect(restored.where((w) => w.status == WalStatus.uploaded && w.jobId == 'cloudflare:old-$count'),
          hasLength(count));
    }
  });

  for (final code in [401, 403, 404, 429, 500]) {
    test('Cloudflare $code retains uploaded WAL, job and original audio', () async {
      final file = File('${directory.path}/audio_omi_opus_16000_1_fs160_1700000000.bin');
      await file.writeAsBytes([1, 2, 3, 4]);
      final wal = Wal(
        timerStart: 1700000000,
        codec: BleAudioCodec.opus,
        seconds: 31,
        status: WalStatus.uploaded,
        storage: WalStorage.disk,
        device: 'omi',
        filePath: file.path,
      )..jobId = 'cloudflare:existing-session';
      final sync = LocalWalSyncImpl(
        _Listener(),
        jobStatusFetcher: (id) => fetchSyncJobStatus(id, brainbaseClient: _UnavailableCloudflare(code)),
      )..testWals = [wal];

      await sync.reconcileUploadedWals();

      expect(wal.status, WalStatus.uploaded);
      expect(wal.jobId, 'cloudflare:existing-session');
      expect(wal.retryCount, 0);
      expect(await file.readAsBytes(), [1, 2, 3, 4]);
    });
  }

  test('all retained members become synced after canonical transcription acknowledgement', () async {
    final wals = List.generate(
        5,
        (index) => Wal(
              timerStart: 1700000000 + index * 60,
              codec: BleAudioCodec.opus,
              seconds: 60,
              status: WalStatus.uploaded,
              storage: WalStorage.disk,
              device: 'omi',
            )..jobId = 'cloudflare:existing-session');
    final sync = LocalWalSyncImpl(
      _Listener(),
      jobStatusFetcher: (id) async => mapBrainbaseSyncJobStatus(
        id,
        sessionId: 'existing-session',
        status: 'transcribed',
        chunkCount: 5,
      ),
    )..testWals = wals;

    await sync.reconcileUploadedWals();

    expect(wals.map((wal) => wal.status), everyElement(WalStatus.synced));
    expect(wals.map((wal) => wal.jobId), everyElement(isNull));
  });
}
