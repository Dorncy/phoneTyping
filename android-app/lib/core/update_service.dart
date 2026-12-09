import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'storage_service.dart';

/**
 * Default GitHub Releases API endpoint for checking the latest phoneTyping release.
 */
const String kDefaultReleaseApiUrl =
    'https://api.github.com/repos/Dorncy/phoneTyping/releases/latest';

/**
 * Fallback semantic version string used when native version lookup is unavailable.
 */
const String kFallbackCurrentVersion = '2.0.0';

/**
 * Default minimum interval between silent background update checks.
 */
const Duration kUpdateThrottleDuration = Duration(hours: 6);

/**
 * Maximum permitted APK download size in bytes (150 MB).
 */
const int kMaxApkDownloadBytes = 150 * 1024 * 1024;

/**
 * Maximum permitted SHA256SUMS.txt payload size in bytes (1 MB).
 */
const int kMaxSha256SumsBytes = 1024 * 1024;

/**
 * Maximum permitted JSON release metadata payload size in bytes (2 MB).
 */
const int kMaxReleaseMetadataBytes = 2 * 1024 * 1024;

/**
 * Maximum HTTP redirect hops allowed while fetching release metadata or assets.
 */
const int kMaxUpdateRedirects = 5;

/**
 * Maximum rune length retained for release notes displayed in the UI.
 */
const int kMaxReleaseNotesRunes = 4000;

/**
 * Default timeout applied to update metadata and checksum HTTP fetches.
 */
const Duration kUpdateMetadataTimeout = Duration(seconds: 15);

/**
 * Default inactivity timeout applied while streaming APK download chunks.
 */
const Duration kUpdateChunkTimeout = Duration(seconds: 30);

/**
 * Exact hostname allowlist permitted for HTTPS update checks and asset downloads.
 */
const Set<String> kAllowedUpdateHosts = <String>{
  'github.com',
  'api.github.com',
  'objects.githubusercontent.com',
  'release-assets.githubusercontent.com',
};

final RegExp _releasePagePathPattern = RegExp(
  r'^/dorncy/phonetyping/releases(/tag/[0-9A-Za-z._-]+)?$',
  caseSensitive: false,
);

/**
 * Canonical Android ABI to release APK filename mapping.
 */
const Map<String, String> kAbiToApkFilename = <String, String>{
  'arm64-v8a': 'phoneTyping-android-arm64.apk',
  'armeabi-v7a': 'phoneTyping-android-armeabi-v7a.apk',
};

/**
 * Expected filename of the release SHA-256 checksum manifest asset.
 */
const String kSha256SumsAssetName = 'SHA256SUMS.txt';

/**
 * Immutable semantic version representation supporting strict parsing and deterministic ordering.
 */
@immutable
class SemVer implements Comparable<SemVer> {
  /**
   * Creates a SemVer value with major, minor, patch, and optional prerelease identifiers.
   */
  SemVer(
    this.major,
    this.minor,
    this.patch, [
    List<String> prerelease = const <String>[],
  ]) : prerelease = List<String>.unmodifiable(prerelease);

  static final RegExp _numericIdentPattern = RegExp(r'^(0|[1-9][0-9]*)$');
  static final RegExp _prereleaseIdentPattern = RegExp(r'^[0-9A-Za-z-]+$');
  static final RegExp _digitsOnlyPattern = RegExp(r'^[0-9]+$');

  final int major;
  final int minor;
  final int patch;
  final List<String> prerelease;

  /**
   * Parses a semantic version string with optional leading v/V, prerelease, and ignored +build metadata.
   */
  factory SemVer.parse(String raw) {
    var trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('Empty semantic version string');
    }
    if (trimmed.startsWith('v') || trimmed.startsWith('V')) {
      trimmed = trimmed.substring(1);
    }

    // Strip optional +build metadata after validating it is non-empty if '+' is present.
    final plusIndex = trimmed.indexOf('+');
    if (plusIndex != -1) {
      final buildMeta = trimmed.substring(plusIndex + 1);
      if (buildMeta.isEmpty) {
        throw FormatException('Invalid empty build metadata in "$raw"');
      }
      trimmed = trimmed.substring(0, plusIndex);
    }

    String corePart = trimmed;
    List<String> prereleaseParts = const <String>[];
    final dashIndex = trimmed.indexOf('-');
    if (dashIndex != -1) {
      corePart = trimmed.substring(0, dashIndex);
      final preRaw = trimmed.substring(dashIndex + 1);
      if (preRaw.isEmpty) {
        throw FormatException('Invalid empty prerelease in "$raw"');
      }
      final splitPre = preRaw.split('.');
      for (final ident in splitPre) {
        if (ident.isEmpty || !_prereleaseIdentPattern.hasMatch(ident)) {
          throw FormatException(
            'Invalid prerelease identifier "$ident" in "$raw"',
          );
        }
        if (_digitsOnlyPattern.hasMatch(ident) &&
            !_numericIdentPattern.hasMatch(ident)) {
          throw FormatException(
            'Numeric prerelease identifier must not have leading zeros in "$raw"',
          );
        }
      }
      prereleaseParts = splitPre;
    }

    final coreSegments = corePart.split('.');
    if (coreSegments.length != 3) {
      throw FormatException('Expected major.minor.patch in "$raw"');
    }
    for (final segment in coreSegments) {
      if (!_numericIdentPattern.hasMatch(segment)) {
        throw FormatException('Invalid numeric version segment "$segment" in "$raw"');
      }
    }

    return SemVer(
      int.parse(coreSegments[0]),
      int.parse(coreSegments[1]),
      int.parse(coreSegments[2]),
      prereleaseParts,
    );
  }

  /**
   * Attempts to parse a semantic version string, returning null if malformed.
   */
  static SemVer? tryParse(String raw) {
    try {
      return SemVer.parse(raw);
    } on FormatException {
      return null;
    }
  }

  /**
   * Normalized version string without a leading v prefix.
   */
  String get normalized {
    if (prerelease.isEmpty) {
      return '$major.$minor.$patch';
    }
    return '$major.$minor.$patch-${prerelease.join('.')}';
  }

  /**
   * Human-friendly display tag prefixed with lowercase v.
   */
  String get displayTag => 'v$normalized';

  @override
  int compareTo(SemVer other) {
    if (major != other.major) {
      return major.compareTo(other.major);
    }
    if (minor != other.minor) {
      return minor.compareTo(other.minor);
    }
    if (patch != other.patch) {
      return patch.compareTo(other.patch);
    }

    if (prerelease.isEmpty && other.prerelease.isEmpty) {
      return 0;
    }
    if (prerelease.isEmpty) {
      return 1;
    }
    if (other.prerelease.isEmpty) {
      return -1;
    }

    final minLen = prerelease.length < other.prerelease.length
        ? prerelease.length
        : other.prerelease.length;
    for (var i = 0; i < minLen; i++) {
      final a = prerelease[i];
      final b = other.prerelease[i];
      if (a == b) {
        continue;
      }
      final aIsNum = _digitsOnlyPattern.hasMatch(a);
      final bIsNum = _digitsOnlyPattern.hasMatch(b);
      if (aIsNum && bIsNum) {
        final cmp = int.parse(a).compareTo(int.parse(b));
        if (cmp != 0) {
          return cmp;
        }
      } else if (aIsNum != bIsNum) {
        return aIsNum ? -1 : 1;
      } else {
        final cmp = a.compareTo(b);
        if (cmp != 0) {
          return cmp;
        }
      }
    }
    return prerelease.length.compareTo(other.prerelease.length);
  }

  bool operator >(SemVer other) => compareTo(other) > 0;
  bool operator >=(SemVer other) => compareTo(other) >= 0;
  bool operator <(SemVer other) => compareTo(other) < 0;
  bool operator <=(SemVer other) => compareTo(other) <= 0;

  @override
  bool operator ==(Object other) {
    return other is SemVer && compareTo(other) == 0;
  }

  @override
  int get hashCode => Object.hash(major, minor, patch, Object.hashAll(prerelease));

  @override
  String toString() => normalized;
}

/**
 * Validates that an update URI strictly uses HTTPS on port 443, an allowlisted GitHub host,
 * no userinfo, and the official Dorncy/phoneTyping repository prefix for github.com/api.github.com.
 */
bool isAllowedUpdateUri(Uri uri) {
  if (uri.scheme.toLowerCase() != 'https') {
    return false;
  }
  if (uri.host.isEmpty || uri.userInfo.isNotEmpty) {
    return false;
  }
  if (uri.hasPort && uri.port != 443) {
    return false;
  }
  final host = uri.host.toLowerCase();
  if (!kAllowedUpdateHosts.contains(host)) {
    return false;
  }
  final pathLower = uri.path.toLowerCase();
  if (host == 'github.com' && !pathLower.startsWith('/dorncy/phonetyping/')) {
    return false;
  }
  if (host == 'api.github.com' &&
      !pathLower.startsWith('/repos/dorncy/phonetyping/')) {
    return false;
  }
  return true;
}

/**
 * Validates that a GitHub Release HTML page URI strictly points to Dorncy/phoneTyping releases.
 */
bool isAllowedReleasePageUri(Uri uri) {
  if (uri.scheme.toLowerCase() != 'https') {
    return false;
  }
  if (uri.host.toLowerCase() != 'github.com' || uri.userInfo.isNotEmpty) {
    return false;
  }
  if (uri.hasPort && uri.port != 443) {
    return false;
  }
  if (uri.path.contains('..')) {
    return false;
  }
  return _releasePagePathPattern.hasMatch(uri.path);
}

/**
 * Cooperative cancellation token allowing callers to abort an in-flight APK download cleanly.
 */
class UpdateCancelToken {
  bool _isCancelled = false;
  final List<VoidCallback> _listeners = <VoidCallback>[];

  /**
   * Returns true after cancel() has been invoked.
   */
  bool get isCancelled => _isCancelled;

  /**
   * Registers a callback invoked immediately if already cancelled or upon cancellation.
   */
  void addListener(VoidCallback listener) {
    if (_isCancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  /**
   * Unregisters a previously added cancellation callback.
   */
  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
  }

  /**
   * Marks this token cancelled and notifies all registered listeners.
   */
  void cancel() {
    if (_isCancelled) {
      return;
    }
    _isCancelled = true;
    final snapshot = List<VoidCallback>.from(_listeners);
    _listeners.clear();
    for (final listener in snapshot) {
      try {
        listener();
      } catch (_) {
        // Ignore listener errors during cancellation cleanup.
      }
    }
  }
}

/**
 * Represents a downloadable asset attached to a GitHub Release.
 */
@immutable
class ReleaseAsset {
  /**
   * Creates a ReleaseAsset with filename, download URL, and byte size.
   */
  const ReleaseAsset({
    required this.name,
    required this.downloadUrl,
    required this.size,
  });

  final String name;
  final String downloadUrl;
  final int size;

  /**
   * Parses a GitHub Release asset JSON object.
   */
  factory ReleaseAsset.fromJson(Map<String, dynamic> json) {
    final name = (json['name'] as String? ?? '').trim();
    final url = (json['browser_download_url'] as String? ?? '').trim();
    final rawSize = json['size'];
    final size = rawSize is num ? rawSize.toInt() : 0;
    return ReleaseAsset(
      name: name,
      downloadUrl: url,
      size: size,
    );
  }
}

/**
 * Metadata for an available GitHub Release and its matched Android APK and checksum assets.
 */
@immutable
class UpdateReleaseInfo {
  /**
   * Creates an UpdateReleaseInfo object.
   */
  const UpdateReleaseInfo({
    required this.tagName,
    required this.version,
    required this.htmlUrl,
    required this.releaseNotes,
    required this.apkAsset,
    this.checksumAsset,
    this.publishedAt,
  });

  final String tagName;
  final SemVer version;
  final String htmlUrl;
  final String releaseNotes;
  final ReleaseAsset apkAsset;
  final ReleaseAsset? checksumAsset;
  final DateTime? publishedAt;
}

/**
 * Lifecycle outcome of a release update check.
 */
enum UpdateCheckStatus {
  idle,
  checking,
  updateAvailable,
  upToDate,
  throttled,
  error,
}

/**
 * Snapshot describing the result of checking for a newer app version.
 */
@immutable
class UpdateCheckResult {
  /**
   * Creates an UpdateCheckResult snapshot.
   */
  const UpdateCheckResult({
    required this.status,
    required this.currentVersion,
    required this.checkedAt,
    this.release,
    this.isIgnored = false,
    this.errorCode,
    this.errorMessage,
  });

  final UpdateCheckStatus status;
  final String currentVersion;
  final DateTime checkedAt;
  final UpdateReleaseInfo? release;
  final bool isIgnored;
  final String? errorCode;
  final String? errorMessage;

  /**
   * Returns a copy of this result with selectively updated fields.
   */
  UpdateCheckResult copyWith({
    UpdateCheckStatus? status,
    String? currentVersion,
    DateTime? checkedAt,
    UpdateReleaseInfo? release,
    bool? isIgnored,
    String? errorCode,
    String? errorMessage,
  }) {
    return UpdateCheckResult(
      status: status ?? this.status,
      currentVersion: currentVersion ?? this.currentVersion,
      checkedAt: checkedAt ?? this.checkedAt,
      release: release ?? this.release,
      isIgnored: isIgnored ?? this.isIgnored,
      errorCode: errorCode ?? this.errorCode,
      errorMessage: errorMessage ?? this.errorMessage,
    );
  }
}

/**
 * Native app version information returned by the Android platform channel.
 */
@immutable
class AppVersionInfo {
  /**
   * Creates an AppVersionInfo record.
   */
  const AppVersionInfo({
    required this.versionName,
    required this.versionCode,
  });

  final String versionName;
  final int versionCode;
}

/**
 * Structured error thrown during update check, download, verification, or installation.
 */
class UpdateException implements Exception {
  /**
   * Creates an UpdateException with an English error code and Traditional Chinese user message.
   */
  const UpdateException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'UpdateException($code): $message';
}

/**
 * Selects the best matching Android APK asset for the device's supported ABIs.
 *
 * Follows supportedAbis priority order, uses deterministic lexical tie-breaking by asset name
 * and download URL, and falls back to the arm64 APK when no ABI directly matches.
 */
ReleaseAsset? selectApkAsset(
  List<ReleaseAsset> assets,
  List<String> supportedAbis,
) {
  if (assets.isEmpty) {
    return null;
  }

  final sortedAssets = List<ReleaseAsset>.from(assets)
    ..sort((a, b) {
      final nameCmp = a.name.compareTo(b.name);
      if (nameCmp != 0) {
        return nameCmp;
      }
      return a.downloadUrl.compareTo(b.downloadUrl);
    });

  ReleaseAsset? findByExpectedName(String expectedName) {
    for (final asset in sortedAssets) {
      if (asset.name == expectedName) {
        return asset;
      }
    }
    final expectedLower = expectedName.toLowerCase();
    for (final asset in sortedAssets) {
      if (asset.name.toLowerCase() == expectedLower) {
        return asset;
      }
    }
    return null;
  }

  var hasRecognizedAbi = false;
  for (final abi in supportedAbis) {
    final mappedFilename = kAbiToApkFilename[abi.trim().toLowerCase()];
    if (mappedFilename == null) {
      continue;
    }
    hasRecognizedAbi = true;
    final matched = findByExpectedName(mappedFilename);
    if (matched != null) {
      return matched;
    }
  }

  if (hasRecognizedAbi) {
    return null;
  }

  // Fallback to arm64-v8a build only when supportedAbis is empty or unrecognized.
  return findByExpectedName(kAbiToApkFilename['arm64-v8a']!);
}

/**
 * Parses a standard SHA256SUMS.txt file into a map of filename to lowercase 64-hex digest.
 */
Map<String, String> parseSha256Sums(String content) {
  final linePattern = RegExp(r'^\s*([0-9a-fA-F]{64})[ \t]+\*?(.+?)\s*$');
  final parsed = <String, String>{};
  final lines = const LineSplitter().convert(content);
  for (final line in lines) {
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed.startsWith('#')) {
      continue;
    }
    final match = linePattern.firstMatch(line);
    if (match == null) {
      continue;
    }
    final digest = match.group(1)!.toLowerCase();
    var filename = match.group(2)!.trim();
    if (filename.startsWith('./') || filename.startsWith(r'.\')) {
      filename = filename.substring(2);
    }
    if (filename.isEmpty ||
        filename.contains('..') ||
        filename.contains('/') ||
        filename.contains(r'\')) {
      continue;
    }
    parsed.putIfAbsent(filename, () => digest);
  }
  return parsed;
}

/**
 * Platform bridge abstraction for native Android update queries and APK installation.
 */
abstract class UpdatePlatformBridge {
  /**
   * Returns the installed application version name and version code.
   */
  Future<AppVersionInfo> getAppVersion();

  /**
   * Returns the ordered list of Android ABIs supported by the current device.
   */
  Future<List<String>> getSupportedAbis();

  /**
   * Ensures and returns the canonical path to the updates cache directory.
   */
  Future<String> getUpdateCacheDir();

  /**
   * Returns true if the app currently holds permission to request package installs.
   */
  Future<bool> canRequestPackageInstalls();

  /**
   * Opens the Android system screen allowing the user to grant unknown-sources install permission.
   */
  Future<void> openUnknownAppSourcesSettings();

  /**
   * Triggers the Android system package installer for a verified APK inside the updates cache dir.
   */
  Future<void> installApk(String path);

  /**
   * Deletes stale .apk and .part files inside the updates cache directory and returns the count.
   */
  Future<int> cleanupOldUpdates();
}

/**
 * Default MethodChannel implementation communicating with Android MainActivity.
 */
class MethodChannelUpdatePlatformBridge implements UpdatePlatformBridge {
  /**
   * Creates a MethodChannelUpdatePlatformBridge using the updater channel name.
   */
  const MethodChannelUpdatePlatformBridge({
    this._channel = const MethodChannel(
      'com.phonetyping.phone_typing/updater',
    ),
  });

  final MethodChannel _channel;

  @override
  Future<AppVersionInfo> getAppVersion() async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>(
        'getAppVersion',
      );
      final name = (raw?['versionName'] as String? ?? '').trim();
      final code = (raw?['versionCode'] as num?)?.toInt() ?? 2;
      return AppVersionInfo(
        versionName: name.isEmpty ? kFallbackCurrentVersion : name,
        versionCode: code,
      );
    } on MissingPluginException {
      return const AppVersionInfo(
        versionName: kFallbackCurrentVersion,
        versionCode: 2,
      );
    } on PlatformException {
      return const AppVersionInfo(
        versionName: kFallbackCurrentVersion,
        versionCode: 2,
      );
    }
  }

  @override
  Future<List<String>> getSupportedAbis() async {
    try {
      final raw = await _channel.invokeListMethod<String>('getSupportedAbis');
      if (raw == null || raw.isEmpty) {
        return const <String>['arm64-v8a'];
      }
      return raw;
    } on MissingPluginException {
      return const <String>['arm64-v8a'];
    } on PlatformException {
      return const <String>['arm64-v8a'];
    }
  }

  @override
  Future<String> getUpdateCacheDir() async {
    try {
      final path = await _channel.invokeMethod<String>('getUpdateCacheDir');
      if (path == null || path.trim().isEmpty) {
        throw const UpdateException(
          'CACHE_DIR_UNAVAILABLE',
          '無法取得更新暫存目錄。',
        );
      }
      return path;
    } on MissingPluginException {
      throw const UpdateException(
        'UNSUPPORTED_PLATFORM',
        '目前平台不支援 App 內自動安裝更新。',
      );
    } on PlatformException catch (ex) {
      throw UpdateException(
        ex.code,
        '無法存取更新暫存目錄：${ex.message ?? ex.code}',
      );
    }
  }

  @override
  Future<bool> canRequestPackageInstalls() async {
    try {
      final allowed = await _channel.invokeMethod<bool>(
        'canRequestPackageInstalls',
      );
      return allowed ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<void> openUnknownAppSourcesSettings() async {
    try {
      await _channel.invokeMethod<void>('openUnknownAppSourcesSettings');
    } on MissingPluginException {
      throw const UpdateException(
        'UNSUPPORTED_PLATFORM',
        '目前平台不支援開啟未知來源安裝設定。',
      );
    } on PlatformException catch (ex) {
      throw UpdateException(
        ex.code,
        '無法開啟安裝權限設定：${ex.message ?? ex.code}',
      );
    }
  }

  @override
  Future<void> installApk(String path) async {
    try {
      await _channel.invokeMethod<void>('installApk', <String, dynamic>{
        'path': path,
      });
    } on MissingPluginException {
      throw const UpdateException(
        'UNSUPPORTED_PLATFORM',
        '目前平台不支援 App 內安裝 APK。',
      );
    } on PlatformException catch (ex) {
      throw UpdateException(
        ex.code,
        '啟動系統安裝程式失敗：${ex.message ?? ex.code}',
      );
    }
  }

  @override
  Future<int> cleanupOldUpdates() async {
    try {
      final count = await _channel.invokeMethod<int>('cleanupOldUpdates');
      return count ?? 0;
    } on MissingPluginException {
      return 0;
    } on PlatformException {
      return 0;
    }
  }
}

class _SingleValueSink<T> implements Sink<T> {
  T? value;

  @override
  void add(T data) {
    value = data;
  }

  @override
  void close() {}
}

/**
 * Coordinates GitHub Release update checks, HTTPS allowlist enforcement, SHA-256 verification, and native APK install.
 */
class UpdateService extends ChangeNotifier {
  /**
   * Creates an UpdateService with injectable storage, native bridge, HTTP client factory, and clock.
   */
  UpdateService({
    required this._storageService,
    UpdatePlatformBridge? platformBridge,
    HttpClient Function()? httpClientFactory,
    DateTime Function()? now,
    Uri? releaseApiUri,
    this._throttleDuration = kUpdateThrottleDuration,
    this._maxDownloadBytes = kMaxApkDownloadBytes,
    this._metadataTimeout = kUpdateMetadataTimeout,
    this._chunkTimeout = kUpdateChunkTimeout,
  }) : _platformBridge =
           platformBridge ?? const MethodChannelUpdatePlatformBridge(),
       _httpClientFactory = httpClientFactory ?? _defaultHttpClientFactory,
       _now = now ?? DateTime.now,
       _releaseApiUri = releaseApiUri ?? Uri.parse(kDefaultReleaseApiUrl);

  static HttpClient _defaultHttpClientFactory() {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 15);
    return client;
  }

  final StorageService _storageService;
  final UpdatePlatformBridge _platformBridge;
  final HttpClient Function() _httpClientFactory;
  final DateTime Function() _now;
  final Uri _releaseApiUri;
  final Duration _throttleDuration;
  final int _maxDownloadBytes;
  final Duration _metadataTimeout;
  final Duration _chunkTimeout;

  String _currentVersion = kFallbackCurrentVersion;
  UpdateCheckResult? _lastResult;
  bool _isChecking = false;
  bool _bannerDismissed = false;
  Future<UpdateCheckResult>? _inFlightCheck;
  bool _inFlightCheckIsForced = false;
  bool _inFlightDownload = false;

  /**
   * Installed version string normalized without a leading v prefix.
   */
  String get currentVersion => _currentVersion;

  /**
   * Formatted display tag for the installed app version (e.g., v2.0.0).
   */
  String get currentVersionTag {
    final parsed = SemVer.tryParse(_currentVersion);
    return parsed?.displayTag ?? 'v$_currentVersion';
  }

  /**
   * Most recent completed update check result, if any.
   */
  UpdateCheckResult? get lastResult => _lastResult;

  /**
   * Returns true while an update check network request is currently running.
   */
  bool get isChecking => _isChecking;

  /**
   * Returns true if the home page update banner should currently be visible.
   */
  bool get shouldShowHomeBanner {
    if (_bannerDismissed) {
      return false;
    }
    final result = _lastResult;
    if (result == null ||
        result.status != UpdateCheckStatus.updateAvailable ||
        result.release == null ||
        result.isIgnored) {
      return false;
    }
    final ignored = _normalizeVersionString(
      _storageService.loadIgnoredUpdateVersion(),
    );
    if (ignored != null && ignored == result.release!.version.normalized) {
      return false;
    }
    return true;
  }

  /**
   * Loads the native version string and cleans up stale cached update files.
   */
  Future<void> initialize() async {
    await _refreshCurrentVersion();
    await cleanupOldUpdates();
    notifyListeners();
  }

  /**
   * Performs startup cache cleanup followed by a silent throttled update check.
   */
  Future<void> runStartupCheck() async {
    try {
      await initialize();
      await checkForUpdate(force: false);
    } catch (_) {
      // Silent startup check must never crash or disrupt app startup.
    }
  }

  /**
   * Dismisses the home page update banner for the remainder of the current session.
   */
  void dismissBannerForSession() {
    if (!_bannerDismissed) {
      _bannerDismissed = true;
      notifyListeners();
    }
  }

  /**
   * Persists a version as ignored so the home page banner stays hidden for that release.
   */
  Future<void> ignoreVersion(String version) async {
    final normalized = _normalizeVersionString(version) ?? version.trim();
    await _storageService.saveIgnoredUpdateVersion(normalized);
    if (_lastResult?.release != null &&
        _lastResult!.release!.version.normalized == normalized) {
      _lastResult = _lastResult!.copyWith(isIgnored: true);
    }
    _bannerDismissed = true;
    notifyListeners();
  }

  /**
   * Checks GitHub Releases for a newer version, honoring the 6-hour throttle unless force is true.
   */
  Future<UpdateCheckResult> checkForUpdate({bool force = false}) async {
    while (_inFlightCheck != null) {
      final inFlight = _inFlightCheck!;
      final inFlightWasForced = _inFlightCheckIsForced;
      if (!force || inFlightWasForced) {
        return inFlight;
      }
      final prior = await inFlight;
      if (prior.status != UpdateCheckStatus.throttled) {
        return prior;
      }
    }

    final future = _performCheckForUpdate(force: force);
    _inFlightCheck = future;
    _inFlightCheckIsForced = force;
    future.whenComplete(() {
      if (identical(_inFlightCheck, future)) {
        _inFlightCheck = null;
        _inFlightCheckIsForced = false;
      }
    });
    return future;
  }

  Future<UpdateCheckResult> _performCheckForUpdate({
    required bool force,
  }) async {
    final nowTime = _now();
    await _refreshCurrentVersion();

    if (!force) {
      final lastMs = _storageService.loadLastUpdateCheckMs();
      if (lastMs != null) {
        final elapsedMs = nowTime.millisecondsSinceEpoch - lastMs;
        if (elapsedMs >= 0 && elapsedMs < _throttleDuration.inMilliseconds) {
          final throttled = UpdateCheckResult(
            status: UpdateCheckStatus.throttled,
            currentVersion: _currentVersion,
            checkedAt: nowTime,
            release: _lastResult?.release,
            isIgnored: _lastResult?.isIgnored ?? false,
          );
          return throttled;
        }
      }
    }

    _isChecking = true;
    notifyListeners();

    final client = _httpClientFactory();
    try {
      final HttpClientResponse response;
      try {
        response = await _openVerifiedUrl(
          client,
          _releaseApiUri,
          headers: <String, String>{
            'Accept': 'application/vnd.github+json',
            'User-Agent': 'phoneTyping-Android/$_currentVersion',
          },
        ).timeout(_metadataTimeout);
      } on UpdateException catch (ex) {
        if (ex.code == 'HTTP_ERROR_404') {
          await _storageService.saveLastUpdateCheckMs(
            nowTime.millisecondsSinceEpoch,
          );
          final upToDateResult = UpdateCheckResult(
            status: UpdateCheckStatus.upToDate,
            currentVersion: _currentVersion,
            checkedAt: nowTime,
          );
          _lastResult = upToDateResult;
          return upToDateResult;
        }
        rethrow;
      }

      final bodyBytes = await _readResponseBytesWithLimit(
        response,
        kMaxReleaseMetadataBytes,
      ).timeout(_metadataTimeout);
      final decoded = jsonDecode(utf8.decode(bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const UpdateException(
          'INVALID_RELEASE_PAYLOAD',
          '更新伺服器回傳的資料格式不正確。',
        );
      }

      final tagName = (decoded['tag_name'] as String? ?? '').trim();
      final latestVersion = SemVer.tryParse(tagName);
      if (latestVersion == null) {
        throw const UpdateException(
          'INVALID_TAG_VERSION',
          '無法解析最新版本的版本號格式。',
        );
      }

      final htmlUrl = (decoded['html_url'] as String? ?? '').trim();
      final parsedHtmlUri = Uri.tryParse(htmlUrl);
      if (parsedHtmlUri == null || !isAllowedReleasePageUri(parsedHtmlUri)) {
        throw const UpdateException(
          'INVALID_RELEASE_URL',
          '更新資訊的發行頁面網址未通過安全白名單驗證。',
        );
      }

      final releaseNotes = _truncateReleaseNotes(
        decoded['body'] as String? ?? '',
      );
      final publishedRaw = decoded['published_at'] as String?;
      final publishedAt = publishedRaw != null
          ? DateTime.tryParse(publishedRaw)
          : null;

      final rawAssets = decoded['assets'];
      final assets = <ReleaseAsset>[];
      if (rawAssets is List) {
        for (final entry in rawAssets) {
          if (entry is Map<String, dynamic>) {
            final asset = ReleaseAsset.fromJson(entry);
            if (asset.name.isNotEmpty && asset.downloadUrl.isNotEmpty) {
              assets.add(asset);
            }
          }
        }
      }

      final currentSemVer =
          SemVer.tryParse(_currentVersion) ??
          SemVer.parse(kFallbackCurrentVersion);

      if (latestVersion.compareTo(currentSemVer) <= 0) {
        await _storageService.saveLastUpdateCheckMs(
          nowTime.millisecondsSinceEpoch,
        );
        final upToDateResult = UpdateCheckResult(
          status: UpdateCheckStatus.upToDate,
          currentVersion: _currentVersion,
          checkedAt: nowTime,
        );
        _lastResult = upToDateResult;
        return upToDateResult;
      }

      final supportedAbis = await _platformBridge.getSupportedAbis();
      final apkAsset = selectApkAsset(assets, supportedAbis);
      if (apkAsset == null) {
        throw const UpdateException(
          'NO_COMPATIBLE_APK',
          '最新版本尚未包含相容於此裝置架構的 Android 安裝檔。',
        );
      }

      final apkUri = Uri.tryParse(apkAsset.downloadUrl);
      if (apkUri == null || !isAllowedUpdateUri(apkUri)) {
        throw const UpdateException(
          'DISALLOWED_APK_URL',
          'APK 下載網址未通過安全白名單驗證。',
        );
      }

      ReleaseAsset? checksumAsset;
      for (final asset in assets) {
        if (asset.name.toLowerCase() == kSha256SumsAssetName.toLowerCase()) {
          final checksumUri = Uri.tryParse(asset.downloadUrl);
          if (checksumUri != null && isAllowedUpdateUri(checksumUri)) {
            checksumAsset = asset;
          }
          break;
        }
      }

      final releaseInfo = UpdateReleaseInfo(
        tagName: tagName,
        version: latestVersion,
        htmlUrl: htmlUrl,
        releaseNotes: releaseNotes,
        apkAsset: apkAsset,
        checksumAsset: checksumAsset,
        publishedAt: publishedAt,
      );

      final ignored = _normalizeVersionString(
        _storageService.loadIgnoredUpdateVersion(),
      );
      final isIgnored = ignored == latestVersion.normalized;

      await _storageService.saveLastUpdateCheckMs(
        nowTime.millisecondsSinceEpoch,
      );

      final availableResult = UpdateCheckResult(
        status: UpdateCheckStatus.updateAvailable,
        currentVersion: _currentVersion,
        checkedAt: nowTime,
        release: releaseInfo,
        isIgnored: isIgnored,
      );
      _lastResult = availableResult;
      if (force) {
        _bannerDismissed = false;
      }
      return availableResult;
    } on TimeoutException {
      final errResult = UpdateCheckResult(
        status: UpdateCheckStatus.error,
        currentVersion: _currentVersion,
        checkedAt: nowTime,
        errorCode: 'UPDATE_TIMEOUT',
        errorMessage: '檢查更新逾時，請確認網路連線後再試。',
      );
      _lastResult = errResult;
      return errResult;
    } on UpdateException catch (ex) {
      final errResult = UpdateCheckResult(
        status: UpdateCheckStatus.error,
        currentVersion: _currentVersion,
        checkedAt: nowTime,
        errorCode: ex.code,
        errorMessage: ex.message,
      );
      _lastResult = errResult;
      return errResult;
    } catch (_) {
      final errResult = UpdateCheckResult(
        status: UpdateCheckStatus.error,
        currentVersion: _currentVersion,
        checkedAt: nowTime,
        errorCode: 'UPDATE_CHECK_FAILED',
        errorMessage: '檢查更新失敗，請確認網路連線後再試。',
      );
      _lastResult = errResult;
      return errResult;
    } finally {
      client.close(force: true);
      _isChecking = false;
      notifyListeners();
    }
  }

  /**
   * Downloads SHA256SUMS.txt and the target APK, verifies the SHA-256 digest, and returns the APK path.
   */
  Future<String> downloadAndVerifyApk(
    UpdateReleaseInfo info, {
    void Function(double progress)? onProgress,
    UpdateCancelToken? cancelToken,
  }) async {
    if (_inFlightDownload) {
      throw const UpdateException(
        'DOWNLOAD_IN_PROGRESS',
        '已有更新檔正在下載中，請稍候。',
      );
    }
    if (cancelToken?.isCancelled ?? false) {
      throw const UpdateException(
        'DOWNLOAD_CANCELLED',
        '已取消下載更新。',
      );
    }

    final checksumAsset = info.checksumAsset;
    if (checksumAsset == null) {
      throw const UpdateException(
        'CHECKSUM_ASSET_MISSING',
        '此發行版本缺少 SHA256SUMS.txt 校驗檔，基於安全考量已拒絕下載與安裝。',
      );
    }

    final checksumUri = Uri.tryParse(checksumAsset.downloadUrl);
    if (checksumUri == null || !isAllowedUpdateUri(checksumUri)) {
      throw const UpdateException(
        'DISALLOWED_CHECKSUM_URL',
        '校驗檔下載網址未通過安全白名單驗證。',
      );
    }

    final apkUri = Uri.tryParse(info.apkAsset.downloadUrl);
    if (apkUri == null || !isAllowedUpdateUri(apkUri)) {
      throw const UpdateException(
        'DISALLOWED_APK_URL',
        'APK 下載網址未通過安全白名單驗證。',
      );
    }

    _inFlightDownload = true;
    final client = _httpClientFactory();
    void onCancel() {
      client.close(force: true);
    }

    cancelToken?.addListener(onCancel);
    IOSink? fileSink;
    File? partFile;

    try {
      final cacheDirPath = await _platformBridge.getUpdateCacheDir();
      if (cancelToken?.isCancelled ?? false) {
        throw const UpdateException('DOWNLOAD_CANCELLED', '已取消下載更新。');
      }

      final safeBaseName = _sanitizeApkFilename(
        'phoneTyping-${info.version.normalized}-${info.apkAsset.name}',
      );
      final finalFile = File(
        '$cacheDirPath${Platform.pathSeparator}$safeBaseName',
      );
      partFile = File('${finalFile.path}.part');

      // Step 1: Fetch and parse SHA256SUMS.txt before writing APK payload.
      final checksumResponse = await _openVerifiedUrl(
        client,
        checksumUri,
        headers: <String, String>{
          'User-Agent': 'phoneTyping-Android/$_currentVersion',
        },
      ).timeout(_metadataTimeout);
      final checksumBytes = await _readResponseBytesWithLimit(
        checksumResponse,
        kMaxSha256SumsBytes,
      ).timeout(_metadataTimeout);
      if (cancelToken?.isCancelled ?? false) {
        throw const UpdateException('DOWNLOAD_CANCELLED', '已取消下載更新。');
      }

      final checksumMap = parseSha256Sums(utf8.decode(checksumBytes));
      final expectedHash = checksumMap[info.apkAsset.name];
      if (expectedHash == null || expectedHash.isEmpty) {
        throw const UpdateException(
          'CHECKSUM_ENTRY_MISSING',
          'SHA256SUMS.txt 中找不到對應安裝檔的雜湊值，已中止安裝。',
        );
      }

      // Step 2: Stream APK into a temporary .part file while computing SHA-256 incrementally.
      await Directory(cacheDirPath).create(recursive: true);
      if (await partFile.exists()) {
        await partFile.delete();
      }

      final apkResponse = await _openVerifiedUrl(
        client,
        apkUri,
        headers: <String, String>{
          'User-Agent': 'phoneTyping-Android/$_currentVersion',
        },
      ).timeout(_metadataTimeout);
      if (cancelToken?.isCancelled ?? false) {
        await apkResponse.drain<void>();
        throw const UpdateException('DOWNLOAD_CANCELLED', '已取消下載更新。');
      }

      final declaredLength = apkResponse.contentLength > 0
          ? apkResponse.contentLength
          : info.apkAsset.size;
      if (declaredLength > _maxDownloadBytes) {
        await apkResponse.drain<void>();
        throw const UpdateException(
          'APK_TOO_LARGE',
          '更新檔案大小超過安全上限，已中止下載。',
        );
      }

      fileSink = partFile.openWrite();
      final digestSink = _SingleValueSink<Digest>();
      final hashInput = sha256.startChunkedConversion(digestSink);
      var receivedBytes = 0;

      onProgress?.call(0.0);
      await for (final chunk in apkResponse.timeout(_chunkTimeout)) {
        if (cancelToken?.isCancelled ?? false) {
          throw const UpdateException('DOWNLOAD_CANCELLED', '已取消下載更新。');
        }
        receivedBytes += chunk.length;
        if (receivedBytes > _maxDownloadBytes) {
          throw const UpdateException(
            'APK_TOO_LARGE',
            '更新檔案大小超過安全上限，已中止下載並清除暫存檔。',
          );
        }
        fileSink.add(chunk);
        hashInput.add(chunk);
        if (declaredLength > 0) {
          final ratio = (receivedBytes / declaredLength).clamp(0.0, 1.0);
          onProgress?.call(ratio);
        }
      }

      if (cancelToken?.isCancelled ?? false) {
        throw const UpdateException('DOWNLOAD_CANCELLED', '已取消下載更新。');
      }

      await fileSink.flush();
      await fileSink.close();
      fileSink = null;
      hashInput.close();

      final actualDigest = digestSink.value?.toString().toLowerCase();
      if (actualDigest == null || actualDigest != expectedHash) {
        await _safeDeleteFile(partFile);
        throw const UpdateException(
          'CHECKSUM_MISMATCH',
          '更新檔案 SHA-256 校驗失敗，已拒絕安裝並刪除暫存檔。',
        );
      }

      if (await finalFile.exists()) {
        await finalFile.delete();
      }
      await partFile.rename(finalFile.path);
      onProgress?.call(1.0);
      return finalFile.path;
    } catch (error) {
      if (fileSink != null) {
        try {
          await fileSink.close();
        } catch (_) {
          // Ignore close errors during cleanup.
        }
      }
      if (partFile != null) {
        await _safeDeleteFile(partFile);
      }
      if (cancelToken?.isCancelled ?? false) {
        throw const UpdateException('DOWNLOAD_CANCELLED', '已取消下載更新。');
      }
      if (error is TimeoutException) {
        throw const UpdateException(
          'DOWNLOAD_TIMEOUT',
          '下載更新檔逾時，請確認網路連線後重試。',
        );
      }
      if (error is UpdateException) {
        rethrow;
      }
      throw const UpdateException(
        'APK_DOWNLOAD_FAILED',
        '下載更新檔時發生錯誤，請稍後再試。',
      );
    } finally {
      cancelToken?.removeListener(onCancel);
      client.close(force: true);
      _inFlightDownload = false;
    }
  }

  /**
   * Returns true if the app can currently launch the Android package installer.
   */
  Future<bool> canRequestPackageInstalls() {
    return _platformBridge.canRequestPackageInstalls();
  }

  /**
   * Opens Android's unknown-app-sources settings screen for this package.
   */
  Future<void> openUnknownAppSourcesSettings() {
    return _platformBridge.openUnknownAppSourcesSettings();
  }

  /**
   * Launches the Android system installer for a verified local APK path.
   */
  Future<void> installDownloadedApk(String path) {
    return _platformBridge.installApk(path);
  }

  /**
   * Removes stale .apk and .part files from the native updates cache directory.
   */
  Future<int> cleanupOldUpdates() {
    return _platformBridge.cleanupOldUpdates();
  }

  Future<void> _refreshCurrentVersion() async {
    final info = await _platformBridge.getAppVersion();
    final normalized = _normalizeVersionString(info.versionName);
    _currentVersion = normalized ?? kFallbackCurrentVersion;
  }

  Future<HttpClientResponse> _openVerifiedUrl(
    HttpClient client,
    Uri initialUri, {
    Map<String, String>? headers,
  }) async {
    if (!isAllowedUpdateUri(initialUri)) {
      throw const UpdateException(
        'DISALLOWED_URL',
        '目標更新網址未通過 HTTPS 白名單驗證。',
      );
    }

    var currentUri = initialUri;
    for (var hop = 0; hop <= kMaxUpdateRedirects; hop++) {
      final request = await client.getUrl(currentUri);
      request.followRedirects = false;
      if (headers != null) {
        headers.forEach((key, value) {
          request.headers.set(key, value);
        });
      }
      final response = await request.close();
      final status = response.statusCode;

      if (_isRedirectStatus(status)) {
        await response.drain<void>();
        if (hop == kMaxUpdateRedirects) {
          throw const UpdateException(
            'TOO_MANY_REDIRECTS',
            '更新伺服器重新導向次數過多，已中止操作。',
          );
        }
        final location = response.headers.value(HttpHeaders.locationHeader);
        if (location == null || location.trim().isEmpty) {
          throw const UpdateException(
            'INVALID_REDIRECT',
            '更新伺服器回傳無效的重新導向標頭。',
          );
        }
        final nextUri = currentUri.resolve(location.trim());
        if (!isAllowedUpdateUri(nextUri)) {
          throw const UpdateException(
            'DISALLOWED_REDIRECT_HOST',
            '更新下載重新導向至未授權網域，基於安全考量已中止下載。',
          );
        }
        currentUri = nextUri;
        continue;
      }

      if (status != HttpStatus.ok) {
        await response.drain<void>();
        throw UpdateException(
          'HTTP_ERROR_$status',
          '更新伺服器回應異常（HTTP $status），請稍後再試。',
        );
      }

      return response;
    }

    throw const UpdateException(
      'TOO_MANY_REDIRECTS',
      '更新伺服器重新導向次數過多，已中止操作。',
    );
  }

  bool _isRedirectStatus(int statusCode) {
    return statusCode == HttpStatus.movedPermanently ||
        statusCode == HttpStatus.found ||
        statusCode == HttpStatus.seeOther ||
        statusCode == HttpStatus.temporaryRedirect ||
        statusCode == HttpStatus.permanentRedirect;
  }

  Future<List<int>> _readResponseBytesWithLimit(
    HttpClientResponse response,
    int maxBytes,
  ) async {
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in response) {
      total += chunk.length;
      if (total > maxBytes) {
        throw const UpdateException(
          'RESPONSE_TOO_LARGE',
          '更新伺服器回應內容超過安全大小上限。',
        );
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  String _truncateReleaseNotes(String raw) {
    final trimmed = raw.trim();
    final runes = trimmed.runes.toList();
    if (runes.length <= kMaxReleaseNotesRunes) {
      return trimmed;
    }
    return '${String.fromCharCodes(runes.sublist(0, kMaxReleaseNotesRunes))}...';
  }

  String _sanitizeApkFilename(String rawName) {
    var sanitized = rawName.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    if (sanitized.isEmpty) {
      sanitized = 'phoneTyping-update.apk';
    }
    if (!sanitized.toLowerCase().endsWith('.apk')) {
      sanitized = '$sanitized.apk';
    }
    return sanitized;
  }

  String? _normalizeVersionString(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return null;
    }
    final parsed = SemVer.tryParse(raw);
    return parsed?.normalized ?? raw.trim();
  }

  Future<void> _safeDeleteFile(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {
      // Ignore best-effort cleanup errors.
    }
  }
}
