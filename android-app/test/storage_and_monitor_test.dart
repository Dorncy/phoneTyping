import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:phone_typing/core/app_theme.dart';
import 'package:phone_typing/core/connection_manager.dart';
import 'package:phone_typing/core/models.dart';
import 'package:phone_typing/core/storage_service.dart';
import 'package:phone_typing/service/background_monitor.dart';
import 'package:shared_preferences/shared_preferences.dart';

/**
 * Fake ForegroundTaskDriver recording service lifecycle operations for verification.
 */
class FakeForegroundTaskDriver implements ForegroundTaskDriver {
  bool initialized = false;
  bool running = false;
  int startCalls = 0;
  int updateCalls = 0;
  int stopCalls = 0;
  MonitorNotificationContent? lastPushed;

  @override
  bool get isSupportedPlatform => true;

  @override
  void initialize() {
    initialized = true;
  }

  @override
  Future<void> ensureNotificationPermission() async {}

  @override
  Future<bool> isRunning() async => running;

  @override
  Future<bool> startService(MonitorNotificationContent content) async {
    startCalls++;
    running = true;
    lastPushed = content;
    return true;
  }

  @override
  Future<bool> updateService(MonitorNotificationContent content) async {
    updateCalls++;
    lastPushed = content;
    return true;
  }

  @override
  Future<bool> stopService() async {
    stopCalls++;
    running = false;
    return true;
  }
}

void main() {
  const validSha =
      'FEDCBA9876543210FEDCBA9876543210FEDCBA9876543210FEDCBA9876543210';

  group('StorageService', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
    });

    test('defaults to InputMode.draft and persists paired PC and preferences', () async {
      final storage = await StorageService.create();

      expect(storage.loadInputMode(), InputMode.draft);
      expect(storage.loadChannelPreference(), ChannelPreference.auto);
      expect(storage.loadBackgroundMonitorEnabled(), isTrue);
      expect(storage.loadShowShortcutPanel(), isFalse);
      expect(storage.loadPairedPc(), isNull);

      await storage.saveShowShortcutPanel(true);
      expect(storage.loadShowShortcutPanel(), isTrue);
      await storage.saveShowShortcutPanel(false);
      expect(storage.loadShowShortcutPanel(), isFalse);

      final clientId = await storage.getOrCreateClientId(random: Random(7));
      expect(clientId, startsWith('android-'));
      expect(await storage.getOrCreateClientId(random: Random(99)), clientId);

      const pc = PairedPc(
        deviceId: 'dev-123',
        pcName: 'Home-PC',
        port: 17890,
        token: 'tok-abc',
        certSha256: validSha,
        ips: <String>['192.168.0.10'],
        lastConnectedIp: '192.168.0.10',
      );
      await storage.savePairedPc(pc);
      final loaded = storage.loadPairedPc();
      expect(loaded, isNotNull);
      expect(loaded!.deviceId, 'dev-123');
      expect(loaded.pcName, 'Home-PC');

      await storage.saveInputMode(InputMode.live);
      expect(storage.loadInputMode(), InputMode.live);

      await storage.clearPairedPc();
      expect(storage.loadPairedPc(), isNull);
    });

    test('caps send history at 30 items with newest first', () async {
      final storage = await StorageService.create();

      for (var i = 1; i <= 35; i++) {
        await storage.addHistoryItem(
          SendHistoryItem(
            id: 'h-$i',
            text: 'Entry $i',
            timestampMs: i * 1000,
          ),
        );
      }

      final history = storage.loadHistory();
      expect(history.length, StorageService.kMaxHistoryItems);
      expect(history.first.id, 'h-35');
      expect(history.last.id, 'h-6');
    });

    test('regenerates clientId when persisted value has invalid characters', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'phonetyping_client_id_v1': 'invalid client id with spaces!',
      });
      final storage = await StorageService.create();
      final regenerated = await storage.getOrCreateClientId(random: Random(11));

      expect(regenerated, matches(RegExp(r'^[A-Za-z0-9._:-]{1,64}$')));
      expect(regenerated, isNot('invalid client id with spaces!'));
    });

    test('defaults to AppThemePreference.light and persists light/dark theme preferences', () async {
      final storage = await StorageService.create();

      expect(storage.loadThemePreference(), AppThemePreference.light);

      await storage.saveThemePreference(AppThemePreference.dark);
      expect(storage.loadThemePreference(), AppThemePreference.dark);

      await storage.saveThemePreference(AppThemePreference.light);
      expect(storage.loadThemePreference(), AppThemePreference.light);
    });

    test('falls back to AppThemePreference.light when persisted theme value is unknown', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'phonetyping_theme_pref_v1': 'unexpected_theme_value',
      });
      final storage = await StorageService.create();

      expect(storage.loadThemePreference(), AppThemePreference.light);
    });
  });

  group('BackgroundMonitor & status mapping', () {
    test('maps connection statuses into Traditional Chinese notification labels', () {
      final usb = mapConnectionStatusToNotification(
        status: ConnectionStateStatus.connected,
        channel: ConnectionChannel.usb,
        pcName: 'Office-PC',
        rttMs: 8,
      );
      expect(usb.title, contains('USB 已連線'));
      expect(usb.text, contains('Office-PC'));
      expect(usb.text, contains('8ms'));

      final wifi = mapConnectionStatusToNotification(
        status: ConnectionStateStatus.connected,
        channel: ConnectionChannel.wifi,
        pcName: 'Office-PC',
        rttMs: 24,
      );
      expect(wifi.title, contains('Wi-Fi 已連線'));
      expect(wifi.text, contains('24ms'));

      final detecting = mapConnectionStatusToNotification(
        status: ConnectionStateStatus.reconnecting,
        pcName: 'Office-PC',
      );
      expect(detecting.title, contains('背景偵測中'));

      final unpaired = mapConnectionStatusToNotification(
        status: ConnectionStateStatus.unpaired,
      );
      expect(unpaired.title, contains('尚未配對'));
    });

    test('starts, deduplicates updates, and stops foreground service cleanly', () async {
      final driver = FakeForegroundTaskDriver();
      final monitor = BackgroundMonitor(driver: driver);

      const detectingSnap = ConnectionSnapshot(
        status: ConnectionStateStatus.reconnecting,
        channelPreference: ChannelPreference.auto,
      );
      await monitor.start(detectingSnap);
      expect(driver.initialized, isTrue);
      expect(driver.startCalls, 1);
      expect(driver.lastPushed!.title, contains('背景偵測中'));

      // Identical snapshot should not trigger redundant updateService call.
      await monitor.syncWithSnapshot(detectingSnap);
      expect(driver.updateCalls, 0);

      const usbSnap = ConnectionSnapshot(
        status: ConnectionStateStatus.connected,
        channelPreference: ChannelPreference.auto,
        activeChannel: ConnectionChannel.usb,
      );
      await monitor.syncWithSnapshot(usbSnap);
      expect(driver.updateCalls, 1);
      expect(driver.lastPushed!.title, contains('USB 已連線'));

      await monitor.stop();
      expect(driver.stopCalls, 1);
      expect(driver.running, isFalse);
    });
  });
}
