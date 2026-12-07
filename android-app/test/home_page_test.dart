import 'dart:async';
import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:phone_typing/core/backoff.dart';
import 'package:phone_typing/core/connection_manager.dart';
import 'package:phone_typing/core/discovery_service.dart';
import 'package:phone_typing/core/models.dart';
import 'package:phone_typing/core/storage_service.dart';
import 'package:phone_typing/core/wss_client.dart';
import 'package:phone_typing/features/home/home_page.dart';
import 'package:phone_typing/main.dart';
import 'package:phone_typing/service/background_monitor.dart';
import 'package:shared_preferences/shared_preferences.dart';

/**
 * Minimal recording transport used in HomePage widget tests.
 */
class WidgetFakeTransport implements TransportClient {
  WidgetFakeTransport({this.failNextAckWithUipi = false});

  bool failNextAckWithUipi;
  final List<ProtocolEnvelope> sent = <ProtocolEnvelope>[];
  final StreamController<ProtocolEnvelope> _incoming =
      StreamController<ProtocolEnvelope>.broadcast(sync: true);
  final Completer<void> _done = Completer<void>();
  bool _open = true;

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
      if (!_incoming.isClosed) {
        _incoming.add(
          ProtocolEnvelope(
            type: 'auth_ok',
            msgId: 'auth-ok',
            ts: envelope.ts + 1,
          ),
        );
      }
    } else if (envelope.type == 'text_commit' ||
        envelope.type == 'key_action' ||
        envelope.type == 'clipboard_push') {
      if (!_incoming.isClosed) {
        if (failNextAckWithUipi) {
          failNextAckWithUipi = false;
          _incoming.add(
            ProtocolEnvelope(
              type: 'ack',
              msgId: 'ack-${envelope.msgId}',
              ts: envelope.ts + 1,
              payload: <String, dynamic>{
                'ref_msg_id': envelope.msgId,
                'status': 'error',
                'error_code': 'inject_failed',
                'detail': 'SendInput blocked by Windows UIPI',
              },
            ),
          );
        } else {
          _incoming.add(
            ProtocolEnvelope(
              type: 'ack',
              msgId: 'ack-${envelope.msgId}',
              ts: envelope.ts + 1,
              payload: <String, dynamic>{
                'ref_msg_id': envelope.msgId,
                'status': 'ok',
              },
            ),
          );
        }
      }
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
    deviceId: 'pc-widget-1',
    pcName: '測試電腦',
    port: 17890,
    token: 'tok-widget',
    certSha256: validSha,
    ips: <String>['192.168.1.20'],
    lastConnectedIp: '192.168.1.20',
  );

  group('computeLiveInputDelta', () {
    test('handles Chinese insertion and emoji rune deletion accurately', () {
      final inserted = computeLiveInputDelta('你好', '你好世界');
      expect(inserted.backspaceCount, 0);
      expect(inserted.insertedText, '世界');

      final deletedEmoji = computeLiveInputDelta('Hi😀', 'Hi');
      expect(deletedEmoji.backspaceCount, 1);
      expect(deletedEmoji.insertedText, '');

      final replaced = computeLiveInputDelta('測試A', '測試B');
      expect(replaced.backspaceCount, 1);
      expect(replaced.insertedText, 'B');
    });
  });

  group('HomePage widget tests', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
    });

    testWidgets(
      'defaults to draft mode, sends text, triggers hotkeys, and switches to live mode',
      (tester) async {
        final storage = await StorageService.create();
        final transport = WidgetFakeTransport();
        final manager = ConnectionManager(
          clientId: 'android-widget-1',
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

        await tester.runAsync(() => manager.connect());
        final monitor = BackgroundMonitor(driver: _NoopDriver());

        await tester.pumpWidget(
          MaterialApp(
            theme: buildPhoneTypingTheme(),
            home: HomePage(
              storageService: storage,
              connectionManager: manager,
              backgroundMonitor: monitor,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Default is draft mode with send buttons visible.
        expect(find.text('草稿確認'), findsOneWidget);
        expect(find.byKey(const Key('send_text_button')), findsOneWidget);
        expect(find.byKey(const Key('send_enter_button')), findsOneWidget);
        expect(find.text('USB'), findsOneWidget);

        // Type draft text and tap Send.
        await tester.enterText(
          find.byKey(const Key('typing_input_field')),
          '早安台灣',
        );
        await tester.tap(find.byKey(const Key('send_text_button')));
        await tester.pumpAndSettle();

        final textCommits = transport.sent
            .where((e) => e.type == 'text_commit')
            .toList();
        expect(textCommits.length, 1);
        expect(textCommits.first.payload['text'], '早安台灣');
        expect(textCommits.first.payload['append_enter'], false);

        // Scroll down to verify the history entry is rendered.
        await tester.scrollUntilVisible(
          find.text('早安台灣'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        expect(find.text('早安台灣'), findsOneWidget);

        // Trigger Ctrl+Z shortcut action chip.
        await tester.scrollUntilVisible(
          find.text('復原 Ctrl+Z'),
          -200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.text('復原 Ctrl+Z'));
        await tester.pumpAndSettle();

        final keyActions = transport.sent
            .where((e) => e.type == 'key_action')
            .toList();
        expect(keyActions.length, 1);
        expect(keyActions.first.payload['key'], 'CTRL_Z');

        // Switch to live sync mode and verify immediate dispatch.
        await tester.scrollUntilVisible(
          find.text('即時同步'),
          -200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.tap(find.text('即時同步'));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('send_text_button')), findsNothing);

        await tester.enterText(
          find.byKey(const Key('typing_input_field')),
          '即時文字',
        );
        await tester.pumpAndSettle();

        final liveCommits = transport.sent
            .where((e) => e.type == 'text_commit')
            .toList();
        expect(liveCommits.length, 2);
        expect(liveCommits.last.payload['text'], '即時文字');
        await tester.runAsync(() => manager.disconnect());
      },
    );

    testWidgets('shows unpaired notice when no PC is paired', (tester) async {
      final storage = await StorageService.create();
      final manager = ConnectionManager(
        clientId: 'android-widget-2',
        discoveryService: _NoopDiscovery(),
      );
      addTearDown(manager.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildPhoneTypingTheme(),
          home: HomePage(
            storageService: storage,
            connectionManager: manager,
            backgroundMonitor: BackgroundMonitor(driver: _NoopDriver()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('未配對'), findsOneWidget);
      expect(find.textContaining('尚未配對電腦'), findsWidgets);
    });

    testWidgets(
      'shows UIPI warning banner while connected on inject_failed and clears on next ok ack',
      (tester) async {
        final storage = await StorageService.create();
        final transport = WidgetFakeTransport(failNextAckWithUipi: true);
        final manager = ConnectionManager(
          clientId: 'android-widget-3',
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

        await tester.runAsync(() => manager.connect());

        await tester.pumpWidget(
          MaterialApp(
            theme: buildPhoneTypingTheme(),
            home: HomePage(
              storageService: storage,
              connectionManager: manager,
              backgroundMonitor: BackgroundMonitor(driver: _NoopDriver()),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('status_notice_banner')), findsNothing);

        // Send text -> receives inject_failed with UIPI detail while still connected.
        await tester.enterText(
          find.byKey(const Key('typing_input_field')),
          '管理員視窗測試',
        );
        await tester.tap(find.byKey(const Key('send_text_button')));
        await tester.pumpAndSettle();

        expect(manager.snapshot.isConnected, isTrue);
        expect(find.byKey(const Key('status_notice_banner')), findsOneWidget);
        expect(find.textContaining('Windows UIPI 權限限制'), findsOneWidget);

        // Subsequent successful send clears the warning banner.
        await tester.enterText(
          find.byKey(const Key('typing_input_field')),
          '一般視窗測試',
        );
        await tester.tap(find.byKey(const Key('send_text_button')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('status_notice_banner')), findsNothing);
        await tester.runAsync(() => manager.disconnect());
      },
    );
  });
}
