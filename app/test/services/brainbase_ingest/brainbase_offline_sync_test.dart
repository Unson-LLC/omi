import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:omi/services/brainbase_ingest/brainbase_offline_sync.dart';

void main() {
  test('uploads a healthy suffix after invalid leading and middle files with contiguous sequences', () async {
    final directory = await Directory.systemTemp.createTemp('suffix_wal_');
    addTearDown(() => directory.delete(recursive: true));
    final files = [
      for (var i = 0; i < 4; i++) await _writePcmWal(directory, timestampMilliseconds: 1700000000000 - i * 60000),
    ];
    await files.first.writeAsBytes([]);
    await files[2].writeAsBytes([2, 0, 0, 0, 1]);
    final paths = <String>[];
    final rejected = <String, String>{};
    final sync = BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'fixture',
      journalDirectory: directory,
      client: MockClient((request) async {
        paths.add(request.url.path);
        if (request.url.path.endsWith('/presign')) return _json({'alreadyUploaded': true});
        if (request.url.path.endsWith('/complete')) return _json({'ok': true});
        if (request.url.path.endsWith('/finalize')) return _json({'queued': true});
        return _json({'sessionId': 'suffix'});
      }),
    );
    expect(
        await sync.upload(files, onRejected: (reasons, hash) async {
          expect(paths, isEmpty);
          rejected.addAll(reasons);
        }),
        'suffix');
    expect(rejected, {files.first.path: 'empty audio WAL', files[2].path: 'invalid WAL frame length'});
    expect(paths, [
      '/v1/upload-sessions',
      for (var i = 0; i < 2; i++) ...[
        '/v1/upload-sessions/suffix/chunks/$i/presign',
        '/v1/upload-sessions/suffix/chunks/$i/complete',
      ],
      '/v1/upload-sessions/suffix/finalize',
    ]);
  });

  for (final count in [4, 3]) {
    test('resumes original $count-chunk journal and retries finalize with clean files', () async {
      final directory = await Directory.systemTemp.createTemp('legacy_wal_');
      addTearDown(() => directory.delete(recursive: true));
      final files = [
        for (var i = 0; i < 5; i++) await _writePcmWal(directory, timestampMilliseconds: 1700000000000 - i * 60000),
      ];
      for (final file in files.skip(count)) {
        await file.writeAsBytes([]);
      }
      final input = BytesBuilder()..add(utf8.encode('conversation:abc\n'));
      for (final file in files) {
        input.add(utf8.encode('file:${file.uri.pathSegments.last}:${await file.length()}\n'));
        input.add(await file.readAsBytes());
      }
      final key = sha256.convert(input.takeBytes()).toString();
      await File('${directory.path}/journal.json').writeAsString(jsonEncode({
        'version': 1,
        'batches': {
          key: {'sessionId': 'old', 'completedSequences': List.generate(count, (i) => i)},
        },
      }));
      final paths = <String>[];
      BrainbaseOfflineSync restart() => BrainbaseOfflineSync(
            baseUrl: 'https://ingest.test',
            token: 'fixture',
            journalDirectory: directory,
            client: MockClient((request) async {
              paths.add(request.url.path);
              if (request.method == 'GET') {
                return _json({
                  'session': {'id': 'old', 'status': 'open', 'chunk_count': count}
                });
              }
              if (paths.length == 2) return http.Response('', 503);
              return _json({'queued': true});
            }),
          );
      await expectLater(restart().upload(files, conversationId: 'abc'),
          throwsA(isA<BrainbaseOfflineSyncException>().having((e) => e.statusCode, 'status', 503)));
      expect(await restart().upload(files.take(count).toList(), conversationId: 'abc'), 'old');
      expect(paths, [
        for (var i = 0; i < 2; i++) ...['/v1/transcript-sessions/old', '/v1/upload-sessions/old/finalize'],
      ]);
    });
  }

  for (final count in [4, 3]) {
    test('finalizes $count good recordings before a zero-byte WAL', () async {
      final directory = await Directory.systemTemp.createTemp('mixed_wal_');
      addTearDown(() => directory.delete(recursive: true));
      final files = [
        for (var i = 0; i <= count; i++)
          await _writePcmWal(directory, timestampMilliseconds: 1700000000000 - i * 60000),
      ];
      await files.last.writeAsBytes([]);
      final completed = <String>[];
      var finalized = 0;
      final sync = BrainbaseOfflineSync(
        baseUrl: 'https://ingest.test',
        token: 'fixture',
        journalDirectory: directory,
        client: MockClient((request) async {
          final path = request.url.path;
          if (path == '/v1/upload-sessions') return _json({'sessionId': 'mixed'});
          if (path.endsWith('/presign')) return _json({'putUrl': 'https://r2.test/chunk'});
          if (request.method == 'PUT') return http.Response('', 200);
          if (path.endsWith('/complete')) {
            completed.add(path);
            return _json({'ok': true});
          }
          if (path.endsWith('/finalize')) {
            finalized++;
            return _json({'queued': true});
          }
          throw StateError('unexpected request');
        }),
      );
      expect(await sync.upload(files), 'mixed');
      expect(completed, [for (var i = 0; i < count; i++) '/v1/upload-sessions/mixed/chunks/$i/complete']);
      expect(finalized, 1);
      expect(await files.last.length(), 0);
    });
  }

  test('creates a session with recording metadata and uploads a WAV chunk', () async {
    final directory = await Directory.systemTemp.createTemp('brainbase_offline_sync_');
    addTearDown(() => directory.delete(recursive: true));
    final file = await _writePcmWal(directory, timestampMilliseconds: 1700000000000);
    final requests = <http.BaseRequest>[];
    Map<String, dynamic>? createBody;
    var putBytes = <int>[];
    final client = MockClient((request) async {
      requests.add(request);
      if (request.method == 'POST' && request.url.path == '/v1/upload-sessions') {
        createBody = jsonDecode(request.body) as Map<String, dynamic>;
        return _json({'sessionId': 'session-1'}, statusCode: 201);
      }
      if (request.method == 'POST' && request.url.path.endsWith('/presign')) {
        return _json({'putUrl': 'https://r2.test/chunk', 'alreadyUploaded': false});
      }
      if (request.method == 'PUT' && request.url.host == 'r2.test') {
        putBytes = request.bodyBytes;
        return http.Response('', 200);
      }
      if (request.method == 'POST' && request.url.path.endsWith('/complete')) {
        return _json({'ok': true});
      }
      if (request.method == 'POST' && request.url.path.endsWith('/finalize')) {
        return _json({'ok': true, 'queued': true, 'chunkCount': 1});
      }
      throw StateError('unexpected ${request.method} ${request.url}');
    });

    final progress = <List<num>>[];
    final sync = BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'test-token',
      client: client,
      journalDirectory: directory,
    );
    final sessionId = await sync.upload(
      [file],
      conversationId: 'conversation-7',
      onProgress: (sent, total, speed) => progress.add([sent, total, speed]),
    );

    expect(sessionId, 'session-1');
    expect(createBody?['deviceId'], 'fixture');
    expect(createBody?['sourceCodec'], 'pcm16');
    expect(createBody?['sampleRate'], 16000);
    expect(createBody?['channels'], 1);
    expect(createBody?['sourceConversationId'], 'conversation-7');
    expect(createBody?['recordedAt'], '2023-11-14T22:13:20.000Z');
    expect(createBody?['chunkDurationSeconds'], 5);
    expect(putBytes.take(4).toList(), [82, 73, 70, 70]); // RIFF
    expect(progress, hasLength(1));
    expect(progress.single[0], progress.single[1]);
    expect(requests.where((request) => request.url.path == '/v1/upload-sessions').length, 1);
  });

  test('keeps the journal and retries finalization after an acknowledgement loss', () async {
    final directory = await Directory.systemTemp.createTemp('brainbase_offline_retry_');
    addTearDown(() => directory.delete(recursive: true));
    final file = await _writePcmWal(directory, timestampMilliseconds: 1700000000000);
    var finalizeCalls = 0;
    var getCalls = 0;
    final client = MockClient((request) async {
      if (request.method == 'POST' && request.url.path == '/v1/upload-sessions') {
        return _json({'sessionId': 'session-retry'}, statusCode: 201);
      }
      if (request.method == 'POST' && request.url.path.endsWith('/presign')) {
        return _json({'putUrl': 'https://r2.test/chunk', 'alreadyUploaded': false});
      }
      if (request.method == 'PUT') return http.Response('', 200);
      if (request.method == 'POST' && request.url.path.endsWith('/complete')) {
        return _json({'ok': true});
      }
      if (request.method == 'POST' && request.url.path.endsWith('/finalize')) {
        finalizeCalls++;
        if (finalizeCalls == 1) return http.Response('temporarily unavailable', 503);
        return _json({'ok': true, 'queued': true});
      }
      if (request.method == 'GET' && request.url.path.endsWith('/session-retry')) {
        getCalls++;
        return _json({
          'session': {
            'id': 'session-retry',
            'status': 'open',
            'chunk_count': 1,
          },
          'chunks': const <dynamic>[],
        });
      }
      throw StateError('unexpected ${request.method} ${request.url}');
    });
    final sync = BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'test-token',
      client: client,
      journalDirectory: directory,
    );

    await expectLater(
        sync.upload([file]), throwsA(isA<BrainbaseOfflineSyncException>().having((e) => e.statusCode, 'status', 503)));
    final journal = jsonDecode(await File('${directory.path}/journal.json').readAsString()) as Map<String, dynamic>;
    expect((journal['batches'] as Map<String, dynamic>).values.single['sessionId'], 'session-retry');

    expect(await sync.upload([file]), 'session-retry');
    expect(finalizeCalls, 2);
    expect(getCalls, 1);
  });

  test('keeps the journal when finalize does not acknowledge queueing', () async {
    await _expectFinalizeRetryAfterUnacknowledgedResponse(
      firstFinalizeResponse: () => _json({'ok': true, 'queued': false}),
    );
  });

  test('keeps the journal when finalize returns an empty body', () async {
    await _expectFinalizeRetryAfterUnacknowledgedResponse(
      firstFinalizeResponse: () => http.Response('', 200),
    );
  });

  test('does not presign a closed session when resuming', () async {
    final directory = await Directory.systemTemp.createTemp('brainbase_offline_closed_');
    addTearDown(() => directory.delete(recursive: true));
    final file = await _writePcmWal(directory, timestampMilliseconds: 1700000000000);
    final seed = File('${directory.path}/journal.json');
    await seed.writeAsString(jsonEncode({
      'version': 1,
      'batches': {
        // This key is replaced below after the first client computes it.
      },
    }));

    var presignCalls = 0;
    var finalizeCalls = 0;
    var getCalls = 0;
    final client = MockClient((request) async {
      if (request.method == 'POST' && request.url.path == '/v1/upload-sessions') {
        return _json({'sessionId': 'session-closed'}, statusCode: 201);
      }
      if (request.method == 'POST' && request.url.path.endsWith('/presign')) {
        presignCalls++;
        return _json({'putUrl': 'https://r2.test/chunk', 'alreadyUploaded': false});
      }
      if (request.method == 'PUT') return http.Response('', 200);
      if (request.method == 'POST' && request.url.path.endsWith('/complete')) return _json({'ok': true});
      if (request.method == 'POST' && request.url.path.endsWith('/finalize')) {
        finalizeCalls++;
        return _json({'ok': true, 'queued': true});
      }
      if (request.method == 'GET' && request.url.path.endsWith('/session-closed')) {
        getCalls++;
        return _json({
          'session': {'id': 'session-closed', 'status': 'queued', 'chunk_count': 1},
          'chunks': const <dynamic>[],
        });
      }
      throw StateError('unexpected ${request.method} ${request.url}');
    });
    final sync = BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'test-token',
      client: client,
      journalDirectory: directory,
    );
    // Seed the journal through a normal upload, then reopen with a queued
    // status. This also exercises the stable batch hash used for retries.
    await sync.upload([file]);
    final journal = jsonDecode(await seed.readAsString()) as Map<String, dynamic>;
    final batches = journal['batches'] as Map<String, dynamic>;
    expect(batches.values.single['sessionId'], 'session-closed');
    expect(presignCalls, 1);
    expect(finalizeCalls, 1);

    final resumed = BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'test-token',
      client: client,
      journalDirectory: directory,
    );
    expect(await resumed.upload([file]), 'session-closed');
    expect(getCalls, 1);
    expect(presignCalls, 1);
    expect(finalizeCalls, 1);
  });

  for (final inProgressStatus in ['queued', 'transcribing', 'transcribed']) {
    test('does not create a new session, presign, or finalize when server status is $inProgressStatus', () async {
      final directory = await Directory.systemTemp.createTemp('brainbase_wait_${inProgressStatus}_');
      addTearDown(() => directory.delete(recursive: true));
      final file = await _writePcmWal(directory, timestampMilliseconds: 1700000000000);
      final key = await BrainbaseOfflineSync(
        baseUrl: 'https://ingest.test',
        token: 'test-token',
        journalDirectory: directory,
      ).batchKey([file], null);
      await File('${directory.path}/journal.json').writeAsString(jsonEncode({
        'version': 1,
        'batches': {
          key: {
            'sessionId': 'existing-session',
            'completedSequences': [0],
          },
        },
      }));
      final requests = <String>[];
      final sync = BrainbaseOfflineSync(
        baseUrl: 'https://ingest.test',
        token: 'test-token',
        journalDirectory: directory,
        clock: () => DateTime.utc(2026, 12, 28, 0, 0),
        client: MockClient((request) async {
          requests.add('${request.method} ${request.url.path}');
          if (request.method == 'GET' && request.url.path == '/v1/transcript-sessions/existing-session') {
            return _json({
              'session': {
                'id': 'existing-session',
                'status': inProgressStatus,
                'created_at': '2026-12-26T00:00:00.000Z',
                'chunk_count': 1,
              },
              'chunks': const <dynamic>[],
            });
          }
          throw StateError('unexpected ${request.method} ${request.url}');
        }),
      );

      expect(await sync.upload([file]), 'existing-session');
      expect(requests, ['GET /v1/transcript-sessions/existing-session']);
    });
  }

  test('rotates a failed session to a fresh session and survives mid-resync crash without creating a second session',
      () async {
    final directory = await Directory.systemTemp.createTemp('brainbase_failed_crash_');
    addTearDown(() => directory.delete(recursive: true));
    final files = [
      for (var i = 0; i < 5; i++) await _writePcmWal(directory, timestampMilliseconds: 1700000000000 - i * 60000),
    ];
    final key = await BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'test-token',
      journalDirectory: directory,
    ).batchKey(files, null);
    await File('${directory.path}/journal.json').writeAsString(jsonEncode({
      'version': 1,
      'batches': {
        key: {
          'sessionId': '56f957b6',
          'completedSequences': [0, 1, 2, 3, 4],
        },
      },
    }));

    final now = DateTime.utc(2026, 12, 27, 14, 0);
    var createdCount = 0;
    var crashOnChunk2 = true;
    final requests = <String>[];
    BrainbaseOfflineSync newClient() => BrainbaseOfflineSync(
          baseUrl: 'https://ingest.test',
          token: 'test-token',
          journalDirectory: directory,
          clock: () => now,
          client: MockClient((request) async {
            requests.add('${request.method} ${request.url.path}');
            if (request.method == 'GET' && request.url.path == '/v1/transcript-sessions/56f957b6') {
              return _json({
                'session': {'id': '56f957b6', 'status': 'failed', 'created_at': '2026-12-26T10:00:00.000Z'},
                'chunks': const <dynamic>[],
              });
            }
            if (request.method == 'GET' && request.url.path == '/v1/transcript-sessions/resync-1') {
              return _json({
                'session': {'id': 'resync-1', 'status': 'open', 'created_at': now.toIso8601String()},
                'chunks': const <dynamic>[],
              });
            }
            if (request.method == 'POST' && request.url.path == '/v1/upload-sessions') {
              createdCount++;
              return _json({'sessionId': 'resync-$createdCount', 'createdAt': now.toIso8601String()}, statusCode: 201);
            }
            if (request.method == 'POST' && request.url.path == '/v1/upload-sessions/resync-1/chunks/2/presign') {
              if (crashOnChunk2) {
                crashOnChunk2 = false;
                throw const SocketException('simulated app crash mid-resync');
              }
            }
            if (request.method == 'POST' && request.url.path.endsWith('/presign')) {
              return _json({'putUrl': 'https://r2.test/chunk', 'alreadyUploaded': false});
            }
            if (request.method == 'PUT') return http.Response('', 200);
            if (request.method == 'POST' && request.url.path.endsWith('/complete')) return _json({'ok': true});
            if (request.method == 'POST' && request.url.path.endsWith('/finalize')) {
              return _json({'ok': true, 'queued': true});
            }
            throw StateError('unexpected ${request.method} ${request.url}');
          }),
        );

    // First attempt rotates 56f957b6 -> resync-1, uploads chunks 0..1, then crashes at chunk 2.
    await expectLater(newClient().upload(files), throwsA(isA<BrainbaseOfflineSyncException>()));
    expect(createdCount, 1);

    // Restarted app reads persisted journal and continues resync-1 from chunk 2 without creating resync-2.
    expect(await newClient().upload(files), 'resync-1');
    expect(createdCount, 1);
    expect(requests.where((r) => r.contains('56f957b6/finalize')), isEmpty);
    expect(requests.where((r) => r.contains('56f957b6/chunks')), isEmpty);
    expect(requests.where((r) => r == 'POST /v1/upload-sessions/resync-1/chunks/0/complete'), hasLength(1));
    expect(requests.where((r) => r == 'POST /v1/upload-sessions/resync-1/chunks/1/complete'), hasLength(1));
    expect(requests.where((r) => r == 'POST /v1/upload-sessions/resync-1/chunks/2/complete'), hasLength(1));
    expect(requests.where((r) => r == 'POST /v1/upload-sessions/resync-1/chunks/3/complete'), hasLength(1));
    expect(requests.where((r) => r == 'POST /v1/upload-sessions/resync-1/chunks/4/complete'), hasLength(1));
    expect(requests.where((r) => r == 'POST /v1/upload-sessions/resync-1/finalize'), hasLength(1));
  });

  test('rotates expiring open session without finalizing old session and enforces auto-resync cap', () async {
    final directory = await Directory.systemTemp.createTemp('brainbase_open_expiry_');
    addTearDown(() => directory.delete(recursive: true));
    final files = [
      for (var i = 0; i < 4; i++) await _writePcmWal(directory, timestampMilliseconds: 1700000000000 - i * 60000),
    ];
    final key = await BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'test-token',
      journalDirectory: directory,
    ).batchKey(files, null);
    await File('${directory.path}/journal.json').writeAsString(jsonEncode({
      'version': 1,
      'batches': {
        key: {
          'sessionId': '1209e024',
          'completedSequences': [0, 1, 2, 3],
        },
      },
    }));

    var createdCount = 0;
    final serverNow = DateTime.utc(2026, 12, 27, 12, 0); // 22h26m after 2026-12-26T13:34:00Z
    final finalizedIds = <String>[];
    final sync = BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'test-token',
      journalDirectory: directory,
      maxAutoResyncAttempts: 2,
      // Intentionally skewed device clock (10h behind) to prove HTTP Date header is authoritative.
      clock: () => serverNow.subtract(const Duration(hours: 10)),
      client: MockClient((request) async {
        if (request.method == 'GET') {
          final id = request.url.pathSegments.last;
          return http.Response(
            jsonEncode({
              'session': {
                'id': id,
                'status': 'open',
                'created_at': '2026-12-26T13:34:00.000Z',
                'chunk_count': 4,
              },
              'chunks': const <dynamic>[],
            }),
            200,
            headers: {
              'content-type': 'application/json',
              'date': HttpDate.format(serverNow),
            },
          );
        }
        if (request.method == 'POST' && request.url.path == '/v1/upload-sessions') {
          createdCount++;
          return _json({'sessionId': 'fresh-$createdCount', 'createdAt': '2026-12-26T13:34:00.000Z'}, statusCode: 201);
        }
        if (request.method == 'POST' && request.url.path.endsWith('/presign')) {
          return _json({'putUrl': 'https://r2.test/chunk', 'alreadyUploaded': false});
        }
        if (request.method == 'PUT') return http.Response('', 200);
        if (request.method == 'POST' && request.url.path.endsWith('/complete')) return _json({'ok': true});
        if (request.method == 'POST' && request.url.path.endsWith('/finalize')) {
          finalizedIds.add(request.url.pathSegments[2]);
          return _json({'ok': true, 'queued': true});
        }
        throw StateError('unexpected ${request.method} ${request.url}');
      }),
    );

    // Rotation 1 & 2 succeed; old 1209e024 is never finalized.
    expect(await sync.upload(files), 'fresh-1');
    expect(await sync.upload(files), 'fresh-2');
    expect(finalizedIds, ['fresh-1', 'fresh-2']);
    expect(finalizedIds, isNot(contains('1209e024')));

    // Rotation 3 hits maxAutoResyncAttempts (2) and fails without creating fresh-3.
    await expectLater(
      sync.upload(files),
      throwsA(
        isA<BrainbaseResyncLimitExceededException>().having(
          (e) => e.diagnostic,
          'diagnostic',
          brainbaseExpiredLimitReachedReason,
        ),
      ),
    );
    expect(createdCount, 2);
  });

  test('keeps legacy and filtered journal keys aligned after rotating an expired open session with a zero-byte tail',
      () async {
    final directory = await Directory.systemTemp.createTemp('brainbase_legacy_expired_crash_');
    addTearDown(() => directory.delete(recursive: true));
    final files = [
      for (var i = 0; i < 4; i++) await _writePcmWal(directory, timestampMilliseconds: 1700000000000 - i * 60000),
    ];
    await files.last.writeAsBytes([]);
    final originalKey = await BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'test-token',
      journalDirectory: directory,
    ).batchKey(files, null);
    await File('${directory.path}/journal.json').writeAsString(jsonEncode({
      'version': 1,
      'batches': {
        originalKey: {
          'sessionId': '2fb4b789',
          'completedSequences': [0, 1, 2],
        },
      },
    }));

    final now = DateTime.utc(2026, 12, 27, 15, 0);
    var created = 0;
    var crashChunk1 = true;
    BrainbaseOfflineSync newClient() => BrainbaseOfflineSync(
          baseUrl: 'https://ingest.test',
          token: 'test-token',
          journalDirectory: directory,
          clock: () => now,
          client: MockClient((request) async {
            if (request.method == 'GET' && request.url.path == '/v1/transcript-sessions/2fb4b789') {
              return _json({
                'session': {'id': '2fb4b789', 'status': 'open', 'created_at': '2026-12-26T13:34:00.000Z'},
                'chunks': const <dynamic>[],
              });
            }
            if (request.method == 'GET' && request.url.path == '/v1/transcript-sessions/rotated-1') {
              return _json({
                'session': {'id': 'rotated-1', 'status': 'open', 'created_at': now.toIso8601String()},
                'chunks': const <dynamic>[],
              });
            }
            if (request.method == 'POST' && request.url.path == '/v1/upload-sessions') {
              created++;
              return _json({'sessionId': 'rotated-$created', 'createdAt': now.toIso8601String()}, statusCode: 201);
            }
            if (request.method == 'POST' && request.url.path == '/v1/upload-sessions/rotated-1/chunks/1/presign') {
              if (crashChunk1) {
                crashChunk1 = false;
                throw const SocketException('crash before WAL index update');
              }
            }
            if (request.method == 'POST' && request.url.path.endsWith('/presign')) {
              return _json({'putUrl': 'https://r2.test/chunk', 'alreadyUploaded': false});
            }
            if (request.method == 'PUT') return http.Response('', 200);
            if (request.method == 'POST' && request.url.path.endsWith('/complete')) return _json({'ok': true});
            if (request.method == 'POST' && request.url.path.endsWith('/finalize')) {
              return _json({'ok': true, 'queued': true});
            }
            throw StateError('unexpected ${request.method} ${request.url}');
          }),
        );

    // Crash after rotating 2fb4b789 -> rotated-1 and uploading chunk 0.
    await expectLater(newClient().upload(files), throwsA(isA<BrainbaseOfflineSyncException>()));
    expect(created, 1);

    // Even if WAL index still contains the zero-byte tail on restart, journal stays consistent and finishes rotated-1.
    expect(await newClient().upload(files), 'rotated-1');
    expect(created, 1);
  });

  test('fetchStatus preserves an empty transcript and strips the legacy prefix', () async {
    final client = MockClient((request) async {
      expect(request.url.path, '/v1/transcript-sessions/session-1');
      return _json({
        'session': {
          'id': 'session-1',
          'status': 'transcribed',
          'recorded_at': '2026-09-26T12:00:00.000Z',
          'source_conversation_id': 'conversation-1',
          'chunk_count': 2,
        },
        'chunks': [
          {'sequence': 1, 'text': ''},
          {'sequence': 0, 'text': ''},
        ],
      });
    });
    final sync = BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'test-token',
      client: client,
    );

    final status = await sync.fetchStatus('cloudflare:session-1');

    expect(status.isTranscribed, isTrue);
    expect(status.transcript, isEmpty);
    expect(status.chunkCount, 2);
    expect(status.conversationId, 'conversation-1');
    expect(status.recordedAt, DateTime.parse('2026-09-26T12:00:00.000Z'));
  });

  test('rejects a transcript response for a different session id', () async {
    final client = MockClient((request) async {
      return _json({
        'session': {'id': 'other-session', 'status': 'transcribed'},
        'chunks': const <dynamic>[],
      });
    });
    final sync = BrainbaseOfflineSync(
      baseUrl: 'https://ingest.test',
      token: 'test-token',
      client: client,
    );

    await expectLater(
      sync.fetchStatus('session-1'),
      throwsA(isA<BrainbaseOfflineSyncException>()),
    );
  });

  test('fromEnvironment is disabled when defines are absent', () {
    expect(BrainbaseOfflineSync.fromEnvironment(), isNull);
  });

  test('fromEnvironment rejects every non-local profile', () {
    const profile = String.fromEnvironment('OMI_APP_PROFILE');
    if (profile.isNotEmpty && profile != 'local_dev') {
      expect(BrainbaseOfflineSync.fromEnvironment(), isNull);
    }
  });
}

Future<void> _expectFinalizeRetryAfterUnacknowledgedResponse({
  required http.Response Function() firstFinalizeResponse,
}) async {
  final directory = await Directory.systemTemp.createTemp('brainbase_offline_finalize_ack_');
  addTearDown(() => directory.delete(recursive: true));
  final file = await _writePcmWal(directory, timestampMilliseconds: 1700000000000);
  var finalizeCalls = 0;
  var getCalls = 0;
  var presignCalls = 0;
  final client = MockClient((request) async {
    if (request.method == 'POST' && request.url.path == '/v1/upload-sessions') {
      return _json({'sessionId': 'session-finalize-ack'});
    }
    if (request.method == 'POST' && request.url.path.endsWith('/presign')) {
      presignCalls++;
      return _json({'putUrl': 'https://r2.test/chunk', 'alreadyUploaded': false});
    }
    if (request.method == 'PUT') return http.Response('', 200);
    if (request.method == 'POST' && request.url.path.endsWith('/complete')) {
      return _json({'ok': true});
    }
    if (request.method == 'POST' && request.url.path.endsWith('/finalize')) {
      finalizeCalls++;
      return finalizeCalls == 1 ? firstFinalizeResponse() : _json({'ok': true, 'queued': true});
    }
    if (request.method == 'GET' && request.url.path.endsWith('/session-finalize-ack')) {
      getCalls++;
      return _json({
        'session': {
          'id': 'session-finalize-ack',
          'status': 'transcribed',
          'chunk_count': 1,
        },
        'chunks': const <dynamic>[],
      });
    }
    throw StateError('unexpected ${request.method} ${request.url}');
  });
  final sync = BrainbaseOfflineSync(
    baseUrl: 'https://ingest.test',
    token: 'test-token',
    client: client,
    journalDirectory: directory,
  );

  await expectLater(
    sync.upload([file]),
    throwsA(
      isA<BrainbaseOfflineSyncException>().having(
        (error) => error.statusCode,
        'statusCode',
        isNull,
      ),
    ),
  );
  final journal = jsonDecode(await File('${directory.path}/journal.json').readAsString()) as Map<String, dynamic>;
  expect((journal['batches'] as Map<String, dynamic>).values.single['sessionId'], 'session-finalize-ack');

  expect(await sync.upload([file]), 'session-finalize-ack');
  expect(getCalls, 1);
  expect(presignCalls, 1);
  expect(finalizeCalls, 1);
}

Future<File> _writePcmWal(
  Directory directory, {
  required int timestampMilliseconds,
}) async {
  final payload = Uint8List(320); // 160 mono 16-bit samples
  final bytes = BytesBuilder()
    ..add(Uint8List.fromList([payload.length & 0xff, (payload.length >> 8) & 0xff, 0, 0]))
    ..add(payload);
  final file = File('${directory.path}/audio_fixture_pcm16_16000_1_fs160_$timestampMilliseconds.bin');
  await file.writeAsBytes(bytes.takeBytes());
  return file;
}

http.Response _json(Object body, {int statusCode = 200}) => http.Response(
      jsonEncode(body),
      statusCode,
      headers: const {'content-type': 'application/json'},
    );
