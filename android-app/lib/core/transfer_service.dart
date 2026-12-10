import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../service/background_monitor.dart';
import 'connection_manager.dart';
import 'models.dart';
import 'security.dart';
import 'storage_service.dart';

/**
 * Default timeout for transfer control HTTP requests (init, complete, cancel).
 */
const Duration kTransferControlTimeout = Duration(seconds: 20);

/**
 * Default timeout for uploading or downloading an individual chunk/stream.
 */
const Duration kTransferDataTimeout = Duration(seconds: 45);

/**
 * Minimum permitted upload chunk size (64 KB) to avoid excessive round trips.
 */
const int kTransferMinChunkBytes = 64 * 1024;

/**
 * Throttle interval in milliseconds for reporting live download progress over WSS.
 */
const int kTransferStatusEmitIntervalMs = 350;

/**
 * Factory producing an HttpClient pinned to the paired PC's SHA-256 TLS certificate fingerprint.
 */
typedef PinnedHttpClientFactory =
    HttpClient Function({
      required String expectedCertSha256,
      required Duration timeout,
    });

/**
 * Creates a production HttpClient enforcing strict SHA-256 certificate pinning without system CAs.
 */
HttpClient createPinnedTransferHttpClient({
  required String expectedCertSha256,
  required Duration timeout,
}) {
  final normalizedExpected = normalizeFingerprint(expectedCertSha256);
  if (!isValidSha256Hex(normalizedExpected)) {
    throw const FormatException('Expected SHA-256 fingerprint is invalid');
  }

  final securityContext = SecurityContext(withTrustedRoots: false);
  final client = HttpClient(context: securityContext)
    ..connectionTimeout = timeout;
  client.badCertificateCallback =
      (X509Certificate cert, String certHost, int certPort) {
        final matched = verifyCertFingerprint(cert.der, normalizedExpected);
        if (!matched) {
          developer.log(
            'Transfer TLS pinning mismatch for $certHost:$certPort',
            name: 'phoneTyping.transfer',
          );
        }
        return matched;
      };
  return client;
}

/**
 * Decoded lightweight thumbnail and optional video duration for staged item long-press preview.
 */
class MediaPreviewData {
  /**
   * Creates an immutable MediaPreviewData snapshot.
   */
  const MediaPreviewData({
    this.thumbnailBytes,
    this.width,
    this.height,
    this.durationMs,
  });

  final Uint8List? thumbnailBytes;
  final int? width;
  final int? height;
  final int? durationMs;

  /**
   * Reports whether decoded thumbnail bytes are available for rendering.
   */
  bool get hasThumbnail =>
      thumbnailBytes != null && thumbnailBytes!.isNotEmpty;
}

/**
 * Abstract native Android bridge for Photo Picker, SAF, Share Sheet, streaming URI reads, and MediaStore writes.
 */
abstract class MediaPlatformBridge {
  /**
   * Launches the system Photo Picker (or media document picker) for photos and videos.
   */
  Future<List<PickedMediaItem>> pickMedia();

  /**
   * Launches the system Storage Access Framework picker for arbitrary files.
   */
  Future<List<PickedMediaItem>> pickFiles();

  /**
   * Reads up to [length] bytes starting at [offset] from a content:// URI without loading the full file into RAM.
   */
  Future<Uint8List> readUriChunk({
    required String uri,
    required int offset,
    required int length,
  });

  /**
   * Returns and clears any pending media items shared to the app via Android Share Sheet.
   */
  Future<List<PickedMediaItem>> consumeSharedItems();

  /**
   * Registers a callback invoked when warm-start ACTION_SEND intents arrive via onNewIntent.
   */
  void setOnSharedItemsHandler(
    void Function(List<PickedMediaItem> items)? handler,
  );

  /**
   * Commits a verified temporary file inside cacheDir/transfers/ into Android MediaStore.
   */
  Future<String> saveDownloadedFile({
    required String sourcePath,
    required String fileName,
    required String mime,
    required TransferMediaKind kind,
  });

  /**
   * Returns the canonical path of the app's cacheDir/transfers/ staging directory.
   */
  Future<String> getTransferCacheDir();

  /**
   * Deletes leftover .part/.tmp staging files in cacheDir/transfers/.
   */
  Future<int> cleanupOldTransfers();

  /**
   * Loads a lightweight downsampled thumbnail (and optional video duration) for a content:// URI.
   */
  Future<MediaPreviewData?> loadMediaPreview({
    required String uri,
    required TransferMediaKind kind,
    int maxSizePx = 720,
  });
}

/**
 * Production MediaPlatformBridge backed by the com.phonetyping.phone_typing/media MethodChannel.
 */
class MethodChannelMediaPlatformBridge implements MediaPlatformBridge {
  /**
   * Creates a MethodChannelMediaPlatformBridge bound to the native media channel.
   */
  MethodChannelMediaPlatformBridge({
    MethodChannel? channel,
  }) : _channel = channel ?? const MethodChannel(kMediaChannelName) {
    _channel.setMethodCallHandler(_handleNativeCallback);
  }

  /**
   * Native MethodChannel identifier shared with MainActivity.kt.
   */
  static const String kMediaChannelName = 'com.phonetyping.phone_typing/media';

  final MethodChannel _channel;
  void Function(List<PickedMediaItem> items)? _onSharedItemsHandler;

  Future<dynamic> _handleNativeCallback(MethodCall call) async {
    if (call.method == 'onSharedItems') {
      final items = _parsePickedList(call.arguments);
      if (items.isNotEmpty) {
        _onSharedItemsHandler?.call(items);
      }
    }
    return null;
  }

  List<PickedMediaItem> _parsePickedList(dynamic raw) {
    if (raw is! List) {
      return const <PickedMediaItem>[];
    }
    final result = <PickedMediaItem>[];
    for (final entry in raw) {
      if (entry is Map<Object?, Object?>) {
        try {
          result.add(PickedMediaItem.fromPlatformMap(entry));
        } catch (error) {
          developer.log(
            'Ignored malformed picked media entry: $error',
            name: 'phoneTyping.transfer',
          );
        }
      }
    }
    return result;
  }

  @override
  Future<List<PickedMediaItem>> pickMedia() async {
    final raw = await _channel.invokeMethod<dynamic>('pickMedia');
    return _parsePickedList(raw);
  }

  @override
  Future<List<PickedMediaItem>> pickFiles() async {
    final raw = await _channel.invokeMethod<dynamic>('pickFiles');
    return _parsePickedList(raw);
  }

  @override
  Future<Uint8List> readUriChunk({
    required String uri,
    required int offset,
    required int length,
  }) async {
    final raw = await _channel.invokeMethod<Uint8List>(
      'readUriChunk',
      <String, dynamic>{
        'uri': uri,
        'offset': offset,
        'length': length,
      },
    );
    return raw ?? Uint8List(0);
  }

  @override
  Future<List<PickedMediaItem>> consumeSharedItems() async {
    final raw = await _channel.invokeMethod<dynamic>('consumeSharedItems');
    return _parsePickedList(raw);
  }

  @override
  void setOnSharedItemsHandler(
    void Function(List<PickedMediaItem> items)? handler,
  ) {
    _onSharedItemsHandler = handler;
  }

  @override
  Future<String> saveDownloadedFile({
    required String sourcePath,
    required String fileName,
    required String mime,
    required TransferMediaKind kind,
  }) async {
    final saved = await _channel.invokeMethod<String>(
      'saveDownloadedFile',
      <String, dynamic>{
        'sourcePath': sourcePath,
        'fileName': fileName,
        'mime': mime,
        'kind': kind.wireValue,
      },
    );
    return saved ?? '';
  }

  @override
  Future<String> getTransferCacheDir() async {
    final path = await _channel.invokeMethod<String>('getTransferCacheDir');
    if (path == null || path.trim().isEmpty) {
      throw StateError('Native transfer cache directory is unavailable');
    }
    return path;
  }

  @override
  Future<int> cleanupOldTransfers() async {
    final count = await _channel.invokeMethod<int>('cleanupOldTransfers');
    return count ?? 0;
  }

  @override
  Future<MediaPreviewData?> loadMediaPreview({
    required String uri,
    required TransferMediaKind kind,
    int maxSizePx = 720,
  }) async {
    final raw = await _channel.invokeMethod<dynamic>(
      'loadMediaPreview',
      <String, dynamic>{
        'uri': uri,
        'kind': kind.wireValue,
        'maxSizePx': maxSizePx,
      },
    );
    if (raw is! Map<Object?, Object?>) {
      return null;
    }
    final rawBytes = raw['bytes'];
    final bytes = rawBytes is Uint8List
        ? rawBytes
        : (rawBytes is List<int> ? Uint8List.fromList(rawBytes) : null);
    final rawWidth = raw['width'];
    final rawHeight = raw['height'];
    final rawDuration = raw['durationMs'];
    return MediaPreviewData(
      thumbnailBytes: bytes,
      width: rawWidth is num ? rawWidth.toInt() : null,
      height: rawHeight is num ? rawHeight.toInt() : null,
      durationMs: rawDuration is num ? rawDuration.toInt() : null,
    );
  }
}

/**
 * Minimal single-value Sink capturing a streaming crypto Digest without external helper packages.
 */
class _SingleDigestSink implements Sink<Digest> {
  Digest? _digest;

  /**
   * Returns the finalized SHA-256 digest after close().
   */
  Digest get digest {
    final value = _digest;
    if (value == null) {
      throw StateError('Digest has not been finalized');
    }
    return value;
  }

  @override
  void add(Digest data) {
    _digest = data;
  }

  @override
  void close() {}
}

/**
 * Internal exception thrown when an in-flight transfer is cancelled by the user or policy change.
 */
class _TransferCancelledException implements Exception {
  const _TransferCancelledException();
}

/**
 * Internal exception carrying a structured transfer error code and English diagnostic detail.
 */
class _TransferFailedException implements Exception {
  const _TransferFailedException(this.code, this.detail);

  final String code;
  final String detail;

  @override
  String toString() => 'TransferFailedException($code): $detail';
}

/**
 * Result of picking local media or files into the outbound staging list.
 */
class StagePickResult {
  /**
   * Creates an immutable StagePickResult with raw picked items and deduplicated added count.
   */
  const StagePickResult({
    required this.picked,
    required this.addedCount,
  });

  final List<PickedMediaItem> picked;
  final int addedCount;
}

/**
 * Bidirectional media and file transfer engine operating over the paired PC's pinned HTTPS data plane.
 */
class TransferService extends ChangeNotifier {
  /**
   * Creates a TransferService with injectable platform bridge, HTTP factory, and clock for deterministic testing.
   */
  TransferService({
    required this._connectionManager,
    required this._storageService,
    this._backgroundMonitor,
    MediaPlatformBridge? bridge,
    PinnedHttpClientFactory? httpClientFactory,
    DateTime Function()? now,
    this.onSharedItemsArrived,
  }) : _bridge = bridge ?? MethodChannelMediaPlatformBridge(),
       _httpClientFactory =
           httpClientFactory ?? createPinnedTransferHttpClient,
       _now = now ?? DateTime.now {
    _allowReceiveFromPc = _storageService.loadAllowReceiveFromPc();
    _confirmBeforeReceiveFromPc = _storageService
        .loadConfirmBeforeReceiveFromPc();
    _connectionManager.addListener(_onConnectionStateChanged);
    _offerSub = _connectionManager.transferOffers.listen(_handleIncomingOffer);
    _statusSub = _connectionManager.transferStatuses.listen(
      _handleIncomingStatus,
    );
  }

  final ConnectionManager _connectionManager;
  final StorageService _storageService;
  final BackgroundMonitor? _backgroundMonitor;
  final MediaPlatformBridge _bridge;
  final PinnedHttpClientFactory _httpClientFactory;
  final DateTime Function() _now;

  /**
   * Optional UI callback invoked when shared items arrive via Android Share Sheet.
   */
  void Function()? onSharedItemsArrived;

  late bool _allowReceiveFromPc;
  late bool _confirmBeforeReceiveFromPc;
  bool _initialized = false;
  bool _disposed = false;
  bool _isProcessingQueue = false;
  bool _hasPendingShareFocus = false;
  int _itemSequence = 0;

  static const int _maxPreviewCacheEntries = 24;

  final List<PickedMediaItem> _stagedItems = <PickedMediaItem>[];
  final LinkedHashMap<String, MediaPreviewData> _previewCache =
      LinkedHashMap<String, MediaPreviewData>();
  final Map<String, Completer<MediaPreviewData?>> _inFlightPreviews =
      <String, Completer<MediaPreviewData?>>{};
  final List<TransferQueueItem> _items = <TransferQueueItem>[];
  final List<TransferOffer> _pendingIncomingOffers = <TransferOffer>[];
  final Set<String> _cancelledItemIds = <String>{};
  HttpClient? _activeHttpClient;
  Completer<void>? _idleCompleter;
  StreamSubscription<TransferOffer>? _offerSub;
  StreamSubscription<TransferStatusUpdate>? _statusSub;

  /**
   * Returns whether this phone allows receiving files from the paired PC (default false).
   */
  bool get allowReceiveFromPc => _allowReceiveFromPc;

  /**
   * Returns whether incoming PC files prompt for user confirmation first (default true).
   */
  bool get confirmBeforeReceiveFromPc => _confirmBeforeReceiveFromPc;

  /**
   * Returns true only when both the phone and connected PC have enabled PC-to-Phone transfer.
   */
  bool get isBidirectionalEnabled =>
      _allowReceiveFromPc &&
      (_connectionManager.pcTransferPolicy?.pcToPhone ?? false);

  /**
   * Returns all tracked transfer items (unmodifiable).
   */
  List<TransferQueueItem> get items =>
      List<TransferQueueItem>.unmodifiable(_items);

  /**
   * Returns transfer items visible to the UI, hiding PC-to-Phone items when bidirectional mode is disabled.
   */
  List<TransferQueueItem> get visibleItems {
    if (isBidirectionalEnabled) {
      return List<TransferQueueItem>.unmodifiable(_items);
    }
    return List<TransferQueueItem>.unmodifiable(
      _items.where((item) => item.direction == TransferDirection.phoneToPc),
    );
  }

  /**
   * Returns all pending incoming offers waiting for user decision.
   */
  List<TransferOffer> get pendingIncomingOffers =>
      List<TransferOffer>.unmodifiable(_pendingIncomingOffers);

  /**
   * Returns pending incoming offers visible in the UI (empty whenever bidirectional mode is disabled).
   */
  List<TransferOffer> get visiblePendingOffers {
    if (!isBidirectionalEnabled) {
      return const <TransferOffer>[];
    }
    return List<TransferOffer>.unmodifiable(_pendingIncomingOffers);
  }

  /**
   * Returns all staged outbound items awaiting explicit user confirmation before upload (unmodifiable).
   */
  List<PickedMediaItem> get stagedItems =>
      List<PickedMediaItem>.unmodifiable(_stagedItems);

  /**
   * Returns the combined byte size of all staged outbound items.
   */
  int get stagedTotalBytes =>
      _stagedItems.fold<int>(0, (sum, item) => sum + item.size);

  /**
   * Returns true when one or more outbound items are staged and waiting to be sent.
   */
  bool get hasStagedItems => _stagedItems.isNotEmpty;

  /**
   * Returns the badge count of active transfers, visible pending incoming offers, and staged outbound items.
   */
  int get activeOrPendingBadgeCount {
    final activeCount = visibleItems.where((item) => item.state.isActive).length;
    return activeCount + visiblePendingOffers.length + _stagedItems.length;
  }

  /**
   * Returns true while the sequential transfer worker is processing an item.
   */
  bool get isTransferring => _isProcessingQueue;

  /**
   * Resolves when the sequential transfer worker finishes all currently queued work.
   */
  Future<void> get idle {
    if (!_isProcessingQueue) {
      return Future<void>.value();
    }
    return (_idleCompleter ??= Completer<void>()).future;
  }

  /**
   * Returns true once if Android Share Sheet delivered items before the UI attached, clearing the flag.
   */
  bool consumePendingShareFocus() {
    if (!_hasPendingShareFocus) {
      return false;
    }
    _hasPendingShareFocus = false;
    return true;
  }

  /**
   * Initializes Share Sheet handlers, cleans stale staging files, and consumes cold-start shared items.
   */
  Future<void> initialize() async {
    if (_initialized || _disposed) {
      return;
    }
    _initialized = true;
    _bridge.setOnSharedItemsHandler(_handleSharedItems);

    try {
      await _bridge.cleanupOldTransfers();
    } catch (error) {
      developer.log(
        'Failed to cleanup old transfer temp files: $error',
        name: 'phoneTyping.transfer',
      );
    }

    try {
      final coldShared = await _bridge.consumeSharedItems();
      if (coldShared.isNotEmpty && !_disposed) {
        _handleSharedItems(coldShared);
      }
    } catch (error) {
      developer.log(
        'Failed to consume cold-start shared items: $error',
        name: 'phoneTyping.transfer',
      );
    }
  }

  void _handleSharedItems(List<PickedMediaItem> sharedItems) {
    if (sharedItems.isEmpty || _disposed) {
      return;
    }
    stagePickedItems(sharedItems);
    if (onSharedItemsArrived != null) {
      onSharedItemsArrived!.call();
    } else {
      _hasPendingShareFocus = true;
    }
  }

  /**
   * Enables or disables receiving files from the paired PC, persisting and syncing policy live.
   */
  Future<void> setAllowReceiveFromPc(bool enabled) async {
    if (_allowReceiveFromPc == enabled) {
      return;
    }
    _allowReceiveFromPc = enabled;
    await _storageService.saveAllowReceiveFromPc(enabled);
    await _connectionManager.setAllowReceiveFromPc(enabled);

    if (!enabled) {
      await _revokeIncomingTransfers(reason: 'pc_to_phone_disabled');
    }
    _notifySafe();
  }

  /**
   * Enables or disables confirmation prompts before downloading incoming PC files.
   */
  Future<void> setConfirmBeforeReceiveFromPc(bool enabled) async {
    if (_confirmBeforeReceiveFromPc == enabled) {
      return;
    }
    _confirmBeforeReceiveFromPc = enabled;
    await _storageService.saveConfirmBeforeReceiveFromPc(enabled);
    _notifySafe();
  }

  /**
   * Adds picked media/file items to the outbound staging list, deduplicating by URI without starting upload.
   * Returns the number of newly added items.
   */
  int stagePickedItems(List<PickedMediaItem> items) {
    if (_disposed || items.isEmpty) {
      return 0;
    }
    final existingUris = _stagedItems.map((item) => item.uri).toSet();
    var added = 0;
    for (final item in items) {
      if (item.uri.isEmpty || !existingUris.add(item.uri)) {
        continue;
      }
      _stagedItems.add(item);
      added++;
    }
    if (added > 0) {
      _notifySafe();
    }
    return added;
  }

  /**
   * Removes a single staged outbound item identified by its content URI.
   */
  void removeStagedItem(String uri) {
    if (_disposed || _stagedItems.isEmpty) {
      return;
    }
    final before = _stagedItems.length;
    _stagedItems.removeWhere((item) => item.uri == uri);
    _previewCache.remove(uri);
    if (_stagedItems.length != before) {
      _notifySafe();
    }
  }

  /**
   * Clears all staged outbound items without affecting active or completed queue entries.
   */
  void clearStagedItems() {
    if (_disposed || _stagedItems.isEmpty) {
      return;
    }
    _stagedItems.clear();
    _previewCache.clear();
    _notifySafe();
  }

  /**
   * Returns an already-cached preview for [uri] synchronously if available.
   */
  MediaPreviewData? peekStagedItemPreview(String uri) {
    final cached = _previewCache.remove(uri);
    if (cached == null) {
      return null;
    }
    _previewCache[uri] = cached;
    return cached;
  }

  /**
   * Loads and caches a lightweight thumbnail/duration preview for a staged photo or video item.
   * Non-media files return null immediately without calling into native code.
   * Failed or empty results are not negative-cached so subsequent long-press attempts can retry.
   */
  Future<MediaPreviewData?> loadStagedItemPreview(
    PickedMediaItem item, {
    int maxSizePx = 720,
  }) {
    if (_disposed ||
        item.uri.isEmpty ||
        item.kind == TransferMediaKind.file) {
      return Future<MediaPreviewData?>.value(null);
    }
    final cached = _previewCache.remove(item.uri);
    if (cached != null) {
      _previewCache[item.uri] = cached;
      return Future<MediaPreviewData?>.value(cached);
    }
    final existingCompleter = _inFlightPreviews[item.uri];
    if (existingCompleter != null) {
      return existingCompleter.future;
    }
    final completer = Completer<MediaPreviewData?>();
    _inFlightPreviews[item.uri] = completer;
    unawaited(_fetchAndResolvePreview(item, maxSizePx, completer));
    return completer.future;
  }

  Future<void> _fetchAndResolvePreview(
    PickedMediaItem item,
    int maxSizePx,
    Completer<MediaPreviewData?> completer,
  ) async {
    try {
      final loaded = await _bridge.loadMediaPreview(
        uri: item.uri,
        kind: item.kind,
        maxSizePx: maxSizePx,
      );
      if (_disposed) {
        if (!completer.isCompleted) {
          completer.complete(null);
        }
        return;
      }
      final hasUsableData =
          loaded != null &&
          (loaded.hasThumbnail ||
              (loaded.durationMs != null && loaded.durationMs! > 0));
      if (hasUsableData &&
          _stagedItems.any((staged) => staged.uri == item.uri)) {
        _previewCache.remove(item.uri);
        _previewCache[item.uri] = loaded;
        while (_previewCache.length > _maxPreviewCacheEntries) {
          _previewCache.remove(_previewCache.keys.first);
        }
      }
      if (!completer.isCompleted) {
        completer.complete(loaded);
      }
    } catch (error) {
      developer.log(
        'Failed to load staged media preview: $error',
        name: 'phoneTyping.transfer',
      );
      if (!completer.isCompleted) {
        completer.complete(null);
      }
    } finally {
      if (identical(_inFlightPreviews[item.uri], completer)) {
        _inFlightPreviews.remove(item.uri);
      }
    }
  }

  /**
   * Launches the system photo/video picker and stages selected items without starting upload immediately.
   */
  Future<StagePickResult> pickMediaToStage() async {
    final picked = await _bridge.pickMedia();
    final addedCount = (picked.isNotEmpty && !_disposed)
        ? stagePickedItems(picked)
        : 0;
    return StagePickResult(
      picked: List<PickedMediaItem>.unmodifiable(picked),
      addedCount: addedCount,
    );
  }

  /**
   * Launches the system document picker and stages selected files without starting upload immediately.
   */
  Future<StagePickResult> pickFilesToStage() async {
    final picked = await _bridge.pickFiles();
    final addedCount = (picked.isNotEmpty && !_disposed)
        ? stagePickedItems(picked)
        : 0;
    return StagePickResult(
      picked: List<PickedMediaItem>.unmodifiable(picked),
      addedCount: addedCount,
    );
  }

  /**
   * Commits all staged outbound items into the upload queue when connected to the paired PC.
   * Preserves staged items and returns 0 if the list is empty or the PC is disconnected.
   */
  Future<int> commitStagedItems() async {
    if (_disposed || _stagedItems.isEmpty) {
      return 0;
    }
    final snapshot = _connectionManager.snapshot;
    final host = snapshot.activeHost;
    if (!snapshot.isConnected ||
        snapshot.pairedPc == null ||
        host == null ||
        host.isEmpty) {
      return 0;
    }
    final toSend = List<PickedMediaItem>.from(_stagedItems);
    _stagedItems.clear();
    _previewCache.clear();
    await enqueuePickedItems(toSend);
    return toSend.length;
  }

  /**
   * Launches the system photo/video picker and enqueues any selected items for upload to PC.
   */
  Future<List<PickedMediaItem>> pickAndEnqueueMedia() async {
    final picked = await _bridge.pickMedia();
    if (picked.isNotEmpty) {
      await enqueuePickedItems(picked);
    }
    return picked;
  }

  /**
   * Launches the system document picker and enqueues any selected files for upload to PC.
   */
  Future<List<PickedMediaItem>> pickAndEnqueueFiles() async {
    final picked = await _bridge.pickFiles();
    if (picked.isNotEmpty) {
      await enqueuePickedItems(picked);
    }
    return picked;
  }

  /**
   * Enqueues picked local media/files for sequential Phone-to-PC chunked upload.
   */
  Future<void> enqueuePickedItems(List<PickedMediaItem> picked) async {
    if (_disposed || picked.isEmpty) {
      return;
    }
    for (final media in picked) {
      final id = _nextLocalItemId();
      final resumeId = _buildResumeId(media);
      _items.insert(
        0,
        TransferQueueItem(
          id: id,
          direction: TransferDirection.phoneToPc,
          name: media.name,
          size: media.size,
          mime: media.mime,
          kind: media.kind,
          uri: media.uri,
          resumeId: resumeId,
          state: TransferItemState.queued,
        ),
      );
    }
    _notifySafe();
    _triggerPump();
  }

  /**
   * Accepts a pending incoming PC-to-Phone offer and starts sequential verified downloads.
   */
  Future<void> acceptIncomingOffer(String batchId) async {
    final index = _pendingIncomingOffers.indexWhere(
      (offer) => offer.batchId == batchId,
    );
    if (index < 0) {
      return;
    }
    final offer = _pendingIncomingOffers.removeAt(index);

    if (!isBidirectionalEnabled) {
      await _connectionManager.sendTransferDecision(
        batchId: offer.batchId,
        decision: 'reject',
        reason: 'pc_to_phone_disabled',
      );
      _notifySafe();
      return;
    }

    await _connectionManager.sendTransferDecision(
      batchId: offer.batchId,
      decision: 'accept',
    );
    _enqueueOfferDownloads(offer);
    _notifySafe();
    _triggerPump();
  }

  /**
   * Rejects a pending incoming PC-to-Phone offer and notifies the PC agent.
   */
  Future<void> rejectIncomingOffer(
    String batchId, {
    String reason = 'user_rejected',
  }) async {
    final index = _pendingIncomingOffers.indexWhere(
      (offer) => offer.batchId == batchId,
    );
    if (index < 0) {
      return;
    }
    final offer = _pendingIncomingOffers.removeAt(index);
    await _connectionManager.sendTransferDecision(
      batchId: offer.batchId,
      decision: 'reject',
      reason: reason,
    );
    _notifySafe();
  }

  /**
   * Cancels a queued or active transfer item and notifies the remote PC agent when applicable.
   */
  Future<void> cancelItem(String itemId) async {
    final index = _items.indexWhere((item) => item.id == itemId);
    if (index < 0) {
      return;
    }
    final item = _items[index];
    if (!item.state.isActive) {
      return;
    }

    _cancelledItemIds.add(itemId);
    if (item.state == TransferItemState.transferring ||
        item.state == TransferItemState.verifying) {
      _activeHttpClient?.close(force: true);
    }

    _items[index] = item.copyWith(
      state: TransferItemState.cancelled,
      speedBytesPerSec: 0.0,
      errorCode: 'CANCELLED',
      errorDetail: 'Cancelled by user',
    );
    _notifySafe();

    if (item.direction == TransferDirection.phoneToPc &&
        item.transferId != null &&
        item.transferId!.isNotEmpty) {
      unawaited(_sendRemoteUploadCancel(item));
    }
    if (item.transferId != null && item.transferId!.isNotEmpty) {
      unawaited(
        _connectionManager.sendTransferStatus(
          transferId: item.transferId!,
          direction: item.direction,
          name: item.name,
          state: TransferItemState.cancelled,
          bytesDone: item.bytesDone,
          totalBytes: item.size,
          errorCode: 'CANCELLED',
        ),
      );
    }
  }

  /**
   * Re-queues a failed or cancelled transfer item so it resumes or restarts cleanly.
   */
  Future<void> retryItem(String itemId) async {
    final index = _items.indexWhere((item) => item.id == itemId);
    if (index < 0) {
      return;
    }
    final item = _items[index];
    if (item.state != TransferItemState.failed &&
        item.state != TransferItemState.cancelled) {
      return;
    }
    if (item.direction == TransferDirection.pcToPhone && !isBidirectionalEnabled) {
      return;
    }

    _cancelledItemIds.remove(itemId);
    _items[index] = item.copyWith(
      state: TransferItemState.queued,
      speedBytesPerSec: 0.0,
      clearError: true,
    );
    _notifySafe();
    _triggerPump();
  }

  /**
   * Removes finished, failed, and cancelled items from the visible queue.
   */
  void clearCompleted() {
    _items.removeWhere((item) => !item.state.isActive);
    _notifySafe();
  }

  void _onConnectionStateChanged() {
    if (_disposed) {
      return;
    }
    if (!isBidirectionalEnabled) {
      unawaited(_revokeIncomingTransfers(reason: 'pc_to_phone_disabled'));
    }
    _notifySafe();
  }

  Future<void> _revokeIncomingTransfers({required String reason}) async {
    var mutated = false;
    if (_pendingIncomingOffers.isNotEmpty) {
      final pendingCopy = List<TransferOffer>.from(_pendingIncomingOffers);
      _pendingIncomingOffers.clear();
      mutated = true;
      for (final offer in pendingCopy) {
        await _connectionManager.sendTransferDecision(
          batchId: offer.batchId,
          decision: 'reject',
          reason: reason,
        );
      }
    }
    for (var i = 0; i < _items.length; i++) {
      final item = _items[i];
      if (item.direction == TransferDirection.pcToPhone && item.state.isActive) {
        final isRunningHttp =
            item.state == TransferItemState.transferring ||
            item.state == TransferItemState.verifying;
        _cancelledItemIds.add(item.id);
        if (isRunningHttp) {
          _activeHttpClient?.close(force: true);
        }
        _items[i] = item.copyWith(
          state: TransferItemState.cancelled,
          speedBytesPerSec: 0.0,
          errorCode: reason,
          errorDetail: 'PC-to-Phone transfer disabled',
        );
        mutated = true;
        if (item.transferId != null && item.transferId!.isNotEmpty) {
          unawaited(
            _connectionManager.sendTransferStatus(
              transferId: item.transferId!,
              direction: item.direction,
              name: item.name,
              state: TransferItemState.cancelled,
              bytesDone: item.bytesDone,
              totalBytes: item.size,
              errorCode: reason,
            ),
          );
        }
      }
    }
    if (mutated) {
      _notifySafe();
    }
  }

  void _handleIncomingOffer(TransferOffer offer) {
    if (_disposed) {
      return;
    }

    // Defense-in-Depth: unconditionally reject PC-to-Phone offers unless BOTH sides enabled bidirectional transfer.
    if (!isBidirectionalEnabled) {
      developer.log(
        'Auto-rejected incoming transfer_offer ${offer.batchId}: pc_to_phone_disabled',
        name: 'phoneTyping.transfer',
      );
      unawaited(
        _connectionManager.sendTransferDecision(
          batchId: offer.batchId,
          decision: 'reject',
          reason: 'pc_to_phone_disabled',
        ),
      );
      return;
    }

    if (_confirmBeforeReceiveFromPc) {
      final alreadyPending = _pendingIncomingOffers.any(
        (existing) => existing.batchId == offer.batchId,
      );
      if (!alreadyPending) {
        _pendingIncomingOffers.insert(0, offer);
        _notifySafe();
      }
      return;
    }

    // Auto-accept when user explicitly turned off confirmation prompts.
    unawaited(
      _connectionManager.sendTransferDecision(
        batchId: offer.batchId,
        decision: 'accept',
      ),
    );
    _enqueueOfferDownloads(offer);
    _notifySafe();
    _triggerPump();
  }

  void _enqueueOfferDownloads(TransferOffer offer) {
    for (final offerItem in offer.items) {
      final localId = _nextLocalItemId();
      _items.insert(
        0,
        TransferQueueItem(
          id: localId,
          transferId: offerItem.transferId,
          batchId: offer.batchId,
          ticket: offer.ticket,
          direction: TransferDirection.pcToPhone,
          name: offerItem.name,
          size: offerItem.size,
          mime: offerItem.mime,
          kind: offerItem.kind,
          expectedSha256: offerItem.sha256,
          state: TransferItemState.queued,
        ),
      );
    }
  }

  void _handleIncomingStatus(TransferStatusUpdate update) {
    if (_disposed) {
      return;
    }
    final index = _items.indexWhere(
      (item) => item.transferId == update.transferId,
    );
    if (index < 0) {
      return;
    }
    final existing = _items[index];
    if (update.state == TransferItemState.cancelled && existing.state.isActive) {
      final isRunningHttp =
          existing.state == TransferItemState.transferring ||
          existing.state == TransferItemState.verifying;
      _cancelledItemIds.add(existing.id);
      if (isRunningHttp) {
        _activeHttpClient?.close(force: true);
      }
      _items[index] = existing.copyWith(
        state: TransferItemState.cancelled,
        speedBytesPerSec: 0.0,
        errorCode: update.errorCode ?? 'REMOTE_CANCELLED',
        errorDetail: 'Cancelled by PC agent',
      );
      _notifySafe();
    }
  }

  void _triggerPump() {
    if (_isProcessingQueue || _disposed) {
      return;
    }
    unawaited(_pumpQueue());
  }

  Future<void> _pumpQueue() async {
    if (_isProcessingQueue || _disposed) {
      return;
    }
    _isProcessingQueue = true;
    _idleCompleter ??= Completer<void>();

    try {
      while (!_disposed) {
        final nextIndex = _items.lastIndexWhere(
          (item) => item.state == TransferItemState.queued,
        );
        if (nextIndex < 0) {
          break;
        }
        final item = _items[nextIndex];
        if (_cancelledItemIds.contains(item.id)) {
          _updateItemById(
            item.id,
            (curr) => curr.copyWith(
              state: TransferItemState.cancelled,
              speedBytesPerSec: 0.0,
            ),
          );
          continue;
        }

        if (item.direction == TransferDirection.phoneToPc) {
          await _processOutboundUpload(item);
        } else {
          await _processInboundDownload(item);
        }
      }
    } finally {
      _isProcessingQueue = false;
      _activeHttpClient = null;
      await _backgroundMonitor?.clearTransferProgress(
        _connectionManager.snapshot,
      );
      final completer = _idleCompleter;
      _idleCompleter = null;
      if (completer != null && !completer.isCompleted) {
        completer.complete();
      }
      _notifySafe();
    }
  }

  Future<void> _processOutboundUpload(TransferQueueItem initialItem) async {
    final snapshot = _connectionManager.snapshot;
    final pc = snapshot.pairedPc;
    final host = snapshot.activeHost;
    if (!snapshot.isConnected || pc == null || host == null || host.isEmpty) {
      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.failed,
          speedBytesPerSec: 0.0,
          errorCode: 'NOT_CONNECTED',
          errorDetail: 'PC is not currently connected',
        ),
      );
      return;
    }

    final maxBytes =
        _connectionManager.pcTransferPolicy?.maxFileBytes ??
        kTransferMaxFileBytes;
    if (initialItem.size > maxBytes) {
      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.failed,
          speedBytesPerSec: 0.0,
          errorCode: 'FILE_TOO_LARGE',
          errorDetail: 'File size exceeds PC transfer limit ($maxBytes bytes)',
        ),
      );
      return;
    }

    final uri = initialItem.uri;
    if (uri == null || uri.isEmpty) {
      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.failed,
          errorCode: 'MISSING_URI',
          errorDetail: 'Media URI is missing',
        ),
      );
      return;
    }

    final client = _httpClientFactory(
      expectedCertSha256: pc.certSha256,
      timeout: kTransferControlTimeout,
    );
    _activeHttpClient = client;

    String? activeTransferId;
    String? activeTicket;

    try {
      _throwIfCancelled(initialItem.id);
      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.transferring,
          clearError: true,
        ),
      );

      // 1. POST /api/v1/transfer/upload/init
      final initUri = Uri(
        scheme: 'https',
        host: host,
        port: pc.port,
        path: '/api/v1/transfer/upload/init',
      );
      final effectiveResumeId =
          (initialItem.transferId != null && initialItem.transferId!.isNotEmpty)
          ? initialItem.transferId
          : initialItem.resumeId;
      final initBody = jsonEncode(<String, dynamic>{
        'name': initialItem.name,
        'size': initialItem.size,
        'mime': initialItem.mime,
        'kind': initialItem.kind.wireValue,
        if (effectiveResumeId != null && effectiveResumeId.isNotEmpty)
          'resume_id': effectiveResumeId,
      });

      final initResp = await _sendJsonRequest(
        client: client,
        method: 'POST',
        uri: initUri,
        headers: <String, String>{
          'X-Client-ID': _connectionManager.clientId,
          'Authorization': 'Bearer ${pc.token}',
          'Content-Type': 'application/json',
        },
        body: initBody,
      );

      final transferId = (initResp['transfer_id'] as String? ?? '').trim();
      final ticket = (initResp['ticket'] as String? ?? '').trim();
      if (transferId.isEmpty || ticket.isEmpty) {
        throw const _TransferFailedException(
          'INVALID_INIT_RESPONSE',
          'Upload init response missing transfer_id or ticket',
        );
      }
      activeTransferId = transferId;
      activeTicket = ticket;

      final rawAccepted = initResp['accepted_offset'];
      final acceptedOffset = (rawAccepted is int && rawAccepted > 0)
          ? (rawAccepted > initialItem.size ? initialItem.size : rawAccepted)
          : 0;
      final rawChunkSize = initResp['chunk_size_bytes'];
      final chunkSize = (rawChunkSize is int && rawChunkSize > 0)
          ? rawChunkSize.clamp(kTransferMinChunkBytes, kTransferMaxChunkBytes)
          : (_connectionManager.pcTransferPolicy?.chunkSizeBytes ??
                    kTransferChunkSizeBytes)
                .clamp(kTransferMinChunkBytes, kTransferMaxChunkBytes);

      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          transferId: transferId,
          ticket: ticket,
          bytesDone: acceptedOffset,
        ),
      );

      // 2. Prepare streaming SHA-256 accumulator across full file (including any resumed prefix).
      final digestSink = _SingleDigestSink();
      final hashSink = sha256.startChunkedConversion(digestSink);

      if (acceptedOffset > 0) {
        var prefixOffset = 0;
        while (prefixOffset < acceptedOffset) {
          _throwIfCancelled(initialItem.id);
          final toRead = (acceptedOffset - prefixOffset < chunkSize)
              ? acceptedOffset - prefixOffset
              : chunkSize;
          final slice = await _bridge.readUriChunk(
            uri: uri,
            offset: prefixOffset,
            length: toRead,
          );
          if (slice.isEmpty) {
            throw const _TransferFailedException(
              'READ_EOF',
              'Unexpected EOF while hashing resumed upload prefix',
            );
          }
          hashSink.add(slice);
          prefixOffset += slice.length;
        }
      }

      // 3. Stream remaining chunks via PUT /api/v1/transfer/upload/{id}/chunk?offset=N
      var offset = acceptedOffset;
      var totalUploadedThisRun = 0;
      final startedAt = _now();

      while (offset < initialItem.size) {
        _throwIfCancelled(initialItem.id);
        final remaining = initialItem.size - offset;
        final toRead = remaining < chunkSize ? remaining : chunkSize;
        final chunk = await _bridge.readUriChunk(
          uri: uri,
          offset: offset,
          length: toRead,
        );
        if (chunk.isEmpty) {
          throw const _TransferFailedException(
            'READ_EOF',
            'Unexpected EOF while reading upload chunk',
          );
        }

        _throwIfCancelled(initialItem.id);
        hashSink.add(chunk);

        final chunkUri = Uri(
          scheme: 'https',
          host: host,
          port: pc.port,
          path: '/api/v1/transfer/upload/$transferId/chunk',
          queryParameters: <String, String>{'offset': '$offset'},
        );

        await _sendBinaryPut(
          client: client,
          uri: chunkUri,
          headers: <String, String>{
            'X-Client-ID': _connectionManager.clientId,
            'Authorization': 'Bearer $ticket',
            'Content-Type': 'application/octet-stream',
            'Content-Length': '${chunk.length}',
          },
          bytes: chunk,
        );

        offset += chunk.length;
        totalUploadedThisRun += chunk.length;
        final elapsedMs = _now().difference(startedAt).inMilliseconds;
        final speed = elapsedMs > 0
            ? (totalUploadedThisRun * 1000.0) / elapsedMs
            : totalUploadedThisRun.toDouble();

        _updateItemById(
          initialItem.id,
          (curr) => curr.copyWith(
            bytesDone: offset,
            speedBytesPerSec: speed,
          ),
        );
        await _backgroundMonitor?.updateTransferProgress(
          fileName: initialItem.name,
          bytesDone: offset,
          totalBytes: initialItem.size,
          direction: TransferDirection.phoneToPc,
        );
      }

      _throwIfCancelled(initialItem.id);
      hashSink.close();
      final computedHex = digestSink.digest.toString().toLowerCase();

      // 4. POST /api/v1/transfer/upload/{id}/complete
      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.verifying,
          bytesDone: initialItem.size,
          computedSha256: computedHex,
        ),
      );

      final completeUri = Uri(
        scheme: 'https',
        host: host,
        port: pc.port,
        path: '/api/v1/transfer/upload/$transferId/complete',
      );
      await _sendJsonRequest(
        client: client,
        method: 'POST',
        uri: completeUri,
        headers: <String, String>{
          'X-Client-ID': _connectionManager.clientId,
          'Authorization': 'Bearer $ticket',
          'Content-Type': 'application/json',
        },
        body: jsonEncode(<String, dynamic>{'sha256': computedHex}),
      );

      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.completed,
          bytesDone: initialItem.size,
          computedSha256: computedHex,
          speedBytesPerSec: 0.0,
          clearError: true,
        ),
      );
    } on _TransferCancelledException {
      if (activeTransferId != null) {
        final current = _findItem(initialItem.id);
        if (current != null) {
          unawaited(
            _sendRemoteUploadCancel(
              current.copyWith(
                transferId: activeTransferId,
                ticket: activeTicket,
              ),
            ),
          );
        }
      }
      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.cancelled,
          speedBytesPerSec: 0.0,
          errorCode: 'CANCELLED',
          errorDetail: 'Upload cancelled',
        ),
      );
    } on _TransferFailedException catch (ex) {
      if (_cancelledItemIds.contains(initialItem.id)) {
        _updateItemById(
          initialItem.id,
          (curr) => curr.copyWith(
            state: TransferItemState.cancelled,
            speedBytesPerSec: 0.0,
            errorCode: 'CANCELLED',
            errorDetail: 'Upload cancelled',
          ),
        );
      } else {
        developer.log(
          'Upload failed for ${initialItem.name}: ${ex.code} ${ex.detail}',
          name: 'phoneTyping.transfer',
        );
        _updateItemById(
          initialItem.id,
          (curr) => curr.copyWith(
            state: TransferItemState.failed,
            speedBytesPerSec: 0.0,
            errorCode: ex.code,
            errorDetail: ex.detail,
          ),
        );
      }
    } catch (error) {
      if (_cancelledItemIds.contains(initialItem.id)) {
        _updateItemById(
          initialItem.id,
          (curr) => curr.copyWith(
            state: TransferItemState.cancelled,
            speedBytesPerSec: 0.0,
            errorCode: 'CANCELLED',
            errorDetail: 'Upload cancelled',
          ),
        );
      } else {
        developer.log(
          'Upload error for ${initialItem.name}: $error',
          name: 'phoneTyping.transfer',
        );
        _updateItemById(
          initialItem.id,
          (curr) => curr.copyWith(
            state: TransferItemState.failed,
            speedBytesPerSec: 0.0,
            errorCode: 'UPLOAD_ERROR',
            errorDetail: error.toString(),
          ),
        );
      }
    } finally {
      if (identical(_activeHttpClient, client)) {
        _activeHttpClient = null;
      }
      client.close(force: true);
    }
  }

  Future<void> _processInboundDownload(TransferQueueItem initialItem) async {
    if (!isBidirectionalEnabled) {
      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.cancelled,
          errorCode: 'pc_to_phone_disabled',
          errorDetail: 'Receiving files from PC is disabled',
        ),
      );
      return;
    }

    final snapshot = _connectionManager.snapshot;
    final pc = snapshot.pairedPc;
    final host = snapshot.activeHost;
    final transferId = initialItem.transferId ?? '';
    final ticket = initialItem.ticket ?? '';
    final expectedSha = initialItem.expectedSha256 ?? '';

    if (!snapshot.isConnected || pc == null || host == null || host.isEmpty) {
      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.failed,
          errorCode: 'NOT_CONNECTED',
          errorDetail: 'PC is not currently connected',
        ),
      );
      return;
    }

    if (transferId.isEmpty || ticket.isEmpty || !isValidSha256Hex(normalizeFingerprint(expectedSha))) {
      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.failed,
          errorCode: 'INVALID_OFFER',
          errorDetail: 'Missing download transfer_id, ticket, or valid sha256',
        ),
      );
      return;
    }

    final maxBytes =
        _connectionManager.pcTransferPolicy?.maxFileBytes ??
        kTransferMaxFileBytes;
    if (initialItem.size > maxBytes) {
      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.failed,
          errorCode: 'FILE_TOO_LARGE',
          errorDetail: 'Incoming file exceeds max transfer limit ($maxBytes bytes)',
        ),
      );
      return;
    }

    final client = _httpClientFactory(
      expectedCertSha256: pc.certSha256,
      timeout: kTransferDataTimeout,
    );
    _activeHttpClient = client;

    File? partFile;
    IOSink? fileSink;

    try {
      _throwIfCancelled(initialItem.id);
      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.transferring,
          clearError: true,
        ),
      );
      unawaited(
        _connectionManager.sendTransferStatus(
          transferId: transferId,
          direction: TransferDirection.pcToPhone,
          name: initialItem.name,
          state: TransferItemState.transferring,
          bytesDone: 0,
          totalBytes: initialItem.size,
        ),
      );

      final cacheDirPath = await _bridge.getTransferCacheDir();
      final safeToken = _sanitizeIdForTempFile(transferId);
      partFile = File('$cacheDirPath${Platform.pathSeparator}dl_$safeToken.part');

      var existingBytes = 0;
      if (await partFile.exists()) {
        final len = await partFile.length();
        if (initialItem.size > 0 && len > initialItem.size) {
          await _safeDeleteFile(partFile);
          existingBytes = 0;
        } else if (len > 0) {
          existingBytes = len;
        }
      }

      if (initialItem.size == 0 || existingBytes < initialItem.size) {
        final downloadUri = Uri(
          scheme: 'https',
          host: host,
          port: pc.port,
          path: '/api/v1/transfer/download/$transferId',
        );
        final request = await client
            .getUrl(downloadUri)
            .timeout(kTransferControlTimeout);
        request.followRedirects = false;
        request.headers.set('X-Client-ID', _connectionManager.clientId);
        request.headers.set('Authorization', 'Bearer $ticket');
        if (existingBytes > 0) {
          request.headers.set('Range', 'bytes=$existingBytes-');
        }

        final response = await request.close().timeout(kTransferDataTimeout);
        if (response.statusCode != HttpStatus.ok &&
            response.statusCode != HttpStatus.partialContent) {
          final body = await _readBoundedResponseText(response);
          throw _TransferFailedException(
            'HTTP_${response.statusCode}',
            body.isEmpty
                ? 'Download rejected with status ${response.statusCode}'
                : body,
          );
        }

        if (response.statusCode == HttpStatus.partialContent) {
          final contentRange =
              (response.headers.value('content-range') ?? '').trim().toLowerCase();
          if (existingBytes <= 0 ||
              !contentRange.startsWith('bytes $existingBytes-')) {
            await response.drain<void>();
            await _safeDeleteFile(partFile);
            throw const _TransferFailedException(
              'INVALID_CONTENT_RANGE',
              'Server returned 206 Partial Content with missing or mismatched Content-Range header',
            );
          }
        }

        final appendMode =
            response.statusCode == HttpStatus.partialContent && existingBytes > 0;
        var bytesWritten = appendMode ? existingBytes : 0;
        fileSink = partFile.openWrite(
          mode: appendMode ? FileMode.append : FileMode.write,
        );

        var downloadedThisRun = 0;
        final startedAt = _now();
        var lastStatusEmitAt = startedAt;

        await for (final chunk in response.timeout(kTransferDataTimeout)) {
          _throwIfCancelled(initialItem.id);
          if (!isBidirectionalEnabled) {
            throw const _TransferCancelledException();
          }
          bytesWritten += chunk.length;
          if (bytesWritten > maxBytes) {
            throw const _TransferFailedException(
              'FILE_TOO_LARGE',
              'Downloaded stream exceeded maximum permitted file size',
            );
          }
          fileSink.add(chunk);
          downloadedThisRun += chunk.length;

          final now = _now();
          final elapsedMs = now.difference(startedAt).inMilliseconds;
          final speed = elapsedMs > 0
              ? (downloadedThisRun * 1000.0) / elapsedMs
              : downloadedThisRun.toDouble();

          _updateItemById(
            initialItem.id,
            (curr) => curr.copyWith(
              bytesDone: bytesWritten,
              speedBytesPerSec: speed,
            ),
          );
          await _backgroundMonitor?.updateTransferProgress(
            fileName: initialItem.name,
            bytesDone: bytesWritten,
            totalBytes: initialItem.size,
            direction: TransferDirection.pcToPhone,
          );
          if (now.difference(lastStatusEmitAt).inMilliseconds >=
              kTransferStatusEmitIntervalMs) {
            lastStatusEmitAt = now;
            unawaited(
              _connectionManager.sendTransferStatus(
                transferId: transferId,
                direction: TransferDirection.pcToPhone,
                name: initialItem.name,
                state: TransferItemState.transferring,
                bytesDone: bytesWritten,
                totalBytes: initialItem.size,
              ),
            );
          }
        }

        await fileSink.flush();
        await fileSink.close();
        fileSink = null;
      }

      _throwIfCancelled(initialItem.id);
      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.verifying,
          speedBytesPerSec: 0.0,
        ),
      );

      // Compute full-file SHA-256 by streaming from disk to keep memory bounded.
      final digestSink = _SingleDigestSink();
      final hashSink = sha256.startChunkedConversion(digestSink);
      var verifiedBytes = 0;
      await for (final block in partFile.openRead()) {
        _throwIfCancelled(initialItem.id);
        hashSink.add(block);
        verifiedBytes += block.length;
      }
      hashSink.close();
      final computedHex = digestSink.digest.toString().toLowerCase();

      if (!constantTimeEquals(
        normalizeFingerprint(computedHex),
        normalizeFingerprint(expectedSha),
      )) {
        await _safeDeleteFile(partFile);
        throw const _TransferFailedException(
          'SHA256_MISMATCH',
          'Downloaded file SHA-256 does not match offered checksum',
        );
      }

      if (initialItem.size > 0 && verifiedBytes != initialItem.size) {
        await _safeDeleteFile(partFile);
        throw _TransferFailedException(
          'SIZE_MISMATCH',
          'Downloaded size ($verifiedBytes) does not match expected size (${initialItem.size})',
        );
      }

      // Commit verified file to Android MediaStore (native bridge deletes .part upon success).
      final savedLocation = await _bridge.saveDownloadedFile(
        sourcePath: partFile.path,
        fileName: initialItem.name,
        mime: initialItem.mime,
        kind: initialItem.kind,
      );

      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.completed,
          bytesDone: verifiedBytes,
          computedSha256: computedHex,
          savedPath: savedLocation,
          speedBytesPerSec: 0.0,
          clearError: true,
        ),
      );
      unawaited(
        _connectionManager.sendTransferStatus(
          transferId: transferId,
          direction: TransferDirection.pcToPhone,
          name: initialItem.name,
          state: TransferItemState.completed,
          bytesDone: verifiedBytes,
          totalBytes: initialItem.size,
        ),
      );
    } on _TransferCancelledException {
      await _safeCloseSink(fileSink);
      await _safeDeleteFile(partFile);
      _updateItemById(
        initialItem.id,
        (curr) => curr.copyWith(
          state: TransferItemState.cancelled,
          speedBytesPerSec: 0.0,
          errorCode: 'CANCELLED',
          errorDetail: 'Download cancelled',
        ),
      );
      unawaited(
        _connectionManager.sendTransferStatus(
          transferId: transferId,
          direction: TransferDirection.pcToPhone,
          name: initialItem.name,
          state: TransferItemState.cancelled,
          bytesDone: 0,
          totalBytes: initialItem.size,
          errorCode: 'CANCELLED',
        ),
      );
    } on _TransferFailedException catch (ex) {
      await _safeCloseSink(fileSink);
      if (ex.code == 'SHA256_MISMATCH' || ex.code == 'SIZE_MISMATCH') {
        await _safeDeleteFile(partFile);
      }
      if (_cancelledItemIds.contains(initialItem.id)) {
        await _safeDeleteFile(partFile);
        _updateItemById(
          initialItem.id,
          (curr) => curr.copyWith(
            state: TransferItemState.cancelled,
            speedBytesPerSec: 0.0,
            errorCode: 'CANCELLED',
            errorDetail: 'Download cancelled',
          ),
        );
      } else {
        developer.log(
          'Download failed for ${initialItem.name}: ${ex.code} ${ex.detail}',
          name: 'phoneTyping.transfer',
        );
        _updateItemById(
          initialItem.id,
          (curr) => curr.copyWith(
            state: TransferItemState.failed,
            speedBytesPerSec: 0.0,
            errorCode: ex.code,
            errorDetail: ex.detail,
          ),
        );
        unawaited(
          _connectionManager.sendTransferStatus(
            transferId: transferId,
            direction: TransferDirection.pcToPhone,
            name: initialItem.name,
            state: TransferItemState.failed,
            bytesDone: _findItem(initialItem.id)?.bytesDone ?? 0,
            totalBytes: initialItem.size,
            errorCode: ex.code,
          ),
        );
      }
    } catch (error) {
      await _safeCloseSink(fileSink);
      if (_cancelledItemIds.contains(initialItem.id)) {
        await _safeDeleteFile(partFile);
        _updateItemById(
          initialItem.id,
          (curr) => curr.copyWith(
            state: TransferItemState.cancelled,
            speedBytesPerSec: 0.0,
            errorCode: 'CANCELLED',
            errorDetail: 'Download cancelled',
          ),
        );
      } else {
        developer.log(
          'Download error for ${initialItem.name}: $error',
          name: 'phoneTyping.transfer',
        );
        _updateItemById(
          initialItem.id,
          (curr) => curr.copyWith(
            state: TransferItemState.failed,
            speedBytesPerSec: 0.0,
            errorCode: 'DOWNLOAD_ERROR',
            errorDetail: error.toString(),
          ),
        );
        unawaited(
          _connectionManager.sendTransferStatus(
            transferId: transferId,
            direction: TransferDirection.pcToPhone,
            name: initialItem.name,
            state: TransferItemState.failed,
            bytesDone: _findItem(initialItem.id)?.bytesDone ?? 0,
            totalBytes: initialItem.size,
            errorCode: 'DOWNLOAD_ERROR',
          ),
        );
      }
    } finally {
      if (identical(_activeHttpClient, client)) {
        _activeHttpClient = null;
      }
      client.close(force: true);
    }
  }

  Future<Map<String, dynamic>> _sendJsonRequest({
    required HttpClient client,
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    final request = await client
        .openUrl(method, uri)
        .timeout(kTransferControlTimeout);
    request.followRedirects = false;
    headers.forEach((key, value) {
      request.headers.set(key, value);
    });
    if (body != null) {
      final encoded = utf8.encode(body);
      request.headers.set('Content-Length', '${encoded.length}');
      request.add(encoded);
    }
    final response = await request.close().timeout(kTransferControlTimeout);
    final rawText = await _readBoundedResponseText(response);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _TransferFailedException(
        'HTTP_${response.statusCode}',
        rawText.isEmpty
            ? 'Request failed with HTTP ${response.statusCode}'
            : rawText,
      );
    }
    if (rawText.trim().isEmpty) {
      return const <String, dynamic>{};
    }
    try {
      final decoded = jsonDecode(rawText);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      return const <String, dynamic>{};
    } catch (_) {
      throw const _TransferFailedException(
        'INVALID_JSON',
        'Server returned malformed JSON response',
      );
    }
  }

  Future<void> _sendBinaryPut({
    required HttpClient client,
    required Uri uri,
    required Map<String, String> headers,
    required Uint8List bytes,
  }) async {
    final request = await client
        .openUrl('PUT', uri)
        .timeout(kTransferDataTimeout);
    request.followRedirects = false;
    headers.forEach((key, value) {
      request.headers.set(key, value);
    });
    request.add(bytes);
    final response = await request.close().timeout(kTransferDataTimeout);
    final rawText = await _readBoundedResponseText(response);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _TransferFailedException(
        'HTTP_${response.statusCode}',
        rawText.isEmpty
            ? 'Chunk upload failed with HTTP ${response.statusCode}'
            : rawText,
      );
    }
  }

  Future<void> _sendRemoteUploadCancel(TransferQueueItem item) async {
    final snapshot = _connectionManager.snapshot;
    final pc = snapshot.pairedPc;
    final host = snapshot.activeHost;
    final transferId = item.transferId;
    if (!snapshot.isConnected ||
        pc == null ||
        host == null ||
        host.isEmpty ||
        transferId == null ||
        transferId.isEmpty) {
      return;
    }
    final authToken = (item.ticket != null && item.ticket!.isNotEmpty)
        ? item.ticket!
        : pc.token;
    final client = _httpClientFactory(
      expectedCertSha256: pc.certSha256,
      timeout: kTransferControlTimeout,
    );
    try {
      final cancelUri = Uri(
        scheme: 'https',
        host: host,
        port: pc.port,
        path: '/api/v1/transfer/upload/$transferId',
      );
      final req = await client
          .openUrl('DELETE', cancelUri)
          .timeout(kTransferControlTimeout);
      req.followRedirects = false;
      req.headers.set('X-Client-ID', _connectionManager.clientId);
      req.headers.set('Authorization', 'Bearer $authToken');
      final resp = await req.close().timeout(kTransferControlTimeout);
      await resp.drain<void>();
    } catch (error) {
      developer.log(
        'Remote upload cancel failed for $transferId: $error',
        name: 'phoneTyping.transfer',
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<String> _readBoundedResponseText(
    HttpClientResponse response, {
    int maxBytes = 64 * 1024,
  }) async {
    final bytes = <int>[];
    await for (final chunk in response) {
      if (bytes.length + chunk.length > maxBytes) {
        final allowed = maxBytes - bytes.length;
        if (allowed > 0) {
          bytes.addAll(chunk.sublist(0, allowed));
        }
        break;
      }
      bytes.addAll(chunk);
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<void> _safeCloseSink(IOSink? sink) async {
    if (sink == null) {
      return;
    }
    try {
      await sink.close();
    } catch (_) {
      // Ignore cleanup errors.
    }
  }

  Future<void> _safeDeleteFile(File? file) async {
    if (file == null) {
      return;
    }
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {
      // Ignore cleanup errors.
    }
  }

  void _throwIfCancelled(String itemId) {
    if (_disposed || _cancelledItemIds.contains(itemId)) {
      throw const _TransferCancelledException();
    }
  }

  String _sanitizeIdForTempFile(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    if (cleaned.isEmpty) {
      return 'transfer_${_now().millisecondsSinceEpoch}';
    }
    return cleaned.length > 64 ? cleaned.substring(0, 64) : cleaned;
  }

  String _buildResumeId(PickedMediaItem media) {
    final digest = sha256.convert(
      utf8.encode('${media.uri}|${media.name}|${media.size}'),
    );
    return digest.toString().substring(0, 24);
  }

  String _nextLocalItemId() {
    _itemSequence++;
    return 'tx-${_now().millisecondsSinceEpoch}-$_itemSequence';
  }

  TransferQueueItem? _findItem(String itemId) {
    for (final item in _items) {
      if (item.id == itemId) {
        return item;
      }
    }
    return null;
  }

  void _updateItemById(
    String itemId,
    TransferQueueItem Function(TransferQueueItem current) updater,
  ) {
    final index = _items.indexWhere((item) => item.id == itemId);
    if (index < 0) {
      return;
    }
    _items[index] = updater(_items[index]);
    _notifySafe();
  }

  void _notifySafe() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _bridge.setOnSharedItemsHandler(null);
    _connectionManager.removeListener(_onConnectionStateChanged);
    unawaited(_offerSub?.cancel() ?? Future<void>.value());
    unawaited(_statusSub?.cancel() ?? Future<void>.value());
    _activeHttpClient?.close(force: true);
    _activeHttpClient = null;
    _previewCache.clear();
    for (final pending in _inFlightPreviews.values) {
      if (!pending.isCompleted) {
        pending.complete(null);
      }
    }
    _inFlightPreviews.clear();
    super.dispose();
  }
}
