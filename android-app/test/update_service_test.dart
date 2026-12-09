import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phone_typing/core/app_theme.dart';
import 'package:phone_typing/core/connection_manager.dart';
import 'package:phone_typing/core/discovery_service.dart';
import 'package:phone_typing/core/models.dart';
import 'package:phone_typing/core/storage_service.dart';
import 'package:phone_typing/core/update_service.dart';
import 'package:phone_typing/features/home/home_page.dart';
import 'package:phone_typing/features/settings/settings_page.dart';
import 'package:phone_typing/service/background_monitor.dart';
import 'package:shared_preferences/shared_preferences.dart';

/**
 * Simple scripted HTTP response used by _FakeHttpClient in unit and widget tests.
 */
class _MockHttpReply {
  /**
   * Creates a scripted HTTP reply with status code, optional headers, raw body bytes, or a custom stream.
   */
  const _MockHttpReply({
    required this.statusCode,
    this.headers = const <String, String>{},
    this.bodyBytes = const <int>[],
    this.bodyStream,
    this.declaredLength,
  });

  final int statusCode;
  final Map<String, String> headers;
  final List<int> bodyBytes;
  final Stream<List<int>>? bodyStream;
  final int? declaredLength;
}

class _FakeHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _values = <String, List<String>>{};

  _FakeHttpHeaders([Map<String, String> initial = const <String, String>{}]) {
    initial.forEach((k, v) {
      _values[k.toLowerCase()] = <String>[v];
    });
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = <String>[value.toString()];
  }

  @override
  String? value(String name) {
    final list = _values[name.toLowerCase()];
    if (list == null || list.isEmpty) {
      return null;
    }
    return list.first;
  }

  @override
  List<String>? operator [](String name) => _values[name.toLowerCase()];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClientResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _FakeHttpClientResponse(this._reply);

  final _MockHttpReply _reply;
  late final _FakeHttpHeaders _headers = _FakeHttpHeaders(_reply.headers);

  @override
  int get statusCode => _reply.statusCode;

  @override
  int get contentLength => _reply.declaredLength ?? _reply.bodyBytes.length;

  @override
  HttpHeaders get headers => _headers;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final customStream = _reply.bodyStream;
    if (customStream != null) {
      return customStream.listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );
    }
    final chunks = <List<int>>[];
    const chunkSize = 16;
    for (var i = 0; i < _reply.bodyBytes.length; i += chunkSize) {
      final end = (i + chunkSize < _reply.bodyBytes.length)
          ? i + chunkSize
          : _reply.bodyBytes.length;
      chunks.add(_reply.bodyBytes.sublist(i, end));
    }
    return Stream<List<int>>.fromIterable(chunks).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClientRequest implements HttpClientRequest {
  _FakeHttpClientRequest(this._reply);

  final _MockHttpReply _reply;
  final _FakeHttpHeaders _headers = _FakeHttpHeaders();

  @override
  bool followRedirects = true;

  @override
  HttpHeaders get headers => _headers;

  @override
  Future<HttpClientResponse> close() async => _FakeHttpClientResponse(_reply);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeHttpClient implements HttpClient {
  _FakeHttpClient(this._handler, {this.onClose});

  final _MockHttpReply Function(Uri uri) _handler;
  final void Function({bool force})? onClose;
  final List<Uri> requestedUris = <Uri>[];

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requestedUris.add(url);
    return _FakeHttpClientRequest(_handler(url));
  }

  @override
  void close({bool force = false}) {
    onClose?.call(force: force);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeUpdatePlatformBridge implements UpdatePlatformBridge {
  _FakeUpdatePlatformBridge({
    this.versionName = '2.0.0',
    this.versionCode = 2,
    this.supportedAbis = const <String>['arm64-v8a', 'armeabi-v7a'],
    this.cacheDir = '',
    this.canInstall = true,
    this.failFirstInstallWithNotFound = false,
  });

  String versionName;
  int versionCode;
  List<String> supportedAbis;
  String cacheDir;
  bool canInstall;
  bool failFirstInstallWithNotFound;
  int cleanupCalls = 0;
  int openSettingsCalls = 0;
  final List<String> installedPaths = <String>[];

  @override
  Future<AppVersionInfo> getAppVersion() async {
    return AppVersionInfo(versionName: versionName, versionCode: versionCode);
  }

  @override
  Future<List<String>> getSupportedAbis() async => supportedAbis;

  @override
  Future<String> getUpdateCacheDir() async => cacheDir;

  @override
  Future<bool> canRequestPackageInstalls() async => canInstall;

  @override
  Future<void> openUnknownAppSourcesSettings() async {
    openSettingsCalls++;
  }

  @override
  Future<void> installApk(String path) async {
    if (failFirstInstallWithNotFound) {
      failFirstInstallWithNotFound = false;
      throw const UpdateException('APK_NOT_FOUND', '找不到更新檔，請重新下載。');
    }
    installedPaths.add(path);
  }

  @override
  Future<int> cleanupOldUpdates() async {
    cleanupCalls++;
    return 1;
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

Map<String, dynamic> _buildReleaseJson({
  String tagName = 'v2.1.0',
  String htmlUrl = 'https://github.com/Dorncy/phoneTyping/releases/tag/v2.1.0',
  String body = '1. 新增檢查更新功能\n2. 改善連線穩定度',
  bool includeChecksumAsset = true,
  String apkUrl =
      'https://github.com/Dorncy/phoneTyping/releases/download/v2.1.0/phoneTyping-android-arm64.apk',
  String checksumUrl =
      'https://github.com/Dorncy/phoneTyping/releases/download/v2.1.0/SHA256SUMS.txt',
}) {
  final assets = <Map<String, dynamic>>[
    <String, dynamic>{
      'name': 'phoneTyping-android-arm64.apk',
      'browser_download_url': apkUrl,
      'size': 2048,
    },
    <String, dynamic>{
      'name': 'phoneTyping-android-armeabi-v7a.apk',
      'browser_download_url':
          'https://github.com/Dorncy/phoneTyping/releases/download/v2.1.0/phoneTyping-android-armeabi-v7a.apk',
      'size': 1900,
    },
    if (includeChecksumAsset)
      <String, dynamic>{
        'name': 'SHA256SUMS.txt',
        'browser_download_url': checksumUrl,
        'size': 256,
      },
  ];
  return <String, dynamic>{
    'tag_name': tagName,
    'html_url': htmlUrl,
    'body': body,
    'published_at': '2026-12-09T12:00:00Z',
    'assets': assets,
  };
}

void main() {
  group('SemVer parsing and comparison', () {
    test('parses v-prefixed, plain, prerelease, and +build versions cleanly', () {
      final v1 = SemVer.parse('v2.0.0');
      final v2 = SemVer.parse('V2.0.0+20261209');
      expect(v1.major, 2);
      expect(v1.minor, 0);
      expect(v1.patch, 0);
      expect(v1.prerelease, isEmpty);
      expect(v1, equals(v2));
      expect(v1.displayTag, 'v2.0.0');

      final rc = SemVer.parse('v2.1.0-rc.2+meta.1');
      expect(rc.normalized, '2.1.0-rc.2');
      expect(rc.prerelease, <String>['rc', '2']);
    });

    test('orders release above prerelease and compares numeric identifiers numerically', () {
      final versions = <SemVer>[
        SemVer.parse('2.0.0'),
        SemVer.parse('2.0.0-rc.1'),
        SemVer.parse('2.0.0-beta.10'),
        SemVer.parse('2.0.0-beta.2'),
        SemVer.parse('2.0.0-alpha'),
        SemVer.parse('2.0.0-1'),
        SemVer.parse('1.9.9'),
        SemVer.parse('2.1.0-alpha.1'),
      ];
      versions.sort();

      expect(
        versions.map((v) => v.normalized).toList(),
        <String>[
          '1.9.9',
          '2.0.0-1',
          '2.0.0-alpha',
          '2.0.0-beta.2',
          '2.0.0-beta.10',
          '2.0.0-rc.1',
          '2.0.0',
          '2.1.0-alpha.1',
        ],
      );
      expect(SemVer.parse('2.0.0') > SemVer.parse('2.0.0-rc.99'), isTrue);
    });

    test('rejects invalid semantic version strings', () {
      const invalidInputs = <String>[
        '',
        '   ',
        '1.0',
        'v1.0.0.1',
        '01.2.3',
        '1.02.3',
        '1.2.3-',
        '1.2.3+',
        '1.2.3-01',
        '1.2.3-rc..1',
        'not-a-version',
      ];
      for (final raw in invalidInputs) {
        expect(
          () => SemVer.parse(raw),
          throwsFormatException,
          reason: 'Expected "$raw" to be rejected',
        );
        expect(SemVer.tryParse(raw), isNull);
      }
    });
  });

  group('isAllowedUpdateUri', () {
    test('allows only HTTPS URLs on exact GitHub allowlisted hosts', () {
      expect(
        isAllowedUpdateUri(
          Uri.parse('https://api.github.com/repos/Dorncy/phoneTyping/releases/latest'),
        ),
        isTrue,
      );
      expect(
        isAllowedUpdateUri(
          Uri.parse('https://github.com/Dorncy/phoneTyping/releases/download/v2.1.0/app.apk'),
        ),
        isTrue,
      );
      expect(
        isAllowedUpdateUri(
          Uri.parse('https://objects.githubusercontent.com/github-production-release-asset/file'),
        ),
        isTrue,
      );
      expect(
        isAllowedUpdateUri(
          Uri.parse('https://github.com:443/Dorncy/phoneTyping/releases/download/v2.1.0/app.apk'),
        ),
        isTrue,
      );
      expect(
        isAllowedUpdateUri(
          Uri.parse('https://release-assets.githubusercontent.com/assets/123'),
        ),
        isTrue,
      );
    });

    test('rejects HTTP, non-443 ports, foreign GitHub repos, spoofed subdomains, and userinfo URLs', () {
      const disallowed = <String>[
        'http://github.com/Dorncy/phoneTyping/releases/latest',
        'http://api.github.com/repos/Dorncy/phoneTyping/releases/latest',
        'https://github.com:8443/Dorncy/phoneTyping/releases/download/v2.1.0/app.apk',
        'https://api.github.com:8443/repos/Dorncy/phoneTyping/releases/latest',
        'https://objects.githubusercontent.com:444/github-production-release-asset/file',
        'https://github.com/evil/repo/releases/download/v2.1.0/app.apk',
        'https://api.github.com/repos/evil/repo/releases/latest',
        'https://github.com.evil.com/Dorncy/phoneTyping/app.apk',
        'https://evilgithub.com/Dorncy/phoneTyping/app.apk',
        'https://sub.objects.githubusercontent.com/file',
        'https://evil.example/phoneTyping-android-arm64.apk',
        'https://user:pass@github.com/Dorncy/phoneTyping/app.apk',
        'file:///tmp/app.apk',
      ];
      for (final raw in disallowed) {
        expect(
          isAllowedUpdateUri(Uri.parse(raw)),
          isFalse,
          reason: 'Expected "$raw" to be disallowed',
        );
      }
    });

    test('isAllowedReleasePageUri accepts only Dorncy/phoneTyping release pages over HTTPS:443', () {
      expect(
        isAllowedReleasePageUri(
          Uri.parse('https://github.com/Dorncy/phoneTyping/releases'),
        ),
        isTrue,
      );
      expect(
        isAllowedReleasePageUri(
          Uri.parse('https://github.com/Dorncy/phoneTyping/releases/tag/v2.1.0-rc.1'),
        ),
        isTrue,
      );
      expect(
        isAllowedReleasePageUri(
          Uri.parse('https://github.com:443/dorncy/phonetyping/releases/tag/v2.1.0'),
        ),
        isTrue,
      );

      const disallowedPages = <String>[
        'http://github.com/Dorncy/phoneTyping/releases/tag/v2.1.0',
        'https://github.com:8443/Dorncy/phoneTyping/releases/tag/v2.1.0',
        'https://user@github.com/Dorncy/phoneTyping/releases/tag/v2.1.0',
        'https://github.com/evil/phoneTyping/releases/tag/v2.1.0',
        'https://github.com/Dorncy/phoneTyping/issues/1',
        'https://github.com/Dorncy/phoneTyping/releases/tag/..',
        'https://api.github.com/repos/Dorncy/phoneTyping/releases/latest',
      ];
      for (final raw in disallowedPages) {
        expect(
          isAllowedReleasePageUri(Uri.parse(raw)),
          isFalse,
          reason: 'Expected release page "$raw" to be disallowed',
        );
      }
    });
  });

  group('selectApkAsset', () {
    const arm64 = ReleaseAsset(
      name: 'phoneTyping-android-arm64.apk',
      downloadUrl: 'https://github.com/Dorncy/phoneTyping/releases/download/v2.1.0/phoneTyping-android-arm64.apk',
      size: 1000,
    );
    const arm32 = ReleaseAsset(
      name: 'phoneTyping-android-armeabi-v7a.apk',
      downloadUrl: 'https://github.com/Dorncy/phoneTyping/releases/download/v2.1.0/phoneTyping-android-armeabi-v7a.apk',
      size: 900,
    );
    const pcExe = ReleaseAsset(
      name: 'phoneTyping.exe',
      downloadUrl: 'https://github.com/Dorncy/phoneTyping/releases/download/v2.1.0/phoneTyping.exe',
      size: 5000,
    );

    test('follows supportedAbis priority order and breaks ties deterministically', () {
      final pickArm64 = selectApkAsset(
        const <ReleaseAsset>[pcExe, arm32, arm64],
        const <String>['arm64-v8a', 'armeabi-v7a'],
      );
      expect(pickArm64?.name, 'phoneTyping-android-arm64.apk');

      final pickArm32 = selectApkAsset(
        const <ReleaseAsset>[arm64, pcExe, arm32],
        const <String>['armeabi-v7a', 'arm64-v8a'],
      );
      expect(pickArm32?.name, 'phoneTyping-android-armeabi-v7a.apk');

      // Deterministic tie-breaking by downloadUrl when identical names appear in different order.
      const dupA = ReleaseAsset(
        name: 'phoneTyping-android-arm64.apk',
        downloadUrl: 'https://github.com/a.apk',
        size: 100,
      );
      const dupB = ReleaseAsset(
        name: 'phoneTyping-android-arm64.apk',
        downloadUrl: 'https://github.com/b.apk',
        size: 100,
      );
      expect(
        selectApkAsset(const <ReleaseAsset>[dupB, dupA], const <String>['arm64-v8a'])
            ?.downloadUrl,
        'https://github.com/a.apk',
      );
    });

    test('falls back to arm64 when ABI list is unknown and returns null for arm32-only device missing arm32 APK', () {
      final fallback = selectApkAsset(
        const <ReleaseAsset>[pcExe, arm64],
        const <String>['x86_64'],
      );
      expect(fallback?.name, 'phoneTyping-android-arm64.apk');

      final emptyFallback = selectApkAsset(
        const <ReleaseAsset>[pcExe, arm64],
        const <String>[],
      );
      expect(emptyFallback?.name, 'phoneTyping-android-arm64.apk');

      // Arm32-only device must NOT fall back to incompatible arm64 APK.
      final incompatibleArm32 = selectApkAsset(
        const <ReleaseAsset>[pcExe, arm64],
        const <String>['armeabi-v7a'],
      );
      expect(incompatibleArm32, isNull);

      final missing = selectApkAsset(
        const <ReleaseAsset>[pcExe],
        const <String>['arm64-v8a'],
      );
      expect(missing, isNull);
    });
  });

  group('parseSha256Sums', () {
    test('parses double-space, single-space, binary asterisk, and ignores invalid lines', () {
      const hashA =
          'ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789';
      const hashB =
          '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
      const content = '''
# Comment line
$hashA  phoneTyping-android-arm64.apk
$hashB *phoneTyping-android-armeabi-v7a.apk
short-hash  invalid.apk
$hashB  ../traversal.apk
$hashB  ./phoneTyping.exe
''';

      final parsed = parseSha256Sums(content);
      expect(parsed['phoneTyping-android-arm64.apk'], hashA.toLowerCase());
      expect(parsed['phoneTyping-android-armeabi-v7a.apk'], hashB);
      expect(parsed['phoneTyping.exe'], hashB);
      expect(parsed.containsKey('invalid.apk'), isFalse);
      expect(parsed.containsKey('../traversal.apk'), isFalse);
    });
  });

  group('UpdateService checkForUpdate and downloadAndVerifyApk', () {
    late Directory tempDir;

    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      tempDir = await Directory.systemTemp.createTemp('phonetyping_update_test_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('respects 6-hour throttle for silent checks and bypasses throttle on force', () async {
      final storage = await StorageService.create();
      final bridge = _FakeUpdatePlatformBridge(cacheDir: tempDir.path);
      var currentTime = DateTime.utc(2026, 12, 9, 10, 0, 0);
      var apiCallCount = 0;

      final service = UpdateService(
        storageService: storage,
        platformBridge: bridge,
        now: () => currentTime,
        httpClientFactory: () => _FakeHttpClient((uri) {
          apiCallCount++;
          return _MockHttpReply(
            statusCode: 200,
            bodyBytes: utf8.encode(jsonEncode(_buildReleaseJson())),
          );
        }),
      );

      final first = await service.checkForUpdate(force: false);
      expect(first.status, UpdateCheckStatus.updateAvailable);
      expect(first.release?.version.displayTag, 'v2.1.0');
      expect(apiCallCount, 1);

      // Within 6 hours -> silent check is throttled without hitting the network.
      currentTime = currentTime.add(const Duration(hours: 2));
      final throttled = await service.checkForUpdate(force: false);
      expect(throttled.status, UpdateCheckStatus.throttled);
      expect(apiCallCount, 1);

      // Forced check bypasses throttle immediately.
      final forced = await service.checkForUpdate(force: true);
      expect(forced.status, UpdateCheckStatus.updateAvailable);
      expect(apiCallCount, 2);

      // After 6 hours -> silent check executes again.
      currentTime = currentTime.add(const Duration(hours: 6, minutes: 1));
      final afterWindow = await service.checkForUpdate(force: false);
      expect(afterWindow.status, UpdateCheckStatus.updateAvailable);
      expect(apiCallCount, 3);
    });

    test('hides home banner when version is ignored and rejects disallowed html_url', () async {
      final storage = await StorageService.create();
      final bridge = _FakeUpdatePlatformBridge(cacheDir: tempDir.path);

      final service = UpdateService(
        storageService: storage,
        platformBridge: bridge,
        httpClientFactory: () => _FakeHttpClient((uri) {
          return _MockHttpReply(
            statusCode: 200,
            bodyBytes: utf8.encode(jsonEncode(_buildReleaseJson())),
          );
        }),
      );

      final result = await service.checkForUpdate(force: true);
      expect(result.status, UpdateCheckStatus.updateAvailable);
      expect(service.shouldShowHomeBanner, isTrue);

      await service.ignoreVersion('v2.1.0');
      expect(storage.loadIgnoredUpdateVersion(), '2.1.0');
      expect(service.shouldShowHomeBanner, isFalse);

      // Disallowed html_url must fail with INVALID_RELEASE_URL.
      final badUrlService = UpdateService(
        storageService: storage,
        platformBridge: bridge,
        httpClientFactory: () => _FakeHttpClient((uri) {
          return _MockHttpReply(
            statusCode: 200,
            bodyBytes: utf8.encode(
              jsonEncode(
                _buildReleaseJson(
                  htmlUrl: 'https://evil.example/releases/v2.1.0',
                ),
              ),
            ),
          );
        }),
      );
      final badResult = await badUrlService.checkForUpdate(force: true);
      expect(badResult.status, UpdateCheckStatus.error);
      expect(badResult.errorCode, 'INVALID_RELEASE_URL');
    });

    test('downloads APK across allowed redirect, verifies SHA-256, and renames .part to .apk', () async {
      final storage = await StorageService.create();
      final bridge = _FakeUpdatePlatformBridge(cacheDir: tempDir.path);
      final apkBytes = utf8.encode('MOCK-APK-BINARY-PAYLOAD-FOR-PHONETYPING-V2.1.0');
      final expectedSha = sha256.convert(apkBytes).toString();
      final shaFileBody = '$expectedSha  phoneTyping-android-arm64.apk\n';

      const redirectedApkUrl =
          'https://objects.githubusercontent.com/github-production-release-asset/arm64.apk';

      final service = UpdateService(
        storageService: storage,
        platformBridge: bridge,
        httpClientFactory: () => _FakeHttpClient((uri) {
          if (uri.toString().endsWith('/releases/latest')) {
            return _MockHttpReply(
              statusCode: 200,
              bodyBytes: utf8.encode(jsonEncode(_buildReleaseJson())),
            );
          }
          if (uri.toString().endsWith('SHA256SUMS.txt')) {
            return _MockHttpReply(
              statusCode: 200,
              bodyBytes: utf8.encode(shaFileBody),
            );
          }
          if (uri.host == 'github.com' &&
              uri.path.endsWith('phoneTyping-android-arm64.apk')) {
            return const _MockHttpReply(
              statusCode: 302,
              headers: <String, String>{'location': redirectedApkUrl},
            );
          }
          if (uri.toString() == redirectedApkUrl) {
            return _MockHttpReply(statusCode: 200, bodyBytes: apkBytes);
          }
          return const _MockHttpReply(statusCode: 404);
        }),
      );

      final check = await service.checkForUpdate(force: true);
      expect(check.release, isNotNull);

      final progressEvents = <double>[];
      final verifiedPath = await service.downloadAndVerifyApk(
        check.release!,
        onProgress: progressEvents.add,
      );

      expect(verifiedPath, endsWith('.apk'));
      expect(await File(verifiedPath).exists(), isTrue);
      expect(await File(verifiedPath).readAsBytes(), apkBytes);
      expect(await File('$verifiedPath.part').exists(), isFalse);
      expect(progressEvents.first, 0.0);
      expect(progressEvents.last, 1.0);
    });

    test('rejects download and deletes .part file when SHA-256 mismatches', () async {
      final storage = await StorageService.create();
      final bridge = _FakeUpdatePlatformBridge(cacheDir: tempDir.path);
      final apkBytes = utf8.encode('TAMPERED-APK-PAYLOAD');
      const wrongSha =
          'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

      final service = UpdateService(
        storageService: storage,
        platformBridge: bridge,
        httpClientFactory: () => _FakeHttpClient((uri) {
          if (uri.toString().endsWith('/releases/latest')) {
            return _MockHttpReply(
              statusCode: 200,
              bodyBytes: utf8.encode(jsonEncode(_buildReleaseJson())),
            );
          }
          if (uri.toString().endsWith('SHA256SUMS.txt')) {
            return _MockHttpReply(
              statusCode: 200,
              bodyBytes: utf8.encode('$wrongSha  phoneTyping-android-arm64.apk\n'),
            );
          }
          return _MockHttpReply(statusCode: 200, bodyBytes: apkBytes);
        }),
      );

      final check = await service.checkForUpdate(force: true);
      await expectLater(
        service.downloadAndVerifyApk(check.release!),
        throwsA(
          isA<UpdateException>().having(
            (e) => e.code,
            'code',
            'CHECKSUM_MISMATCH',
          ),
        ),
      );

      final remainingFiles = tempDir.listSync();
      expect(remainingFiles, isEmpty);
    });

    test('rejects download when SHA256SUMS.txt asset is missing', () async {
      final storage = await StorageService.create();
      final bridge = _FakeUpdatePlatformBridge(cacheDir: tempDir.path);

      final service = UpdateService(
        storageService: storage,
        platformBridge: bridge,
        httpClientFactory: () => _FakeHttpClient((uri) {
          return _MockHttpReply(
            statusCode: 200,
            bodyBytes: utf8.encode(
              jsonEncode(_buildReleaseJson(includeChecksumAsset: false)),
            ),
          );
        }),
      );

      final check = await service.checkForUpdate(force: true);
      expect(check.release?.checksumAsset, isNull);
      await expectLater(
        service.downloadAndVerifyApk(check.release!),
        throwsA(
          isA<UpdateException>().having(
            (e) => e.code,
            'code',
            'CHECKSUM_ASSET_MISSING',
          ),
        ),
      );
    });

    test('blocks redirect to disallowed host and leaves no temporary files', () async {
      final storage = await StorageService.create();
      final bridge = _FakeUpdatePlatformBridge(cacheDir: tempDir.path);
      const validSha =
          'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

      final service = UpdateService(
        storageService: storage,
        platformBridge: bridge,
        httpClientFactory: () => _FakeHttpClient((uri) {
          if (uri.toString().endsWith('/releases/latest')) {
            return _MockHttpReply(
              statusCode: 200,
              bodyBytes: utf8.encode(jsonEncode(_buildReleaseJson())),
            );
          }
          if (uri.toString().endsWith('SHA256SUMS.txt')) {
            return _MockHttpReply(
              statusCode: 200,
              bodyBytes: utf8.encode('$validSha  phoneTyping-android-arm64.apk\n'),
            );
          }
          return const _MockHttpReply(
            statusCode: 302,
            headers: <String, String>{
              'location': 'https://github.com.evil.com/malicious.apk',
            },
          );
        }),
      );

      final check = await service.checkForUpdate(force: true);
      await expectLater(
        service.downloadAndVerifyApk(check.release!),
        throwsA(
          isA<UpdateException>().having(
            (e) => e.code,
            'code',
            'DISALLOWED_REDIRECT_HOST',
          ),
        ),
      );
      expect(tempDir.listSync(), isEmpty);
    });

    test('reports upToDate when installed version matches latest and selects ABI-matched APK on startup', () async {
      final storage = await StorageService.create();
      final upToDateBridge = _FakeUpdatePlatformBridge(
        versionName: '2.1.0',
        versionCode: 3,
        supportedAbis: const <String>['armeabi-v7a'],
        cacheDir: tempDir.path,
      );

      final upToDateService = UpdateService(
        storageService: storage,
        platformBridge: upToDateBridge,
        httpClientFactory: () => _FakeHttpClient((uri) {
          return _MockHttpReply(
            statusCode: 200,
            bodyBytes: utf8.encode(jsonEncode(_buildReleaseJson())),
          );
        }),
      );

      await upToDateService.runStartupCheck();
      expect(upToDateBridge.cleanupCalls, 1);
      expect(upToDateService.lastResult?.status, UpdateCheckStatus.upToDate);
      expect(upToDateService.shouldShowHomeBanner, isFalse);

      // Older installed version on 32-bit device picks armeabi-v7a APK.
      final arm32Bridge = _FakeUpdatePlatformBridge(
        versionName: '2.0.0',
        versionCode: 2,
        supportedAbis: const <String>['armeabi-v7a'],
        cacheDir: tempDir.path,
      );
      final arm32Service = UpdateService(
        storageService: storage,
        platformBridge: arm32Bridge,
        httpClientFactory: () => _FakeHttpClient((uri) {
          return _MockHttpReply(
            statusCode: 200,
            bodyBytes: utf8.encode(jsonEncode(_buildReleaseJson())),
          );
        }),
      );
      final check = await arm32Service.checkForUpdate(force: true);
      expect(check.status, UpdateCheckStatus.updateAvailable);
      expect(check.release?.apkAsset.name, 'phoneTyping-android-armeabi-v7a.apk');
    });

    test('aborts and cleans up temp file when APK exceeds maxDownloadBytes', () async {
      final storage = await StorageService.create();
      final bridge = _FakeUpdatePlatformBridge(cacheDir: tempDir.path);
      final apkBytes = List<int>.filled(64, 0x41);
      final sha = sha256.convert(apkBytes).toString();

      final service = UpdateService(
        storageService: storage,
        platformBridge: bridge,
        maxDownloadBytes: 32,
        httpClientFactory: () => _FakeHttpClient((uri) {
          if (uri.toString().endsWith('/releases/latest')) {
            return _MockHttpReply(
              statusCode: 200,
              bodyBytes: utf8.encode(jsonEncode(_buildReleaseJson())),
            );
          }
          if (uri.toString().endsWith('SHA256SUMS.txt')) {
            return _MockHttpReply(
              statusCode: 200,
              bodyBytes: utf8.encode('$sha  phoneTyping-android-arm64.apk\n'),
            );
          }
          return _MockHttpReply(statusCode: 200, bodyBytes: apkBytes);
        }),
      );

      final check = await service.checkForUpdate(force: true);
      await expectLater(
        service.downloadAndVerifyApk(check.release!),
        throwsA(
          isA<UpdateException>().having(
            (e) => e.code,
            'code',
            'APK_TOO_LARGE',
          ),
        ),
      );
      expect(tempDir.listSync(), isEmpty);
    });

    test('treats HTTP 404 on releases/latest as upToDate and does not persist throttle on invalid payloads', () async {
      final storage = await StorageService.create();
      final bridge = _FakeUpdatePlatformBridge(cacheDir: tempDir.path);
      final fixedTime = DateTime.utc(2026, 12, 9, 12, 0, 0);

      // Invalid release payload (foreign repo html_url) must NOT save lastUpdateCheckMs.
      final invalidService = UpdateService(
        storageService: storage,
        platformBridge: bridge,
        now: () => fixedTime,
        httpClientFactory: () => _FakeHttpClient((uri) {
          return _MockHttpReply(
            statusCode: 200,
            bodyBytes: utf8.encode(
              jsonEncode(
                _buildReleaseJson(
                  htmlUrl: 'https://github.com/evil/repo/releases/tag/v2.1.0',
                ),
              ),
            ),
          );
        }),
      );
      final invalidRes = await invalidService.checkForUpdate(force: false);
      expect(invalidRes.status, UpdateCheckStatus.error);
      expect(invalidRes.errorCode, 'INVALID_RELEASE_URL');
      expect(storage.loadLastUpdateCheckMs(), isNull);

      // HTTP 404 when no release is published yet -> upToDate and saves timestamp.
      final notFoundService = UpdateService(
        storageService: storage,
        platformBridge: bridge,
        now: () => fixedTime,
        httpClientFactory: () => _FakeHttpClient((uri) {
          return const _MockHttpReply(statusCode: 404);
        }),
      );
      final notFoundRes = await notFoundService.checkForUpdate(force: false);
      expect(notFoundRes.status, UpdateCheckStatus.upToDate);
      expect(storage.loadLastUpdateCheckMs(), fixedTime.millisecondsSinceEpoch);
    });

    test('truncates release notes beyond 4000 runes and ensures force: true never inherits throttled', () async {
      final storage = await StorageService.create();
      final bridge = _FakeUpdatePlatformBridge(cacheDir: tempDir.path);
      final fixedTime = DateTime.utc(2026, 12, 9, 12, 0, 0);
      await storage.saveLastUpdateCheckMs(
        fixedTime.subtract(const Duration(minutes: 5)).millisecondsSinceEpoch,
      );

      final longNotes = '中' * 4050;
      final service = UpdateService(
        storageService: storage,
        platformBridge: bridge,
        now: () => fixedTime,
        httpClientFactory: () => _FakeHttpClient((uri) {
          return _MockHttpReply(
            statusCode: 200,
            bodyBytes: utf8.encode(
              jsonEncode(_buildReleaseJson(body: longNotes)),
            ),
          );
        }),
      );

      // Trigger unforced check (throttled) and forced check concurrently.
      final unforcedFuture = service.checkForUpdate(force: false);
      final forcedFuture = service.checkForUpdate(force: true);

      final unforcedResult = await unforcedFuture;
      final forcedResult = await forcedFuture;

      expect(unforcedResult.status, UpdateCheckStatus.throttled);
      expect(forcedResult.status, UpdateCheckStatus.updateAvailable);
      expect(forcedResult.release, isNotNull);
      expect(forcedResult.release!.releaseNotes.endsWith('...'), isTrue);
      expect(
        forcedResult.release!.releaseNotes.runes.length,
        kMaxReleaseNotesRunes + 3,
      );
    });

    test('rejects concurrent download with DOWNLOAD_IN_PROGRESS and supports cancel with .part cleanup', () async {
      final storage = await StorageService.create();
      final bridge = _FakeUpdatePlatformBridge(cacheDir: tempDir.path);
      final firstChunk = utf8.encode('PARTIAL-APK-CHUNK-1');
      final controller = StreamController<List<int>>();
      final firstChunkSent = Completer<void>();

      final service = UpdateService(
        storageService: storage,
        platformBridge: bridge,
        httpClientFactory: () {
          var servedApkStream = false;
          return _FakeHttpClient(
            (uri) {
              if (uri.toString().endsWith('/releases/latest')) {
                return _MockHttpReply(
                  statusCode: 200,
                  bodyBytes: utf8.encode(jsonEncode(_buildReleaseJson())),
                );
              }
              if (uri.toString().endsWith('SHA256SUMS.txt')) {
                const dummyHash =
                    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
                return _MockHttpReply(
                  statusCode: 200,
                  bodyBytes: utf8.encode(
                    '$dummyHash  phoneTyping-android-arm64.apk\n',
                  ),
                );
              }
              servedApkStream = true;
              return _MockHttpReply(
                statusCode: 200,
                bodyStream: controller.stream,
                declaredLength: 1024,
              );
            },
            onClose: ({bool force = false}) {
              if (servedApkStream && force && !controller.isClosed) {
                controller.addError(const SocketException('Aborted'));
                unawaited(controller.close());
              }
            },
          );
        },
      );

      final check = await service.checkForUpdate(force: true);
      final cancelToken = UpdateCancelToken();

      final downloadFuture = service.downloadAndVerifyApk(
        check.release!,
        cancelToken: cancelToken,
        onProgress: (ratio) {
          if (ratio > 0 && !firstChunkSent.isCompleted) {
            firstChunkSent.complete();
          }
        },
      );

      // Push first chunk so download is actively streaming to .part file.
      controller.add(firstChunk);
      await firstChunkSent.future;

      // Second concurrent download must fail immediately with DOWNLOAD_IN_PROGRESS.
      await expectLater(
        service.downloadAndVerifyApk(check.release!),
        throwsA(
          isA<UpdateException>().having(
            (e) => e.code,
            'code',
            'DOWNLOAD_IN_PROGRESS',
          ),
        ),
      );

      // Cancelling the active download aborts stream and deletes .part file.
      cancelToken.cancel();
      await expectLater(
        downloadFuture,
        throwsA(
          isA<UpdateException>().having(
            (e) => e.code,
            'code',
            'DOWNLOAD_CANCELLED',
          ),
        ),
      );
      expect(tempDir.listSync(), isEmpty);
    });
  });

  group('Update UI widget tests', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(<String, Object>{});
    });

    testWidgets(
      'HomePage displays dismissible update banner and opens UpdateDialog with permission prompt',
      (tester) async {
        final storage = await StorageService.create();
        final bridge = _FakeUpdatePlatformBridge(canInstall: false);
        final updateService = UpdateService(
          storageService: storage,
          platformBridge: bridge,
          httpClientFactory: () => _FakeHttpClient((uri) {
            return _MockHttpReply(
              statusCode: 200,
              bodyBytes: utf8.encode(jsonEncode(_buildReleaseJson())),
            );
          }),
        );
        await updateService.checkForUpdate(force: true);

        final manager = ConnectionManager(
          clientId: 'android-update-ui-1',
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
              updateService: updateService,
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('update_available_banner')), findsOneWidget);
        expect(find.text('發現新版本 v2.1.0'), findsOneWidget);

        // Open UpdateDialog via "查看更新".
        await tester.tap(find.byKey(const Key('view_update_button')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('update_dialog')), findsOneWidget);
        expect(find.textContaining('v2.0.0 → v2.1.0'), findsOneWidget);
        expect(find.textContaining('新增檢查更新功能'), findsOneWidget);

        // Tapping "立即更新" without install permission reveals "前往授權".
        await tester.tap(find.byKey(const Key('start_update_button')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('update_permission_prompt')), findsOneWidget);
        expect(find.byKey(const Key('open_unknown_sources_button')), findsOneWidget);

        await tester.tap(find.byKey(const Key('open_unknown_sources_button')));
        await tester.pumpAndSettle();
        expect(bridge.openSettingsCalls, 1);

        // Tapping "忽略此版本" persists ignored version and hides the banner.
        await tester.tap(find.byKey(const Key('ignore_update_button')));
        await tester.pumpAndSettle();

        expect(storage.loadIgnoredUpdateVersion(), '2.1.0');
        expect(find.byKey(const Key('update_available_banner')), findsNothing);
      },
    );

    testWidgets(
      'SettingsPage renders Software Update card and updates status after tapping Check Update',
      (tester) async {
        final storage = await StorageService.create();
        final bridge = _FakeUpdatePlatformBridge();
        final updateService = UpdateService(
          storageService: storage,
          platformBridge: bridge,
          httpClientFactory: () => _FakeHttpClient((uri) {
            return _MockHttpReply(
              statusCode: 200,
              bodyBytes: utf8.encode(jsonEncode(_buildReleaseJson())),
            );
          }),
        );
        final manager = ConnectionManager(
          clientId: 'android-update-settings-1',
          discoveryService: _NoopDiscovery(),
        );
        addTearDown(manager.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildPhoneTypingTheme(),
            home: SettingsPage(
              connectionManager: manager,
              backgroundMonitorEnabled: true,
              textCommitMode: TextCommitMode.unicode,
              showShortcutPanel: false,
              onBackgroundMonitorChanged: (_) async {},
              onChannelPreferenceChanged: (_) async {},
              onTextCommitModeChanged: (_) async {},
              onShowShortcutPanelChanged: (_) async {},
              onClearPairing: () async {},
              updateService: updateService,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.byKey(const Key('software_update_card')),
          200,
        );
        await tester.pumpAndSettle();

        expect(find.text('軟體更新'), findsOneWidget);
        expect(find.text('v2.0.0'), findsOneWidget);
        expect(find.byKey(const Key('check_update_button')), findsOneWidget);

        await tester.tap(find.byKey(const Key('check_update_button')));
        await tester.pumpAndSettle();

        expect(find.text('發現新版本 v2.1.0'), findsOneWidget);
        expect(
          find.byKey(const Key('settings_install_update_button')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'UpdateDialog allows cancelling download and re-downloads cleanly after APK_NOT_FOUND',
      (tester) async {
        final storage = await StorageService.create();
        final bridge = _FakeUpdatePlatformBridge(
          canInstall: true,
          failFirstInstallWithNotFound: true,
        );
        final firstDownloadStarted = Completer<void>();
        final updateService = _StubDownloadUpdateService(
          storageService: storage,
          platformBridge: bridge,
          onFirstDownloadStarted: () {
            if (!firstDownloadStarted.isCompleted) {
              firstDownloadStarted.complete();
            }
          },
          httpClientFactory: () => _FakeHttpClient((uri) {
            return _MockHttpReply(
              statusCode: 200,
              bodyBytes: utf8.encode(jsonEncode(_buildReleaseJson())),
            );
          }),
        );
        await updateService.checkForUpdate(force: true);

        final manager = ConnectionManager(
          clientId: 'android-update-dialog-cancel',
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
              updateService: updateService,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('view_update_button')));
        await tester.pumpAndSettle();

        // Start download #1 (hangs awaiting cancel), then tap "取消下載".
        await tester.tap(find.byKey(const Key('start_update_button')));
        await firstDownloadStarted.future;
        await tester.pump();

        expect(find.byKey(const Key('cancel_download_button')), findsOneWidget);
        await tester.tap(find.byKey(const Key('cancel_download_button')));
        await tester.pumpAndSettle();

        // Dialog cleanly returns to idle state after cancellation.
        expect(find.byKey(const Key('start_update_button')), findsOneWidget);
        expect(updateService.cancelledDownloadCount, 1);

        // Download #2 succeeds, but first installApk throws APK_NOT_FOUND -> clears cached path.
        await tester.tap(find.byKey(const Key('start_update_button')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('update_error_panel')), findsOneWidget);
        expect(updateService.downloadAttempts, 2);

        // Retry triggers download #3 (proving _verifiedApkPath was cleared) and installs!
        await tester.tap(find.byKey(const Key('start_update_button')));
        await tester.pumpAndSettle();

        expect(updateService.downloadAttempts, 3);
        expect(bridge.installedPaths.length, 1);
        expect(find.byKey(const Key('update_dialog')), findsNothing);
      },
    );
  });
}

class _StubDownloadUpdateService extends UpdateService {
  _StubDownloadUpdateService({
    required super.storageService,
    required super.platformBridge,
    required super.httpClientFactory,
    required this.onFirstDownloadStarted,
  });

  final VoidCallback onFirstDownloadStarted;
  int downloadAttempts = 0;
  int cancelledDownloadCount = 0;

  @override
  Future<String> downloadAndVerifyApk(
    UpdateReleaseInfo info, {
    void Function(double progress)? onProgress,
    UpdateCancelToken? cancelToken,
  }) async {
    downloadAttempts++;
    onProgress?.call(0.25);
    if (downloadAttempts == 1) {
      onFirstDownloadStarted();
      final cancelled = Completer<void>();
      cancelToken?.addListener(() {
        if (!cancelled.isCompleted) {
          cancelled.complete();
        }
      });
      await cancelled.future;
      cancelledDownloadCount++;
      throw const UpdateException('DOWNLOAD_CANCELLED', '已取消下載更新。');
    }
    onProgress?.call(1.0);
    return '/cache/updates/phoneTyping-2.1.0-arm64.apk';
  }
}
