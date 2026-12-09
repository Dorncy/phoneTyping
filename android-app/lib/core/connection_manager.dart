import 'dart:async';
import 'dart:collection';
import 'dart:developer' as developer;

import 'package:flutter/foundation.dart';

import 'backoff.dart';
import 'discovery_service.dart';
import 'models.dart';
import 'security.dart';
import 'wss_client.dart';

/**
 * Internal outcome of a single host connection and authentication attempt.
 */
enum _HostConnectOutcome {
  connected,
  failed,
  authTerminalFailed,
  superseded,
}

/**
 * Immutable UI snapshot of the current connection manager state.
 */
class ConnectionSnapshot {
  /**
   * Creates a ConnectionSnapshot instance.
   */
  const ConnectionSnapshot({
    required this.status,
    required this.channelPreference,
    this.activeChannel,
    this.activeHost,
    this.rttMs,
    this.pairedPc,
    this.pendingCount = 0,
    this.lastErrorCode,
    this.lastErrorDetail,
  });

  final ConnectionStateStatus status;
  final ChannelPreference channelPreference;
  final ConnectionChannel? activeChannel;
  final String? activeHost;
  final int? rttMs;
  final PairedPc? pairedPc;
  final int pendingCount;
  final String? lastErrorCode;
  final String? lastErrorDetail;

  /**
   * Returns true when an authenticated WebSocket session is active.
   */
  bool get isConnected => status == ConnectionStateStatus.connected;
}

/**
 * Dual-channel (USB loopback primary + Wi-Fi WSS failover) connection state machine.
 */
class ConnectionManager extends ChangeNotifier {
  /**
   * Maximum number of unacknowledged outbound commands retained in memory.
   */
  static const int kMaxPendingQueueSize = 200;

  /**
   * Maximum delivery attempts before a stale unacknowledged message is evicted.
   */
  static const int kMaxDeliveryAttempts = 3;

  /**
   * Auth error codes returned by the PC agent that require user re-pairing rather than background retry.
   */
  static const Set<String> _terminalAuthErrorCodes = <String>{
    'invalid_token',
    'auth_required',
    'invalid_auth_payload',
    'AUTH_REJECTED',
  };

  /**
   * Creates a ConnectionManager with optional injectable collaborators for deterministic testing.
   */
  ConnectionManager({
    required this.clientId,
    this.clientName = 'Android Phone',
    PairedPc? initialPairedPc,
    ChannelPreference initialChannelPreference = ChannelPreference.auto,
    bool initialAllowReceiveFromPc = false,
    String? initialLastKnownPcReceiveDir,
    TransportConnector? connector,
    DiscoveryServiceBase? discoveryService,
    BackoffPolicy? backoffPolicy,
    DateTime Function()? now,
    this.idGenerator,
    this.heartbeatInterval = const Duration(milliseconds: kHeartbeatIntervalMs),
    this.heartbeatTimeout = const Duration(milliseconds: kHeartbeatTimeoutMs),
    this.authTimeout = const Duration(seconds: 5),
    this.connectTimeout = const Duration(seconds: 4),
    this.pendingRetryInterval = const Duration(seconds: 4),
    this.onPairedPcUpdated,
    this.onAckReceived,
    this.onPcReceiveDirUpdated,
  }) : _pairedPc = initialPairedPc,
       _channelPreference = initialChannelPreference,
       _allowReceiveFromPc = initialAllowReceiveFromPc,
       _lastKnownPcReceiveDir = initialLastKnownPcReceiveDir?.trim().isEmpty == true
           ? null
           : initialLastKnownPcReceiveDir?.trim(),
       _connector = connector ?? WssTransportClient.connect,
       _discoveryService = discoveryService ?? const DiscoveryService(),
       _backoffPolicy = backoffPolicy ?? BackoffPolicy(),
       _now = now ?? DateTime.now {
    _status = initialPairedPc == null
        ? ConnectionStateStatus.unpaired
        : ConnectionStateStatus.disconnected;
  }

  final String clientId;
  final String clientName;
  final TransportConnector _connector;
  final DiscoveryServiceBase _discoveryService;
  final BackoffPolicy _backoffPolicy;
  final DateTime Function() _now;
  final String Function()? idGenerator;
  final Duration heartbeatInterval;
  final Duration heartbeatTimeout;
  final Duration authTimeout;
  final Duration connectTimeout;
  final Duration pendingRetryInterval;

  /**
   * Invoked whenever UDP discovery or auth_ok updates the PC metadata or latest IP.
   */
  final FutureOr<void> Function(PairedPc updatedPc)? onPairedPcUpdated;

  /**
   * Optional callback triggered when an AckMessage is processed.
   */
  final void Function(AckMessage ack)? onAckReceived;

  /**
   * Optional callback invoked whenever the PC syncs a non-empty receive_dir path.
   */
  final FutureOr<void> Function(String receiveDir)? onPcReceiveDirUpdated;

  PairedPc? _pairedPc;
  ChannelPreference _channelPreference;
  bool _allowReceiveFromPc;
  TransferPolicySnapshot? _pcTransferPolicy;
  List<String> _serverCapabilities = const <String>[];
  String? _lastKnownPcReceiveDir;
  ConnectionStateStatus _status = ConnectionStateStatus.unpaired;
  ConnectionChannel? _activeChannel;
  String? _activeHost;
  int? _rttMs;
  String? _lastErrorCode;
  String? _lastErrorDetail;

  final StreamController<TransferOffer> _transferOfferController =
      StreamController<TransferOffer>.broadcast(sync: true);
  final StreamController<TransferStatusUpdate> _transferStatusController =
      StreamController<TransferStatusUpdate>.broadcast(sync: true);

  TransportClient? _transport;
  StreamSubscription<ProtocolEnvelope>? _messageSub;
  Timer? _heartbeatTimer;
  Timer? _reconnectTimer;
  bool _manualDisconnect = false;
  bool _disposed = false;
  bool _isConnecting = false;
  bool _pendingReconnect = false;
  Completer<void>? _activeCycleCompleter;
  bool _preferWifiNextAttempt = false;
  int _sessionGeneration = 0;
  int _msgSequence = 0;
  DateTime? _lastPongOrActivityAt;
  DateTime? _lastPingSentAt;
  String? _lastPingMsgId;

  final LinkedHashMap<String, PendingMessage> _pendingQueue =
      LinkedHashMap<String, PendingMessage>();

  /**
   * Returns an immutable snapshot of the current connection state.
   */
  ConnectionSnapshot get snapshot => ConnectionSnapshot(
    status: _status,
    channelPreference: _channelPreference,
    activeChannel: _activeChannel,
    activeHost: _activeHost,
    rttMs: _rttMs,
    pairedPc: _pairedPc,
    pendingCount: _pendingQueue.length,
    lastErrorCode: _lastErrorCode,
    lastErrorDetail: _lastErrorDetail,
  );

  /**
   * Returns an unmodifiable view of currently queued pending message IDs.
   */
  List<String> get pendingMessageIds =>
      List<String>.unmodifiable(_pendingQueue.keys);

  /**
   * Returns whether this phone currently permits receiving files from the paired PC.
   */
  bool get allowReceiveFromPc => _allowReceiveFromPc;

  /**
   * Returns the latest live transfer policy synchronized from the connected PC, or null if offline.
   */
  TransferPolicySnapshot? get pcTransferPolicy => _pcTransferPolicy;

  /**
   * Returns the server capability strings advertised in the latest auth_ok payload.
   */
  List<String> get serverCapabilities => _serverCapabilities;

  /**
   * Returns the most recent PC receive directory synced while connected, persisted across offline periods.
   */
  String? get lastKnownPcReceiveDir => _lastKnownPcReceiveDir;

  /**
   * Returns the live synced PC receive directory when currently connected, or null when offline.
   */
  String? get syncedPcReceiveDir {
    final liveDir = _pcTransferPolicy?.receiveDir.trim();
    if (_status == ConnectionStateStatus.connected &&
        liveDir != null &&
        liveDir.isNotEmpty) {
      return liveDir;
    }
    return null;
  }

  /**
   * Returns true only when BOTH the phone and the connected PC have enabled PC-to-Phone transfer.
   */
  bool get isBidirectionalTransferActive =>
      _allowReceiveFromPc && (_pcTransferPolicy?.pcToPhone ?? false);

  /**
   * Broadcast stream of incoming PC-to-Phone transfer offers.
   */
  Stream<TransferOffer> get transferOffers => _transferOfferController.stream;

  /**
   * Broadcast stream of incoming transfer status updates from the PC agent.
   */
  Stream<TransferStatusUpdate> get transferStatuses =>
      _transferStatusController.stream;

  /**
   * Updates the paired PC record, invalidating any in-flight connection attempt, and optionally connects.
   */
  Future<void> setPairedPc(PairedPc? pc, {bool autoConnect = true}) async {
    _sessionGeneration++;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _pairedPc = pc;
    _lastErrorCode = null;
    _lastErrorDetail = null;
    _preferWifiNextAttempt = false;
    _backoffPolicy.reset();

    if (pc == null) {
      _pendingQueue.clear();
      _pcTransferPolicy = null;
      _serverCapabilities = const <String>[];
      _lastKnownPcReceiveDir = null;
      await disconnect(keepUnpairedStatus: true);
      return;
    }

    await _teardownTransport();
    _activeChannel = null;
    _activeHost = null;
    _rttMs = null;
    _pcTransferPolicy = null;
    _serverCapabilities = const <String>[];
    _status = ConnectionStateStatus.disconnected;
    _notifySafe();
    if (autoConnect) {
      await connect();
    }
  }

  /**
   * Updates the channel preference (auto / usbOnly / wifiOnly) and reconnects if needed.
   */
  Future<void> setChannelPreference(ChannelPreference preference) async {
    if (_channelPreference == preference) {
      return;
    }
    _sessionGeneration++;
    _channelPreference = preference;
    _preferWifiNextAttempt = preference == ChannelPreference.wifiOnly;
    _notifySafe();

    if (_pairedPc == null || _manualDisconnect) {
      return;
    }
    final incompatibleActive =
        (preference == ChannelPreference.usbOnly &&
            _activeChannel == ConnectionChannel.wifi) ||
        (preference == ChannelPreference.wifiOnly &&
            _activeChannel == ConnectionChannel.usb);
    if (incompatibleActive || !_statusIsActive || _isConnecting) {
      await reconnectNow();
    }
  }

  bool get _statusIsActive =>
      _status == ConnectionStateStatus.connected ||
      _status == ConnectionStateStatus.connecting;

  /**
   * Starts connecting to the paired PC using the configured dual-channel strategy.
   */
  Future<void> connect({ConnectionChannel? preferredChannel}) async {
    if (_disposed) {
      return;
    }
    if (_pairedPc == null) {
      _status = ConnectionStateStatus.unpaired;
      _notifySafe();
      return;
    }
    _manualDisconnect = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;

    if (preferredChannel == ConnectionChannel.wifi) {
      _preferWifiNextAttempt = true;
    } else if (preferredChannel == ConnectionChannel.usb) {
      _preferWifiNextAttempt = false;
    }

    await _attemptConnectCycle();
  }

  /**
   * Immediately invalidates any current or in-flight session and attempts a fresh connection.
   */
  Future<void> reconnectNow({ConnectionChannel? preferredChannel}) async {
    if (_disposed || _pairedPc == null) {
      return;
    }
    _sessionGeneration++;
    _manualDisconnect = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _backoffPolicy.reset();
    _lastErrorCode = null;
    _lastErrorDetail = null;
    await _teardownTransport();
    _activeChannel = null;
    _activeHost = null;
    _rttMs = null;
    if (preferredChannel == ConnectionChannel.wifi) {
      _preferWifiNextAttempt = true;
    } else if (preferredChannel == ConnectionChannel.usb) {
      _preferWifiNextAttempt = false;
    }
    await _attemptConnectCycle();
  }

  /**
   * Explicitly switches to the opposite or requested transport channel.
   */
  Future<void> switchChannel(ConnectionChannel target) async {
    if (_pairedPc == null) {
      return;
    }
    _sessionGeneration++;
    if (_channelPreference == ChannelPreference.usbOnly &&
        target == ConnectionChannel.wifi) {
      _channelPreference = ChannelPreference.auto;
    } else if (_channelPreference == ChannelPreference.wifiOnly &&
        target == ConnectionChannel.usb) {
      _channelPreference = ChannelPreference.auto;
    }
    await reconnectNow(preferredChannel: target);
  }

  /**
   * Disconnects and disables automatic reconnection until connect() is called again.
   */
  Future<void> disconnect({bool keepUnpairedStatus = false}) async {
    _sessionGeneration++;
    _manualDisconnect = true;
    _pendingReconnect = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _teardownTransport();
    _activeChannel = null;
    _activeHost = null;
    _rttMs = null;
    _pcTransferPolicy = null;
    _serverCapabilities = const <String>[];
    _status = keepUnpairedStatus || _pairedPc == null
        ? ConnectionStateStatus.unpaired
        : ConnectionStateStatus.disconnected;
    _notifySafe();
  }

  /**
   * Updates the phone's PC-to-Phone receive permission and syncs it live over WSS if connected.
   */
  Future<void> setAllowReceiveFromPc(bool enabled) async {
    if (_allowReceiveFromPc != enabled) {
      _allowReceiveFromPc = enabled;
      _notifySafe();
    }
    await sendTransferPolicySync(allowReceiveFromPc: enabled);
  }

  /**
   * Sends a lightweight transfer_policy_sync control frame to the connected PC agent.
   */
  Future<void> sendTransferPolicySync({
    required bool allowReceiveFromPc,
  }) async {
    await _sendControlEnvelope(
      type: 'transfer_policy_sync',
      payload: <String, dynamic>{
        'allow_receive_from_pc': allowReceiveFromPc,
      },
    );
  }

  /**
   * Sends a transfer_decision control frame accepting or rejecting an incoming PC offer.
   */
  Future<void> sendTransferDecision({
    required String batchId,
    String? transferId,
    required String decision,
    String reason = '',
  }) async {
    final payload = <String, dynamic>{
      'batch_id': batchId,
      'decision': decision,
      if (transferId != null && transferId.isNotEmpty) 'transfer_id': transferId,
      if (reason.isNotEmpty) 'reason': reason,
    };
    await _sendControlEnvelope(
      type: 'transfer_decision',
      payload: payload,
    );
  }

  /**
   * Sends a transfer_status control frame reporting transfer lifecycle progress.
   */
  Future<void> sendTransferStatus({
    required String transferId,
    required TransferDirection direction,
    required String name,
    required TransferItemState state,
    int bytesDone = 0,
    int totalBytes = 0,
    String? errorCode,
  }) async {
    final payload = <String, dynamic>{
      'transfer_id': transferId,
      'direction': direction.wireValue,
      'name': name,
      'state': state.wireValue,
      'bytes_done': bytesDone,
      'total_bytes': totalBytes,
      if (errorCode != null && errorCode.isNotEmpty) 'error_code': errorCode,
    };
    await _sendControlEnvelope(
      type: 'transfer_status',
      payload: payload,
    );
  }

  Future<void> _sendControlEnvelope({
    required String type,
    required Map<String, dynamic> payload,
  }) async {
    final transport = _transport;
    if (_status != ConnectionStateStatus.connected ||
        transport == null ||
        !transport.isOpen) {
      return;
    }
    final envelope = ProtocolEnvelope(
      type: type,
      msgId: _nextMsgId(),
      ts: _now().millisecondsSinceEpoch,
      payload: payload,
    );
    try {
      await transport.send(envelope);
    } catch (error) {
      developer.log(
        'Failed to send control frame ($type): $error',
        name: 'phoneTyping.conn',
      );
    }
  }

  /**
   * Queues and sends a text_commit message. Returns the generated msg_id.
   */
  Future<String> sendText(
    String text, {
    TextCommitMode mode = TextCommitMode.unicode,
    bool appendEnter = false,
  }) async {
    if (text.isEmpty) {
      throw ArgumentError.value(text, 'text', 'Text must not be empty');
    }
    final runeCount = text.runes.length;
    if (runeCount > kMaxTextCommitLength) {
      throw RangeError.range(
        runeCount,
        1,
        kMaxTextCommitLength,
        'text.runes.length',
      );
    }
    final envelope = ProtocolEnvelope(
      type: 'text_commit',
      msgId: _nextMsgId(),
      ts: _now().millisecondsSinceEpoch,
      payload: <String, dynamic>{
        'text': text,
        'mode': mode.wireValue,
        'append_enter': appendEnter,
      },
    );
    return _enqueueAndDispatch(envelope);
  }

  /**
   * Queues and sends a key_action message. Returns the generated msg_id.
   */
  Future<String> sendKeyAction(KeyActionType key, {int repeat = 1}) async {
    if (repeat < 1 || repeat > 50) {
      throw RangeError.range(repeat, 1, 50, 'repeat');
    }
    final envelope = ProtocolEnvelope(
      type: 'key_action',
      msgId: _nextMsgId(),
      ts: _now().millisecondsSinceEpoch,
      payload: <String, dynamic>{
        'key': key.wireValue,
        'repeat': repeat,
      },
    );
    return _enqueueAndDispatch(envelope);
  }

  /**
   * Queues and sends a clipboard_push message. Returns the generated msg_id.
   */
  Future<String> sendClipboardPush(String text) async {
    if (text.isEmpty) {
      throw ArgumentError.value(text, 'text', 'Clipboard text must not be empty');
    }
    final runeCount = text.runes.length;
    if (runeCount > kMaxClipboardPushLength) {
      throw RangeError.range(
        runeCount,
        1,
        kMaxClipboardPushLength,
        'text.runes.length',
      );
    }
    final envelope = ProtocolEnvelope(
      type: 'clipboard_push',
      msgId: _nextMsgId(),
      ts: _now().millisecondsSinceEpoch,
      payload: <String, dynamic>{
        'text': text,
      },
    );
    return _enqueueAndDispatch(envelope);
  }

  Future<String> _enqueueAndDispatch(ProtocolEnvelope envelope) async {
    while (_pendingQueue.length >= kMaxPendingQueueSize) {
      final oldestKey = _pendingQueue.keys.first;
      _pendingQueue.remove(oldestKey);
      _lastErrorCode = 'QUEUE_OVERFLOW';
      _lastErrorDetail =
          'Pending queue reached limit ($kMaxPendingQueueSize); evicted $oldestKey';
      developer.log(
        'Pending queue overflow; evicted oldest message $oldestKey',
        name: 'phoneTyping.conn',
      );
    }

    final pending = PendingMessage(
      envelope: envelope,
      createdAtMs: _now().millisecondsSinceEpoch,
    );
    _pendingQueue[envelope.msgId] = pending;
    _notifySafe();

    if (_status == ConnectionStateStatus.connected &&
        _transport != null &&
        _transport!.isOpen) {
      await _dispatchPending(pending);
    } else if (!_manualDisconnect &&
        _pairedPc != null &&
        !_isConnecting &&
        _reconnectTimer == null) {
      unawaited(_attemptConnectCycle());
    }
    return envelope.msgId;
  }

  Future<void> _dispatchPending(PendingMessage pending) async {
    final transport = _transport;
    if (transport == null || !transport.isOpen) {
      return;
    }
    try {
      pending.attempts++;
      pending.lastSentAtMs = _now().millisecondsSinceEpoch;
      await transport.send(pending.envelope);
    } catch (error) {
      developer.log(
        'Failed to dispatch message ${pending.envelope.msgId}: $error',
        name: 'phoneTyping.conn',
      );
      await _handleSessionLost(
        reasonCode: 'SEND_FAILED',
        reasonDetail: error.toString(),
      );
    }
  }

  Future<void> _flushPendingQueue() async {
    if (_status != ConnectionStateStatus.connected) {
      return;
    }
    final items = _pendingQueue.values.toList();
    for (final pending in items) {
      if (_status != ConnectionStateStatus.connected ||
          _transport == null ||
          !_transport!.isOpen) {
        break;
      }
      await _dispatchPending(pending);
    }
  }

  Future<void> _attemptConnectCycle() async {
    if (_disposed || _manualDisconnect) {
      return;
    }
    if (_isConnecting) {
      _pendingReconnect = true;
      final active = _activeCycleCompleter;
      if (active != null) {
        await active.future;
      }
      return;
    }

    _isConnecting = true;
    final cycleCompleter = Completer<void>();
    _activeCycleCompleter = cycleCompleter;

    try {
      do {
        _pendingReconnect = false;
        if (_disposed || _manualDisconnect) {
          return;
        }
        final pc = _pairedPc;
        if (pc == null) {
          _status = ConnectionStateStatus.unpaired;
          _notifySafe();
          return;
        }

        final generation = ++_sessionGeneration;
        _status = _status == ConnectionStateStatus.reconnecting
            ? ConnectionStateStatus.reconnecting
            : ConnectionStateStatus.connecting;
        _notifySafe();

        var cycleFinished = false;
        final order = _buildChannelOrder();
        for (final channel in order) {
          if (_disposed ||
              _manualDisconnect ||
              generation != _sessionGeneration) {
            cycleFinished = true;
            break;
          }
          final outcome = channel == ConnectionChannel.usb
              ? await _tryConnectHost(
                  pc: pc,
                  channel: ConnectionChannel.usb,
                  host: kUsbLoopbackHost,
                  port: pc.port,
                  generation: generation,
                )
              : await _tryConnectWifi(pc: pc, generation: generation);

          if (outcome == _HostConnectOutcome.connected) {
            _preferWifiNextAttempt = false;
            _backoffPolicy.reset();
            cycleFinished = true;
            break;
          }
          if (outcome == _HostConnectOutcome.authTerminalFailed) {
            // Stop background retries and keep the auth error visible until user re-pairs or retries manually.
            _manualDisconnect = true;
            _pendingReconnect = false;
            _reconnectTimer?.cancel();
            _reconnectTimer = null;
            _activeChannel = null;
            _activeHost = null;
            _rttMs = null;
            _status = ConnectionStateStatus.disconnected;
            _notifySafe();
            cycleFinished = true;
            break;
          }
          if (outcome == _HostConnectOutcome.superseded) {
            cycleFinished = true;
            break;
          }
        }

        if (!cycleFinished &&
            !_pendingReconnect &&
            !_disposed &&
            !_manualDisconnect &&
            generation == _sessionGeneration) {
          _scheduleReconnect();
        }
      } while (_pendingReconnect &&
          !_disposed &&
          !_manualDisconnect &&
          _pairedPc != null);
    } finally {
      _isConnecting = false;
      if (identical(_activeCycleCompleter, cycleCompleter)) {
        _activeCycleCompleter = null;
      }
      if (!cycleCompleter.isCompleted) {
        cycleCompleter.complete();
      }
    }
  }

  List<ConnectionChannel> _buildChannelOrder() {
    switch (_channelPreference) {
      case ChannelPreference.usbOnly:
        return const <ConnectionChannel>[ConnectionChannel.usb];
      case ChannelPreference.wifiOnly:
        return const <ConnectionChannel>[ConnectionChannel.wifi];
      case ChannelPreference.auto:
        if (_preferWifiNextAttempt) {
          return const <ConnectionChannel>[
            ConnectionChannel.wifi,
            ConnectionChannel.usb,
          ];
        }
        return const <ConnectionChannel>[
          ConnectionChannel.usb,
          ConnectionChannel.wifi,
        ];
    }
  }

  Future<_HostConnectOutcome> _tryConnectWifi({
    required PairedPc pc,
    required int generation,
  }) async {
    final candidates = pc.candidateWifiHosts();
    for (final host in candidates) {
      if (_disposed || _manualDisconnect || generation != _sessionGeneration) {
        return _HostConnectOutcome.superseded;
      }
      final outcome = await _tryConnectHost(
        pc: pc,
        channel: ConnectionChannel.wifi,
        host: host,
        port: pc.port,
        generation: generation,
      );
      if (outcome == _HostConnectOutcome.connected) {
        await _recordSuccessfulWifiHost(host, pc.port);
        return _HostConnectOutcome.connected;
      }
      if (outcome == _HostConnectOutcome.authTerminalFailed ||
          outcome == _HostConnectOutcome.superseded) {
        return outcome;
      }
    }

    if (_disposed || _manualDisconnect || generation != _sessionGeneration) {
      return _HostConnectOutcome.superseded;
    }

    final discovered = await _discoveryService.discover(
      targetDeviceId: pc.deviceId,
      expectedCertSha256: pc.certSha256,
    );
    for (final item in discovered) {
      if (_disposed || _manualDisconnect || generation != _sessionGeneration) {
        return _HostConnectOutcome.superseded;
      }
      if (!constantTimeEquals(
        normalizeFingerprint(item.certSha256),
        normalizeFingerprint(pc.certSha256),
      )) {
        developer.log(
          'Discovery response rejected due to fingerprint mismatch from ${item.senderIp}',
          name: 'phoneTyping.conn',
        );
        continue;
      }
      if (candidates.contains(item.senderIp) && item.port == pc.port) {
        continue;
      }
      final outcome = await _tryConnectHost(
        pc: pc,
        channel: ConnectionChannel.wifi,
        host: item.senderIp,
        port: item.port,
        generation: generation,
      );
      if (outcome == _HostConnectOutcome.connected) {
        await _recordSuccessfulWifiHost(
          item.senderIp,
          item.port,
          pcName: item.pcName,
        );
        return _HostConnectOutcome.connected;
      }
      if (outcome == _HostConnectOutcome.authTerminalFailed ||
          outcome == _HostConnectOutcome.superseded) {
        return outcome;
      }
    }

    return _HostConnectOutcome.failed;
  }

  Future<_HostConnectOutcome> _tryConnectHost({
    required PairedPc pc,
    required ConnectionChannel channel,
    required String host,
    required int port,
    required int generation,
  }) async {
    TransportClient? client;
    StreamSubscription<ProtocolEnvelope>? sub;
    try {
      developer.log(
        'Attempting ${channel.wireValue} connection to $host:$port',
        name: 'phoneTyping.conn',
      );
      client = await _connector(
        host: host,
        port: port,
        expectedCertSha256: pc.certSha256,
        timeout: connectTimeout,
      );

      if (_disposed || _manualDisconnect || generation != _sessionGeneration) {
        await client.close();
        return _HostConnectOutcome.superseded;
      }

      final authCompleter = Completer<ProtocolEnvelope>();
      sub = client.messages.listen(
        (envelope) {
          if (!authCompleter.isCompleted &&
              (envelope.type == 'auth_ok' || envelope.type == 'auth_error')) {
            authCompleter.complete(envelope);
          }
        },
        onDone: () {
          if (!authCompleter.isCompleted) {
            authCompleter.completeError(
              StateError('Transport closed before authentication completed'),
            );
          }
        },
      );

      final authEnvelope = ProtocolEnvelope(
        type: 'auth',
        msgId: _nextMsgId(),
        ts: _now().millisecondsSinceEpoch,
        payload: <String, dynamic>{
          'client_id': clientId,
          'client_name': clientName,
          'token': pc.token,
          'channel': channel.wireValue,
          'capabilities': const <String>[kMediaTransferCapability],
          'allow_receive_from_pc': _allowReceiveFromPc,
        },
      );
      await client.send(authEnvelope);

      final authResp = await authCompleter.future.timeout(authTimeout);
      if (authResp.type != 'auth_ok') {
        final code =
            (authResp.payload['code'] as String?) ??
            (authResp.payload['error_code'] as String?) ??
            'invalid_token';
        final detail =
            (authResp.payload['detail'] as String?) ??
            (authResp.payload['message'] as String?) ??
            'Authentication failed';
        _lastErrorCode = code;
        _lastErrorDetail = detail;
        developer.log(
          'Authentication failed on $host:$port ($code): $detail',
          name: 'phoneTyping.conn',
        );
        await sub.cancel();
        await client.close();
        if (_terminalAuthErrorCodes.contains(code)) {
          return _HostConnectOutcome.authTerminalFailed;
        }
        return _HostConnectOutcome.failed;
      }

      await sub.cancel();
      sub = null;

      if (_disposed || _manualDisconnect || generation != _sessionGeneration) {
        await client.close();
        return _HostConnectOutcome.superseded;
      }

      await _syncPairedPcFromAuthOk(authResp.payload);

      _transport = client;
      _activeChannel = channel;
      _activeHost = host;
      _rttMs = null;
      _lastErrorCode = null;
      _lastErrorDetail = null;
      _lastPongOrActivityAt = _now();
      _status = ConnectionStateStatus.connected;

      _messageSub = client.messages.listen(
        (envelope) => _handleIncomingEnvelope(envelope, generation),
      );
      unawaited(
        client.done.then((_) {
          if (!_disposed &&
              !_manualDisconnect &&
              generation == _sessionGeneration &&
              identical(_transport, client)) {
            unawaited(
              _handleSessionLost(
                reasonCode: 'TRANSPORT_CLOSED',
                reasonDetail: 'Remote connection closed',
              ),
            );
          }
        }),
      );

      _startHeartbeat(generation);
      _notifySafe();
      await _flushPendingQueue();
      return _HostConnectOutcome.connected;
    } catch (error) {
      developer.log(
        'Connection attempt failed on ${channel.wireValue} $host:$port: $error',
        name: 'phoneTyping.conn',
      );
      if (!_terminalAuthErrorCodes.contains(_lastErrorCode)) {
        _lastErrorCode = 'CONNECT_FAILED';
        _lastErrorDetail = error.toString();
      }
      await sub?.cancel();
      await client?.close();
      if (_disposed || _manualDisconnect || generation != _sessionGeneration) {
        return _HostConnectOutcome.superseded;
      }
      return _HostConnectOutcome.failed;
    }
  }

  Future<void> _syncPairedPcFromAuthOk(Map<String, dynamic> payload) async {
    final rawCaps = payload['capabilities'];
    if (rawCaps is List) {
      _serverCapabilities = List<String>.unmodifiable(
        rawCaps.whereType<String>(),
      );
    } else {
      _serverCapabilities = const <String>[];
    }

    final rawPolicy = payload['transfer_policy'];
    if (rawPolicy is Map<String, dynamic>) {
      final parsedPolicy = TransferPolicySnapshot.fromJson(rawPolicy);
      _pcTransferPolicy = parsedPolicy;
      if (parsedPolicy.receiveDir.isNotEmpty) {
        _lastKnownPcReceiveDir = parsedPolicy.receiveDir;
        if (onPcReceiveDirUpdated != null) {
          await onPcReceiveDirUpdated!(parsedPolicy.receiveDir);
        }
      }
    } else {
      _pcTransferPolicy = null;
    }

    final current = _pairedPc;
    if (current == null) {
      return;
    }
    final serverDeviceId = (payload['device_id'] as String?)?.trim();
    final serverPcName = (payload['pc_name'] as String?)?.trim();
    final nextDeviceId =
        (serverDeviceId != null && serverDeviceId.isNotEmpty)
        ? serverDeviceId
        : current.deviceId;
    final nextPcName = (serverPcName != null && serverPcName.isNotEmpty)
        ? serverPcName
        : current.pcName;

    if (nextDeviceId == current.deviceId && nextPcName == current.pcName) {
      return;
    }
    final updated = current.copyWith(
      deviceId: nextDeviceId,
      pcName: nextPcName,
    );
    _pairedPc = updated;
    if (onPairedPcUpdated != null) {
      await onPairedPcUpdated!(updated);
    }
  }

  Future<void> _recordSuccessfulWifiHost(
    String ip,
    int port, {
    String? pcName,
  }) async {
    final current = _pairedPc;
    if (current == null) {
      return;
    }
    final updatedIps = <String>[
      ip,
      ...current.ips.where((existing) => existing != ip),
    ];
    final changed =
        current.lastConnectedIp != ip ||
        current.port != port ||
        (pcName != null && pcName.isNotEmpty && pcName != current.pcName) ||
        !listEquals(current.ips, updatedIps);
    if (!changed) {
      return;
    }
    final updated = current.copyWith(
      lastConnectedIp: ip,
      port: port,
      pcName: pcName ?? current.pcName,
      ips: List<String>.unmodifiable(updatedIps),
    );
    _pairedPc = updated;
    _notifySafe();
    if (onPairedPcUpdated != null) {
      await onPairedPcUpdated!(updated);
    }
  }

  void _startHeartbeat(int generation) {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(heartbeatInterval, (_) {
      if (_disposed ||
          _manualDisconnect ||
          generation != _sessionGeneration ||
          _status != ConnectionStateStatus.connected) {
        return;
      }
      final now = _now();
      final lastActivity = _lastPongOrActivityAt ?? now;
      if (now.difference(lastActivity) >= heartbeatTimeout) {
        developer.log(
          'Heartbeat timeout exceeded (${heartbeatTimeout.inMilliseconds}ms)',
          name: 'phoneTyping.conn',
        );
        unawaited(
          _handleSessionLost(
            reasonCode: 'HEARTBEAT_TIMEOUT',
            reasonDetail: 'Heartbeat timeout exceeded',
          ),
        );
        return;
      }

      unawaited(_sendPing());
      unawaited(_retryStalePending(now));
    });
  }

  Future<void> _sendPing() async {
    final transport = _transport;
    if (transport == null || !transport.isOpen) {
      return;
    }
    final pingId = _nextMsgId();
    _lastPingMsgId = pingId;
    _lastPingSentAt = _now();
    try {
      await transport.send(
        ProtocolEnvelope(
          type: 'ping',
          msgId: pingId,
          ts: _lastPingSentAt!.millisecondsSinceEpoch,
        ),
      );
    } catch (error) {
      await _handleSessionLost(
        reasonCode: 'PING_FAILED',
        reasonDetail: error.toString(),
      );
    }
  }

  Future<void> _retryStalePending(DateTime now) async {
    final nowMs = now.millisecondsSinceEpoch;
    final items = _pendingQueue.values.toList();
    var evictedAny = false;
    for (final pending in items) {
      if (_status != ConnectionStateStatus.connected) {
        return;
      }
      final lastSent = pending.lastSentAtMs;
      if (lastSent == null) {
        await _dispatchPending(pending);
      } else if (nowMs - lastSent >= pendingRetryInterval.inMilliseconds) {
        if (pending.attempts < kMaxDeliveryAttempts) {
          await _dispatchPending(pending);
        } else {
          _pendingQueue.remove(pending.envelope.msgId);
          _lastErrorCode = 'DELIVERY_TIMEOUT';
          _lastErrorDetail =
              'Dropped ${pending.envelope.msgId} after $kMaxDeliveryAttempts unacknowledged attempts';
          evictedAny = true;
          developer.log(
            'Dropped pending message ${pending.envelope.msgId} after max retries',
            name: 'phoneTyping.conn',
          );
        }
      }
    }
    if (evictedAny) {
      _notifySafe();
    }
  }

  void _handleIncomingEnvelope(ProtocolEnvelope envelope, int generation) {
    if (_disposed || generation != _sessionGeneration) {
      return;
    }
    _lastPongOrActivityAt = _now();

    switch (envelope.type) {
      case 'pong':
        final sentAt = _lastPingSentAt;
        if (sentAt != null &&
            (_lastPingMsgId == null || envelope.msgId == _lastPingMsgId)) {
          final elapsed = _now().difference(sentAt).inMilliseconds;
          _rttMs = elapsed < 0 ? 0 : elapsed;
          _notifySafe();
        }
        break;
      case 'ack':
        try {
          final ack = AckMessage.fromPayload(envelope.payload);
          _pendingQueue.remove(ack.refMsgId);
          if (ack.isSuccess) {
            _lastErrorCode = null;
            _lastErrorDetail = null;
          } else {
            _lastErrorCode = ack.errorCode ?? 'inject_failed';
            _lastErrorDetail = ack.detail ?? 'Command rejected by PC agent';
            developer.log(
              'Command ${ack.refMsgId} failed ($_lastErrorCode): $_lastErrorDetail',
              name: 'phoneTyping.conn',
            );
          }
          onAckReceived?.call(ack);
          _notifySafe();
        } catch (error) {
          developer.log(
            'Malformed ack payload: $error',
            name: 'phoneTyping.conn',
          );
        }
        break;
      case 'transfer_policy_sync':
        final basePolicy = _pcTransferPolicy ?? const TransferPolicySnapshot();
        final updatedPolicy = basePolicy.applySyncPayload(envelope.payload);
        _pcTransferPolicy = updatedPolicy;
        if (updatedPolicy.receiveDir.isNotEmpty &&
            updatedPolicy.receiveDir != _lastKnownPcReceiveDir) {
          _lastKnownPcReceiveDir = updatedPolicy.receiveDir;
          final callback = onPcReceiveDirUpdated;
          if (callback != null) {
            unawaited(Future<void>.sync(() => callback(updatedPolicy.receiveDir)));
          }
        }
        _notifySafe();
        break;
      case 'transfer_offer':
        try {
          final offer = TransferOffer.fromPayload(envelope.payload);
          if (!_transferOfferController.isClosed) {
            _transferOfferController.add(offer);
          }
        } catch (error) {
          developer.log(
            'Malformed transfer_offer payload: $error',
            name: 'phoneTyping.conn',
          );
        }
        break;
      case 'transfer_status':
        try {
          final statusUpdate = TransferStatusUpdate.fromPayload(envelope.payload);
          if (!_transferStatusController.isClosed) {
            _transferStatusController.add(statusUpdate);
          }
        } catch (error) {
          developer.log(
            'Malformed transfer_status payload: $error',
            name: 'phoneTyping.conn',
          );
        }
        break;
      default:
        break;
    }
  }

  Future<void> _handleSessionLost({
    required String reasonCode,
    required String reasonDetail,
  }) async {
    if (_disposed || _manualDisconnect) {
      return;
    }
    final previousChannel = _activeChannel;
    await _teardownTransport();
    _activeChannel = null;
    _activeHost = null;
    _rttMs = null;
    _pcTransferPolicy = null;
    _serverCapabilities = const <String>[];
    _lastErrorCode = reasonCode;
    _lastErrorDetail = reasonDetail;

    if (_channelPreference == ChannelPreference.auto &&
        previousChannel == ConnectionChannel.usb) {
      _preferWifiNextAttempt = true;
    } else if (_channelPreference == ChannelPreference.auto &&
        previousChannel == ConnectionChannel.wifi) {
      _preferWifiNextAttempt = false;
    }

    _scheduleReconnect(immediateFailover: previousChannel == ConnectionChannel.usb);
  }

  void _scheduleReconnect({bool immediateFailover = false}) {
    if (_disposed || _manualDisconnect || _pairedPc == null) {
      return;
    }
    _status = ConnectionStateStatus.reconnecting;
    _notifySafe();

    _reconnectTimer?.cancel();
    final delay = immediateFailover
        ? const Duration(milliseconds: 50)
        : _backoffPolicy.nextDelay();
    developer.log(
      'Scheduling reconnect in ${delay.inMilliseconds}ms (preferWifi=$_preferWifiNextAttempt)',
      name: 'phoneTyping.conn',
    );
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      unawaited(_attemptConnectCycle());
    });
  }

  Future<void> _teardownTransport() async {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    await _messageSub?.cancel();
    _messageSub = null;
    final current = _transport;
    _transport = null;
    if (current != null) {
      await current.close();
    }
  }

  String _nextMsgId() {
    if (idGenerator != null) {
      return idGenerator!();
    }
    _msgSequence++;
    return 'm-${_now().millisecondsSinceEpoch}-$_msgSequence';
  }

  void _notifySafe() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _sessionGeneration++;
    _manualDisconnect = true;
    _pendingReconnect = false;
    _heartbeatTimer?.cancel();
    _reconnectTimer?.cancel();
    _messageSub?.cancel();
    final current = _transport;
    _transport = null;
    if (current != null) {
      unawaited(current.close());
    }
    if (!_transferOfferController.isClosed) {
      unawaited(_transferOfferController.close());
    }
    if (!_transferStatusController.isClosed) {
      unawaited(_transferStatusController.close());
    }
    super.dispose();
  }
}
