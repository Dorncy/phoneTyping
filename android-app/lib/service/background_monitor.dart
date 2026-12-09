import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

import '../core/connection_manager.dart';
import '../core/models.dart';

/**
 * Immutable notification title and body pair shown by the Android foreground service.
 */
class MonitorNotificationContent {
  /**
   * Creates a MonitorNotificationContent instance.
   */
  const MonitorNotificationContent({
    required this.title,
    required this.text,
  });

  final String title;
  final String text;

  @override
  bool operator ==(Object other) {
    return other is MonitorNotificationContent &&
        other.title == title &&
        other.text == text;
  }

  @override
  int get hashCode => Object.hash(title, text);
}

/**
 * Pure mapping function translating connection state into Traditional Chinese notification copy.
 */
MonitorNotificationContent mapConnectionStatusToNotification({
  required ConnectionStateStatus status,
  ConnectionChannel? channel,
  String? pcName,
  int? rttMs,
}) {
  final targetName = (pcName != null && pcName.trim().isNotEmpty)
      ? pcName.trim()
      : '已配對電腦';

  if (status == ConnectionStateStatus.unpaired) {
    return const MonitorNotificationContent(
      title: 'phoneTyping - 尚未配對',
      text: '點擊開啟並掃碼配對電腦',
    );
  }

  if (status == ConnectionStateStatus.connected) {
    final latencySuffix = rttMs != null ? '（${rttMs}ms）' : '';
    if (channel == ConnectionChannel.usb) {
      return MonitorNotificationContent(
        title: 'phoneTyping - USB 已連線',
        text: '已透過 USB 連線至 $targetName$latencySuffix，點擊開啟輸入介面',
      );
    }
    return MonitorNotificationContent(
      title: 'phoneTyping - Wi-Fi 已連線',
      text: '已透過 Wi-Fi 連線至 $targetName$latencySuffix，點擊開啟輸入介面',
    );
  }

  return MonitorNotificationContent(
    title: 'phoneTyping - 背景偵測中',
    text: '正在背景偵測 $targetName（USB／區域網），點擊開啟輸入介面',
  );
}

/**
 * Top-level entry point invoked by flutter_foreground_task in the background isolate.
 */
@pragma('vm:entry-point')
void phoneTypingForegroundCallback() {
  FlutterForegroundTask.setTaskHandler(PhoneTypingTaskHandler());
}

/**
 * Minimal background task handler keeping the foreground service alive and responsive.
 */
class PhoneTypingTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    developer.log(
      'Foreground monitor started (starter=${starter.name})',
      name: 'phoneTyping.bg',
    );
  }

  @override
  void onRepeatEvent(DateTime timestamp) {
    FlutterForegroundTask.sendDataToMain(<String, dynamic>{
      'event': 'heartbeat',
      'ts': timestamp.millisecondsSinceEpoch,
    });
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    developer.log(
      'Foreground monitor stopped (isTimeout=$isTimeout)',
      name: 'phoneTyping.bg',
    );
  }

  @override
  void onNotificationPressed() {
    FlutterForegroundTask.launchApp('/');
  }
}

/**
 * Platform driver abstraction for flutter_foreground_task to enable deterministic testing.
 */
abstract class ForegroundTaskDriver {
  /**
   * Returns true when the current runtime platform supports the foreground service.
   */
  bool get isSupportedPlatform;

  /**
   * Initializes the foreground task notification channel and runtime options.
   */
  void initialize();

  /**
   * Requests notification permission when required on Android 13+.
   */
  Future<void> ensureNotificationPermission();

  /**
   * Returns whether the foreground service is currently active.
   */
  Future<bool> isRunning();

  /**
   * Starts the foreground service with the provided notification content.
   */
  Future<bool> startService(MonitorNotificationContent content);

  /**
   * Updates the active foreground notification content.
   */
  Future<bool> updateService(MonitorNotificationContent content);

  /**
   * Stops the active foreground service.
   */
  Future<bool> stopService();
}

/**
 * Production ForegroundTaskDriver backed by flutter_foreground_task 11.x.
 */
class FlutterForegroundTaskDriver implements ForegroundTaskDriver {
  /**
   * Creates a FlutterForegroundTaskDriver.
   */
  const FlutterForegroundTaskDriver();

  @override
  bool get isSupportedPlatform => !kIsWeb && Platform.isAndroid;

  @override
  void initialize() {
    if (!isSupportedPlatform) {
      return;
    }
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'phonetyping_monitor_channel',
        channelName: 'phoneTyping 常駐連線偵測',
        channelDescription: '維持 USB 與區域網連線偵測，方便隨時從通知欄快速開啟輸入介面。',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
        enableVibration: false,
        playSound: false,
        showWhen: false,
        showBadge: false,
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.repeat(5000),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: true,
        allowAutoRestart: true,
      ),
    );
  }

  @override
  Future<void> ensureNotificationPermission() async {
    if (!isSupportedPlatform) {
      return;
    }
    final status =
        await FlutterForegroundTask.checkNotificationPermission();
    if (status != NotificationPermission.granted) {
      await FlutterForegroundTask.requestNotificationPermission();
    }
  }

  @override
  Future<bool> isRunning() async {
    if (!isSupportedPlatform) {
      return false;
    }
    return FlutterForegroundTask.isRunningService;
  }

  @override
  Future<bool> startService(MonitorNotificationContent content) async {
    if (!isSupportedPlatform) {
      return false;
    }
    final result = await FlutterForegroundTask.startService(
      serviceId: 17890,
      serviceTypes: <ForegroundServiceTypes>[
        ForegroundServiceTypes.dataSync,
      ],
      notificationTitle: content.title,
      notificationText: content.text,
      notificationInitialRoute: '/',
      callback: phoneTypingForegroundCallback,
    );
    return result is ServiceRequestSuccess;
  }

  @override
  Future<bool> updateService(MonitorNotificationContent content) async {
    if (!isSupportedPlatform) {
      return false;
    }
    final result = await FlutterForegroundTask.updateService(
      notificationTitle: content.title,
      notificationText: content.text,
    );
    return result is ServiceRequestSuccess;
  }

  @override
  Future<bool> stopService() async {
    if (!isSupportedPlatform) {
      return true;
    }
    final result = await FlutterForegroundTask.stopService();
    return result is ServiceRequestSuccess;
  }
}

/**
 * Coordinates the Android foreground monitoring service and keeps its notification in sync.
 */
class BackgroundMonitor {
  /**
   * Creates a BackgroundMonitor with an optional mockable driver.
   */
  BackgroundMonitor({
    ForegroundTaskDriver? driver,
  }) : _driver = driver ?? const FlutterForegroundTaskDriver();

  final ForegroundTaskDriver _driver;
  bool _initialized = false;
  bool _enabled = false;
  MonitorNotificationContent? _lastContent;

  /**
   * Returns true when background monitoring is enabled by the user.
   */
  bool get isEnabled => _enabled;

  /**
   * Returns the most recent notification content pushed to the foreground service.
   */
  MonitorNotificationContent? get lastContent => _lastContent;

  /**
   * Initializes the underlying foreground task configuration once.
   */
  void initialize() {
    if (_initialized) {
      return;
    }
    _driver.initialize();
    _initialized = true;
  }

  /**
   * Enables or disables the foreground service according to user preference.
   */
  Future<void> setEnabled(
    bool enabled, {
    required ConnectionSnapshot currentSnapshot,
  }) async {
    _enabled = enabled;
    if (!enabled) {
      await stop();
      return;
    }
    await start(currentSnapshot);
  }

  /**
   * Starts the foreground service if supported and not already running.
   */
  Future<void> start(ConnectionSnapshot snapshot) async {
    initialize();
    _enabled = true;
    final content = mapConnectionStatusToNotification(
      status: snapshot.status,
      channel: snapshot.activeChannel,
      pcName: snapshot.pairedPc?.pcName,
      rttMs: snapshot.rttMs,
    );
    _lastContent = content;

    if (!_driver.isSupportedPlatform) {
      return;
    }
    try {
      await _driver.ensureNotificationPermission();
      if (await _driver.isRunning()) {
        await _driver.updateService(content);
      } else {
        await _driver.startService(content);
      }
    } catch (error) {
      developer.log(
        'Failed to start foreground monitor: $error',
        name: 'phoneTyping.bg',
      );
    }
  }

  /**
   * Updates the notification whenever the connection manager state changes.
   */
  Future<void> syncWithSnapshot(ConnectionSnapshot snapshot) async {
    final content = mapConnectionStatusToNotification(
      status: snapshot.status,
      channel: snapshot.activeChannel,
      pcName: snapshot.pairedPc?.pcName,
      rttMs: snapshot.rttMs,
    );
    if (!_enabled) {
      return;
    }
    if (_lastContent == content) {
      return;
    }
    _lastContent = content;

    if (!_driver.isSupportedPlatform) {
      return;
    }
    try {
      if (await _driver.isRunning()) {
        await _driver.updateService(content);
      }
    } catch (error) {
      developer.log(
        'Failed to update foreground notification: $error',
        name: 'phoneTyping.bg',
      );
    }
  }

  /**
   * Stops the foreground service when background monitoring is disabled.
   */
  Future<void> stop() async {
    _enabled = false;
    if (!_driver.isSupportedPlatform) {
      return;
    }
    try {
      if (await _driver.isRunning()) {
        await _driver.stopService();
      }
    } catch (error) {
      developer.log(
        'Failed to stop foreground monitor: $error',
        name: 'phoneTyping.bg',
      );
    }
  }

  /**
   * Displays active media/file transfer progress in the foreground notification.
   */
  Future<void> updateTransferProgress({
    required String fileName,
    required int bytesDone,
    required int totalBytes,
    required TransferDirection direction,
  }) async {
    if (!_enabled) {
      return;
    }
    final pct = totalBytes > 0
        ? ((bytesDone * 100) ~/ totalBytes).clamp(0, 100)
        : 0;
    final dirLabel = direction == TransferDirection.phoneToPc
        ? '傳送至電腦'
        : '接收自電腦';
    final content = MonitorNotificationContent(
      title: 'phoneTyping - $dirLabel ($pct%)',
      text: fileName,
    );
    if (_lastContent == content) {
      return;
    }
    _lastContent = content;
    if (!_driver.isSupportedPlatform) {
      return;
    }
    try {
      if (await _driver.isRunning()) {
        await _driver.updateService(content);
      }
    } catch (error) {
      developer.log(
        'Failed to update transfer notification: $error',
        name: 'phoneTyping.bg',
      );
    }
  }

  /**
   * Restores the standard connection status notification after transfer finishes.
   */
  Future<void> clearTransferProgress(ConnectionSnapshot snapshot) async {
    await syncWithSnapshot(snapshot);
  }
}
