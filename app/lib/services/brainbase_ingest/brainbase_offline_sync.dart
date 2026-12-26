import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'package:omi/backend/schema/bt_device/bt_device.dart';
import 'package:omi/env/env.dart';
import 'package:omi/env/environment_profile.dart';
import 'package:omi/services/brainbase_ingest/brainbase_resync_policy.dart';
import 'package:omi/utils/audio/audio_transcoder.dart';
import 'package:omi/utils/batch_recording.dart';

export 'package:omi/services/brainbase_ingest/brainbase_resync_policy.dart';

/// Progress reported while a local WAL batch is being sent to the ingest
/// worker. Bytes refer to the source WAL files, so the value remains stable
/// when a file is transcoded before its PUT request.
typedef BrainbaseOfflineUploadProgress = void Function(
  int bytesSent,
  int totalBytes,
  double speedKBps,
);

typedef WalRejectionHandler = Future<void> Function(Map<String, String> rejectedPaths, String batchHash);

class BrainbaseOfflineSyncException implements Exception {
  BrainbaseOfflineSyncException(
    this.message, {
    this.statusCode,
    this.retryAfterSeconds,
    this.cause,
  });

  final String message;
  final int? statusCode;
  final int? retryAfterSeconds;
  final Object? cause;

  // Never render response bodies, signed URLs, file names or exception text.
  String get diagnostic {
    final kind = cause?.runtimeType.toString() ?? 'invalid response';
    return statusCode == null ? '$message ($kind)' : message;
  }

  @override
  String toString() {
    final code = statusCode == null ? '' : ' ($statusCode)';
    return 'BrainbaseOfflineSyncException$code: $message';
  }
}

/// Thrown when automatic resync rotations for a batch have reached the cap.
/// The message is always a bounded, sanitized reason safe for logs and UI.
class BrainbaseResyncLimitExceededException extends BrainbaseOfflineSyncException {
  BrainbaseResyncLimitExceededException(super.message);

  @override
  String get diagnostic => message;
}

/// A server-side view of one upload session.
class BrainbaseOfflineStatus {
  const BrainbaseOfflineStatus({
    required this.sessionId,
    required this.status,
    required this.chunkCount,
    required this.httpStatus,
    this.createdAt,
    this.serverTime,
    this.recordedAt,
    this.transcript = '',
    this.conversationId,
  });

  final String sessionId;
  final String status;
  final int chunkCount;
  final DateTime? createdAt;
  final DateTime? serverTime;
  final DateTime? recordedAt;
  final String transcript;
  final String? conversationId;
  final int httpStatus;

  String get normalizedStatus => status.trim().toLowerCase();
  bool get isTranscribed => normalizedStatus == 'transcribed';
  bool get isFailed => normalizedStatus == 'failed';
  bool get isOpen => normalizedStatus == 'open';
  bool get isInProgress => normalizedStatus == 'queued' || normalizedStatus == 'transcribing';

  @override
  String toString() => 'BrainbaseOfflineStatus(sessionId: $sessionId, status: $status, chunkCount: $chunkCount)';
}

/// Durable client for the Cloudflare transcript-session upload contract.
///
/// The client deliberately owns only transport and local WAL state. Mapping
/// the result to the app's generic sync model belongs to the caller, which
/// keeps this service independent from conversation routing.
class BrainbaseOfflineSync {
  BrainbaseOfflineSync({
    required String baseUrl,
    required this.token,
    http.Client? client,
    Directory? journalDirectory,
    this.requestTimeout = const Duration(seconds: 15),
    this.uploadTimeout = const Duration(seconds: 60),
    this.authFailureCooldown = const Duration(seconds: 30),
    this.maxOpenSessionAge = brainbaseMaxOpenSessionAge,
    this.maxAutoResyncAttempts = brainbaseMaxAutoResyncAttempts,
    DateTime Function()? clock,
  })  : _client = client ?? http.Client(),
        _configuredJournalDirectory = journalDirectory,
        _baseUri = _parseBaseUrl(baseUrl),
        _clock = clock ?? DateTime.now;

  static const _journalVersion = 1;
  static const _minimumChunkDurationSeconds = 5;
  static const _journalName = 'journal.json';

  final String token;
  final http.Client _client;
  final Directory? _configuredJournalDirectory;
  final Uri _baseUri;
  final Duration requestTimeout;
  final Duration uploadTimeout;
  final Duration authFailureCooldown;
  final Duration maxOpenSessionAge;
  final int maxAutoResyncAttempts;
  final DateTime Function() _clock;

  File? _journalFile;
  Future<void>? _journalInitialization;
  Map<String, _JournalBatch> _journal = <String, _JournalBatch>{};
  Future<void> _serial = Future<void>.value();
  DateTime? _authFailureUntil;
  int? _authFailureStatus;

  /// Returns a client only for local_dev builds.
  ///
  /// The production-family profiles intentionally return null even when the
  /// two defines are present. This keeps an accidental define from routing
  /// production recordings to a diagnostic ingest endpoint.
  static BrainbaseOfflineSync? fromEnvironment({
    http.Client? client,
    Directory? journalDirectory,
  }) {
    try {
      if (Env.profile != AppEnvironmentProfile.localDev) return null;
    } catch (_) {
      return null;
    }

    const baseUrl = String.fromEnvironment('BRAINBASE_INGEST_URL');
    const token = String.fromEnvironment('BRAINBASE_INGEST_TOKEN');
    if (baseUrl.trim().isEmpty || token.trim().isEmpty) return null;
    return BrainbaseOfflineSync(
      baseUrl: baseUrl,
      token: token,
      client: client,
      journalDirectory: journalDirectory,
    );
  }

  /// Uploads the given local WAL files as one transcript session.
  ///
  /// A content hash in the journal identifies the batch. If a previous run
  /// created a session, this method resumes that session instead of creating
  /// a second one.
  Future<String> upload(
    List<File> files, {
    BrainbaseOfflineUploadProgress? onProgress,
    WalRejectionHandler? onRejected,
    String? conversationId,
    bool resetResyncLimit = false,
  }) {
    final operation = _serial.then<String>(
      (_) => _uploadImpl(
        files,
        onProgress: onProgress,
        onRejected: onRejected,
        conversationId: conversationId,
        resetResyncLimit: resetResyncLimit,
      ),
    );
    _serial = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return operation;
  }

  /// Fetches one Worker transcript session. The `cloudflare:` prefix used by
  /// the legacy local job records is accepted for callers that reconcile old
  /// pending entries.
  Future<BrainbaseOfflineStatus> fetchStatus(String sessionId) async {
    final normalized = _normalizeSessionId(sessionId);
    final response = await _request(
      operation: 'fetch transcript session',
      timeout: requestTimeout,
      send: () => _client.get(
        _uri('/v1/transcript-sessions/${Uri.encodeComponent(normalized)}'),
        headers: _authHeaders,
      ),
    );
    final body = _decodeObject(response, 'fetch transcript session');
    final status = _parseStatus(
      body,
      httpStatus: response.statusCode,
      serverTime: _parseHttpDate(response.headers['date']),
    );
    if (status.sessionId != normalized) {
      throw BrainbaseOfflineSyncException(
        'transcript session response id does not match the requested session',
        cause: <String, String>{'requested': normalized, 'received': status.sessionId},
      );
    }
    return status;
  }

  Future<String> _uploadImpl(
    List<File> files, {
    required BrainbaseOfflineUploadProgress? onProgress,
    required WalRejectionHandler? onRejected,
    required String? conversationId,
    required bool resetResyncLimit,
  }) async {
    if (files.isEmpty) {
      throw BrainbaseOfflineSyncException('offline upload requires at least one file');
    }
    await _ensureJournal();
    final originalHash = await batchKey(files, conversationId);
    final metadata = <_RecordingMetadata>[];
    final audio = <Uint8List>[];
    final rejected = <String, String>{};
    var totalBytes = 0;
    var firstFrameCount = 0;
    for (final file in files) {
      try {
        final item = await _parseMetadata(file);
        final frames = _parseFrames(await file.readAsBytes());
        audio.add(_transcode(item, frames));
        if (metadata.isEmpty) firstFrameCount = frames.length;
        metadata.add(item);
        totalBytes += item.byteLength;
      } on _InvalidWal catch (error) {
        rejected[file.path] = error.message;
      }
    }
    final hash =
        rejected.isEmpty ? originalHash : await batchKey(metadata.map((item) => item.file).toList(), conversationId);
    final legacy = _journal[originalHash];
    if (legacy != null && rejected.isNotEmpty) {
      // The old uploader stopped at the first bad frame. Never shift a
      // sequence already acknowledged by the Worker onto a different file.
      final prefix = files.takeWhile((file) => !rejected.containsKey(file.path)).length;
      if (legacy.completedSequences.any((index) => index < 0 || index >= prefix) ||
          (_journal[hash] != null && _journal[hash]!.sessionId != legacy.sessionId)) {
        throw BrainbaseOfflineSyncException('resume upload session failed: inconsistent journal');
      }
      if (metadata.isNotEmpty && _journal[hash] == null) {
        // Save both keys atomically. After a crash before the WAL
        // index save, the original group must still be discoverable.
        _journal[hash] = legacy;
        await _saveJournal();
      }
    }
    if (rejected.isNotEmpty) {
      await onRejected?.call(rejected, hash);
      if (metadata.isEmpty) throw _InvalidWal(rejected.values.first);
    }
    final existingBatch = _journal[hash];
    final _JournalBatch activeBatch;
    if (existingBatch != null) {
      // Always check live server state before presign or finalize. Completed
      // and in-progress sessions never re-upload; failed or expired open
      // sessions rotate atomically to a fresh session before uploading chunk 0.
      final existingStatus = await fetchStatus(existingBatch.sessionId);
      final decision = decideBrainbaseSessionAction(
        serverStatus: existingStatus.status,
        serverCreatedAt: existingStatus.createdAt,
        serverTime: existingStatus.serverTime,
        localCreatedAt: existingBatch.createdAt,
        localNow: _clock(),
        resyncCount: existingBatch.resyncCount,
        maxOpenSessionAge: maxOpenSessionAge,
        maxAutoResyncAttempts: maxAutoResyncAttempts,
        allowExhaustedReset: resetResyncLimit,
      );
      switch (decision.action) {
        case BrainbaseSessionAction.alreadyTranscribed:
        case BrainbaseSessionAction.waitInProgress:
          return existingBatch.sessionId;
        case BrainbaseSessionAction.resumeOpen:
          activeBatch = existingBatch;
          break;
        case BrainbaseSessionAction.rotateNewSession:
          final created = await _createSession(
            metadata.first,
            conversationId,
            _chunkDurationSeconds(metadata.first, firstFrameCount),
          );
          final rotated = _JournalBatch(
            sessionId: created.sessionId,
            completedSequences: <int>{},
            createdAt: created.createdAt,
            resyncCount: resetResyncLimit ? 1 : existingBatch.resyncCount + 1,
          );
          _journal[hash] = rotated;
          if (originalHash != hash && _journal.containsKey(originalHash)) {
            _journal[originalHash] = rotated;
          }
          await _saveJournal();
          activeBatch = rotated;
          break;
        case BrainbaseSessionAction.exhausted:
          throw BrainbaseResyncLimitExceededException(decision.reason ?? brainbaseFailedLimitReachedReason);
        case BrainbaseSessionAction.unknownState:
          throw BrainbaseOfflineSyncException(decision.reason ?? 'cannot resume session in unknown state');
      }
    } else {
      final created = await _createSession(
        metadata.first,
        conversationId,
        _chunkDurationSeconds(metadata.first, firstFrameCount),
      );
      activeBatch = _JournalBatch(
        sessionId: created.sessionId,
        completedSequences: <int>{},
        createdAt: created.createdAt,
        resyncCount: 0,
      );
      _journal[hash] = activeBatch;
      await _saveJournal();
    }

    final sessionId = activeBatch.sessionId;
    final completed = <int>{...activeBatch.completedSequences};
    final stopwatch = Stopwatch()..start();
    var sentBytes = 0;
    for (var sequence = 0; sequence < metadata.length; sequence++) {
      final item = metadata[sequence];
      if (completed.contains(sequence)) {
        sentBytes += item.byteLength;
        _reportProgress(onProgress, sentBytes, totalBytes, stopwatch);
        continue;
      }
      final wav = audio[sequence];
      final digest = sha256.convert(wav).toString();
      final presign = await _presign(
        sessionId: sessionId,
        sequence: sequence,
        digest: digest,
        byteLength: wav.length,
      );
      if (presign['alreadyUploaded'] != true) {
        final putUrl = presign['putUrl'];
        if (putUrl is! String || putUrl.isEmpty) {
          throw BrainbaseOfflineSyncException(
            'presign response did not include putUrl',
            cause: presign,
          );
        }
        final uri = Uri.tryParse(putUrl);
        if (uri == null || !uri.hasAuthority) {
          throw BrainbaseOfflineSyncException('presign audio chunk returned invalid URL');
        }
        await _putWav(uri, wav, digest);
      }
      await _complete(sessionId, sequence);
      completed.add(sequence);
      activeBatch.completedSequences = completed;
      await _saveJournal();
      sentBytes += item.byteLength;
      _reportProgress(onProgress, sentBytes, totalBytes, stopwatch);
    }
    stopwatch.stop();

    // Finalize is safe to repeat. Keeping the journal until this succeeds
    // makes a lost finalize response retryable without creating a new session.
    await _finalize(sessionId);
    return sessionId;
  }

  int _chunkDurationSeconds(_RecordingMetadata first, int firstFrameCount) {
    return math
        .max(
          _minimumChunkDurationSeconds,
          (firstFrameCount * first.frameSize / first.sampleRate).round(),
        )
        .toInt();
  }

  Future<_RecordingMetadata> _parseMetadata(File file) async {
    final name = p.basename(file.path);
    final parsed = BatchRecordingInfo.fromFileName(name);
    if (parsed == null) {
      throw _InvalidWal('unsupported WAL filename');
    }
    final match = RegExp(
      r'^audio_(.+)_(pcm16|pcm8|opus(?:_fs320)?)_(\d+)_(\d+)_fs(\d+)(?:_r[^_]+)?_(\d+)\.bin$',
    ).firstMatch(name);
    if (match == null) {
      throw _InvalidWal('WAL filename metadata is incomplete');
    }
    final sampleRate = int.tryParse(match.group(3)!);
    final channels = int.tryParse(match.group(4)!);
    final frameSize = int.tryParse(match.group(5)!);
    final timestamp = int.tryParse(match.group(6)!);
    if (sampleRate == null ||
        sampleRate <= 0 ||
        channels == null ||
        channels <= 0 ||
        frameSize == null ||
        frameSize <= 0 ||
        timestamp == null) {
      throw _InvalidWal('invalid WAL filename metadata');
    }
    if (channels != 1) {
      throw _InvalidWal(
        'Worker accepts mono audio only (channels=$channels)',
      );
    }
    final codecName = match.group(2)!;
    final codec = mapNameToCodec(codecName);
    if (!codec.isCustomSttSupported) {
      throw _InvalidWal('unsupported audio codec');
    }
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw BrainbaseOfflineSyncException('read WAL failed: unavailable file');
    }
    return _RecordingMetadata(
      file: file,
      deviceId: match.group(1)!,
      codec: codec,
      sampleRate: sampleRate,
      channels: channels,
      frameSize: frameSize,
      recordedAt: DateTime.fromMillisecondsSinceEpoch(
        timestamp > 100000000000 ? timestamp : timestamp * 1000,
        isUtc: true,
      ),
      byteLength: stat.size,
    );
  }

  Uint8List _transcode(_RecordingMetadata metadata, List<Uint8List> frames) {
    if (metadata.codec == BleAudioCodec.pcm16 && frames.any((frame) => frame.length.isOdd)) {
      throw _InvalidWal('incomplete PCM sample');
    }
    final transcoder = AudioTranscoderFactory.createToWav(
      sourceCodec: metadata.codec,
      sampleRate: metadata.sampleRate,
      channels: metadata.channels,
    );
    if (metadata.codec == BleAudioCodec.opus || metadata.codec == BleAudioCodec.opusFS320) {
      // OpusToWavTranscoder.transcodeFrames intentionally skips bad frames.
      // Validate each frame first so a damaged WAL cannot be acknowledged as a
      // complete upload containing only a partial recording.
      final validator = AudioTranscoderFactory.createToWav(
        sourceCodec: metadata.codec,
        sampleRate: metadata.sampleRate,
        channels: metadata.channels,
      );
      for (var index = 0; index < frames.length; index++) {
        try {
          validator.transcode(frames[index]);
        } catch (error) {
          throw _InvalidWal(
            'unable to decode Opus frame $index',
            cause: error,
          );
        }
      }
    }
    final wav = transcoder.transcodeFrames(frames);
    if (wav.length <= 44) {
      throw _InvalidWal(
        'audio WAL produced no decodable audio',
      );
    }
    return wav;
  }

  List<Uint8List> _parseFrames(Uint8List data) {
    final frames = <Uint8List>[];
    var offset = 0;
    while (offset < data.length) {
      if (data.length - offset < 4) {
        throw _InvalidWal('truncated WAL frame header');
      }
      final length = ByteData.sublistView(data, offset, offset + 4).getUint32(0, Endian.little);
      offset += 4;
      if (length == 0 || length > data.length - offset) {
        throw _InvalidWal('invalid WAL frame length');
      }
      frames.add(Uint8List.sublistView(data, offset, offset + length));
      offset += length;
    }
    if (frames.isEmpty) throw _InvalidWal('empty audio WAL');
    return frames;
  }

  Future<String?> journalKeyFor(List<File> files, String? conversationId) async {
    await _ensureJournal();
    if (_journal.isEmpty) return null;
    final hash = await batchKey(files, conversationId);
    return _journal.containsKey(hash) ? hash : null;
  }

  Future<String> batchKey(List<File> files, String? conversationId) async {
    final output = _DigestSink();
    final input = sha256.startChunkedConversion(output);
    void addText(String value) => input.add(utf8.encode(value));
    addText('conversation:${conversationId ?? ''}\n');
    for (final file in files) {
      final name = p.basename(file.path);
      final length = await file.length();
      addText('file:$name:$length\n');
      final handle = await file.open();
      try {
        final buffer = Uint8List(64 * 1024);
        while (true) {
          final count = await handle.readInto(buffer);
          if (count == 0) break;
          input.add(buffer.sublist(0, count));
        }
      } finally {
        await handle.close();
      }
    }
    input.close();
    return output.value.toString();
  }

  Future<({String sessionId, DateTime createdAt})> _createSession(
    _RecordingMetadata first,
    String? conversationId,
    int chunkDurationSeconds,
  ) async {
    final payload = <String, dynamic>{
      'deviceId': first.deviceId,
      'sourceCodec': first.codec.toString(),
      'sampleRate': first.sampleRate,
      'channels': first.channels,
      'chunkDurationSeconds': chunkDurationSeconds,
      'recordedAt': first.recordedAt.toIso8601String(),
    };
    if (conversationId != null && conversationId.trim().isNotEmpty) {
      payload['sourceConversationId'] = conversationId.trim();
    }
    final response = await _request(
      operation: 'create upload session',
      timeout: requestTimeout,
      send: () => _client.post(
        _uri('/v1/upload-sessions'),
        headers: _authHeaders,
        body: jsonEncode(payload),
      ),
    );
    final body = _decodeObject(response, 'create upload session');
    final sessionId = body['sessionId'] ?? body['session_id'];
    if (sessionId is! String || sessionId.isEmpty) {
      throw BrainbaseOfflineSyncException('create upload session response omitted sessionId', cause: body);
    }
    final createdAtValue = _stringValue(body, const ['createdAt', 'created_at']);
    final createdAt = (createdAtValue == null ? null : DateTime.tryParse(createdAtValue)?.toUtc()) ?? _clock().toUtc();
    return (sessionId: sessionId, createdAt: createdAt);
  }

  Future<Map<String, dynamic>> _presign({
    required String sessionId,
    required int sequence,
    required String digest,
    required int byteLength,
  }) async {
    final response = await _request(
      operation: 'presign audio chunk',
      timeout: requestTimeout,
      send: () => _client.post(
        _uri('/v1/upload-sessions/${Uri.encodeComponent(sessionId)}/chunks/$sequence/presign'),
        headers: _authHeaders,
        body: jsonEncode({
          'sha256': digest,
          'byteLength': byteLength,
          'contentType': 'audio/wav',
        }),
      ),
    );
    return _decodeObject(response, 'presign audio chunk');
  }

  Future<void> _putWav(Uri putUrl, Uint8List wav, String digest) async {
    final response = await _request(
      operation: 'upload audio chunk',
      timeout: uploadTimeout,
      authenticated: false,
      send: () => _client.put(
        putUrl,
        headers: {
          'content-type': 'audio/wav',
          'x-amz-meta-sha256': digest,
        },
        body: wav,
      ),
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _responseException(response, 'upload audio chunk');
    }
  }

  Future<void> _complete(String sessionId, int sequence) async {
    final response = await _request(
      operation: 'complete audio chunk',
      timeout: requestTimeout,
      send: () => _client.post(
        _uri('/v1/upload-sessions/${Uri.encodeComponent(sessionId)}/chunks/$sequence/complete'),
        headers: _authHeaders,
      ),
    );
    _decodeObject(response, 'complete audio chunk');
  }

  Future<void> _finalize(String sessionId) async {
    final response = await _request(
      operation: 'finalize upload session',
      timeout: requestTimeout,
      send: () => _client.post(
        _uri('/v1/upload-sessions/${Uri.encodeComponent(sessionId)}/finalize'),
        headers: _authHeaders,
      ),
    );
    final body = _decodeObject(response, 'finalize upload session');
    if (body['queued'] != true) {
      throw BrainbaseOfflineSyncException(
        'finalize upload session was not acknowledged as queued',
        cause: body,
      );
    }
  }

  Future<http.Response> _request({
    required String operation,
    required Duration timeout,
    required Future<http.Response> Function() send,
    bool authenticated = true,
  }) async {
    if (authenticated) _throwAuthCooldownIfActive(operation);
    try {
      final response = await send().timeout(timeout);
      if (response.statusCode == 401 || response.statusCode == 403) {
        _authFailureUntil = _clock().add(authFailureCooldown);
        _authFailureStatus = response.statusCode;
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw _responseException(response, operation);
      }
      return response;
    } on BrainbaseOfflineSyncException {
      rethrow;
    } on TimeoutException catch (error) {
      throw BrainbaseOfflineSyncException('$operation timed out', cause: error);
    } on IOException catch (error) {
      throw BrainbaseOfflineSyncException('$operation failed', cause: error);
    } catch (error) {
      throw BrainbaseOfflineSyncException('$operation failed', cause: error);
    }
  }

  BrainbaseOfflineSyncException _responseException(http.Response response, String operation) {
    return BrainbaseOfflineSyncException(
      '$operation failed with HTTP ${response.statusCode}',
      statusCode: response.statusCode,
      retryAfterSeconds: _retryAfter(response),
      cause: response.body,
    );
  }

  Map<String, dynamic> _decodeObject(http.Response response, String operation) {
    if (response.body.trim().isEmpty) return <String, dynamic>{};
    try {
      final value = jsonDecode(response.body);
      if (value is Map) {
        return value.map<String, dynamic>((key, value) => MapEntry(key.toString(), value));
      }
      throw const FormatException('expected JSON object');
    } catch (error) {
      throw BrainbaseOfflineSyncException('$operation returned invalid JSON', cause: error);
    }
  }

  BrainbaseOfflineStatus _parseStatus(
    Map<String, dynamic> body, {
    required int httpStatus,
    DateTime? serverTime,
  }) {
    final session = _asMap(body['session']) ?? body;
    final id = _stringValue(session, const ['id', 'sessionId', 'session_id']);
    if (id == null || id.isEmpty) {
      throw BrainbaseOfflineSyncException('transcript session response omitted session id');
    }
    final status = _stringValue(session, const ['status']) ?? 'unknown';
    final chunkCount =
        _intValue(session, const ['chunkCount', 'chunk_count']) ?? (_asList(body['chunks'])?.length ?? 0);
    final chunks = _asList(body['chunks']) ?? const <dynamic>[];
    final ordered = chunks.whereType<Map>().toList()
      ..sort((a, b) =>
          (_intValue(_asMap(a), const ['sequence']) ?? 0).compareTo(_intValue(_asMap(b), const ['sequence']) ?? 0));
    final transcript = ordered
        .map((chunk) => _asMap(chunk)?['text'])
        .whereType<String>()
        .where((text) => text.trim().isNotEmpty)
        .join('\n');
    final createdAtValue = _stringValue(session, const ['createdAt', 'created_at']);
    final recordedAtValue = _stringValue(session, const ['recordedAt', 'recorded_at']);
    return BrainbaseOfflineStatus(
      sessionId: id,
      status: status,
      chunkCount: chunkCount,
      createdAt: createdAtValue == null ? null : DateTime.tryParse(createdAtValue)?.toUtc(),
      serverTime: serverTime,
      recordedAt: recordedAtValue == null ? null : DateTime.tryParse(recordedAtValue),
      transcript: transcript,
      conversationId: _stringValue(session, const ['sourceConversationId', 'source_conversation_id']),
      httpStatus: httpStatus,
    );
  }

  static DateTime? _parseHttpDate(String? value) {
    if (value == null || value.trim().isEmpty) return null;
    try {
      return HttpDate.parse(value.trim()).toUtc();
    } catch (_) {
      return null;
    }
  }

  Future<void> _ensureJournal() {
    return _journalInitialization ??= _initializeJournal();
  }

  Future<void> _initializeJournal() async {
    final directory = _configuredJournalDirectory ??
        Directory(p.join((await getApplicationSupportDirectory()).path, 'brainbase_offline_sync'));
    await directory.create(recursive: true);
    _journalFile = File(p.join(directory.path, _journalName));
    if (!await _journalFile!.exists()) return;
    final text = await _journalFile!.readAsString();
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) throw const FormatException('journal root is not an object');
      final version = decoded['version'];
      if (version != _journalVersion) throw FormatException('unsupported journal version: $version');
      final batches = _asMap(decoded['batches']);
      if (batches == null) throw const FormatException('journal batches are missing');
      _journal = <String, _JournalBatch>{};
      for (final entry in batches.entries) {
        final value = _asMap(entry.value);
        if (value == null) throw const FormatException('invalid journal batch');
        final sessionId = value['sessionId'];
        final sequenceList = value['completedSequences'];
        if (sessionId is! String || sessionId.isEmpty || sequenceList is! List) {
          throw const FormatException('invalid journal batch fields');
        }
        final rawCreatedAt = value['createdAt'];
        if (rawCreatedAt != null && rawCreatedAt is! String) {
          throw const FormatException('invalid journal batch createdAt');
        }
        final createdAt = rawCreatedAt is String ? DateTime.tryParse(rawCreatedAt)?.toUtc() : null;
        final rawResyncCount = value['resyncCount'];
        var resyncCount = 0;
        if (rawResyncCount != null) {
          if (rawResyncCount is! num || rawResyncCount < 0) {
            throw const FormatException('invalid journal batch resyncCount');
          }
          resyncCount = rawResyncCount.toInt();
        }
        _journal[entry.key] = _JournalBatch(
          sessionId: sessionId,
          completedSequences: sequenceList.whereType<num>().map((value) => value.toInt()).toSet(),
          createdAt: createdAt,
          resyncCount: resyncCount,
        );
      }
    } catch (error) {
      throw BrainbaseOfflineSyncException('offline sync journal is corrupt', cause: error);
    }
  }

  Future<void> _saveJournal() async {
    final journalFile = _journalFile;
    if (journalFile == null) throw StateError('journal is not initialized');
    final body = jsonEncode({
      'version': _journalVersion,
      'batches': {
        for (final entry in _journal.entries)
          entry.key: {
            'sessionId': entry.value.sessionId,
            'completedSequences': entry.value.completedSequences.toList()..sort(),
            if (entry.value.createdAt != null) 'createdAt': entry.value.createdAt!.toUtc().toIso8601String(),
            if (entry.value.resyncCount > 0) 'resyncCount': entry.value.resyncCount,
          },
      },
    });
    final temporary = File('${journalFile.path}.tmp');
    await temporary.writeAsString(body, flush: true);
    await temporary.rename(journalFile.path);
  }

  void _throwAuthCooldownIfActive(String operation) {
    final until = _authFailureUntil;
    if (until == null || _clock().isAfter(until)) return;
    final seconds = math.max(1, until.difference(_clock()).inSeconds);
    throw BrainbaseOfflineSyncException(
      '$operation skipped after recent authentication failure',
      statusCode: _authFailureStatus,
      retryAfterSeconds: seconds,
    );
  }

  void _reportProgress(
    BrainbaseOfflineUploadProgress? callback,
    int sent,
    int total,
    Stopwatch stopwatch,
  ) {
    if (callback == null) return;
    final elapsedSeconds = stopwatch.elapsedMicroseconds / Duration.microsecondsPerSecond;
    final double speed = elapsedSeconds <= 0 ? 0.0 : sent / 1024 / elapsedSeconds;
    callback(sent, total, speed);
  }

  Map<String, String> get _authHeaders => {
        'authorization': 'Bearer $token',
        'content-type': 'application/json',
      };

  Uri _uri(String path) => _baseUri.resolve(path.startsWith('/') ? path.substring(1) : path);

  static Uri _parseBaseUrl(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw ArgumentError.value(value, 'baseUrl', 'must be an absolute URL');
    }
    final normalized = value.trim().endsWith('/') ? value.trim() : '${value.trim()}/';
    return Uri.parse(normalized);
  }

  static String _normalizeSessionId(String sessionId) =>
      sessionId.startsWith('cloudflare:') ? sessionId.substring('cloudflare:'.length) : sessionId;

  static int? _retryAfter(http.Response response) {
    final value = response.headers['retry-after'];
    return value == null ? null : int.tryParse(value);
  }

  static Map<String, dynamic>? _asMap(dynamic value) {
    if (value is! Map) return null;
    return value.map<String, dynamic>((key, value) => MapEntry(key.toString(), value));
  }

  static List<dynamic>? _asList(dynamic value) => value is List ? value : null;

  static String? _stringValue(Map<String, dynamic>? value, List<String> keys) {
    if (value == null) return null;
    for (final key in keys) {
      final candidate = value[key];
      if (candidate is String) return candidate;
    }
    return null;
  }

  static int? _intValue(Map<String, dynamic>? value, List<String> keys) {
    if (value == null) return null;
    for (final key in keys) {
      final candidate = value[key];
      if (candidate is num) return candidate.toInt();
      if (candidate is String) return int.tryParse(candidate);
    }
    return null;
  }
}

class _InvalidWal extends BrainbaseOfflineSyncException {
  _InvalidWal(super.message, {super.cause});

  @override
  String get diagnostic => 'validate audio WAL ($message)';
}

class _RecordingMetadata {
  const _RecordingMetadata({
    required this.file,
    required this.deviceId,
    required this.codec,
    required this.sampleRate,
    required this.channels,
    required this.frameSize,
    required this.recordedAt,
    required this.byteLength,
  });

  final File file;
  final String deviceId;
  final BleAudioCodec codec;
  final int sampleRate;
  final int channels;
  final int frameSize;
  final DateTime recordedAt;
  final int byteLength;
}

class _JournalBatch {
  _JournalBatch({
    required this.sessionId,
    required this.completedSequences,
    this.createdAt,
    this.resyncCount = 0,
  });

  final String sessionId;
  Set<int> completedSequences;
  final DateTime? createdAt;
  final int resyncCount;
}

class _DigestSink implements Sink<Digest> {
  Digest? _digest;

  Digest get value {
    final digest = _digest;
    if (digest == null) throw StateError('digest sink was not closed');
    return digest;
  }

  @override
  void add(Digest digest) {
    if (_digest != null) throw StateError('digest sink received more than one value');
    _digest = digest;
  }

  @override
  void close() {}
}
