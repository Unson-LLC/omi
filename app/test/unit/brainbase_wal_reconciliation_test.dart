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

  test('reconciles two failed 5-WAL uploaded sessions (56f957b6, 33284328) and recovers all 10 via new sessions',
      () async {
    final wals = <Wal>[];
    final batches = <String, dynamic>{};
    final sessionStatuses = <String, String>{
      '56f957b6': 'failed',
      '33284328': 'failed',
    };
    final sessionCreatedAt = <String, String>{
      '56f957b6': '2026-12-25T10:00:00.000Z',
      '33284328': '2026-12-25T11:00:00.000Z',
    };
    var nextNewSession = 0;
    final uploadedChunksBySession = <String, List<int>>{};
    final finalizedSessions = <String>[];
    final presignedSessions = <String>[];

    for (final oldId in ['56f957b6', '33284328']) {
      final input = BytesBuilder()..add(utf8.encode('conversation:\n'));
      for (var i = 0; i < 5; i++) {
        final wal = Wal(
          timerStart: 1700000000 - wals.length * 60,
          codec: BleAudioCodec.pcm16,
          seconds: 60,
          storage: WalStorage.disk,
          status: WalStatus.uploaded,
          jobId: 'cloudflare:$oldId',
        );
        wal.filePath = wal.getFileName();
        final bytes = [2, 0, 0, 0, 1, 2];
        await File('${directory.path}/${wal.filePath}').writeAsBytes(bytes);
        input.add(utf8.encode('file:${wal.filePath}:${bytes.length}\n'));
        input.add(bytes);
        wals.add(wal);
      }
      batches[sha256.convert(input.takeBytes()).toString()] = {
        'sessionId': oldId,
        'completedSequences': [0, 1, 2, 3, 4],
      };
    }
    await File('${directory.path}/journal.json').writeAsString(jsonEncode({'version': 1, 'batches': batches}));

    final now = DateTime.utc(2026, 12, 27, 15, 0);
    final client = BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'fixture',
      journalDirectory: directory,
      clock: () => now,
      client: MockClient((request) async {
        final path = request.url.path;
        if (request.method == 'GET' && path.startsWith('/v1/transcript-sessions/')) {
          final id = request.url.pathSegments.last;
          return http.Response(
            jsonEncode({
              'session': {
                'id': id,
                'status': sessionStatuses[id] ?? 'unknown',
                'created_at': sessionCreatedAt[id] ?? now.toIso8601String(),
                'chunk_count': uploadedChunksBySession[id]?.length ?? 0,
              },
              'chunks': const <dynamic>[],
            }),
            200,
            headers: {'content-type': 'application/json', 'date': HttpDate.format(now)},
          );
        }
        if (request.method == 'POST' && path == '/v1/upload-sessions') {
          nextNewSession++;
          final id = 'recovered-$nextNewSession';
          sessionStatuses[id] = 'open';
          sessionCreatedAt[id] = now.toIso8601String();
          return http.Response(jsonEncode({'sessionId': id, 'createdAt': now.toIso8601String()}), 201);
        }
        if (request.method == 'POST' && path.endsWith('/presign')) {
          final id = request.url.pathSegments[2];
          presignedSessions.add(id);
          if (sessionStatuses[id] != 'open') return http.Response('{"error":"session_closed"}', 409);
          return http.Response(jsonEncode({'putUrl': 'https://r2.test/$id', 'alreadyUploaded': false}), 200);
        }
        if (request.method == 'PUT') return http.Response('', 200);
        if (request.method == 'POST' && path.endsWith('/complete')) {
          final id = request.url.pathSegments[2];
          final seq = int.parse(request.url.pathSegments[4]);
          (uploadedChunksBySession[id] ??= <int>[]).add(seq);
          return http.Response(jsonEncode({'ok': true}), 200);
        }
        if (request.method == 'POST' && path.endsWith('/finalize')) {
          final id = request.url.pathSegments[2];
          finalizedSessions.add(id);
          sessionStatuses[id] = 'queued';
          return http.Response(jsonEncode({'ok': true, 'queued': true}), 200);
        }
        throw StateError('unexpected ${request.method} ${request.url}');
      }),
    );

    final sync = LocalWalSyncImpl(
      _Listener(),
      now: () => now,
      jobStatusFetcher: (id) => fetchSyncJobStatus(id, brainbaseClient: client),
      uploadGate: SyncUploadGate(
        limiter: SyncRateLimiter.instance,
        uploader: uploadLocalFilesV2,
        fairUseStatusLoader: () async => null,
        brainbaseClient: client,
      ),
    )..testWals = wals;

    // Pass 1: reconcile detects both failed sessions and reverts all 10 WALs to miss.
    await sync.reconcileUploadedWals();
    expect(wals.map((w) => w.status), everyElement(WalStatus.miss));
    expect(wals.map((w) => w.jobId), everyElement(isNull));
    expect(wals.map((w) => w.retryCount), everyElement(1));
    expect(wals.map((w) => w.syncFailureReason), everyElement(brainbaseFailedReason));

    // Pass 2: syncAll creates two brand-new sessions and uploads all 5 chunks each.
    await sync.syncAll();
    expect(nextNewSession, 2);
    expect(presignedSessions, isNot(contains('56f957b6')));
    expect(presignedSessions, isNot(contains('33284328')));
    expect(finalizedSessions, ['recovered-1', 'recovered-2']);
    expect(uploadedChunksBySession['recovered-1'], [0, 1, 2, 3, 4]);
    expect(uploadedChunksBySession['recovered-2'], [0, 1, 2, 3, 4]);
    expect(wals.map((w) => w.status), everyElement(WalStatus.uploaded));

    // While server is queued / transcribing, reconcile waits without reverting.
    sessionStatuses['recovered-1'] = 'transcribing';
    sessionStatuses['recovered-2'] = 'queued';
    await sync.reconcileUploadedWals();
    expect(wals.map((w) => w.status), everyElement(WalStatus.uploaded));

    // Once transcribed, all 10 WALs become synced and failure reason clears.
    sessionStatuses['recovered-1'] = 'transcribed';
    sessionStatuses['recovered-2'] = 'transcribed';
    await sync.reconcileUploadedWals();
    expect(wals.map((w) => w.status), everyElement(WalStatus.synced));
    expect(wals.map((w) => w.jobId), everyElement(isNull));
    expect(wals.map((w) => w.syncFailureReason), everyElement(isNull));
  });

  test('rotates two expiring open sessions (1209e024 4-WAL, 2fb4b789 3-WAL) without finalizing old sessions', () async {
    final wals = <Wal>[];
    final batches = <String, dynamic>{};
    final finalized = <String>[];
    final uploadedChunks = <String, List<int>>{};
    var createdCount = 0;

    final openGroups = [('1209e024', 4), ('2fb4b789', 3)];
    for (final (oldId, count) in openGroups) {
      final input = BytesBuilder()..add(utf8.encode('conversation:\n'));
      final groupWals = <Wal>[];
      for (var i = 0; i < count; i++) {
        final wal = Wal(
          timerStart: 1700000000 - wals.length * 60,
          codec: BleAudioCodec.pcm16,
          seconds: 60,
          storage: WalStorage.disk,
          status: WalStatus.miss,
        );
        wal.filePath = wal.getFileName();
        final bytes = [2, 0, 0, 0, 1, 2];
        await File('${directory.path}/${wal.filePath}').writeAsBytes(bytes);
        input.add(utf8.encode('file:${wal.filePath}:${bytes.length}\n'));
        input.add(bytes);
        wals.add(wal);
        groupWals.add(wal);
      }
      final hash = sha256.convert(input.takeBytes()).toString();
      for (final wal in groupWals) {
        wal.offlineBatchHash = hash;
      }
      batches[hash] = {
        'sessionId': oldId,
        'completedSequences': List.generate(count, (i) => i),
      };
    }
    await File('${directory.path}/journal.json').writeAsString(jsonEncode({'version': 1, 'batches': batches}));

    // Created 2026-12-26T13:34:00Z (22:34 JST); now is 2026-12-27T12:00:00Z (22h26m old -> inside 2h safety margin).
    final createdAt = DateTime.utc(2026, 12, 26, 13, 34, 0);
    final now = DateTime.utc(2026, 12, 27, 12, 0, 0);
    final client = BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'fixture',
      journalDirectory: directory,
      clock: () => now,
      client: MockClient((request) async {
        final path = request.url.path;
        if (request.method == 'GET' && path.startsWith('/v1/transcript-sessions/')) {
          final id = request.url.pathSegments.last;
          return http.Response(
            jsonEncode({
              'session': {'id': id, 'status': 'open', 'created_at': createdAt.toIso8601String()},
              'chunks': const <dynamic>[],
            }),
            200,
            headers: {'content-type': 'application/json', 'date': HttpDate.format(now)},
          );
        }
        if (request.method == 'POST' && path == '/v1/upload-sessions') {
          createdCount++;
          return http.Response(
            jsonEncode({'sessionId': 'rotated-$createdCount', 'createdAt': now.toIso8601String()}),
            201,
          );
        }
        if (request.method == 'POST' && path.endsWith('/presign')) {
          return http.Response(jsonEncode({'putUrl': 'https://r2.test/chunk', 'alreadyUploaded': false}), 200);
        }
        if (request.method == 'PUT') return http.Response('', 200);
        if (request.method == 'POST' && path.endsWith('/complete')) {
          final id = request.url.pathSegments[2];
          final seq = int.parse(request.url.pathSegments[4]);
          (uploadedChunks[id] ??= <int>[]).add(seq);
          return http.Response(jsonEncode({'ok': true}), 200);
        }
        if (request.method == 'POST' && path.endsWith('/finalize')) {
          finalized.add(request.url.pathSegments[2]);
          return http.Response(jsonEncode({'ok': true, 'queued': true}), 200);
        }
        throw StateError('unexpected ${request.method} ${request.url}');
      }),
    );

    final sync = LocalWalSyncImpl(
      _Listener(),
      now: () => now,
      uploadGate: SyncUploadGate(
        limiter: SyncRateLimiter.instance,
        uploader: uploadLocalFilesV2,
        fairUseStatusLoader: () async => null,
        brainbaseClient: client,
      ),
    )..testWals = wals;

    await sync.syncAll();

    expect(createdCount, 2);
    expect(finalized, ['rotated-1', 'rotated-2']);
    expect(finalized, isNot(contains('1209e024')));
    expect(finalized, isNot(contains('2fb4b789')));
    expect(uploadedChunks['rotated-1'], [0, 1, 2, 3]);
    expect(uploadedChunks['rotated-2'], [0, 1, 2]);
    expect(wals.where((w) => w.status == WalStatus.uploaded && w.jobId == 'cloudflare:rotated-1'), hasLength(4));
    expect(wals.where((w) => w.status == WalStatus.uploaded && w.jobId == 'cloudflare:rotated-2'), hasLength(3));
  });

  test('isolates WALs with sanitized reason after auto-resync limit without deleting audio files', () async {
    final wal = Wal(
      timerStart: 1700000000,
      codec: BleAudioCodec.pcm16,
      seconds: 60,
      storage: WalStorage.disk,
      status: WalStatus.miss,
    );
    wal.filePath = wal.getFileName();
    final file = File('${directory.path}/${wal.filePath}');
    final originalBytes = [2, 0, 0, 0, 1, 2];
    await file.writeAsBytes(originalBytes);

    final now = DateTime.utc(2026, 12, 27, 15, 0);
    final oldCreatedAt = DateTime.utc(2026, 12, 26, 10, 0);
    var createdSessions = 0;

    final client = BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'fixture',
      journalDirectory: directory,
      clock: () => now,
      client: MockClient((request) async {
        final path = request.url.path;
        if (request.method == 'GET' && path.startsWith('/v1/transcript-sessions/')) {
          final id = request.url.pathSegments.last;
          return http.Response(
            jsonEncode({
              'session': {'id': id, 'status': 'open', 'created_at': oldCreatedAt.toIso8601String()},
              'chunks': const <dynamic>[],
            }),
            200,
            headers: {'content-type': 'application/json', 'date': HttpDate.format(now)},
          );
        }
        if (request.method == 'POST' && path == '/v1/upload-sessions') {
          createdSessions++;
          return http.Response(
            jsonEncode({'sessionId': 's-$createdSessions', 'createdAt': oldCreatedAt.toIso8601String()}),
            201,
          );
        }
        throw StateError('unexpected ${request.method} ${request.url}');
      }),
    );

    final key = await client.batchKey([file], null);
    await File('${directory.path}/journal.json').writeAsString(jsonEncode({
      'version': 1,
      'batches': {
        key: {
          'sessionId': 'expired-capped',
          'completedSequences': [0],
          'createdAt': oldCreatedAt.toIso8601String(),
          'resyncCount': brainbaseMaxAutoResyncAttempts,
        },
      },
    }));

    final sync = LocalWalSyncImpl(
      _Listener(),
      now: () => now,
      uploadGate: SyncUploadGate(
        limiter: SyncRateLimiter.instance,
        uploader: uploadLocalFilesV2,
        fairUseStatusLoader: () async => null,
        brainbaseClient: client,
      ),
    )..testWals = [wal];

    await sync.syncAll();

    expect(createdSessions, 0);
    expect(wal.status, WalStatus.miss);
    expect(wal.retryCount, walMaxAutoRetries);
    expect(wal.syncDisplayState, WalSyncDisplayState.failed);
    expect(isAutoUploadEligible(wal), isFalse);
    expect(wal.syncFailureReason, brainbaseExpiredLimitReachedReason);
    expect(await file.exists(), isTrue);
    expect(await file.readAsBytes(), originalBytes);

    // Persisted failure reason survives reload and subsequent syncAll stays a no-op.
    final reloaded = await WalFileManager.loadWals();
    expect(reloaded.single.syncFailureReason, brainbaseExpiredLimitReachedReason);
    expect(reloaded.single.syncDisplayState, WalSyncDisplayState.failed);
    expect(await sync.syncAll(), isNull);
    expect(createdSessions, 0);
  });

  test('stops automatic resync after walMaxAutoRetries failed sessions, preserves audio, and allows manual retry',
      () async {
    final wal = Wal(
      timerStart: 1700000000,
      codec: BleAudioCodec.pcm16,
      seconds: 60,
      storage: WalStorage.disk,
      status: WalStatus.uploaded,
      jobId: 'cloudflare:fail-0',
    );
    wal.filePath = wal.getFileName();
    final file = File('${directory.path}/${wal.filePath}');
    final originalBytes = [2, 0, 0, 0, 1, 2];
    await file.writeAsBytes(originalBytes);

    final now = DateTime.utc(2026, 12, 27, 15, 0);
    final statuses = <String, String>{'fail-0': 'failed'};
    var created = 0;
    var failNewSessions = true;

    final client = BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'fixture',
      journalDirectory: directory,
      clock: () => now,
      client: MockClient((request) async {
        final path = request.url.path;
        if (request.method == 'GET' && path.startsWith('/v1/transcript-sessions/')) {
          final id = request.url.pathSegments.last;
          return http.Response(
            jsonEncode({
              'session': {'id': id, 'status': statuses[id] ?? 'unknown', 'created_at': now.toIso8601String()},
              'chunks': const <dynamic>[],
            }),
            200,
            headers: {'content-type': 'application/json', 'date': HttpDate.format(now)},
          );
        }
        if (request.method == 'POST' && path == '/v1/upload-sessions') {
          created++;
          final id = 'retry-$created';
          statuses[id] = 'open';
          return http.Response(jsonEncode({'sessionId': id, 'createdAt': now.toIso8601String()}), 201);
        }
        if (request.method == 'POST' && path.endsWith('/presign')) {
          return http.Response(jsonEncode({'putUrl': 'https://r2.test/chunk', 'alreadyUploaded': false}), 200);
        }
        if (request.method == 'PUT') return http.Response('', 200);
        if (request.method == 'POST' && path.endsWith('/complete')) return http.Response(jsonEncode({'ok': true}), 200);
        if (request.method == 'POST' && path.endsWith('/finalize')) {
          final id = request.url.pathSegments[2];
          statuses[id] = failNewSessions ? 'failed' : 'transcribed';
          return http.Response(jsonEncode({'ok': true, 'queued': true}), 200);
        }
        throw StateError('unexpected ${request.method} ${request.url}');
      }),
    );

    final sync = LocalWalSyncImpl(
      _Listener(),
      now: () => now,
      jobStatusFetcher: (id) => fetchSyncJobStatus(id, brainbaseClient: client),
      uploadGate: SyncUploadGate(
        limiter: SyncRateLimiter.instance,
        uploader: uploadLocalFilesV2,
        fairUseStatusLoader: () async => null,
        brainbaseClient: client,
      ),
    )..testWals = [wal];

    for (var attempt = 0; attempt < walMaxAutoRetries; attempt++) {
      await sync.reconcileUploadedWals();
      if (attempt < walMaxAutoRetries - 1) {
        expect(isAutoUploadEligible(wal), isTrue);
        await sync.syncAll();
        expect(wal.status, WalStatus.uploaded);
      }
    }

    expect(wal.status, WalStatus.miss);
    expect(wal.retryCount, walMaxAutoRetries);
    expect(wal.syncDisplayState, WalSyncDisplayState.failed);
    expect(wal.syncFailureReason, brainbaseFailedLimitReachedReason);
    expect(isAutoUploadEligible(wal), isFalse);
    expect(await file.readAsBytes(), originalBytes);

    final sessionsAtCap = created;
    expect(await sync.syncAll(), isNull);
    expect(created, sessionsAtCap);

    // Deliberate manual retry resets budget and recovers once server succeeds.
    failNewSessions = false;
    await sync.syncWal(wal: wal);
    expect(wal.status, WalStatus.uploaded);
    await sync.reconcileUploadedWals();
    expect(wal.status, WalStatus.synced);
    expect(wal.syncFailureReason, isNull);
  });
}
