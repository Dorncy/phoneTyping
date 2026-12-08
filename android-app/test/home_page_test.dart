import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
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
  /**
   * Creates a WidgetFakeTransport with optional UIPI failure injection on the next ack.
   */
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

    test(
      'detects backspace on empty live editor via sentinel deletion and rearms without false positives',
      () {
        // Empty armed editor loses sentinel -> must send 1 backspace and rearm.
        final emptyDel = evaluateLiveInputChange(
          previousCommitted: '',
          rawCurrentText: '',
        );
        expect(emptyDel.delta.backspaceCount, 1);
        expect(emptyDel.delta.insertedText, '');
        expect(emptyDel.shouldRearmSentinel, isTrue);

        // Armed editor with intact sentinel (e.g. cursor tap) -> no-op.
        final armedIdle = evaluateLiveInputChange(
          previousCommitted: '',
          rawCurrentText: kLiveBackspaceSentinel,
        );
        expect(armedIdle.delta.isEmpty, isTrue);
        expect(armedIdle.shouldRearmSentinel, isFalse);

        // Typing with leading sentinel strips sentinel cleanly before sending.
        final typed = evaluateLiveInputChange(
          previousCommitted: '',
          rawCurrentText: '$kLiveBackspaceSentinel' '你好',
        );
        expect(typed.delta.backspaceCount, 0);
        expect(typed.delta.insertedText, '你好');
        expect(typed.nextCommitted, '你好');
        expect(typed.shouldRearmSentinel, isFalse);

        // Select-all delete removes exact rune count (not +1) and rearms sentinel.
        final selectAllDel = evaluateLiveInputChange(
          previousCommitted: '你好',
          rawCurrentText: '',
        );
        expect(selectAllDel.delta.backspaceCount, 2);
        expect(selectAllDel.delta.insertedText, '');
        expect(selectAllDel.nextCommitted, '');
        expect(selectAllDel.shouldRearmSentinel, isTrue);
      },
    );
  });

  group('HomePage widget tests', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
    });

    testWidgets(
      'hides shortcut panel by default, omits send history, sends draft text, and switches to live mode',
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

        // Streamlined default view: shortcut panel and history strip are absent.
        expect(find.text('草稿'), findsOneWidget);
        expect(find.byKey(const Key('send_text_button')), findsOneWidget);
        expect(find.byKey(const Key('send_enter_button')), findsOneWidget);
        expect(find.text('USB 已連線'), findsOneWidget);
        expect(find.byKey(const Key('shortcut_panel')), findsNothing);
        expect(find.byKey(const Key('recent_history_strip')), findsNothing);
        expect(find.text('最近發送'), findsNothing);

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

        // Editor clears after send and no recent history UI is rendered or persisted.
        final textField = tester.widget<TextField>(
          find.byKey(const Key('typing_input_field')),
        );
        expect(textField.controller?.text, isEmpty);
        expect(find.byKey(const Key('recent_history_strip')), findsNothing);
        expect(find.text('最近發送'), findsNothing);
        expect(storage.loadHistory(), isEmpty);

        // Switch to live sync mode, then verify immediate dispatch.
        await tester.tap(find.text('即時'));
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

        // Clear live editor -> arms invisible sentinel; pressing backspace on empty
        // editor deletes sentinel, sends BACKSPACE to PC, and rearms for repeated presses.
        await tester.tap(find.byKey(const Key('clear_input_button')));
        await tester.pumpAndSettle();

        final liveField = tester.widget<TextField>(
          find.byKey(const Key('typing_input_field')),
        );
        expect(liveField.controller?.text, kLiveBackspaceSentinel);

        // Simulate soft-keyboard Backspace pressed twice on empty live field.
        liveField.controller!.value = const TextEditingValue(
          text: '',
          selection: TextSelection.collapsed(offset: 0),
        );
        await tester.pumpAndSettle();
        expect(liveField.controller?.text, kLiveBackspaceSentinel);

        liveField.controller!.value = const TextEditingValue(
          text: '',
          selection: TextSelection.collapsed(offset: 0),
        );
        await tester.pumpAndSettle();
        expect(liveField.controller?.text, kLiveBackspaceSentinel);

        final backspaceActions = transport.sent
            .where(
              (e) =>
                  e.type == 'key_action' && e.payload['key'] == 'BACKSPACE',
            )
            .toList();
        expect(backspaceActions.length, 2);

        // Switching back to Draft mode must strip the invisible sentinel cleanly.
        await tester.tap(find.text('草稿'));
        await tester.pumpAndSettle();
        expect(liveField.controller?.text, isEmpty);
        await tester.runAsync(() => manager.disconnect());
      },
    );

    testWidgets(
      'renders shortcut panel when enabled and dispatches Enter, Ctrl+Z, Tab, and Arrow keys',
      (tester) async {
        final storage = await StorageService.create();
        await storage.saveShowShortcutPanel(true);

        final transport = WidgetFakeTransport();
        final manager = ConnectionManager(
          clientId: 'android-widget-shortcuts',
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

        await tester.pumpWidget(
          MaterialApp(
            theme: buildPhoneTypingTheme(),
            home: HomePage(
              storageService: storage,
              connectionManager: manager,
              backgroundMonitor: BackgroundMonitor(driver: _NoopDriver()),
              initialShowShortcutPanel: true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('shortcut_panel')), findsOneWidget);

        await tester.tap(find.byKey(const Key('key_enter')));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('key_ctrl_z')));
        await tester.pumpAndSettle();

        // Expand extended navigation and function keys group.
        expect(find.byKey(const Key('key_tab')), findsNothing);
        await tester.tap(find.byKey(const Key('toggle_extended_keys_button')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('key_tab')), findsOneWidget);
        expect(find.byKey(const Key('key_arrow_up')), findsOneWidget);

        await tester.ensureVisible(find.byKey(const Key('key_tab')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('key_tab')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.byKey(const Key('key_arrow_up')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('key_arrow_up')));
        await tester.pumpAndSettle();

        final sentKeys = transport.sent
            .where((e) => e.type == 'key_action')
            .map((e) => e.payload['key'])
            .toList();
        expect(sentKeys, <String>['ENTER', 'CTRL_Z', 'TAB', 'ARROW_UP']);

        await tester.runAsync(() => manager.disconnect());
      },
    );

    testWidgets(
      'enabling shortcut panel switch in SettingsPage immediately reveals shortcut_panel on HomePage',
      (tester) async {
        final storage = await StorageService.create();
        final manager = ConnectionManager(
          clientId: 'android-widget-settings-toggle',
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

        expect(find.byKey(const Key('shortcut_panel')), findsNothing);
        expect(storage.loadShowShortcutPanel(), isFalse);

        // Open SettingsPage and toggle the shortcut panel switch on.
        await tester.tap(find.byKey(const Key('open_settings_button')));
        await tester.pumpAndSettle();

        final toggleFinder = find.byKey(const Key('toggle_shortcut_panel'));
        expect(toggleFinder, findsOneWidget);
        await tester.tap(toggleFinder);
        await tester.pumpAndSettle();

        expect(storage.loadShowShortcutPanel(), isTrue);

        // Navigate back to HomePage and verify shortcut_panel is immediately rendered.
        await tester.pageBack();
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('shortcut_panel')), findsOneWidget);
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

    testWidgets(
      'defaults to Warm Linen light theme, toggles via AppBar button and SettingsPage selector with persistence',
      (tester) async {
        final storage = await StorageService.create();
        final manager = ConnectionManager(
          clientId: 'android-widget-theme',
          discoveryService: _NoopDiscovery(),
        );
        addTearDown(manager.dispose);

        await tester.pumpWidget(
          PhoneTypingApp(
            storageService: storage,
            connectionManager: manager,
            backgroundMonitor: BackgroundMonitor(driver: _NoopDriver()),
          ),
        );
        await tester.pumpAndSettle();

        // Defaults to Warm Linen light theme.
        final initialScaffold = tester.widget<Scaffold>(find.byType(Scaffold));
        expect(initialScaffold.backgroundColor, AppPalette.light.background);
        expect(storage.loadThemePreference(), AppThemePreference.light);
        expect(find.byIcon(Icons.dark_mode_rounded), findsOneWidget);

        // Tap AppBar quick toggle button -> immediately switches to dark and persists.
        await tester.tap(find.byKey(const Key('toggle_theme_button')));
        await tester.pumpAndSettle();

        final darkScaffold = tester.widget<Scaffold>(find.byType(Scaffold));
        expect(darkScaffold.backgroundColor, AppPalette.dark.background);
        expect(storage.loadThemePreference(), AppThemePreference.dark);
        expect(find.byIcon(Icons.light_mode_rounded), findsOneWidget);

        // Open SettingsPage and verify theme_mode_selector switches back to light immediately.
        await tester.tap(find.byKey(const Key('open_settings_button')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('theme_mode_selector')), findsOneWidget);
        expect(
          tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
          AppPalette.dark.background,
        );

        await tester.tap(find.text('淺色（米色）'));
        await tester.pumpAndSettle();

        expect(
          tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
          AppPalette.light.background,
        );
        expect(storage.loadThemePreference(), AppThemePreference.light);

        // Switch to dark via SettingsPage selector and verify immediate update.
        await tester.tap(find.text('深色（極光）'));
        await tester.pumpAndSettle();

        expect(
          tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
          AppPalette.dark.background,
        );
        expect(storage.loadThemePreference(), AppThemePreference.dark);

        // Switch back to light, return to HomePage, and confirm HomePage reflects light theme.
        await tester.tap(find.text('淺色（米色）'));
        await tester.pumpAndSettle();

        await tester.pageBack();
        await tester.pumpAndSettle();

        expect(
          tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
          AppPalette.light.background,
        );
        expect(storage.loadThemePreference(), AppThemePreference.light);
      },
    );
  });
}
