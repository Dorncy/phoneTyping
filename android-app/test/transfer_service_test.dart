import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phone_typing/core/app_theme.dart';
import 'package:phone_typing/core/backoff.dart';
import 'package:phone_typing/core/connection_manager.dart';
import 'package:phone_typing/core/discovery_service.dart';
import 'package:phone_typing/core/models.dart';
import 'package:phone_typing/core/storage_service.dart';
import 'package:phone_typing/core/transfer_service.dart';
import 'package:phone_typing/core/wss_client.dart';
import 'package:phone_typing/features/home/home_page.dart';
import 'package:phone_typing/features/settings/settings_page.dart';
import 'package:phone_typing/features/transfer/transfer_page.dart';
import 'package:phone_typing/service/background_monitor.dart';
import 'package:shared_preferences/shared_preferences.dart';

/**
 * Recorded HTTP request captured by _TransferFakeHttpClient.
 */
class _CapturedHttpRequest {
  _CapturedHttpRequest({
    required this.method,
    required this.uri,
    required this.headers,
    required this.bodyBytes,
  });

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final Uint8List bodyBytes;
}

/**
 * Scripted HTTP reply returned by _TransferFakeHttpClient.
 */
class _ScriptedHttpReply {
  const _ScriptedHttpReply({
    required this.statusCode,
    this.bodyBytes = const <int>[],
    this.headers = const <String, String>{},
  });

  final int statusCode;
  final List<int> bodyBytes;
  final Map<String, String> headers;
}

class _FakeHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _map = <String, List<String>>{};

  _FakeHttpHeaders([Map<String, String> initial = const <String, String>{}]) {
    initial.forEach((k, v) {
      _map[k.toLowerCase()] = <String>[v];
    });
  }

  Map<String, String> toSingleValueMap() {
    final out = <String, String>{};
    _map.forEach((k, v) {
      if (v.isNotEmpty) {
        out[k] = v.first;
      }
    });
    return out;
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _map[name.toLowerCase()] = <String>[value.toString()];
  }

  @override
  String? value(String name) {
    final values = _map[name.toLowerCase()];
    if (values == null || values.isEmpty) {
      return null;
    }
    return values.first;
  }

  @override
  List<String>? operator [](String name) => _map[name.toLowerCase()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpResponse extends Stream<List<int>> implements HttpClientResponse {
  _FakeHttpResponse(this._reply);

  final _ScriptedHttpReply _reply;
  late final _FakeHttpHeaders _headers = _FakeHttpHeaders(_reply.headers);

  @override
  int get statusCode => _reply.statusCode;

  @override
  int get contentLength => _reply.bodyBytes.length;

  @override
  HttpHeaders get headers => _headers;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final chunks = <List<int>>[];
    const step = 4096;
    for (var i = 0; i < _reply.bodyBytes.length; i += step) {
      final end = (i + step < _reply.bodyBytes.length)
          ? i + step
          : _reply.bodyBytes.length;
      chunks.add(_reply.bodyBytes.sublist(i, end));
    }
    return Stream<List<int>>.fromIterable(chunks).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpRequest implements HttpClientRequest {
  _FakeHttpRequest({
    required this.method,
    required this.uri,
    required this.onComplete,
  });

  @override
  final String method;

  @override
  final Uri uri;

  final Future<_ScriptedHttpReply> Function(_CapturedHttpRequest req) onComplete;
  final _FakeHttpHeaders _headers = _FakeHttpHeaders();
  final BytesBuilder _body = BytesBuilder(copy: false);

  @override
  bool followRedirects = true;

  @override
  HttpHeaders get headers => _headers;

  @override
  void add(List<int> data) {
    _body.add(data);
  }

  @override
  Future<HttpClientResponse> close() async {
    final captured = _CapturedHttpRequest(
      method: method,
      uri: uri,
      headers: _headers.toSingleValueMap(),
      bodyBytes: _body.toBytes(),
    );
    final reply = await onComplete(captured);
    return _FakeHttpResponse(reply);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TransferFakeHttpClient implements HttpClient {
  _TransferFakeHttpClient(this._handler);

  final Future<_ScriptedHttpReply> Function(_CapturedHttpRequest req) _handler;
  bool closed = false;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    return _FakeHttpRequest(
      method: method,
      uri: url,
      onComplete: _handler,
    );
  }

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);

  @override
  void close({bool force = false}) {
    closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/**
 * In-memory fake MediaPlatformBridge supporting deterministic chunked reads, Share Sheet events, and MediaStore saves.
 */
class _FakeMediaBridge implements MediaPlatformBridge {
  _FakeMediaBridge({
    required this.cacheDir,
    Map<String, Uint8List>? uriContents,
  }) : _uriContents = uriContents ?? <String, Uint8List>{};

  final Directory cacheDir;
  final Map<String, Uint8List> _uriContents;
  List<PickedMediaItem> nextPickMediaResult = const <PickedMediaItem>[];
  List<PickedMediaItem> nextPickFilesResult = const <PickedMediaItem>[];
  Object? nextPickMediaError;
  Object? nextPickFilesError;
  List<PickedMediaItem> coldSharedItems = const <PickedMediaItem>[];
  void Function(List<PickedMediaItem> items)? _sharedHandler;
  final List<Map<String, dynamic>> savedDownloads = <Map<String, dynamic>>[];
  final Map<String, MediaPreviewData?> previewResults =
      <String, MediaPreviewData?>{};
  final Map<String, Completer<MediaPreviewData?>> pendingPreviewCompleters =
      <String, Completer<MediaPreviewData?>>{};
  final List<String> previewLoadCalls = <String>[];
  int cleanupCalls = 0;

  void pushWarmSharedItems(List<PickedMediaItem> items) {
    _sharedHandler?.call(items);
  }

  @override
  Future<List<PickedMediaItem>> pickMedia() async {
    final err = nextPickMediaError;
    if (err != null) {
      throw err;
    }
    return nextPickMediaResult;
  }

  @override
  Future<List<PickedMediaItem>> pickFiles() async {
    final err = nextPickFilesError;
    if (err != null) {
      throw err;
    }
    return nextPickFilesResult;
  }

  @override
  Future<Uint8List> readUriChunk({
    required String uri,
    required int offset,
    required int length,
  }) async {
    final data = _uriContents[uri];
    if (data == null || offset >= data.length) {
      return Uint8List(0);
    }
    final end = (offset + length < data.length) ? offset + length : data.length;
    return Uint8List.sublistView(data, offset, end);
  }

  @override
  Future<List<PickedMediaItem>> consumeSharedItems() async {
    final result = List<PickedMediaItem>.from(coldSharedItems);
    coldSharedItems = const <PickedMediaItem>[];
    return result;
  }

  @override
  void setOnSharedItemsHandler(
    void Function(List<PickedMediaItem> items)? handler,
  ) {
    _sharedHandler = handler;
  }

  @override
  Future<String> saveDownloadedFile({
    required String sourcePath,
    required String fileName,
    required String mime,
    required TransferMediaKind kind,
  }) async {
    final file = File(sourcePath);
    final bytes = await file.readAsBytes();
    savedDownloads.add(<String, dynamic>{
      'sourcePath': sourcePath,
      'fileName': fileName,
      'mime': mime,
      'kind': kind.wireValue,
      'bytes': bytes,
    });
    if (await file.exists()) {
      await file.delete();
    }
    final folder = switch (kind) {
      TransferMediaKind.photo => 'Pictures/phoneTyping',
      TransferMediaKind.video => 'Movies/phoneTyping',
      TransferMediaKind.file => 'Downloads/phoneTyping',
    };
    return '$folder/$fileName';
  }

  @override
  Future<String> getTransferCacheDir() async {
    if (!await cacheDir.exists()) {
      await cacheDir.create(recursive: true);
    }
    return cacheDir.path;
  }

  @override
  Future<int> cleanupOldTransfers() async {
    cleanupCalls++;
    return 0;
  }

  @override
  Future<MediaPreviewData?> loadMediaPreview({
    required String uri,
    required TransferMediaKind kind,
    int maxSizePx = 720,
  }) async {
    previewLoadCalls.add(uri);
    final pending = pendingPreviewCompleters[uri];
    if (pending != null) {
      return pending.future;
    }
    return previewResults[uri];
  }
}

/**
 * Scriptable fake WSS transport supporting auth_ok policy injection and live transfer frames.
 */
class _TransferFakeTransport implements TransportClient {
  _TransferFakeTransport({
    this.initialPcToPhone = false,
    this.initialReceiveDir = r'C:\Users\Test\Downloads\phoneTyping',
    this.initialChunkSizeBytes = 65536,
  });

  final bool initialPcToPhone;
  final String initialReceiveDir;
  final int initialChunkSizeBytes;
  final List<ProtocolEnvelope> sent = <ProtocolEnvelope>[];
  final StreamController<ProtocolEnvelope> _incoming =
      StreamController<ProtocolEnvelope>.broadcast(sync: true);
  final Completer<void> _done = Completer<void>();
  bool _open = true;

  void push(ProtocolEnvelope envelope) {
    if (!_incoming.isClosed) {
      _incoming.add(envelope);
    }
  }

  @override
  Stream<ProtocolEnvelope> get messages => _incoming.stream;

  @override
  Future<void> get done => _done.future;

  @override
  bool get isOpen => _open;

  @override
  Future<void> send(ProtocolEnvelope envelope) async {
    sent.add(envelope);
    if (envelope.type == 'auth') {
      push(
        ProtocolEnvelope(
          type: 'auth_ok',
          msgId: 'auth-ok-transfer',
          ts: envelope.ts + 1,
          payload: <String, dynamic>{
            'device_id': 'pc-transfer-1',
            'pc_name': '桌面電腦',
            'server_version': '3.0.0',
            'channel': envelope.payload['channel'],
            'capabilities': const <String>[kMediaTransferCapability],
            'transfer_policy': <String, dynamic>{
              'phone_to_pc': true,
              'pc_to_phone': initialPcToPhone,
              'receive_dir': initialReceiveDir,
              'organize_by_type': false,
              'max_file_bytes': kTransferMaxFileBytes,
              'chunk_size_bytes': initialChunkSizeBytes,
            },
          },
        ),
      );
    }
  }

  @override
  Future<void> close() async {
    _open = false;
    if (!_done.isCompleted) {
      _done.complete();
    }
    if (!_incoming.isClosed) {
      await _incoming.close();
    }
  }
}

class _NoopDiscovery implements DiscoveryServiceBase {
  @override
  Future<List<DiscoveryResponse>> discover({
    String? targetDeviceId,
    String? expectedCertSha256,
    Duration timeout = const Duration(milliseconds: 1500),
  }) async {
    return const <DiscoveryResponse>[];
  }
}

class _NoopDriver implements ForegroundTaskDriver {
  @override
  bool get isSupportedPlatform => false;

  @override
  void initialize() {}

  @override
  Future<void> ensureNotificationPermission() async {}

  @override
  Future<bool> isRunning() async => false;

  @override
  Future<bool> startService(MonitorNotificationContent content) async => true;

  @override
  Future<bool> updateService(MonitorNotificationContent content) async => true;

  @override
  Future<bool> stopService() async => true;
}

void main() {
  const validSha =
      '00112233445566778899AABBCCDDEEFF00112233445566778899AABBCCDDEEFF';
  const pairedPc = PairedPc(
    deviceId: 'pc-transfer-1',
    pcName: '桌面電腦',
    port: 17890,
    token: 'tok-transfer-secret',
    certSha256: validSha,
    ips: <String>['192.168.1.88'],
    lastConnectedIp: '192.168.1.88',
  );

  Uint8List makeDeterministicBytes(int length, int seed) {
    final rng = Random(seed);
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = rng.nextInt(256);
    }
    return out;
  }

  group('TransferService core engine', () {
    late Directory tempDir;

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tempDir = await Directory.systemTemp.createTemp('phonetyping_tx_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test(
      'uploads file in sequential chunks with on-the-fly SHA-256 verification',
      () async {
        final storage = await StorageService.create();
        final transport = _TransferFakeTransport(initialChunkSizeBytes: 65536);
        final manager = ConnectionManager(
          clientId: 'android-tx-1',
          initialPairedPc: pairedPc,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(1)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);
        await manager.connect();

        // Verify auth frame advertised capabilities & allow_receive_from_pc=false by default.
        final authFrame = transport.sent.firstWhere((e) => e.type == 'auth');
        expect(authFrame.payload['capabilities'], <String>[kMediaTransferCapability]);
        expect(authFrame.payload['allow_receive_from_pc'], isFalse);

        final fileBytes = makeDeterministicBytes(150000, 42);
        final expectedSha = sha256.convert(fileBytes).toString().toLowerCase();
        const mediaUri = 'content://media/external/images/101';

        final bridge = _FakeMediaBridge(
          cacheDir: tempDir,
          uriContents: <String, Uint8List>{mediaUri: fileBytes},
        );

        final requests = <_CapturedHttpRequest>[];
        final receivedChunks = <int, Uint8List>{};
        String? completedSha;

        var clockMs = 1700000000000;
        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
          now: () {
            clockMs += 250;
            return DateTime.fromMillisecondsSinceEpoch(clockMs);
          },
          httpClientFactory: ({
            required String expectedCertSha256,
            required Duration timeout,
          }) {
            expect(expectedCertSha256, validSha);
            return _TransferFakeHttpClient((req) async {
              requests.add(req);
              if (req.method == 'POST' &&
                  req.uri.path == '/api/v1/transfer/upload/init') {
                expect(req.headers['x-client-id'], 'android-tx-1');
                expect(req.headers['authorization'], 'Bearer tok-transfer-secret');
                return _ScriptedHttpReply(
                  statusCode: 200,
                  bodyBytes: utf8.encode(
                    jsonEncode(<String, dynamic>{
                      'transfer_id': 'up-001',
                      'ticket': 'ticket-up-001',
                      'accepted_offset': 0,
                      'chunk_size_bytes': 65536,
                    }),
                  ),
                );
              }
              if (req.method == 'PUT' &&
                  req.uri.path == '/api/v1/transfer/upload/up-001/chunk') {
                expect(req.headers['authorization'], 'Bearer ticket-up-001');
                final offset = int.parse(req.uri.queryParameters['offset']!);
                receivedChunks[offset] = req.bodyBytes;
                return const _ScriptedHttpReply(statusCode: 200);
              }
              if (req.method == 'POST' &&
                  req.uri.path == '/api/v1/transfer/upload/up-001/complete') {
                expect(req.headers['authorization'], 'Bearer ticket-up-001');
                final decoded =
                    jsonDecode(utf8.decode(req.bodyBytes)) as Map<String, dynamic>;
                completedSha = decoded['sha256'] as String?;
                return _ScriptedHttpReply(
                  statusCode: 200,
                  bodyBytes: utf8.encode(jsonEncode(<String, dynamic>{'state': 'completed'})),
                );
              }
              return const _ScriptedHttpReply(statusCode: 404);
            });
          },
        );
        addTearDown(service.dispose);

        await service.enqueuePickedItems(<PickedMediaItem>[
          PickedMediaItem(
            uri: mediaUri,
            name: 'IMG_4021.jpg',
            size: fileBytes.length,
            mime: 'image/jpeg',
            kind: TransferMediaKind.photo,
          ),
        ]);
        await service.idle;

        expect(service.items.length, 1);
        final item = service.items.first;
        expect(item.state, TransferItemState.completed);
        expect(item.bytesDone, fileBytes.length);
        expect(item.computedSha256, expectedSha);
        expect(completedSha, expectedSha);

        // 150,000 bytes with 65,536 chunk size -> offsets 0, 65536, 131072.
        expect(receivedChunks.keys.toList()..sort(), <int>[0, 65536, 131072]);
        final reassembled = BytesBuilder();
        for (final offset in <int>[0, 65536, 131072]) {
          reassembled.add(receivedChunks[offset]!);
        }
        expect(reassembled.toBytes(), fileBytes);
        expect(requests.length, 5); // init + 3 chunks + complete
      },
    );

    test(
      'resumes upload from server accepted_offset while computing full-file SHA-256',
      () async {
        final storage = await StorageService.create();
        final transport = _TransferFakeTransport();
        final manager = ConnectionManager(
          clientId: 'android-tx-resume',
          initialPairedPc: pairedPc,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(2)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);
        await manager.connect();

        final fileBytes = makeDeterministicBytes(140000, 99);
        final expectedSha = sha256.convert(fileBytes).toString().toLowerCase();
        const mediaUri = 'content://media/external/video/202';

        final bridge = _FakeMediaBridge(
          cacheDir: tempDir,
          uriContents: <String, Uint8List>{mediaUri: fileBytes},
        );

        final uploadedOffsets = <int>[];
        String? completedSha;

        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
          httpClientFactory: ({
            required String expectedCertSha256,
            required Duration timeout,
          }) {
            return _TransferFakeHttpClient((req) async {
              if (req.uri.path == '/api/v1/transfer/upload/init') {
                return _ScriptedHttpReply(
                  statusCode: 200,
                  bodyBytes: utf8.encode(
                    jsonEncode(<String, dynamic>{
                      'transfer_id': 'up-resume',
                      'ticket': 'ticket-resume',
                      'accepted_offset': 65536,
                      'chunk_size_bytes': 65536,
                    }),
                  ),
                );
              }
              if (req.uri.path == '/api/v1/transfer/upload/up-resume/chunk') {
                uploadedOffsets.add(int.parse(req.uri.queryParameters['offset']!));
                return const _ScriptedHttpReply(statusCode: 200);
              }
              if (req.uri.path == '/api/v1/transfer/upload/up-resume/complete') {
                final decoded =
                    jsonDecode(utf8.decode(req.bodyBytes)) as Map<String, dynamic>;
                completedSha = decoded['sha256'] as String?;
                return const _ScriptedHttpReply(statusCode: 200);
              }
              return const _ScriptedHttpReply(statusCode: 404);
            });
          },
        );
        addTearDown(service.dispose);

        await service.enqueuePickedItems(<PickedMediaItem>[
          PickedMediaItem(
            uri: mediaUri,
            name: 'clip.mp4',
            size: fileBytes.length,
            mime: 'video/mp4',
            kind: TransferMediaKind.video,
          ),
        ]);
        await service.idle;

        expect(uploadedOffsets, <int>[65536, 131072]);
        expect(completedSha, expectedSha);
        expect(service.items.first.state, TransferItemState.completed);
      },
    );

    test(
      'cancels an in-flight upload with DELETE and allows retrying cleanly',
      () async {
        final storage = await StorageService.create();
        final transport = _TransferFakeTransport();
        final manager = ConnectionManager(
          clientId: 'android-tx-cancel',
          initialPairedPc: pairedPc,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(3)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);
        await manager.connect();

        final fileBytes = makeDeterministicBytes(140000, 7);
        const mediaUri = 'content://media/external/file/303';
        final bridge = _FakeMediaBridge(
          cacheDir: tempDir,
          uriContents: <String, Uint8List>{mediaUri: fileBytes},
        );

        final firstChunkStarted = Completer<void>();
        final allowChunkFinish = Completer<void>();
        var deleteCalled = false;
        var attempt = 0;

        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
          httpClientFactory: ({
            required String expectedCertSha256,
            required Duration timeout,
          }) {
            return _TransferFakeHttpClient((req) async {
              if (req.uri.path == '/api/v1/transfer/upload/init') {
                attempt++;
                return _ScriptedHttpReply(
                  statusCode: 200,
                  bodyBytes: utf8.encode(
                    jsonEncode(<String, dynamic>{
                      'transfer_id': 'up-cancel-$attempt',
                      'ticket': 'ticket-cancel-$attempt',
                      'accepted_offset': 0,
                      'chunk_size_bytes': 65536,
                    }),
                  ),
                );
              }
              if (req.method == 'PUT' && req.uri.path.endsWith('/chunk')) {
                if (attempt == 1 && !firstChunkStarted.isCompleted) {
                  firstChunkStarted.complete();
                  await allowChunkFinish.future;
                }
                return const _ScriptedHttpReply(statusCode: 200);
              }
              if (req.method == 'DELETE' &&
                  req.uri.path == '/api/v1/transfer/upload/up-cancel-1') {
                deleteCalled = true;
                return const _ScriptedHttpReply(statusCode: 200);
              }
              if (req.uri.path.endsWith('/complete')) {
                return const _ScriptedHttpReply(statusCode: 200);
              }
              return const _ScriptedHttpReply(statusCode: 404);
            });
          },
        );
        addTearDown(service.dispose);

        await service.enqueuePickedItems(<PickedMediaItem>[
          PickedMediaItem(
            uri: mediaUri,
            name: 'archive.zip',
            size: fileBytes.length,
            mime: 'application/zip',
            kind: TransferMediaKind.file,
          ),
        ]);

        await firstChunkStarted.future;
        final itemId = service.items.first.id;
        await service.cancelItem(itemId);
        allowChunkFinish.complete();
        await service.idle;

        expect(service.items.first.state, TransferItemState.cancelled);
        expect(deleteCalled, isTrue);

        // Retry completes on second attempt.
        await service.retryItem(itemId);
        await service.idle;
        expect(service.items.first.state, TransferItemState.completed);
      },
    );

    test(
      'auto-rejects incoming PC transfer_offer with pc_to_phone_disabled when allowReceiveFromPc is false',
      () async {
        final storage = await StorageService.create();
        expect(storage.loadAllowReceiveFromPc(), isFalse);
        expect(storage.loadConfirmBeforeReceiveFromPc(), isTrue);

        final transport = _TransferFakeTransport(initialPcToPhone: true);
        final manager = ConnectionManager(
          clientId: 'android-tx-reject',
          initialPairedPc: pairedPc,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(4)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);
        await manager.connect();

        var httpCalled = false;
        final bridge = _FakeMediaBridge(cacheDir: tempDir);
        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
          httpClientFactory: ({
            required String expectedCertSha256,
            required Duration timeout,
          }) {
            httpCalled = true;
            return _TransferFakeHttpClient(
              (_) async => const _ScriptedHttpReply(statusCode: 500),
            );
          },
        );
        addTearDown(service.dispose);

        final payloadBytes = makeDeterministicBytes(1024, 5);
        final fileSha = sha256.convert(payloadBytes).toString();
        transport.push(
          ProtocolEnvelope(
            type: 'transfer_offer',
            msgId: 'offer-blocked',
            ts: 1700000001000,
            payload: <String, dynamic>{
              'batch_id': 'batch-blocked',
              'ticket': 'dl-ticket-1',
              'items': <Map<String, dynamic>>[
                <String, dynamic>{
                  'transfer_id': 'dl-1',
                  'name': 'secret.pdf',
                  'size': payloadBytes.length,
                  'mime': 'application/pdf',
                  'kind': 'file',
                  'sha256': fileSha,
                },
              ],
            },
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(service.pendingIncomingOffers, isEmpty);
        expect(service.items, isEmpty);
        expect(httpCalled, isFalse);

        final decisions = transport.sent
            .where((e) => e.type == 'transfer_decision')
            .toList();
        expect(decisions.length, 1);
        expect(decisions.first.payload['batch_id'], 'batch-blocked');
        expect(decisions.first.payload['decision'], 'reject');
        expect(decisions.first.payload['reason'], 'pc_to_phone_disabled');
      },
    );

    test(
      'queues PC offer for confirmation when enabled, downloads with SHA-256 verification and saves to MediaStore',
      () async {
        final storage = await StorageService.create();
        await storage.saveAllowReceiveFromPc(true);
        await storage.saveConfirmBeforeReceiveFromPc(true);

        final transport = _TransferFakeTransport(initialPcToPhone: true);
        final manager = ConnectionManager(
          clientId: 'android-tx-accept',
          initialPairedPc: pairedPc,
          initialAllowReceiveFromPc: true,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(5)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);
        await manager.connect();

        final fileBytes = makeDeterministicBytes(32768, 123);
        final fileSha = sha256.convert(fileBytes).toString().toLowerCase();
        final bridge = _FakeMediaBridge(cacheDir: tempDir);

        var downloadRequestCount = 0;
        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
          httpClientFactory: ({
            required String expectedCertSha256,
            required Duration timeout,
          }) {
            return _TransferFakeHttpClient((req) async {
              if (req.method == 'GET' &&
                  req.uri.path == '/api/v1/transfer/download/dl-ok-1') {
                downloadRequestCount++;
                expect(req.headers['authorization'], 'Bearer dl-ticket-ok');
                return _ScriptedHttpReply(
                  statusCode: 200,
                  bodyBytes: fileBytes,
                );
              }
              return const _ScriptedHttpReply(statusCode: 404);
            });
          },
        );
        addTearDown(service.dispose);

        transport.push(
          ProtocolEnvelope(
            type: 'transfer_offer',
            msgId: 'offer-confirm-1',
            ts: 1700000002000,
            payload: <String, dynamic>{
              'batch_id': 'batch-ok',
              'ticket': 'dl-ticket-ok',
              'items': <Map<String, dynamic>>[
                <String, dynamic>{
                  'transfer_id': 'dl-ok-1',
                  'name': 'vacation.jpg',
                  'size': fileBytes.length,
                  'mime': 'image/jpeg',
                  'kind': 'photo',
                  'sha256': fileSha,
                },
              ],
            },
          ),
        );
        await Future<void>.delayed(Duration.zero);

        // Waiting for explicit user confirmation — no HTTP call yet.
        expect(service.pendingIncomingOffers.length, 1);
        expect(downloadRequestCount, 0);

        await service.acceptIncomingOffer('batch-ok');
        await service.idle;

        expect(service.pendingIncomingOffers, isEmpty);
        expect(downloadRequestCount, 1);
        expect(service.items.length, 1);
        expect(service.items.first.state, TransferItemState.completed);
        expect(service.items.first.savedPath, 'Pictures/phoneTyping/vacation.jpg');
        expect(bridge.savedDownloads.length, 1);
        expect(bridge.savedDownloads.first['bytes'], fileBytes);

        final acceptDecision = transport.sent.firstWhere(
          (e) => e.type == 'transfer_decision',
        );
        expect(acceptDecision.payload['batch_id'], 'batch-ok');
        expect(acceptDecision.payload['decision'], 'accept');

        final completedStatus = transport.sent.lastWhere(
          (e) => e.type == 'transfer_status',
        );
        expect(completedStatus.payload['transfer_id'], 'dl-ok-1');
        expect(completedStatus.payload['state'], 'completed');
      },
    );

    test(
      'rejects corrupted PC download on SHA-256 mismatch, deletes .part file, and never saves to MediaStore',
      () async {
        final storage = await StorageService.create();
        await storage.saveAllowReceiveFromPc(true);
        await storage.saveConfirmBeforeReceiveFromPc(false);

        final transport = _TransferFakeTransport(initialPcToPhone: true);
        final manager = ConnectionManager(
          clientId: 'android-tx-corrupt',
          initialPairedPc: pairedPc,
          initialAllowReceiveFromPc: true,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(6)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);
        await manager.connect();

        final expectedBytes = makeDeterministicBytes(8192, 55);
        final corruptedBytes = Uint8List.fromList(expectedBytes);
        corruptedBytes[100] ^= 0xFF;
        final expectedSha = sha256.convert(expectedBytes).toString().toLowerCase();

        final bridge = _FakeMediaBridge(cacheDir: tempDir);
        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
          httpClientFactory: ({
            required String expectedCertSha256,
            required Duration timeout,
          }) {
            return _TransferFakeHttpClient((req) async {
              if (req.method == 'GET' &&
                  req.uri.path == '/api/v1/transfer/download/dl-bad-1') {
                return _ScriptedHttpReply(
                  statusCode: 200,
                  bodyBytes: corruptedBytes,
                );
              }
              return const _ScriptedHttpReply(statusCode: 404);
            });
          },
        );
        addTearDown(service.dispose);

        transport.push(
          ProtocolEnvelope(
            type: 'transfer_offer',
            msgId: 'offer-bad-1',
            ts: 1700000003000,
            payload: <String, dynamic>{
              'batch_id': 'batch-bad',
              'ticket': 'dl-ticket-bad',
              'items': <Map<String, dynamic>>[
                <String, dynamic>{
                  'transfer_id': 'dl-bad-1',
                  'name': 'corrupted.bin',
                  'size': expectedBytes.length,
                  'mime': 'application/octet-stream',
                  'kind': 'file',
                  'sha256': expectedSha,
                },
              ],
            },
          ),
        );
        await Future<void>.delayed(Duration.zero);
        await service.idle;

        expect(service.items.length, 1);
        expect(service.items.first.state, TransferItemState.failed);
        expect(service.items.first.errorCode, 'SHA256_MISMATCH');
        expect(bridge.savedDownloads, isEmpty);

        // Staging .part file must be deleted on mismatch.
        final partFile = File('${tempDir.path}${Platform.pathSeparator}dl_dl-bad-1.part');
        expect(await partFile.exists(), isFalse);

        final failedStatus = transport.sent.lastWhere(
          (e) => e.type == 'transfer_status',
        );
        expect(failedStatus.payload['state'], 'failed');
        expect(failedStatus.payload['error_code'], 'SHA256_MISMATCH');
      },
    );

    test(
      'resumes partial PC download with Range header and verifies full SHA-256',
      () async {
        final storage = await StorageService.create();
        await storage.saveAllowReceiveFromPc(true);
        await storage.saveConfirmBeforeReceiveFromPc(false);

        final transport = _TransferFakeTransport(initialPcToPhone: true);
        final manager = ConnectionManager(
          clientId: 'android-tx-range',
          initialPairedPc: pairedPc,
          initialAllowReceiveFromPc: true,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(7)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);
        await manager.connect();

        final fullBytes = makeDeterministicBytes(16384, 77);
        final fullSha = sha256.convert(fullBytes).toString().toLowerCase();

        // Seed an existing 4096-byte .part file to simulate interrupted download.
        final partFile = File('${tempDir.path}${Platform.pathSeparator}dl_dl-range-1.part');
        await partFile.writeAsBytes(fullBytes.sublist(0, 4096));

        String? capturedRangeHeader;
        final bridge = _FakeMediaBridge(cacheDir: tempDir);
        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
          httpClientFactory: ({
            required String expectedCertSha256,
            required Duration timeout,
          }) {
            return _TransferFakeHttpClient((req) async {
              capturedRangeHeader = req.headers['range'];
              return _ScriptedHttpReply(
                statusCode: 206,
                headers: const <String, String>{
                  'content-range': 'bytes 4096-16383/16384',
                },
                bodyBytes: fullBytes.sublist(4096),
              );
            });
          },
        );
        addTearDown(service.dispose);

        transport.push(
          ProtocolEnvelope(
            type: 'transfer_offer',
            msgId: 'offer-range-1',
            ts: 1700000004000,
            payload: <String, dynamic>{
              'batch_id': 'batch-range',
              'ticket': 'dl-ticket-range',
              'items': <Map<String, dynamic>>[
                <String, dynamic>{
                  'transfer_id': 'dl-range-1',
                  'name': 'movie.mp4',
                  'size': fullBytes.length,
                  'mime': 'video/mp4',
                  'kind': 'video',
                  'sha256': fullSha,
                },
              ],
            },
          ),
        );
        await Future<void>.delayed(Duration.zero);
        await service.idle;

        expect(capturedRangeHeader, 'bytes=4096-');
        expect(service.items.first.state, TransferItemState.completed);
        expect(service.items.first.savedPath, 'Movies/phoneTyping/movie.mp4');
        expect(bridge.savedDownloads.first['bytes'], fullBytes);
      },
    );

    test(
      'stages picked media and files without starting HTTP upload, deduplicates by URI, and supports remove/clear',
      () async {
        final storage = await StorageService.create();
        final transport = _TransferFakeTransport();
        final manager = ConnectionManager(
          clientId: 'android-tx-stage',
          initialPairedPc: pairedPc,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(11)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);
        await manager.connect();

        var httpRequestCount = 0;
        final bridge = _FakeMediaBridge(cacheDir: tempDir);
        const photoItem = PickedMediaItem(
          uri: 'content://media/external/images/501',
          name: 'IMG_501.jpg',
          size: 4096,
          mime: 'image/jpeg',
          kind: TransferMediaKind.photo,
        );
        const videoItem = PickedMediaItem(
          uri: 'content://media/external/video/502',
          name: 'CLIP_502.mp4',
          size: 8192,
          mime: 'video/mp4',
          kind: TransferMediaKind.video,
        );
        const fileItem = PickedMediaItem(
          uri: 'content://documents/503',
          name: 'report.pdf',
          size: 2048,
          mime: 'application/pdf',
          kind: TransferMediaKind.file,
        );

        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
          httpClientFactory: ({
            required String expectedCertSha256,
            required Duration timeout,
          }) {
            return _TransferFakeHttpClient((_) async {
              httpRequestCount++;
              return const _ScriptedHttpReply(statusCode: 500);
            });
          },
        );
        addTearDown(service.dispose);

        var notifications = 0;
        service.addListener(() => notifications++);

        bridge.nextPickMediaResult = const <PickedMediaItem>[
          photoItem,
          videoItem,
          photoItem, // Duplicate within the same picker result.
        ];
        final mediaPickResult = await service.pickMediaToStage();
        expect(mediaPickResult.picked.length, 3);
        expect(mediaPickResult.addedCount, 2);
        expect(service.hasStagedItems, isTrue);
        expect(service.stagedItems.length, 2);
        expect(service.stagedTotalBytes, 4096 + 8192);
        expect(service.activeOrPendingBadgeCount, 2);
        expect(service.items, isEmpty);
        expect(httpRequestCount, 0);
        expect(notifications, 1);

        // Picking again with one duplicate and one new file only adds the new item.
        bridge.nextPickFilesResult = const <PickedMediaItem>[
          photoItem,
          fileItem,
        ];
        final filePickResult = await service.pickFilesToStage();
        expect(filePickResult.picked.length, 2);
        expect(filePickResult.addedCount, 1);
        expect(service.stagedItems.length, 3);
        expect(service.stagedTotalBytes, 4096 + 8192 + 2048);
        expect(service.activeOrPendingBadgeCount, 3);
        expect(httpRequestCount, 0);
        expect(notifications, 2);

        // Explicit stagePickedItems with only duplicates returns 0 and does not notify.
        expect(service.stagePickedItems(const <PickedMediaItem>[photoItem]), 0);
        expect(notifications, 2);

        // Removing a single item updates stagedItems and total bytes.
        service.removeStagedItem(videoItem.uri);
        expect(service.stagedItems.map((e) => e.uri).toList(), <String>[
          photoItem.uri,
          fileItem.uri,
        ]);
        expect(service.stagedTotalBytes, 4096 + 2048);
        expect(notifications, 3);

        // Clearing removes all remaining staged items.
        service.clearStagedItems();
        expect(service.hasStagedItems, isFalse);
        expect(service.stagedItems, isEmpty);
        expect(service.stagedTotalBytes, 0);
        expect(service.activeOrPendingBadgeCount, 0);
        expect(notifications, 4);
        expect(httpRequestCount, 0);
      },
    );

    test(
      'commitStagedItems preserves staged items and sends no HTTP requests when disconnected, then uploads after connecting',
      () async {
        final storage = await StorageService.create();
        final transport = _TransferFakeTransport(initialChunkSizeBytes: 65536);
        final manager = ConnectionManager(
          clientId: 'android-tx-commit-guard',
          initialPairedPc: pairedPc,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(12)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);

        final fileBytes = makeDeterministicBytes(4096, 33);
        const mediaUri = 'content://media/external/images/601';
        final bridge = _FakeMediaBridge(
          cacheDir: tempDir,
          uriContents: <String, Uint8List>{mediaUri: fileBytes},
        );

        var httpRequestCount = 0;
        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
          httpClientFactory: ({
            required String expectedCertSha256,
            required Duration timeout,
          }) {
            return _TransferFakeHttpClient((req) async {
              httpRequestCount++;
              if (req.method == 'POST' &&
                  req.uri.path == '/api/v1/transfer/upload/init') {
                return _ScriptedHttpReply(
                  statusCode: 200,
                  bodyBytes: utf8.encode(
                    jsonEncode(<String, dynamic>{
                      'transfer_id': 'up-commit-1',
                      'ticket': 'ticket-commit-1',
                      'accepted_offset': 0,
                      'chunk_size_bytes': 65536,
                    }),
                  ),
                );
              }
              if (req.method == 'PUT' &&
                  req.uri.path == '/api/v1/transfer/upload/up-commit-1/chunk') {
                return const _ScriptedHttpReply(statusCode: 200);
              }
              if (req.method == 'POST' &&
                  req.uri.path ==
                      '/api/v1/transfer/upload/up-commit-1/complete') {
                return const _ScriptedHttpReply(statusCode: 200);
              }
              return const _ScriptedHttpReply(statusCode: 404);
            });
          },
        );
        addTearDown(service.dispose);

        service.stagePickedItems(<PickedMediaItem>[
          PickedMediaItem(
            uri: mediaUri,
            name: 'offline_photo.jpg',
            size: fileBytes.length,
            mime: 'image/jpeg',
            kind: TransferMediaKind.photo,
          ),
        ]);

        // Disconnected: commitStagedItems must return 0 and preserve stagedItems.
        expect(manager.snapshot.isConnected, isFalse);
        final committedOffline = await service.commitStagedItems();
        expect(committedOffline, 0);
        expect(service.stagedItems.length, 1);
        expect(service.items, isEmpty);
        expect(httpRequestCount, 0);

        // Connect and commit: clears stagedItems and uploads completely without badge flickering to 0.
        await manager.connect();
        final badgeSnapshotsDuringCommit = <int>[];
        void recordBadge() {
          badgeSnapshotsDuringCommit.add(service.activeOrPendingBadgeCount);
        }

        service.addListener(recordBadge);
        final committedOnline = await service.commitStagedItems();
        service.removeListener(recordBadge);

        expect(committedOnline, 1);
        expect(badgeSnapshotsDuringCommit, isNotEmpty);
        expect(badgeSnapshotsDuringCommit.first, 1);
        expect(service.stagedItems, isEmpty);
        await service.idle;

        expect(service.items.length, 1);
        expect(service.items.first.state, TransferItemState.completed);
        expect(httpRequestCount, 3); // init + 1 chunk + complete
      },
    );

    test(
      'cold-start Share Sheet items enter stagedItems without auto-uploading and flag pending tab focus',
      () async {
        final storage = await StorageService.create();
        final transport = _TransferFakeTransport();
        final manager = ConnectionManager(
          clientId: 'android-tx-cold-share',
          initialPairedPc: pairedPc,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(13)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);
        await manager.connect();

        var httpRequestCount = 0;
        final bridge = _FakeMediaBridge(cacheDir: tempDir)
          ..coldSharedItems = const <PickedMediaItem>[
            PickedMediaItem(
              uri: 'content://media/external/images/701',
              name: 'cold_shared.png',
              size: 5120,
              mime: 'image/png',
              kind: TransferMediaKind.photo,
            ),
          ];

        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
          httpClientFactory: ({
            required String expectedCertSha256,
            required Duration timeout,
          }) {
            return _TransferFakeHttpClient((_) async {
              httpRequestCount++;
              return const _ScriptedHttpReply(statusCode: 500);
            });
          },
        );
        addTearDown(service.dispose);

        await service.initialize();

        expect(service.stagedItems.length, 1);
        expect(service.stagedItems.first.name, 'cold_shared.png');
        expect(service.items, isEmpty);
        expect(httpRequestCount, 0);
        expect(service.consumePendingShareFocus(), isTrue);
        expect(service.consumePendingShareFocus(), isFalse);
      },
    );
  });

  group('Transfer UI & Settings widget tests', () {
    late Directory tempDir;

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tempDir = await Directory.systemTemp.createTemp('phonetyping_ui_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    testWidgets(
      'SettingsPage syncs PC receive_dir live via auth_ok and transfer_policy_sync, and shows last synced when offline',
      (tester) async {
        final storage = await StorageService.create();
        final transport = _TransferFakeTransport(
          initialReceiveDir: r'D:\Media\PhoneInbox',
        );
        final manager = ConnectionManager(
          clientId: 'android-settings-dir',
          initialPairedPc: pairedPc,
          onPcReceiveDirUpdated: (dir) => storage.saveLastKnownPcReceiveDir(dir),
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(8)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);

        final bridge = _FakeMediaBridge(cacheDir: tempDir);
        final transferService = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
        );
        addTearDown(transferService.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildPhoneTypingTheme(),
            home: SettingsPage(
              connectionManager: manager,
              backgroundMonitorEnabled: true,
              textCommitMode: TextCommitMode.unicode,
              showShortcutPanel: false,
              onBackgroundMonitorChanged: (_) async {},
              onChannelPreferenceChanged: (_) async {},
              onTextCommitModeChanged: (_) async {},
              onShowShortcutPanelChanged: (_) async {},
              onClearPairing: () async {},
              transferService: transferService,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.byKey(const Key('pc_receive_dir_box')),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        // Offline and never synced yet.
        expect(find.text('尚未連線電腦（連線後自動同步顯示）'), findsOneWidget);
        expect(find.textContaining('相簿 / phoneTyping'), findsNothing);

        // Connect -> auth_ok syncs initial receive_dir.
        await tester.runAsync(() => manager.connect());
        await tester.pumpAndSettle();
        expect(find.text(r'D:\Media\PhoneInbox'), findsOneWidget);
        expect(storage.loadLastKnownPcReceiveDir(), r'D:\Media\PhoneInbox');

        // Live transfer_policy_sync updates receive_dir immediately.
        transport.push(
          const ProtocolEnvelope(
            type: 'transfer_policy_sync',
            msgId: 'sync-dir-1',
            ts: 1700000010000,
            payload: <String, dynamic>{
              'receive_dir': r'E:\Archive\Phone',
              'allow_pc_to_phone': true,
            },
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(r'E:\Archive\Phone'), findsOneWidget);
        expect(storage.loadLastKnownPcReceiveDir(), r'E:\Archive\Phone');

        // Toggle allow_receive_from_pc ON -> persists and sends transfer_policy_sync.
        await tester.scrollUntilVisible(
          find.byKey(const Key('toggle_allow_receive_from_pc')),
          -150,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('toggle_allow_receive_from_pc')));
        await tester.pumpAndSettle();

        expect(storage.loadAllowReceiveFromPc(), isTrue);
        final syncFrames = transport.sent
            .where((e) => e.type == 'transfer_policy_sync')
            .toList();
        expect(syncFrames.length, 1);
        expect(syncFrames.first.payload['allow_receive_from_pc'], isTrue);

        // Disconnect -> shows last known path with (上次同步).
        await tester.runAsync(() => manager.disconnect());
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.byKey(const Key('pc_receive_dir_box')),
          150,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(find.text(r'E:\Archive\Phone (上次同步)'), findsOneWidget);
      },
    );

    testWidgets(
      'TransferPage completely hides incoming offer UI when PC-to-Phone is disabled and shows it only when both sides enable it',
      (tester) async {
        final storage = await StorageService.create();
        await storage.saveAllowReceiveFromPc(true);
        await storage.saveConfirmBeforeReceiveFromPc(true);

        // PC starts with pc_to_phone = false!
        final transport = _TransferFakeTransport(initialPcToPhone: false);
        final manager = ConnectionManager(
          clientId: 'android-ui-hide',
          initialPairedPc: pairedPc,
          initialAllowReceiveFromPc: true,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(9)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);
        await tester.runAsync(() => manager.connect());

        final bridge = _FakeMediaBridge(cacheDir: tempDir);
        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
        );
        addTearDown(service.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildPhoneTypingTheme(),
            home: Scaffold(
              body: TransferPage(
                connectionManager: manager,
                transferService: service,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Even if an offer arrives while PC policy pc_to_phone is false, UI must hide it!
        final sampleSha = sha256.convert(utf8.encode('hello')).toString();
        transport.push(
          ProtocolEnvelope(
            type: 'transfer_offer',
            msgId: 'offer-ui-1',
            ts: 1700000020000,
            payload: <String, dynamic>{
              'batch_id': 'batch-ui-1',
              'ticket': 'ticket-ui-1',
              'items': <Map<String, dynamic>>[
                <String, dynamic>{
                  'transfer_id': 'dl-ui-1',
                  'name': 'slides.pdf',
                  'size': 5120,
                  'mime': 'application/pdf',
                  'kind': 'file',
                  'sha256': sampleSha,
                },
              ],
            },
          ),
        );
        await tester.pumpAndSettle();

        expect(service.isBidirectionalEnabled, isFalse);
        expect(service.pendingIncomingOffers, isEmpty);
        expect(find.byKey(const Key('incoming_offer_card_batch-ui-1')), findsNothing);
        expect(find.text('電腦傳送檔案請求（等待確認）'), findsNothing);
        expect(find.byKey(const Key('pick_media_button')), findsOneWidget);
        expect(find.byKey(const Key('pick_files_button')), findsOneWidget);

        // Once PC enables allow_pc_to_phone via transfer_policy_sync, a fresh offer displays the confirm card!
        transport.push(
          const ProtocolEnvelope(
            type: 'transfer_policy_sync',
            msgId: 'sync-enable-bidi',
            ts: 1700000021000,
            payload: <String, dynamic>{'allow_pc_to_phone': true},
          ),
        );
        await tester.pumpAndSettle();
        expect(service.isBidirectionalEnabled, isTrue);

        transport.push(
          ProtocolEnvelope(
            type: 'transfer_offer',
            msgId: 'offer-ui-2',
            ts: 1700000022000,
            payload: <String, dynamic>{
              'batch_id': 'batch-ui-2',
              'ticket': 'ticket-ui-2',
              'items': <Map<String, dynamic>>[
                <String, dynamic>{
                  'transfer_id': 'dl-ui-2',
                  'name': 'slides.pdf',
                  'size': 5120,
                  'mime': 'application/pdf',
                  'kind': 'file',
                  'sha256': sampleSha,
                },
              ],
            },
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('incoming_offer_card_batch-ui-2')),
          findsOneWidget,
        );
        expect(find.text('電腦傳送檔案請求（等待確認）'), findsOneWidget);
        expect(find.text('確認接收'), findsOneWidget);
        expect(find.text('拒絕'), findsOneWidget);

        // Turning PC toggle OFF immediately hides and rejects the pending offer.
        transport.push(
          const ProtocolEnvelope(
            type: 'transfer_policy_sync',
            msgId: 'sync-disable-bidi',
            ts: 1700000023000,
            payload: <String, dynamic>{'allow_pc_to_phone': false},
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('incoming_offer_card_batch-ui-2')), findsNothing);
        expect(service.pendingIncomingOffers, isEmpty);
      },
    );

    testWidgets(
      'TransferPage stages picked media, supports removing an item, and uploads only after tapping send button',
      (tester) async {
        final storage = await StorageService.create();
        final transport = _TransferFakeTransport(initialChunkSizeBytes: 65536);
        final manager = ConnectionManager(
          clientId: 'android-ui-stage',
          initialPairedPc: pairedPc,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(14)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);

        final photoBytes = makeDeterministicBytes(4096, 21);
        final videoBytes = makeDeterministicBytes(8192, 22);
        const photoUri = 'content://media/external/images/801';
        const videoUri = 'content://media/external/video/802';

        final bridge = _FakeMediaBridge(
          cacheDir: tempDir,
          uriContents: <String, Uint8List>{
            photoUri: photoBytes,
            videoUri: videoBytes,
          },
        )..nextPickMediaResult = <PickedMediaItem>[
            PickedMediaItem(
              uri: photoUri,
              name: 'sunset.jpg',
              size: photoBytes.length,
              mime: 'image/jpeg',
              kind: TransferMediaKind.photo,
            ),
            PickedMediaItem(
              uri: videoUri,
              name: 'beach.mp4',
              size: videoBytes.length,
              mime: 'video/mp4',
              kind: TransferMediaKind.video,
            ),
          ];

        final uploadedNames = <String>[];
        var httpRequestCount = 0;
        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
          httpClientFactory: ({
            required String expectedCertSha256,
            required Duration timeout,
          }) {
            return _TransferFakeHttpClient((req) async {
              httpRequestCount++;
              if (req.method == 'POST' &&
                  req.uri.path == '/api/v1/transfer/upload/init') {
                final decoded =
                    jsonDecode(utf8.decode(req.bodyBytes))
                        as Map<String, dynamic>;
                uploadedNames.add(decoded['name'] as String);
                return _ScriptedHttpReply(
                  statusCode: 200,
                  bodyBytes: utf8.encode(
                    jsonEncode(<String, dynamic>{
                      'transfer_id': 'up-ui-${uploadedNames.length}',
                      'ticket': 'ticket-ui-${uploadedNames.length}',
                      'accepted_offset': 0,
                      'chunk_size_bytes': 65536,
                    }),
                  ),
                );
              }
              if (req.method == 'PUT' && req.uri.path.endsWith('/chunk')) {
                return const _ScriptedHttpReply(statusCode: 200);
              }
              if (req.method == 'POST' && req.uri.path.endsWith('/complete')) {
                return const _ScriptedHttpReply(statusCode: 200);
              }
              return const _ScriptedHttpReply(statusCode: 404);
            });
          },
        );
        addTearDown(service.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildPhoneTypingTheme(),
            home: Scaffold(
              body: TransferPage(
                connectionManager: manager,
                transferService: service,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('staged_outbound_card')), findsNothing);

        // Tap pick media while disconnected -> stages 2 items without sending any HTTP request.
        await tester.tap(find.byKey(const Key('pick_media_button')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('staged_outbound_card')), findsOneWidget);
        expect(find.byKey(const Key('send_staged_items_button')), findsOneWidget);
        expect(find.text('sunset.jpg'), findsOneWidget);
        expect(find.text('beach.mp4'), findsOneWidget);
        expect(find.text('送出（2）'), findsOneWidget);
        expect(
          find.text('尚未連線至電腦，連線後即可按「送出」開始傳送'),
          findsOneWidget,
        );
        final disabledSendBtn = tester.widget<FilledButton>(
          find.byKey(const Key('send_staged_items_button')),
        );
        expect(disabledSendBtn.onPressed, isNull);
        expect(httpRequestCount, 0);
        expect(service.items, isEmpty);

        // Remove the first staged item -> only beach.mp4 remains.
        await tester.tap(find.byKey(const Key('remove_staged_0')));
        await tester.pumpAndSettle();

        expect(find.text('sunset.jpg'), findsNothing);
        expect(find.text('beach.mp4'), findsOneWidget);
        expect(find.text('送出（1）'), findsOneWidget);
        expect(httpRequestCount, 0);

        // Connect PC -> send button becomes enabled and warning disappears.
        await tester.runAsync(() => manager.connect());
        await tester.pumpAndSettle();

        expect(
          find.text('尚未連線至電腦，連線後即可按「送出」開始傳送'),
          findsNothing,
        );
        final enabledSendBtn = tester.widget<FilledButton>(
          find.byKey(const Key('send_staged_items_button')),
        );
        expect(enabledSendBtn.onPressed, isNotNull);

        // Tap send -> staged card disappears and upload completes for beach.mp4 only.
        await tester.tap(find.byKey(const Key('send_staged_items_button')));
        await tester.runAsync(() => service.idle);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('staged_outbound_card')), findsNothing);
        expect(service.stagedItems, isEmpty);
        expect(uploadedNames, <String>['beach.mp4']);
        expect(service.items.length, 1);
        expect(service.items.first.state, TransferItemState.completed);
        expect(httpRequestCount, 3);
      },
    );

    testWidgets(
      'HomePage defaults to Input tab, switches cleanly to Transfer tab, stages Share Sheet items with badge, and uploads only on send',
      (tester) async {
        final storage = await StorageService.create();
        final transport = _TransferFakeTransport(initialChunkSizeBytes: 65536);
        final manager = ConnectionManager(
          clientId: 'android-home-nav',
          initialPairedPc: pairedPc,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(10)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);

        final fileBytes = makeDeterministicBytes(1024, 11);
        const sharedUri = 'content://media/external/images/999';
        final bridge = _FakeMediaBridge(
          cacheDir: tempDir,
          uriContents: <String, Uint8List>{sharedUri: fileBytes},
        );
        var httpRequestCount = 0;
        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
          httpClientFactory: ({
            required String expectedCertSha256,
            required Duration timeout,
          }) {
            return _TransferFakeHttpClient((req) async {
              httpRequestCount++;
              if (req.method == 'POST' &&
                  req.uri.path == '/api/v1/transfer/upload/init') {
                return _ScriptedHttpReply(
                  statusCode: 200,
                  bodyBytes: utf8.encode(
                    jsonEncode(<String, dynamic>{
                      'transfer_id': 'up-share-1',
                      'ticket': 'ticket-share-1',
                      'accepted_offset': 0,
                      'chunk_size_bytes': 65536,
                    }),
                  ),
                );
              }
              if (req.method == 'PUT' && req.uri.path.endsWith('/chunk')) {
                return const _ScriptedHttpReply(statusCode: 200);
              }
              if (req.method == 'POST' && req.uri.path.endsWith('/complete')) {
                return const _ScriptedHttpReply(statusCode: 200);
              }
              return const _ScriptedHttpReply(statusCode: 404);
            });
          },
        );
        addTearDown(service.dispose);
        await tester.runAsync(() => service.initialize());

        await tester.pumpWidget(
          MaterialApp(
            theme: buildPhoneTypingTheme(),
            home: HomePage(
              storageService: storage,
              connectionManager: manager,
              backgroundMonitor: BackgroundMonitor(driver: _NoopDriver()),
              transferService: service,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Starts on Input tab.
        expect(find.byKey(const Key('typing_input_field')), findsOneWidget);
        expect(find.byKey(const Key('transfer_page_view')), findsNothing);
        expect(find.byKey(const Key('home_bottom_nav')), findsOneWidget);
        expect(find.byKey(const Key('nav_transfer_badge')), findsNothing);

        // Tap Transfer tab -> shows TransferPage.
        await tester.tap(find.byKey(const Key('nav_tab_transfer')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('transfer_page_view')), findsOneWidget);
        expect(find.byKey(const Key('typing_input_field')), findsNothing);

        // Tap Input tab -> returns to typing interface cleanly.
        await tester.tap(find.byKey(const Key('nav_tab_input')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('typing_input_field')), findsOneWidget);

        // Connect PC, then warm-start Share Sheet arrival switches to Transfer tab and stages without auto-uploading!
        await tester.runAsync(() => manager.connect());
        await tester.pumpAndSettle();

        bridge.pushWarmSharedItems(<PickedMediaItem>[
          PickedMediaItem(
            uri: sharedUri,
            name: 'shared_photo.jpg',
            size: fileBytes.length,
            mime: 'image/jpeg',
            kind: TransferMediaKind.photo,
          ),
        ]);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('transfer_page_view')), findsOneWidget);
        expect(find.byKey(const Key('staged_outbound_card')), findsOneWidget);
        expect(find.text('shared_photo.jpg'), findsOneWidget);
        expect(find.byKey(const Key('nav_transfer_badge')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const Key('nav_transfer_badge')),
            matching: find.text('1'),
          ),
          findsOneWidget,
        );
        expect(service.stagedItems.length, 1);
        expect(service.items, isEmpty);
        expect(httpRequestCount, 0);

        // Tap explicit Send button -> begins and finishes upload.
        await tester.tap(find.byKey(const Key('send_staged_items_button')));
        await tester.runAsync(() => service.idle);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('staged_outbound_card')), findsNothing);
        expect(find.byKey(const Key('nav_transfer_badge')), findsNothing);
        expect(service.items.length, 1);
        expect(service.items.first.state, TransferItemState.completed);
        expect(httpRequestCount, 3);
      },
    );

    testWidgets(
      'TransferPage renders staged card cleanly on 360x720 narrow viewport and add-more sheet picks files',
      (tester) async {
        tester.view.physicalSize = const Size(360, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final storage = await StorageService.create();
        final transport = _TransferFakeTransport();
        final manager = ConnectionManager(
          clientId: 'android-ui-narrow',
          initialPairedPc: pairedPc,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(15)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);
        await tester.runAsync(() => manager.connect());

        final bridge = _FakeMediaBridge(cacheDir: tempDir)
          ..nextPickMediaResult = const <PickedMediaItem>[
            PickedMediaItem(
              uri: 'content://media/external/images/901',
              name: 'very_long_camera_photo_name_2026_12_10.jpg',
              size: 2048576,
              mime: 'image/jpeg',
              kind: TransferMediaKind.photo,
            ),
          ]
          ..nextPickFilesResult = const <PickedMediaItem>[
            PickedMediaItem(
              uri: 'content://documents/902',
              name: 'project_specs_v3.pdf',
              size: 1048576,
              mime: 'application/pdf',
              kind: TransferMediaKind.file,
            ),
          ];

        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
        );
        addTearDown(service.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildPhoneTypingTheme(),
            home: Scaffold(
              body: TransferPage(
                connectionManager: manager,
                transferService: service,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('pick_media_button')));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('staged_outbound_card')), findsOneWidget);
        expect(find.byKey(const Key('add_more_staged_button')), findsOneWidget);
        expect(find.byKey(const Key('send_staged_items_button')), findsOneWidget);

        // Tap "繼續新增" -> opens bottom sheet offering both media and arbitrary file pickers.
        await tester.tap(find.byKey(const Key('add_more_staged_button')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('add_more_pick_media_option')), findsOneWidget);
        expect(find.byKey(const Key('add_more_pick_files_option')), findsOneWidget);

        // Choose arbitrary file picker from sheet -> stages file without error or overflow.
        await tester.tap(find.byKey(const Key('add_more_pick_files_option')));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(service.stagedItems.length, 2);
        expect(find.text('project_specs_v3.pdf'), findsOneWidget);
        expect(find.text('送出（2）'), findsOneWidget);
      },
    );

    testWidgets(
      'TransferPage silently ignores PICKER_BUSY PlatformException and shows SnackBar for other picker errors',
      (tester) async {
        final storage = await StorageService.create();
        final transport = _TransferFakeTransport();
        final manager = ConnectionManager(
          clientId: 'android-ui-busy',
          initialPairedPc: pairedPc,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(16)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);

        final bridge = _FakeMediaBridge(cacheDir: tempDir)
          ..nextPickMediaError = PlatformException(
            code: 'PICKER_BUSY',
            message: 'Another picker is active',
          )
          ..nextPickFilesError = PlatformException(
            code: 'PICKER_BUSY',
            message: 'Another picker is active',
          );

        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
        );
        addTearDown(service.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildPhoneTypingTheme(),
            home: Scaffold(
              body: TransferPage(
                connectionManager: manager,
                transferService: service,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // PICKER_BUSY on media picker -> silent return, no SnackBar.
        await tester.tap(find.byKey(const Key('pick_media_button')));
        await tester.pumpAndSettle();
        expect(find.text('開啟系統相簿失敗，請稍後再試'), findsNothing);

        // PICKER_BUSY on file picker -> silent return, no SnackBar.
        await tester.tap(find.byKey(const Key('pick_files_button')));
        await tester.pumpAndSettle();
        expect(find.text('開啟檔案選擇器失敗，請稍後再試'), findsNothing);

        // Non-busy PlatformException -> shows error SnackBar.
        bridge.nextPickFilesError = PlatformException(
          code: 'IO_ERROR',
          message: 'Document picker failed',
        );
        await tester.tap(find.byKey(const Key('pick_files_button')));
        await tester.pumpAndSettle();
        expect(find.text('開啟檔案選擇器失敗，請稍後再試'), findsOneWidget);
      },
    );

    test(
      'formatMediaDuration and computeFloatingPreviewTop handle normal, top-edge, and hour durations',
      () {
        expect(formatMediaDuration(-1), '');
        expect(formatMediaDuration(0), '00:00');
        expect(formatMediaDuration(9000), '00:09');
        expect(formatMediaDuration(84000), '01:24');
        expect(formatMediaDuration(3661000), '1:01:01');

        // Sufficient room above anchor -> floats directly above row.
        final aboveTop = computeFloatingPreviewTop(
          anchorTop: 420.0,
          anchorBottom: 472.0,
          previewHeight: 260.0,
          screenHeight: 800.0,
          topSafePadding: 24.0,
          bottomSafePadding: 16.0,
        );
        expect(aboveTop, closeTo(150.0, 0.01));
        expect(aboveTop + 260.0, lessThan(420.0));

        // Adaptive height lets first staged item still float upward above the user's finger.
        final adapted = computeFloatingPreviewPlacement(
          anchorTop: 265.0,
          anchorBottom: 315.0,
          preferredHeight: 260.0,
          minAboveHeight: 184.0,
          screenHeight: 800.0,
          topSafePadding: 24.0,
          bottomSafePadding: 16.0,
        );
        expect(adapted.top, greaterThanOrEqualTo(34.0));
        expect(adapted.top + adapted.height, lessThanOrEqualTo(255.0));
        expect(adapted.height, greaterThanOrEqualTo(184.0));

        // Near top of screen -> avoids clipping above safe area by placing below anchor.
        final topEdgeTop = computeFloatingPreviewTop(
          anchorTop: 90.0,
          anchorBottom: 140.0,
          previewHeight: 260.0,
          screenHeight: 800.0,
          topSafePadding: 24.0,
          bottomSafePadding: 16.0,
        );
        expect(topEdgeTop, closeTo(150.0, 0.01));
        expect(topEdgeTop, greaterThanOrEqualTo(34.0));

        // Ultra-short viewport and preferredHeight < 120 must never throw ArgumentError or overflow bottom edge.
        final shortPlacement = computeFloatingPreviewPlacement(
          anchorTop: 60.0,
          anchorBottom: 90.0,
          preferredHeight: 90.0,
          minAboveHeight: 110.0,
          screenHeight: 140.0,
          topSafePadding: 24.0,
          bottomSafePadding: 16.0,
        );
        expect(shortPlacement.top, closeTo(34.0, 0.01));
        expect(shortPlacement.height, closeTo(80.0, 0.01));
        expect(shortPlacement.top + shortPlacement.height, lessThanOrEqualTo(114.0));
      },
    );

    test(
      'TransferService caches staged media previews, skips native calls for files, and evicts on remove/clear',
      () async {
        final tinyPng = Uint8List.fromList(const <int>[
          0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
          0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
          0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
          0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
          0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
          0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
          0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
          0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
          0x42, 0x60, 0x82,
        ]);
        final storage = await StorageService.create();
        final transport = _TransferFakeTransport();
        final manager = ConnectionManager(
          clientId: 'android-preview-cache',
          initialPairedPc: pairedPc,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(17)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);

        const photoItem = PickedMediaItem(
          uri: 'content://media/photo_cache_1',
          name: 'IMG_CACHE.jpg',
          size: 4096,
          mime: 'image/jpeg',
          kind: TransferMediaKind.photo,
        );
        const fileItem = PickedMediaItem(
          uri: 'content://docs/manual_cache.pdf',
          name: 'manual.pdf',
          size: 12000,
          mime: 'application/pdf',
          kind: TransferMediaKind.file,
        );
        final bridge = _FakeMediaBridge(cacheDir: tempDir);
        bridge.previewResults[photoItem.uri] = MediaPreviewData(
          thumbnailBytes: tinyPng,
          width: 400,
          height: 300,
        );
        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
        );
        addTearDown(service.dispose);

        service.stagePickedItems(const <PickedMediaItem>[photoItem, fileItem]);

        // Non-media file must never invoke native thumbnail loader.
        final filePreview = await service.loadStagedItemPreview(fileItem);
        expect(filePreview, isNull);
        expect(bridge.previewLoadCalls, isEmpty);

        // First photo load hits bridge; second hits cache without extra native call.
        final first = await service.loadStagedItemPreview(photoItem);
        expect(first?.hasThumbnail, isTrue);
        expect(bridge.previewLoadCalls.length, 1);
        expect(service.peekStagedItemPreview(photoItem.uri)?.hasThumbnail, isTrue);

        final second = await service.loadStagedItemPreview(photoItem);
        expect(second?.hasThumbnail, isTrue);
        expect(bridge.previewLoadCalls.length, 1);

        // Removing the staged item evicts its cached preview.
        service.removeStagedItem(photoItem.uri);
        expect(service.peekStagedItemPreview(photoItem.uri), isNull);

        // Transient null result must NOT be negative-cached; retry succeeds once data is available.
        const retryItem = PickedMediaItem(
          uri: 'content://media/photo_retry_1',
          name: 'IMG_RETRY.jpg',
          size: 4096,
          mime: 'image/jpeg',
          kind: TransferMediaKind.photo,
        );
        service.stagePickedItems(const <PickedMediaItem>[retryItem]);
        final failedFirst = await service.loadStagedItemPreview(retryItem);
        expect(failedFirst, isNull);
        expect(service.peekStagedItemPreview(retryItem.uri), isNull);
        bridge.previewResults[retryItem.uri] = MediaPreviewData(
          thumbnailBytes: tinyPng,
          width: 200,
          height: 200,
        );
        final succeededRetry = await service.loadStagedItemPreview(retryItem);
        expect(succeededRetry?.hasThumbnail, isTrue);
        expect(service.peekStagedItemPreview(retryItem.uri)?.hasThumbnail, isTrue);

        // LRU cap (24 entries) evicts oldest untouched entry once 25 distinct previews are cached.
        final lruItems = List<PickedMediaItem>.generate(
          25,
          (i) => PickedMediaItem(
            uri: 'content://media/lru_$i',
            name: 'IMG_LRU_$i.jpg',
            size: 1024,
            mime: 'image/jpeg',
            kind: TransferMediaKind.photo,
          ),
        );
        service.clearStagedItems();
        service.stagePickedItems(lruItems);
        for (final it in lruItems) {
          bridge.previewResults[it.uri] = MediaPreviewData(
            thumbnailBytes: tinyPng,
            width: 100,
            height: 100,
          );
          await service.loadStagedItemPreview(it);
        }
        expect(service.peekStagedItemPreview('content://media/lru_0'), isNull);
        expect(
          service.peekStagedItemPreview('content://media/lru_24')?.hasThumbnail,
          isTrue,
        );

        // Concurrent in-flight preview deduplicates native calls and resolves to null if disposed early.
        const inflightItem = PickedMediaItem(
          uri: 'content://media/inflight_dispose',
          name: 'IMG_INFLIGHT.jpg',
          size: 2048,
          mime: 'image/jpeg',
          kind: TransferMediaKind.photo,
        );
        final disposableService = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
        );
        disposableService.stagePickedItems(const <PickedMediaItem>[inflightItem]);
        bridge.pendingPreviewCompleters[inflightItem.uri] =
            Completer<MediaPreviewData?>();
        final callsBefore = bridge.previewLoadCalls.length;
        final f1 = disposableService.loadStagedItemPreview(inflightItem);
        final f2 = disposableService.loadStagedItemPreview(inflightItem);
        expect(bridge.previewLoadCalls.length, callsBefore + 1);
        disposableService.dispose();
        expect(await f1, isNull);
        expect(await f2, isNull);
      },
    );

    testWidgets(
      'TransferPage shows upward floating preview on long-press for photo, video with duration, and file, then dismisses on release',
      (WidgetTester tester) async {
        final tinyPng = Uint8List.fromList(const <int>[
          0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
          0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
          0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
          0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
          0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
          0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
          0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
          0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
          0x42, 0x60, 0x82,
        ]);

        tester.view.physicalSize = const Size(400, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final storage = await StorageService.create();
        final transport = _TransferFakeTransport();
        final manager = ConnectionManager(
          clientId: 'android-preview-widget',
          initialPairedPc: pairedPc,
          backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(18)),
          discoveryService: _NoopDiscovery(),
          heartbeatInterval: const Duration(minutes: 5),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async => transport,
        );
        addTearDown(manager.dispose);

        const photoItem = PickedMediaItem(
          uri: 'content://media/preview_photo',
          name: 'IMG_SUNSET_PREVIEW.jpg',
          size: 3200000,
          mime: 'image/jpeg',
          kind: TransferMediaKind.photo,
        );
        const videoItem = PickedMediaItem(
          uri: 'content://media/preview_video',
          name: 'VID_TRIP_4K.mp4',
          size: 48000000,
          mime: 'video/mp4',
          kind: TransferMediaKind.video,
        );
        const fileItem = PickedMediaItem(
          uri: 'content://docs/preview_report',
          name: 'very_long_quarterly_financial_report_final_v2.pdf',
          size: 512000,
          mime: 'application/pdf',
          kind: TransferMediaKind.file,
        );

        final bridge = _FakeMediaBridge(cacheDir: tempDir);
        bridge.previewResults[photoItem.uri] = MediaPreviewData(
          thumbnailBytes: tinyPng,
          width: 1200,
          height: 900,
        );
        bridge.previewResults[videoItem.uri] = MediaPreviewData(
          thumbnailBytes: tinyPng,
          width: 1920,
          height: 1080,
          durationMs: 84000,
        );

        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
        );
        addTearDown(service.dispose);
        service.stagePickedItems(const <PickedMediaItem>[
          photoItem,
          videoItem,
          fileItem,
        ]);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildPhoneTypingTheme(),
            home: Scaffold(
              body: TransferPage(
                connectionManager: manager,
                transferService: service,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('staged_preview_hint')), findsOneWidget);
        expect(find.byKey(const Key('staged_item_preview_overlay')), findsNothing);

        // 1) Long-press photo row -> floating preview appears above row with image, then dismisses on release.
        final photoRowFinder = find.byKey(const Key('staged_item_row_0'));
        final photoRowTop = tester.getTopLeft(photoRowFinder).dy;
        final photoGesture = await tester.startGesture(
          tester.getCenter(photoRowFinder),
        );
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('staged_item_preview_overlay')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('staged_preview_image')), findsOneWidget);
        final previewCardRect = tester.getRect(
          find.byKey(const Key('staged_item_preview_card')),
        );
        expect(previewCardRect.bottom, lessThanOrEqualTo(photoRowTop));

        await photoGesture.up();
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('staged_item_preview_overlay')), findsNothing);

        // 2) Long-press video row -> floating preview shows cover image + formatted duration pill "01:24".
        final videoRowFinder = find.byKey(const Key('staged_item_row_1'));
        final videoGesture = await tester.startGesture(
          tester.getCenter(videoRowFinder),
        );
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('staged_preview_image')), findsOneWidget);
        expect(find.byKey(const Key('preview_video_duration')), findsOneWidget);
        expect(find.text('01:24'), findsOneWidget);

        await videoGesture.up();
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('staged_item_preview_overlay')), findsNothing);

        // 3) Long-press general file row -> shows untruncated filename card with zero extra native thumbnail call.
        final callsBeforeFile = bridge.previewLoadCalls.length;
        final fileRowFinder = find.byKey(const Key('staged_item_row_2'));
        final fileGesture = await tester.startGesture(
          tester.getCenter(fileRowFinder),
        );
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('preview_file_full_name')), findsOneWidget);
        expect(bridge.previewLoadCalls.length, callsBeforeFile);

        await fileGesture.up();
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('staged_item_preview_overlay')), findsNothing);

        // 4) Pointer cancel during active long-press dismisses preview cleanly without orphan overlay.
        final cancelGesture = await tester.startGesture(
          tester.getCenter(photoRowFinder),
        );
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('staged_item_preview_overlay')),
          findsOneWidget,
        );
        await cancelGesture.cancel();
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('staged_item_preview_overlay')), findsNothing);
      },
    );
  });
}
