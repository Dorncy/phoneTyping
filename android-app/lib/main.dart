import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

import 'core/connection_manager.dart';
import 'core/storage_service.dart';
import 'features/home/home_page.dart';
import 'service/background_monitor.dart';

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

  final connectionManager = ConnectionManager(
    clientId: clientId,
    initialPairedPc: initialPc,
    initialChannelPreference: initialPref,
    onPairedPcUpdated: (updatedPc) async {
      await storageService.savePairedPc(updatedPc);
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

  runApp(
    PhoneTypingApp(
      storageService: storageService,
      connectionManager: connectionManager,
      backgroundMonitor: backgroundMonitor,
    ),
  );
}

/**
 * Builds the dark mode Material theme matching the project visual specification.
 */
ThemeData buildPhoneTypingTheme() {
  const bg = Color(0xFF0D1117);
  const surface = Color(0xFF161B22);
  const accent = Color(0xFF58A6FF);
  const border = Color(0xFF30363D);

  final colorScheme = const ColorScheme.dark(
    primary: accent,
    secondary: Color(0xFF3FB950),
    surface: surface,
    onPrimary: Color(0xFF0D1117),
    onSurface: Color(0xFFE6EDF3),
    outline: border,
  );

  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    colorScheme: colorScheme,
    scaffoldBackgroundColor: bg,
    appBarTheme: const AppBarTheme(
      backgroundColor: surface,
      foregroundColor: Color(0xFFE6EDF3),
      elevation: 0,
    ),
    cardTheme: CardThemeData(
      color: surface,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: border),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: const Color(0xFF0B0F14),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: accent, width: 1.5),
      ),
    ),
  );
}

/**
 * Root Flutter application widget wrapped in WithForegroundTask for background lifecycle support.
 */
class PhoneTypingApp extends StatelessWidget {
  /**
   * Creates a PhoneTypingApp widget.
   */
  const PhoneTypingApp({
    super.key,
    required this.storageService,
    required this.connectionManager,
    required this.backgroundMonitor,
  });

  final StorageService storageService;
  final ConnectionManager connectionManager;
  final BackgroundMonitor backgroundMonitor;

  @override
  Widget build(BuildContext context) {
    return WithForegroundTask(
      child: MaterialApp(
        title: 'phoneTyping',
        debugShowCheckedModeBanner: false,
        theme: buildPhoneTypingTheme(),
        home: HomePage(
          storageService: storageService,
          connectionManager: connectionManager,
          backgroundMonitor: backgroundMonitor,
        ),
      ),
    );
  }
}
