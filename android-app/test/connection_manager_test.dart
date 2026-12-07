import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:phone_typing/core/backoff.dart';
import 'package:phone_typing/core/connection_manager.dart';
import 'package:phone_typing/core/discovery_service.dart';
import 'package:phone_typing/core/models.dart';
import 'package:phone_typing/core/wss_client.dart';

/**
 * In-memory fake TransportClient for deterministic connection state machine testing.
 */
class FakeTransportClient implements TransportClient {
  FakeTransportClient({
    required this.host,
    required this.port,
    this.autoAuthOk = true,
    this.autoAuthError = false,
    this.authErrorCode = 'invalid_token',
    this.authOkDeviceId = 'pc-001',
    this.authOkPcName = 'Desktop-PC',
  });

  final String host;
  final int port;
  final bool autoAuthOk;
  final bool autoAuthError;
  final String authErrorCode;
  final String authOkDeviceId;
  final String authOkPcName;
  bool closed = false;

  final List<ProtocolEnvelope> sent = <ProtocolEnvelope>[];
  final StreamController<ProtocolEnvelope> _incoming =
      StreamController<ProtocolEnvelope>.broadcast();
  final Completer<void> _doneCompleter = Completer<void>();
  bool _open = true;

  @override
  Stream<ProtocolEnvelope> get messages => _incoming.stream;

  @override
  Future<void> get done => _doneCompleter.future;

  @override
  bool get isOpen => _open;

  /**
   * Simulates receiving a message from the PC server.
   */
  void pushIncoming(ProtocolEnvelope envelope) {
    if (!_incoming.isClosed) {
      _incoming.add(envelope);
    }
  }

  /**
   * Simulates an abrupt network drop from the remote server.
   */
  Future<void> simulateRemoteClose() async {
    _open = false;
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete();
    }
    if (!_incoming.isClosed) {
      await _incoming.close();
    }
  }

  @override
  Future<void> send(ProtocolEnvelope envelope) async {
    if (!_open) {
      throw StateError('Fake transport is closed');
    }
    sent.add(envelope);
    if (envelope.type == 'auth') {
      if (autoAuthError) {
        scheduleMicrotask(() {
          pushIncoming(
            ProtocolEnvelope(
              type: 'auth_error',
              msgId: 'auth-err-1',
              ts: envelope.ts + 1,
              payload: <String, dynamic>{
                'code': authErrorCode,
                'detail': 'Invalid pairing token',
              },
            ),
          );
        });
      } else if (autoAuthOk) {
        scheduleMicrotask(() {
          pushIncoming(
            ProtocolEnvelope(
              type: 'auth_ok',
              msgId: 'auth-ok-1',
              ts: envelope.ts + 1,
              payload: <String, dynamic>{
                'device_id': authOkDeviceId,
                'pc_name': authOkPcName,
                'server_version': '1.0.0',
              },
            ),
          );
        });
      }
    }
  }

  @override
  Future<void> close() async {
    _open = false;
    closed = true;
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete();
    }
    if (!_incoming.isClosed) {
      await _incoming.close();
    }
  }
}

/**
 * Fake DiscoveryService returning scripted LAN announce responses.
 */
class FakeDiscoveryService implements DiscoveryServiceBase {
  FakeDiscoveryService(this.responses);

  final List<DiscoveryResponse> responses;
  int discoverCalls = 0;
  String? lastExpectedCertSha256;

  @override
  Future<List<DiscoveryResponse>> discover({
    String? targetDeviceId,
    String? expectedCertSha256,
    Duration timeout = const Duration(milliseconds: 1500),
  }) async {
    discoverCalls++;
    lastExpectedCertSha256 = expectedCertSha256;
    return responses;
  }
}

void main() {
  const validSha =
      '111122223333444455556666777788889999AAAABBBBCCCCDDDDEEEEFFFF0000';

  const samplePc = PairedPc(
    deviceId: 'pc-001',
    pcName: 'Desktop-PC',
    port: 17890,
    token: 'pair-token-xyz',
    certSha256: validSha,
    ips: <String>['192.168.1.50'],
    lastConnectedIp: '192.168.1.50',
  );

  group('ConnectionManager', () {
    test('authenticates over USB first and sends expected auth payload', () async {
      final created = <FakeTransportClient>[];
      final manager = ConnectionManager(
        clientId: 'android-test-1',
        initialPairedPc: samplePc,
        backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(1)),
        connector: ({
          required String host,
          required int port,
          required String expectedCertSha256,
          required Duration timeout,
        }) async {
          final client = FakeTransportClient(host: host, port: port);
          created.add(client);
          return client;
        },
        discoveryService: FakeDiscoveryService(const <DiscoveryResponse>[]),
      );
      addTearDown(manager.dispose);

      await manager.connect();

      expect(manager.snapshot.status, ConnectionStateStatus.connected);
      expect(manager.snapshot.activeChannel, ConnectionChannel.usb);
      expect(manager.snapshot.activeHost, kUsbLoopbackHost);
      expect(created.length, 1);
      expect(created.first.sent.length, 1);
      expect(created.first.sent.first.type, 'auth');
      expect(created.first.sent.first.payload['token'], 'pair-token-xyz');
      expect(created.first.sent.first.payload['channel'], 'usb');
    });

    test('fails over from USB to Wi-Fi automatically when USB drops', () async {
      var usbAvailable = true;
      final clientsByHost = <String, List<FakeTransportClient>>{};

      final manager = ConnectionManager(
        clientId: 'android-test-2',
        initialPairedPc: samplePc,
        backoffPolicy: BackoffPolicy(
          baseDelaysMs: const <int>[40, 80],
          jitterRatio: 0.0,
          random: Random(2),
        ),
        connector: ({
          required String host,
          required int port,
          required String expectedCertSha256,
          required Duration timeout,
        }) async {
          if (host == kUsbLoopbackHost && !usbAvailable) {
            throw StateError('USB disconnected');
          }
          final client = FakeTransportClient(host: host, port: port);
          clientsByHost.putIfAbsent(host, () => <FakeTransportClient>[]).add(client);
          return client;
        },
        discoveryService: FakeDiscoveryService(const <DiscoveryResponse>[]),
      );
      addTearDown(manager.dispose);

      await manager.connect();
      expect(manager.snapshot.activeChannel, ConnectionChannel.usb);

      usbAvailable = false;
      await clientsByHost[kUsbLoopbackHost]!.first.simulateRemoteClose();

      await Future<void>.delayed(const Duration(milliseconds: 160));
      expect(manager.snapshot.status, ConnectionStateStatus.connected);
      expect(manager.snapshot.activeChannel, ConnectionChannel.wifi);
      expect(manager.snapshot.activeHost, '192.168.1.50');
    });

    test('retains unacked messages, clears on ack, and replays after reconnect', () async {
      final clients = <FakeTransportClient>[];
      var seq = 0;

      final manager = ConnectionManager(
        clientId: 'android-test-3',
        initialPairedPc: samplePc,
        backoffPolicy: BackoffPolicy(
          baseDelaysMs: const <int>[40],
          jitterRatio: 0.0,
          random: Random(3),
        ),
        idGenerator: () => 'id-${++seq}',
        connector: ({
          required String host,
          required int port,
          required String expectedCertSha256,
          required Duration timeout,
        }) async {
          final client = FakeTransportClient(host: host, port: port);
          clients.add(client);
          return client;
        },
        discoveryService: FakeDiscoveryService(const <DiscoveryResponse>[]),
      );
      addTearDown(manager.dispose);

      await manager.connect();
      final firstClient = clients.first;

      final msg1 = await manager.sendText('First line', appendEnter: false);
      final msg2 = await manager.sendText('Second line', appendEnter: true);
      expect(manager.pendingMessageIds, <String>[msg1, msg2]);

      // Acknowledge msg1 only; msg2 remains pending.
      firstClient.pushIncoming(
        ProtocolEnvelope(
          type: 'ack',
          msgId: 'ack-1',
          ts: 1000,
          payload: <String, dynamic>{
            'ref_msg_id': msg1,
            'status': 'ok',
          },
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(manager.pendingMessageIds, <String>[msg2]);

      // Simulate disconnect and wait for automatic reconnect replay.
      await firstClient.simulateRemoteClose();
      await Future<void>.delayed(const Duration(milliseconds: 160));

      expect(clients.length, greaterThanOrEqualTo(2));
      final reconnectedClient = clients.last;
      final replayed = reconnectedClient.sent
          .where((e) => e.type == 'text_commit')
          .toList();
      expect(replayed.length, 1);
      expect(replayed.first.msgId, msg2);
      expect(replayed.first.payload['text'], 'Second line');

      // Server deduplicates or accepts replayed message -> queue becomes empty.
      reconnectedClient.pushIncoming(
        ProtocolEnvelope(
          type: 'ack',
          msgId: 'ack-2',
          ts: 2000,
          payload: <String, dynamic>{
            'ref_msg_id': msg2,
            'status': 'dedup',
          },
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(manager.pendingMessageIds, isEmpty);
    });

    test('discovers new DHCP IP via UDP when saved IPs fail and persists update', () async {
      PairedPc? persistedPc;
      final discovery = FakeDiscoveryService(
        const <DiscoveryResponse>[
          DiscoveryResponse(
            deviceId: 'pc-001',
            pcName: 'Desktop-PC-New',
            port: 17890,
            certSha256: validSha,
            senderIp: '192.168.1.99',
          ),
        ],
      );

      final manager = ConnectionManager(
        clientId: 'android-test-4',
        initialPairedPc: samplePc,
        initialChannelPreference: ChannelPreference.wifiOnly,
        backoffPolicy: BackoffPolicy(jitterRatio: 0.0, random: Random(4)),
        discoveryService: discovery,
        onPairedPcUpdated: (updated) {
          persistedPc = updated;
        },
        connector: ({
          required String host,
          required int port,
          required String expectedCertSha256,
          required Duration timeout,
        }) async {
          if (host != '192.168.1.99') {
            throw StateError('Old IP unreachable');
          }
          return FakeTransportClient(host: host, port: port);
        },
      );
      addTearDown(manager.dispose);

      await manager.connect();

      expect(discovery.discoverCalls, 1);
      expect(discovery.lastExpectedCertSha256, validSha);
      expect(manager.snapshot.status, ConnectionStateStatus.connected);
      expect(manager.snapshot.activeHost, '192.168.1.99');
      expect(persistedPc, isNotNull);
      expect(persistedPc!.lastConnectedIp, '192.168.1.99');
      expect(persistedPc!.ips.first, '192.168.1.99');
    });

    test(
      'preserves invalid_token auth_error without CONNECT_FAILED overwrite and stops retries',
      () async {
        final attemptedHosts = <String>[];
        final manager = ConnectionManager(
          clientId: 'android-test-5',
          initialPairedPc: samplePc,
          initialChannelPreference: ChannelPreference.auto,
          backoffPolicy: BackoffPolicy(
            baseDelaysMs: const <int>[30],
            jitterRatio: 0.0,
            random: Random(5),
          ),
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async {
            attemptedHosts.add(host);
            if (host == kUsbLoopbackHost) {
              return FakeTransportClient(
                host: host,
                port: port,
                autoAuthOk: false,
                autoAuthError: true,
                authErrorCode: 'invalid_token',
              );
            }
            throw StateError('Wi-Fi should not be attempted after invalid_token');
          },
          discoveryService: FakeDiscoveryService(const <DiscoveryResponse>[]),
        );
        addTearDown(manager.dispose);

        await manager.connect();
        await Future<void>.delayed(const Duration(milliseconds: 100));

        expect(attemptedHosts, <String>[kUsbLoopbackHost]);
        expect(manager.snapshot.status, ConnectionStateStatus.disconnected);
        expect(manager.snapshot.lastErrorCode, 'invalid_token');
      },
    );

    test(
      'clears previous error after successful ack and syncs pc_name from auth_ok',
      () async {
        PairedPc? syncedPc;
        late FakeTransportClient transport;
        final manager = ConnectionManager(
          clientId: 'android-test-6',
          initialPairedPc: samplePc,
          onPairedPcUpdated: (pc) => syncedPc = pc,
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async {
            transport = FakeTransportClient(
              host: host,
              port: port,
              authOkPcName: 'Renamed-PC',
            );
            return transport;
          },
          discoveryService: FakeDiscoveryService(const <DiscoveryResponse>[]),
        );
        addTearDown(manager.dispose);

        await manager.connect();
        expect(syncedPc?.pcName, 'Renamed-PC');
        expect(manager.snapshot.pairedPc?.pcName, 'Renamed-PC');

        final m1 = await manager.sendText('fail');
        transport.pushIncoming(
          ProtocolEnvelope(
            type: 'ack',
            msgId: 'ack-err',
            ts: 100,
            payload: <String, dynamic>{
              'ref_msg_id': m1,
              'status': 'error',
              'error_code': 'inject_failed',
              'detail': 'SendInput blocked by UIPI',
            },
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(manager.snapshot.lastErrorCode, 'inject_failed');

        final m2 = await manager.sendText('ok');
        transport.pushIncoming(
          ProtocolEnvelope(
            type: 'ack',
            msgId: 'ack-ok',
            ts: 200,
            payload: <String, dynamic>{
              'ref_msg_id': m2,
              'status': 'ok',
            },
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(manager.snapshot.lastErrorCode, isNull);
        expect(manager.snapshot.lastErrorDetail, isNull);
      },
    );

    test(
      'invalidates in-flight connect on setPairedPc and connects to new PC without race',
      () async {
        final slowOldConnect = Completer<FakeTransportClient>();
        final oldClient = FakeTransportClient(
          host: kUsbLoopbackHost,
          port: 17890,
          authOkDeviceId: 'pc-001',
          authOkPcName: 'Old-PC',
        );
        FakeTransportClient? newClient;

        const newPc = PairedPc(
          deviceId: 'pc-002',
          pcName: 'New-PC',
          port: 17890,
          token: 'new-token',
          certSha256: validSha,
          ips: <String>['192.168.1.88'],
          lastConnectedIp: '192.168.1.88',
        );

        var callCount = 0;
        final manager = ConnectionManager(
          clientId: 'android-test-7',
          initialPairedPc: samplePc,
          initialChannelPreference: ChannelPreference.usbOnly,
          connector: ({
            required String host,
            required int port,
            required String expectedCertSha256,
            required Duration timeout,
          }) async {
            callCount++;
            if (callCount == 1) {
              return slowOldConnect.future;
            }
            newClient = FakeTransportClient(
              host: host,
              port: port,
              authOkDeviceId: 'pc-002',
              authOkPcName: 'New-PC',
            );
            return newClient!;
          },
          discoveryService: FakeDiscoveryService(const <DiscoveryResponse>[]),
        );
        addTearDown(manager.dispose);

        final firstConnectFuture = manager.connect();
        await Future<void>.delayed(const Duration(milliseconds: 10));

        // While first connect is still in flight, switch to a newly paired PC.
        final setPairedFuture = manager.setPairedPc(newPc, autoConnect: true);
        slowOldConnect.complete(oldClient);

        await Future.wait<void>(<Future<void>>[
          firstConnectFuture,
          setPairedFuture,
        ]);

        expect(oldClient.closed, isTrue);
        expect(newClient, isNotNull);
        expect(manager.snapshot.status, ConnectionStateStatus.connected);
        expect(manager.snapshot.pairedPc?.deviceId, 'pc-002');
        expect(newClient!.sent.first.payload['token'], 'new-token');
      },
    );

    test('evicts oldest pending message when queue exceeds 200 items', () async {
      final manager = ConnectionManager(
        clientId: 'android-test-8',
        initialPairedPc: samplePc,
        discoveryService: FakeDiscoveryService(const <DiscoveryResponse>[]),
      );
      addTearDown(manager.dispose);
      await manager.disconnect();

      for (var i = 0; i < 205; i++) {
        await manager.sendText('msg-$i');
      }

      expect(
        manager.pendingMessageIds.length,
        ConnectionManager.kMaxPendingQueueSize,
      );
      expect(manager.snapshot.lastErrorCode, 'QUEUE_OVERFLOW');
    });
  });
}
