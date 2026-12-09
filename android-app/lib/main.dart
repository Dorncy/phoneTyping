import 'dart:async';

import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:material_ui/material_ui.dart';

import 'core/app_theme.dart';
import 'core/connection_manager.dart';
import 'core/storage_service.dart';
import 'core/transfer_service.dart';
import 'core/update_service.dart';
import 'features/home/home_page.dart';
import 'service/background_monitor.dart';

export 'core/app_theme.dart';

/**
 * Application entry point initializing communication ports, storage, connection, and foreground service.
 */
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterForegroundTask.initCommunicationPort();

  final storageService = await StorageService.create();
  final clientId = await storageService.getOrCreateClientId();
  final initialPc = storageService.loadPairedPc();
  final initialPref = storageService.loadChannelPreference();
  final backgroundEnabled = storageService.loadBackgroundMonitorEnabled();
  final initialShowShortcutPanel = storageService.loadShowShortcutPanel();
  final initialThemePreference = storageService.loadThemePreference();
  final initialAllowReceiveFromPc = storageService.loadAllowReceiveFromPc();
  final initialLastKnownPcReceiveDir = storageService
      .loadLastKnownPcReceiveDir();

  final connectionManager = ConnectionManager(
    clientId: clientId,
    initialPairedPc: initialPc,
    initialChannelPreference: initialPref,
    initialAllowReceiveFromPc: initialAllowReceiveFromPc,
    initialLastKnownPcReceiveDir: initialLastKnownPcReceiveDir,
    onPairedPcUpdated: (updatedPc) async {
      await storageService.savePairedPc(updatedPc);
    },
    onPcReceiveDirUpdated: (receiveDir) async {
      await storageService.saveLastKnownPcReceiveDir(receiveDir);
    },
  );

  final backgroundMonitor = BackgroundMonitor();
  backgroundMonitor.initialize();
  connectionManager.addListener(() {
    unawaited(backgroundMonitor.syncWithSnapshot(connectionManager.snapshot));
  });
  if (backgroundEnabled) {
    unawaited(backgroundMonitor.start(connectionManager.snapshot));
  }
  if (initialPc != null) {
    unawaited(connectionManager.connect());
  }

  final transferService = TransferService(
    connectionManager: connectionManager,
    storageService: storageService,
    backgroundMonitor: backgroundMonitor,
  );
  unawaited(transferService.initialize());

  final updateService = UpdateService(storageService: storageService);
  unawaited(updateService.runStartupCheck());

  runApp(
    PhoneTypingApp(
      storageService: storageService,
      connectionManager: connectionManager,
      backgroundMonitor: backgroundMonitor,
      updateService: updateService,
      transferService: transferService,
      initialShowShortcutPanel: initialShowShortcutPanel,
      initialThemePreference: initialThemePreference,
    ),
  );
}

/**
 * Root Flutter application widget managing global theme state and foreground service wrapping.
 */
class PhoneTypingApp extends StatefulWidget {
  /**
   * Creates a PhoneTypingApp widget.
   */
  const PhoneTypingApp({
    super.key,
    required this.storageService,
    required this.connectionManager,
    required this.backgroundMonitor,
    this.updateService,
    this.transferService,
    this.initialShowShortcutPanel,
    this.initialThemePreference,
  });

  final StorageService storageService;
  final ConnectionManager connectionManager;
  final BackgroundMonitor backgroundMonitor;
  final UpdateService? updateService;
  final TransferService? transferService;
  final bool? initialShowShortcutPanel;
  final AppThemePreference? initialThemePreference;

  @override
  State<PhoneTypingApp> createState() => _PhoneTypingAppState();
}

class _PhoneTypingAppState extends State<PhoneTypingApp> {
  late AppThemePreference _themePreference;

  @override
  void initState() {
    super.initState();
    _themePreference =
        widget.initialThemePreference ??
        widget.storageService.loadThemePreference();
  }

  Future<void> _handleThemePreferenceChanged(
    AppThemePreference nextPreference,
  ) async {
    if (_themePreference != nextPreference) {
      setState(() {
        _themePreference = nextPreference;
      });
    }
    await widget.storageService.saveThemePreference(nextPreference);
  }

  @override
  Widget build(BuildContext context) {
    return WithForegroundTask(
      child: MaterialApp(
        title: 'phoneTyping',
        debugShowCheckedModeBanner: false,
        theme: buildPhoneTypingTheme(_themePreference),
        home: HomePage(
          storageService: widget.storageService,
          connectionManager: widget.connectionManager,
          backgroundMonitor: widget.backgroundMonitor,
          updateService: widget.updateService,
          transferService: widget.transferService,
          initialShowShortcutPanel: widget.initialShowShortcutPanel,
          themePreference: _themePreference,
          onThemePreferenceChanged: _handleThemePreferenceChanged,
        ),
      ),
    );
  }
}
