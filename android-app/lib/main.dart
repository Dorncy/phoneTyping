import 'dart:async';

import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:material_ui/material_ui.dart';

import 'core/connection_manager.dart';
import 'core/storage_service.dart';
import 'features/home/home_page.dart';
import 'service/background_monitor.dart';

/**
 * Shared Midnight Precision dark palette tokens used across the mobile interface.
 */
abstract final class MidnightPalette {
  static const Color background = Color(0xFF0B0F17);
  static const Color surface = Color(0xFF131A26);
  static const Color surfaceAlt = Color(0xFF1A2333);
  static const Color inputFill = Color(0xFF0E1420);
  static const Color border = Color(0xFF263247);
  static const Color textPrimary = Color(0xFFE6EDF3);
  static const Color textMuted = Color(0xFF94A3B8);
  static const Color accent = Color(0xFF38BDF8);
  static const Color indigo = Color(0xFF6366F1);
  static const Color usbGreen = Color(0xFF22C55E);
  static const Color warning = Color(0xFFF59E0B);
  static const Color error = Color(0xFFF43F5E);
}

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
      initialShowShortcutPanel: initialShowShortcutPanel,
    ),
  );
}

/**
 * Builds the Midnight Precision dark Material theme aligned with the cross-platform design tokens.
 */
ThemeData buildPhoneTypingTheme() {
  const colorScheme = ColorScheme.dark(
    primary: MidnightPalette.accent,
    secondary: MidnightPalette.indigo,
    tertiary: MidnightPalette.usbGreen,
    surface: MidnightPalette.surface,
    surfaceContainerHighest: MidnightPalette.surfaceAlt,
    onPrimary: MidnightPalette.background,
    onSecondary: MidnightPalette.textPrimary,
    onSurface: MidnightPalette.textPrimary,
    onSurfaceVariant: MidnightPalette.textMuted,
    error: MidnightPalette.error,
    onError: Color(0xFFFFFFFF),
    outline: MidnightPalette.border,
  );

  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    colorScheme: colorScheme,
    scaffoldBackgroundColor: MidnightPalette.background,
    appBarTheme: const AppBarTheme(
      backgroundColor: MidnightPalette.background,
      foregroundColor: MidnightPalette.textPrimary,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
    ),
    cardTheme: CardThemeData(
      color: MidnightPalette.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: MidnightPalette.border),
      ),
    ),
    dividerTheme: const DividerThemeData(
      color: MidnightPalette.border,
      thickness: 1,
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: MidnightPalette.surfaceAlt,
      contentTextStyle: const TextStyle(color: MidnightPalette.textPrimary),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: const BorderSide(color: MidnightPalette.border),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: MidnightPalette.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: MidnightPalette.border),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return MidnightPalette.background;
        }
        return MidnightPalette.textMuted;
      }),
      trackColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return MidnightPalette.accent;
        }
        return MidnightPalette.surfaceAlt;
      }),
      trackOutlineColor: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return MidnightPalette.accent;
        }
        return MidnightPalette.border;
      }),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        backgroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return MidnightPalette.accent.withValues(alpha: 0.18);
          }
          return MidnightPalette.surfaceAlt;
        }),
        foregroundColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return MidnightPalette.accent;
          }
          return MidnightPalette.textMuted;
        }),
        side: WidgetStateProperty.all(
          const BorderSide(color: MidnightPalette.border),
        ),
        shape: WidgetStateProperty.all(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        ),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        textStyle: const TextStyle(fontWeight: FontWeight.w600),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: MidnightPalette.textPrimary,
        side: const BorderSide(color: MidnightPalette.border),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: MidnightPalette.inputFill,
      hintStyle: const TextStyle(color: MidnightPalette.textMuted),
      labelStyle: const TextStyle(color: MidnightPalette.textMuted),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: MidnightPalette.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: MidnightPalette.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(
          color: MidnightPalette.accent,
          width: 1.5,
        ),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: MidnightPalette.error),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(
          color: MidnightPalette.error,
          width: 1.5,
        ),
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
    this.initialShowShortcutPanel,
  });

  final StorageService storageService;
  final ConnectionManager connectionManager;
  final BackgroundMonitor backgroundMonitor;
  final bool? initialShowShortcutPanel;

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
          initialShowShortcutPanel: initialShowShortcutPanel,
        ),
      ),
    );
  }
}
