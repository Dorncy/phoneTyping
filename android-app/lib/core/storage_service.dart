import 'dart:convert';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import 'app_theme.dart';
import 'models.dart';

/**
 * Local persistence wrapper built on SharedPreferences for pairing state, settings, and send history.
 */
class StorageService {
  /**
   * Creates a StorageService using an already-initialized SharedPreferences instance.
   */
  StorageService(this._prefs);

  static const String _keyPairedPc = 'phonetyping_paired_pc_v1';
  static const String _keyInputMode = 'phonetyping_input_mode_v1';
  static const String _keyChannelPref = 'phonetyping_channel_pref_v1';
  static const String _keyCommitMode = 'phonetyping_commit_mode_v1';
  static const String _keyBackgroundEnabled = 'phonetyping_bg_enabled_v1';
  static const String _keyShowShortcutPanel = 'phonetyping_show_shortcut_panel_v1';
  static const String _keyThemePref = 'phonetyping_theme_pref_v1';
  static const String _keyClientId = 'phonetyping_client_id_v1';
  static const String _keyHistory = 'phonetyping_send_history_v1';
  static const String _keyIgnoredUpdateVersion =
      'phonetyping_ignored_update_version_v1';
  static const String _keyLastUpdateCheckMs =
      'phonetyping_last_update_check_ms_v1';
  static const String _keyAllowReceiveFromPc =
      'phonetyping_allow_receive_from_pc_v1';
  static const String _keyConfirmBeforeReceiveFromPc =
      'phonetyping_confirm_before_receive_from_pc_v1';
  static const String _keyLastKnownPcReceiveDir =
      'phonetyping_last_known_pc_receive_dir_v1';
  static const int kMaxHistoryItems = 30;
  static final RegExp _validClientIdPattern = RegExp(r'^[A-Za-z0-9._:-]{1,64}$');

  final SharedPreferences _prefs;

  /**
   * Opens SharedPreferences and returns a ready StorageService instance.
   */
  static Future<StorageService> create() async {
    final prefs = await SharedPreferences.getInstance();
    return StorageService(prefs);
  }

  /**
   * Returns a stable unique client identifier, regenerating if missing or malformed.
   */
  Future<String> getOrCreateClientId({Random? random}) async {
    final existing = _prefs.getString(_keyClientId);
    if (existing != null && _validClientIdPattern.hasMatch(existing)) {
      return existing;
    }
    final rng = random ?? Random.secure();
    final bytes = List<int>.generate(12, (_) => rng.nextInt(256));
    final hex = bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final generated = 'android-$hex';
    await _prefs.setString(_keyClientId, generated);
    return generated;
  }

  /**
   * Loads the currently paired PC record, or null if unpaired or corrupted.
   */
  PairedPc? loadPairedPc() {
    final raw = _prefs.getString(_keyPairedPc);
    if (raw == null || raw.isEmpty) {
      return null;
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return PairedPc.fromJson(decoded);
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  /**
   * Persists the paired PC record.
   */
  Future<void> savePairedPc(PairedPc pc) async {
    await _prefs.setString(_keyPairedPc, jsonEncode(pc.toJson()));
  }

  /**
   * Removes the stored paired PC record.
   */
  Future<void> clearPairedPc() async {
    await _prefs.remove(_keyPairedPc);
  }

  /**
   * Loads the preferred input mode, defaulting to InputMode.draft.
   */
  InputMode loadInputMode() {
    return InputMode.fromStorage(_prefs.getString(_keyInputMode));
  }

  /**
   * Persists the preferred input mode.
   */
  Future<void> saveInputMode(InputMode mode) async {
    await _prefs.setString(_keyInputMode, mode.storageValue);
  }

  /**
   * Loads the preferred connection channel policy, defaulting to ChannelPreference.auto.
   */
  ChannelPreference loadChannelPreference() {
    return ChannelPreference.fromStorage(_prefs.getString(_keyChannelPref));
  }

  /**
   * Persists the preferred connection channel policy.
   */
  Future<void> saveChannelPreference(ChannelPreference pref) async {
    await _prefs.setString(_keyChannelPref, pref.storageValue);
  }

  /**
   * Loads the default text commit mode, defaulting to TextCommitMode.unicode.
   */
  TextCommitMode loadTextCommitMode() {
    return TextCommitMode.fromWire(_prefs.getString(_keyCommitMode));
  }

  /**
   * Persists the default text commit mode.
   */
  Future<void> saveTextCommitMode(TextCommitMode mode) async {
    await _prefs.setString(_keyCommitMode, mode.wireValue);
  }

  /**
   * Loads whether the foreground background monitor should be active, defaulting to true.
   */
  bool loadBackgroundMonitorEnabled() {
    return _prefs.getBool(_keyBackgroundEnabled) ?? true;
  }

  /**
   * Persists whether the foreground background monitor is enabled.
   */
  Future<void> saveBackgroundMonitorEnabled(bool enabled) async {
    await _prefs.setBool(_keyBackgroundEnabled, enabled);
  }

  /**
   * Loads whether the home screen shortcut panel is displayed, defaulting to false.
   */
  bool loadShowShortcutPanel() {
    return _prefs.getBool(_keyShowShortcutPanel) ?? false;
  }

  /**
   * Persists whether the home screen shortcut panel is displayed.
   */
  Future<void> saveShowShortcutPanel(bool value) async {
    await _prefs.setBool(_keyShowShortcutPanel, value);
  }

  /**
   * Loads the preferred appearance theme, defaulting to AppThemePreference.light.
   */
  AppThemePreference loadThemePreference() {
    final raw = _prefs.getString(_keyThemePref);
    if (raw == null) {
      return AppThemePreference.light;
    }
    return AppThemePreference.fromStorage(raw);
  }

  /**
   * Persists the preferred appearance theme.
   */
  Future<void> saveThemePreference(AppThemePreference preference) async {
    await _prefs.setString(_keyThemePref, preference.storageValue);
  }

  /**
   * Loads recent sent text history ordered from newest to oldest.
   */
  List<SendHistoryItem> loadHistory() {
    final raw = _prefs.getString(_keyHistory);
    if (raw == null || raw.isEmpty) {
      return const <SendHistoryItem>[];
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        return const <SendHistoryItem>[];
      }
      final items = <SendHistoryItem>[];
      for (final entry in decoded) {
        if (entry is Map<String, dynamic>) {
          try {
            items.add(SendHistoryItem.fromJson(entry));
          } catch (_) {
            // Skip malformed individual history rows.
          }
        }
      }
      return items;
    } catch (_) {
      return const <SendHistoryItem>[];
    }
  }

  /**
   * Prepends a new history item and trims the list to kMaxHistoryItems entries.
   */
  Future<List<SendHistoryItem>> addHistoryItem(SendHistoryItem item) async {
    final current = loadHistory();
    final updated = <SendHistoryItem>[
      item,
      ...current.where((existing) => existing.id != item.id),
    ];
    final trimmed = updated.length > kMaxHistoryItems
        ? updated.sublist(0, kMaxHistoryItems)
        : updated;
    await _prefs.setString(
      _keyHistory,
      jsonEncode(trimmed.map((e) => e.toJson()).toList()),
    );
    return trimmed;
  }

  /**
   * Clears all saved send history entries.
   */
  Future<void> clearHistory() async {
    await _prefs.remove(_keyHistory);
  }

  /**
   * Loads the user-ignored update version string, or null if none is ignored.
   */
  String? loadIgnoredUpdateVersion() {
    final value = _prefs.getString(_keyIgnoredUpdateVersion);
    if (value == null || value.trim().isEmpty) {
      return null;
    }
    return value.trim();
  }

  /**
   * Persists or clears the user-ignored update version string.
   */
  Future<void> saveIgnoredUpdateVersion(String? version) async {
    final trimmed = version?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      await _prefs.remove(_keyIgnoredUpdateVersion);
      return;
    }
    await _prefs.setString(_keyIgnoredUpdateVersion, trimmed);
  }

  /**
   * Loads the epoch millisecond timestamp of the last update check, or null if never checked.
   */
  int? loadLastUpdateCheckMs() {
    return _prefs.getInt(_keyLastUpdateCheckMs);
  }

  /**
   * Persists the epoch millisecond timestamp of the latest update check.
   */
  Future<void> saveLastUpdateCheckMs(int timestampMs) async {
    await _prefs.setInt(_keyLastUpdateCheckMs, timestampMs);
  }

  /**
   * Loads whether receiving files from PC is allowed, defaulting to false for safety.
   */
  bool loadAllowReceiveFromPc() {
    return _prefs.getBool(_keyAllowReceiveFromPc) ?? false;
  }

  /**
   * Persists whether receiving files from PC is allowed.
   */
  Future<void> saveAllowReceiveFromPc(bool allowed) async {
    await _prefs.setBool(_keyAllowReceiveFromPc, allowed);
  }

  /**
   * Loads whether incoming PC files require confirmation before downloading, defaulting to true.
   */
  bool loadConfirmBeforeReceiveFromPc() {
    return _prefs.getBool(_keyConfirmBeforeReceiveFromPc) ?? true;
  }

  /**
   * Persists whether incoming PC files require confirmation before downloading.
   */
  Future<void> saveConfirmBeforeReceiveFromPc(bool confirm) async {
    await _prefs.setBool(_keyConfirmBeforeReceiveFromPc, confirm);
  }

  /**
   * Loads the last synced PC receive directory path, or null if never synced.
   */
  String? loadLastKnownPcReceiveDir() {
    final value = _prefs.getString(_keyLastKnownPcReceiveDir);
    if (value == null || value.trim().isEmpty) {
      return null;
    }
    return value.trim();
  }

  /**
   * Persists or clears the last synced PC receive directory path.
   */
  Future<void> saveLastKnownPcReceiveDir(String? dirPath) async {
    final trimmed = dirPath?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      await _prefs.remove(_keyLastKnownPcReceiveDir);
      return;
    }
    await _prefs.setString(_keyLastKnownPcReceiveDir, trimmed);
  }
}
