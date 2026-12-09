import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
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
  List<PickedMediaItem> coldSharedItems = const <PickedMediaItem>[];
  void Function(List<PickedMediaItem> items)? _sharedHandler;
  final List<Map<String, dynamic>> savedDownloads = <Map<String, dynamic>>[];
  int cleanupCalls = 0;

  void pushWarmSharedItems(List<PickedMediaItem> items) {
    _sharedHandler?.call(items);
  }

  @override
  Future<List<PickedMediaItem>> pickMedia() async => nextPickMediaResult;

  @override
  Future<List<PickedMediaItem>> pickFiles() async => nextPickFilesResult;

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
      'HomePage defaults to Input tab, switches cleanly to Transfer tab, and auto-switches on Share Sheet items',
      (tester) async {
        final storage = await StorageService.create();
        final transport = _TransferFakeTransport();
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
        final service = TransferService(
          connectionManager: manager,
          storageService: storage,
          bridge: bridge,
          httpClientFactory: ({
            required String expectedCertSha256,
            required Duration timeout,
          }) {
            return _TransferFakeHttpClient(
              (_) async => const _ScriptedHttpReply(statusCode: 500),
            );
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

        // Tap Transfer tab -> shows TransferPage.
        await tester.tap(find.byKey(const Key('nav_tab_transfer')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('transfer_page_view')), findsOneWidget);
        expect(find.byKey(const Key('typing_input_field')), findsNothing);

        // Tap Input tab -> returns to typing interface cleanly.
        await tester.tap(find.byKey(const Key('nav_tab_input')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('typing_input_field')), findsOneWidget);

        // Warm-start Share Sheet arrival automatically switches to Transfer tab!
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
        expect(find.text('shared_photo.jpg'), findsOneWidget);
      },
    );
  });
}
