import 'dart:convert';

import 'security.dart';

/**
 * Shared protocol constants aligned with protocol/schema.json.
 */
const int kProtocolVersion = 1;
const int kDefaultWssPort = 17890;
const int kDefaultDiscoveryUdpPort = 17891;
const String kUsbLoopbackHost = '127.0.0.1';
const int kHeartbeatIntervalMs = 3000;
const int kHeartbeatTimeoutMs = 8000;
const String kDiscoveryMagic = 'PHONETYPING_DISCOVER';
const int kMaxTextCommitLength = 20000;
const int kMaxClipboardPushLength = 100000;
const String kMediaTransferCapability = 'media_transfer_v1';
const int kTransferChunkSizeBytes = 2097152;
const int kTransferMaxChunkBytes = 4194304;
const int kTransferMaxFileBytes = 4294967296;

/**
 * Physical transport channel used to communicate with the PC agent.
 */
enum ConnectionChannel {
  usb('usb'),
  wifi('wifi');

  const ConnectionChannel(this.wireValue);

  final String wireValue;

  /**
   * Parses a wire string into a ConnectionChannel value.
   */
  static ConnectionChannel? fromWire(String? value) {
    for (final channel in values) {
      if (channel.wireValue == value) {
        return channel;
      }
    }
    return null;
  }
}

/**
 * User-selected channel preference strategy.
 */
enum ChannelPreference {
  auto('auto'),
  usbOnly('usb_only'),
  wifiOnly('wifi_only');

  const ChannelPreference(this.storageValue);

  final String storageValue;

  /**
   * Parses a persisted string into a ChannelPreference value.
   */
  static ChannelPreference fromStorage(String? value) {
    for (final pref in values) {
      if (pref.storageValue == value) {
        return pref;
      }
    }
    return ChannelPreference.auto;
  }
}

/**
 * Lifecycle state of the connection manager.
 */
enum ConnectionStateStatus {
  unpaired,
  disconnected,
  connecting,
  connected,
  reconnecting,
}

/**
 * Text input interaction mode on the mobile client.
 */
enum InputMode {
  draft('draft'),
  live('live');

  const InputMode(this.storageValue);

  final String storageValue;

  /**
   * Parses a persisted string into an InputMode value, defaulting to draft.
   */
  static InputMode fromStorage(String? value) {
    for (final mode in values) {
      if (mode.storageValue == value) {
        return mode;
      }
    }
    return InputMode.draft;
  }
}

/**
 * Text injection strategy requested from the PC agent.
 */
enum TextCommitMode {
  unicode('unicode'),
  clipboardPaste('clipboard_paste');

  const TextCommitMode(this.wireValue);

  final String wireValue;

  /**
   * Parses a persisted or wire string into a TextCommitMode value.
   */
  static TextCommitMode fromWire(String? value) {
    for (final mode in values) {
      if (mode.wireValue == value) {
        return mode;
      }
    }
    return TextCommitMode.unicode;
  }
}

/**
 * Supported virtual key actions defined in protocol/schema.json.
 */
enum KeyActionType {
  enter('ENTER'),
  backspace('BACKSPACE'),
  tab('TAB'),
  esc('ESC'),
  ctrlA('CTRL_A'),
  ctrlC('CTRL_C'),
  ctrlV('CTRL_V'),
  ctrlZ('CTRL_Z'),
  arrowUp('ARROW_UP'),
  arrowDown('ARROW_DOWN'),
  arrowLeft('ARROW_LEFT'),
  arrowRight('ARROW_RIGHT');

  const KeyActionType(this.wireValue);

  final String wireValue;
}

/**
 * Exception raised when a QR pairing payload fails validation.
 */
class PairingPayloadException implements Exception {
  /**
   * Creates a PairingPayloadException with an error code and English diagnostic detail.
   */
  const PairingPayloadException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'PairingPayloadException($code): $message';
}

/**
 * Represents a paired PC agent persisted on the mobile device.
 */
class PairedPc {
  /**
   * Creates an immutable PairedPc record.
   */
  const PairedPc({
    required this.deviceId,
    required this.pcName,
    required this.port,
    required this.token,
    required this.certSha256,
    required this.ips,
    this.lastConnectedIp,
    this.pairedAtMs = 0,
  });

  final String deviceId;
  final String pcName;
  final int port;
  final String token;
  final String certSha256;
  final List<String> ips;
  final String? lastConnectedIp;
  final int pairedAtMs;

  /**
   * Returns a deterministic ordered list of candidate Wi-Fi IPv4 hosts.
   */
  List<String> candidateWifiHosts() {
    final result = <String>[];
    final seen = <String>{};
    if (lastConnectedIp != null && lastConnectedIp!.trim().isNotEmpty) {
      final ip = lastConnectedIp!.trim();
      seen.add(ip);
      result.add(ip);
    }
    for (final rawIp in ips) {
      final ip = rawIp.trim();
      if (ip.isNotEmpty && seen.add(ip)) {
        result.add(ip);
      }
    }
    return result;
  }

  /**
   * Returns the first 12 characters of the normalized SHA-256 certificate fingerprint.
   */
  String get shortFingerprint {
    final normalized = normalizeFingerprint(certSha256);
    if (normalized.length <= 12) {
      return normalized;
    }
    return normalized.substring(0, 12);
  }

  /**
   * Creates a copy with updated fields.
   */
  PairedPc copyWith({
    String? deviceId,
    String? pcName,
    int? port,
    String? token,
    String? certSha256,
    List<String>? ips,
    String? lastConnectedIp,
    int? pairedAtMs,
  }) {
    return PairedPc(
      deviceId: deviceId ?? this.deviceId,
      pcName: pcName ?? this.pcName,
      port: port ?? this.port,
      token: token ?? this.token,
      certSha256: certSha256 ?? this.certSha256,
      ips: ips ?? this.ips,
      lastConnectedIp: lastConnectedIp ?? this.lastConnectedIp,
      pairedAtMs: pairedAtMs ?? this.pairedAtMs,
    );
  }

  /**
   * Serializes this record to a JSON map for local storage.
   */
  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'device_id': deviceId,
      'pc_name': pcName,
      'port': port,
      'token': token,
      'cert_sha256': normalizeFingerprint(certSha256),
      'ips': ips,
      'last_connected_ip': lastConnectedIp,
      'paired_at_ms': pairedAtMs,
    };
  }

  /**
   * Deserializes a PairedPc record from a JSON map.
   */
  factory PairedPc.fromJson(Map<String, dynamic> json) {
    final deviceId = (json['device_id'] as String? ?? '').trim();
    final pcName = (json['pc_name'] as String? ?? '').trim();
    final port = json['port'];
    final token = (json['token'] as String? ?? '').trim();
    final certSha256 = normalizeFingerprint(
      json['cert_sha256'] as String? ?? '',
    );
    final rawIps = json['ips'];
    final ips = <String>[];
    if (rawIps is List) {
      for (final item in rawIps) {
        if (item is String && item.trim().isNotEmpty) {
          ips.add(item.trim());
        }
      }
    }
    if (deviceId.isEmpty ||
        pcName.isEmpty ||
        port is! int ||
        port < 1024 ||
        port > 65535 ||
        token.isEmpty ||
        !isValidSha256Hex(certSha256)) {
      throw const FormatException('Invalid PairedPc JSON payload');
    }
    return PairedPc(
      deviceId: deviceId,
      pcName: pcName,
      port: port,
      token: token,
      certSha256: certSha256,
      ips: List<String>.unmodifiable(ips),
      lastConnectedIp: (json['last_connected_ip'] as String?)?.trim(),
      pairedAtMs: json['paired_at_ms'] is int ? json['paired_at_ms'] as int : 0,
    );
  }
}

/**
 * Validated pairing QR Code payload matching protocol/schema.json.
 */
class QrPairingPayload {
  /**
   * Creates a validated QrPairingPayload instance.
   */
  const QrPairingPayload({
    required this.version,
    required this.deviceId,
    required this.pcName,
    required this.port,
    required this.token,
    required this.certSha256,
    required this.ips,
  });

  final int version;
  final String deviceId;
  final String pcName;
  final int port;
  final String token;
  final String certSha256;
  final List<String> ips;

  /**
   * Parses and strictly validates a QR code JSON string.
   */
  static QrPairingPayload parse(String rawJson) {
    final Object? decoded;
    try {
      decoded = jsonDecode(rawJson);
    } catch (_) {
      throw const PairingPayloadException(
        'INVALID_JSON',
        'QR payload is not valid JSON',
      );
    }
    if (decoded is! Map<String, dynamic>) {
      throw const PairingPayloadException(
        'INVALID_ROOT',
        'QR payload root must be a JSON object',
      );
    }
    return fromJson(decoded);
  }

  /**
   * Validates and builds a QrPairingPayload from a decoded JSON map.
   */
  static QrPairingPayload fromJson(Map<String, dynamic> json) {
    final version = json['v'];
    if (version is! int || version != kProtocolVersion) {
      throw PairingPayloadException(
        'UNSUPPORTED_VERSION',
        'Unsupported protocol version: $version',
      );
    }

    final deviceId = json['device_id'];
    if (deviceId is! String || deviceId.trim().isEmpty) {
      throw const PairingPayloadException(
        'MISSING_DEVICE_ID',
        'device_id must be a non-empty string',
      );
    }

    final pcName = json['pc_name'];
    if (pcName is! String || pcName.trim().isEmpty) {
      throw const PairingPayloadException(
        'MISSING_PC_NAME',
        'pc_name must be a non-empty string',
      );
    }

    final port = json['port'];
    if (port is! int || port < 1024 || port > 65535) {
      throw PairingPayloadException(
        'INVALID_PORT',
        'port must be an integer between 1024 and 65535: $port',
      );
    }

    final token = json['token'];
    if (token is! String || token.trim().isEmpty) {
      throw const PairingPayloadException(
        'MISSING_TOKEN',
        'token must be a non-empty string',
      );
    }

    final rawCert = json['cert_sha256'];
    if (rawCert is! String) {
      throw const PairingPayloadException(
        'MISSING_CERT_SHA256',
        'cert_sha256 must be a string',
      );
    }
    final normalizedCert = normalizeFingerprint(rawCert);
    if (!isValidSha256Hex(normalizedCert)) {
      throw const PairingPayloadException(
        'INVALID_CERT_SHA256',
        'cert_sha256 must be a 64-character hex string',
      );
    }

    final rawIps = json['ips'];
    if (rawIps is! List) {
      throw const PairingPayloadException(
        'MISSING_IPS',
        'ips must be a JSON array of IPv4 strings',
      );
    }
    final ips = <String>[];
    for (final entry in rawIps) {
      if (entry is! String || entry.trim().isEmpty) {
        throw const PairingPayloadException(
          'INVALID_IP_ENTRY',
          'Each entry in ips must be a non-empty string',
        );
      }
      ips.add(entry.trim());
    }

    return QrPairingPayload(
      version: version,
      deviceId: deviceId.trim(),
      pcName: pcName.trim(),
      port: port,
      token: token.trim(),
      certSha256: normalizedCert,
      ips: List<String>.unmodifiable(ips),
    );
  }

  /**
   * Serializes this payload back into its wire JSON map.
   */
  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'v': version,
      'device_id': deviceId,
      'pc_name': pcName,
      'port': port,
      'token': token,
      'cert_sha256': certSha256,
      'ips': ips,
    };
  }

  /**
   * Converts this pairing payload into a persistable PairedPc object.
   */
  PairedPc toPairedPc({int? pairedAtMs}) {
    return PairedPc(
      deviceId: deviceId,
      pcName: pcName,
      port: port,
      token: token,
      certSha256: certSha256,
      ips: ips,
      lastConnectedIp: ips.isNotEmpty ? ips.first : null,
      pairedAtMs: pairedAtMs ?? DateTime.now().millisecondsSinceEpoch,
    );
  }
}

/**
 * WebSocket protocol message envelope defined in protocol/schema.json.
 */
class ProtocolEnvelope {
  /**
   * Creates a ProtocolEnvelope instance.
   */
  const ProtocolEnvelope({
    required this.type,
    required this.msgId,
    required this.ts,
    this.payload = const <String, dynamic>{},
  });

  final String type;
  final String msgId;
  final int ts;
  final Map<String, dynamic> payload;

  static const Set<String> allowedTypes = <String>{
    'auth',
    'auth_ok',
    'auth_error',
    'text_commit',
    'key_action',
    'clipboard_push',
    'ack',
    'ping',
    'pong',
    'transfer_policy_sync',
    'transfer_offer',
    'transfer_decision',
    'transfer_status',
  };

  /**
   * Serializes the envelope into a JSON map.
   */
  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'type': type,
      'msg_id': msgId,
      'ts': ts,
      if (payload.isNotEmpty) 'payload': payload,
    };
  }

  /**
   * Encodes the envelope into a compact JSON string.
   */
  String toJsonString() => jsonEncode(toJson());

  /**
   * Parses an envelope from a JSON map with strict field validation.
   */
  factory ProtocolEnvelope.fromJson(Map<String, dynamic> json) {
    final type = json['type'];
    final msgId = json['msg_id'];
    final ts = json['ts'];
    final rawPayload = json['payload'];

    if (type is! String || !allowedTypes.contains(type)) {
      throw FormatException('Unsupported envelope type: $type');
    }
    if (msgId is! String || msgId.isEmpty || msgId.length > 64) {
      throw FormatException('Invalid envelope msg_id: $msgId');
    }
    if (ts is! int) {
      throw FormatException('Invalid envelope ts: $ts');
    }
    Map<String, dynamic> payload = const <String, dynamic>{};
    if (rawPayload != null) {
      if (rawPayload is! Map<String, dynamic>) {
        throw const FormatException('Envelope payload must be a JSON object');
      }
      payload = Map<String, dynamic>.unmodifiable(rawPayload);
    }

    return ProtocolEnvelope(
      type: type,
      msgId: msgId,
      ts: ts,
      payload: payload,
    );
  }

  /**
   * Parses an envelope from a raw JSON string.
   */
  factory ProtocolEnvelope.fromJsonString(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Envelope root must be a JSON object');
    }
    return ProtocolEnvelope.fromJson(decoded);
  }
}

/**
 * Parsed acknowledgement payload from the PC agent.
 */
class AckMessage {
  /**
   * Creates an AckMessage instance.
   */
  const AckMessage({
    required this.refMsgId,
    required this.status,
    this.errorCode,
    this.detail,
  });

  final String refMsgId;
  final String status;
  final String? errorCode;
  final String? detail;

  static const Set<String> allowedStatuses = <String>{'ok', 'dedup', 'error'};

  /**
   * Returns true when the command was accepted or safely deduplicated.
   */
  bool get isSuccess => status == 'ok' || status == 'dedup';

  /**
   * Parses an AckMessage from an envelope payload map.
   */
  factory AckMessage.fromPayload(Map<String, dynamic> payload) {
    final refMsgId = payload['ref_msg_id'];
    final status = payload['status'];
    if (refMsgId is! String || refMsgId.isEmpty) {
      throw const FormatException('Ack payload missing ref_msg_id');
    }
    if (status is! String || !allowedStatuses.contains(status)) {
      throw FormatException('Ack payload has invalid status: $status');
    }
    return AckMessage(
      refMsgId: refMsgId,
      status: status,
      errorCode: (payload['error_code'] as String?) ??
          (payload['code'] as String?),
      detail: payload['detail'] as String?,
    );
  }
}

/**
 * Validated LAN UDP discovery announce response from a PC agent.
 */
class DiscoveryResponse {
  /**
   * Creates a DiscoveryResponse instance.
   */
  const DiscoveryResponse({
    required this.deviceId,
    required this.pcName,
    required this.port,
    required this.certSha256,
    required this.senderIp,
  });

  final String deviceId;
  final String pcName;
  final int port;
  final String certSha256;
  final String senderIp;
}

/**
 * Represents an outbound protocol message awaiting acknowledgement.
 */
class PendingMessage {
  /**
   * Creates a PendingMessage entry.
   */
  PendingMessage({
    required this.envelope,
    required this.createdAtMs,
    this.attempts = 0,
    this.lastSentAtMs,
  });

  final ProtocolEnvelope envelope;
  final int createdAtMs;
  int attempts;
  int? lastSentAtMs;
}

/**
 * Represents a recent text entry sent by the user for quick resend.
 */
class SendHistoryItem {
  /**
   * Creates a SendHistoryItem entry.
   */
  const SendHistoryItem({
    required this.id,
    required this.text,
    required this.timestampMs,
    this.appendEnter = false,
    this.mode = TextCommitMode.unicode,
  });

  final String id;
  final String text;
  final int timestampMs;
  final bool appendEnter;
  final TextCommitMode mode;

  /**
   * Serializes this history entry to JSON.
   */
  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'id': id,
      'text': text,
      'timestamp_ms': timestampMs,
      'append_enter': appendEnter,
      'mode': mode.wireValue,
    };
  }

  /**
   * Deserializes a history entry from JSON.
   */
  factory SendHistoryItem.fromJson(Map<String, dynamic> json) {
    final id = json['id'] as String? ?? '';
    final text = json['text'] as String? ?? '';
    final timestampMs = json['timestamp_ms'] is int
        ? json['timestamp_ms'] as int
        : 0;
    if (id.isEmpty || text.isEmpty) {
      throw const FormatException('Invalid SendHistoryItem JSON');
    }
    return SendHistoryItem(
      id: id,
      text: text,
      timestampMs: timestampMs,
      appendEnter: json['append_enter'] == true,
      mode: TextCommitMode.fromWire(json['mode'] as String?),
    );
  }
}

/**
 * Media category classification aligned with protocol/schema.json.
 */
enum TransferMediaKind {
  photo('photo'),
  video('video'),
  file('file');

  const TransferMediaKind(this.wireValue);

  final String wireValue;

  /**
   * Parses a wire string into a TransferMediaKind, defaulting to file.
   */
  static TransferMediaKind fromWire(String? value) {
    for (final kind in values) {
      if (kind.wireValue == value) {
        return kind;
      }
    }
    return TransferMediaKind.file;
  }

  /**
   * Infers a TransferMediaKind from a MIME type string.
   */
  static TransferMediaKind inferFromMime(String? mime) {
    final lower = (mime ?? '').trim().toLowerCase();
    if (lower.startsWith('image/')) {
      return TransferMediaKind.photo;
    }
    if (lower.startsWith('video/')) {
      return TransferMediaKind.video;
    }
    return TransferMediaKind.file;
  }
}

/**
 * Direction of a media or file transfer job.
 */
enum TransferDirection {
  phoneToPc('phone_to_pc'),
  pcToPhone('pc_to_phone');

  const TransferDirection(this.wireValue);

  final String wireValue;

  /**
   * Parses a wire string into a TransferDirection, defaulting to phoneToPc.
   */
  static TransferDirection fromWire(String? value) {
    for (final direction in values) {
      if (direction.wireValue == value) {
        return direction;
      }
    }
    return TransferDirection.phoneToPc;
  }
}

/**
 * Lifecycle state of a single transfer item aligned with protocol/schema.json.
 */
enum TransferItemState {
  queued('queued'),
  transferring('transferring'),
  verifying('verifying'),
  completed('completed'),
  failed('failed'),
  cancelled('cancelled');

  const TransferItemState(this.wireValue);

  final String wireValue;

  /**
   * Returns true while the item is actively queued, streaming, or verifying.
   */
  bool get isActive =>
      this == TransferItemState.queued ||
      this == TransferItemState.transferring ||
      this == TransferItemState.verifying;

  /**
   * Parses a wire string into a TransferItemState, defaulting to queued.
   */
  static TransferItemState fromWire(String? value) {
    for (final state in values) {
      if (state.wireValue == value) {
        return state;
      }
    }
    return TransferItemState.queued;
  }
}

/**
 * Snapshot of the PC agent's transfer policy synchronized via auth_ok and transfer_policy_sync.
 */
class TransferPolicySnapshot {
  /**
   * Creates an immutable TransferPolicySnapshot.
   */
  const TransferPolicySnapshot({
    this.phoneToPc = true,
    this.pcToPhone = false,
    this.receiveDir = '',
    this.organizeByType = false,
    this.maxFileBytes = kTransferMaxFileBytes,
    this.chunkSizeBytes = kTransferChunkSizeBytes,
  });

  final bool phoneToPc;
  final bool pcToPhone;
  final String receiveDir;
  final bool organizeByType;
  final int maxFileBytes;
  final int chunkSizeBytes;

  /**
   * Parses a TransferPolicySnapshot from the auth_ok transfer_policy JSON object.
   */
  factory TransferPolicySnapshot.fromJson(Map<String, dynamic> json) {
    final phoneToPc = json['phone_to_pc'] is bool
        ? json['phone_to_pc'] as bool
        : true;
    final pcToPhone = json['pc_to_phone'] is bool
        ? json['pc_to_phone'] as bool
        : (json['allow_pc_to_phone'] is bool
              ? json['allow_pc_to_phone'] as bool
              : false);
    final receiveDir = (json['receive_dir'] as String? ?? '').trim();
    final organizeByType = json['organize_by_type'] == true;
    final rawMaxBytes = json['max_file_bytes'];
    final maxFileBytes = rawMaxBytes is int && rawMaxBytes > 0
        ? rawMaxBytes
        : kTransferMaxFileBytes;
    final rawChunkBytes = json['chunk_size_bytes'];
    final chunkSizeBytes = rawChunkBytes is int && rawChunkBytes > 0
        ? rawChunkBytes
        : kTransferChunkSizeBytes;

    return TransferPolicySnapshot(
      phoneToPc: phoneToPc,
      pcToPhone: pcToPhone,
      receiveDir: receiveDir,
      organizeByType: organizeByType,
      maxFileBytes: maxFileBytes,
      chunkSizeBytes: chunkSizeBytes,
    );
  }

  /**
   * Merges fields from a transfer_policy_sync envelope payload into this snapshot.
   */
  TransferPolicySnapshot applySyncPayload(Map<String, dynamic> payload) {
    final nextPcToPhone = payload['allow_pc_to_phone'] is bool
        ? payload['allow_pc_to_phone'] as bool
        : (payload['pc_to_phone'] is bool
              ? payload['pc_to_phone'] as bool
              : pcToPhone);
    final nextReceiveDir = payload['receive_dir'] is String
        ? (payload['receive_dir'] as String).trim()
        : receiveDir;
    final nextOrganize = payload['organize_by_type'] is bool
        ? payload['organize_by_type'] as bool
        : organizeByType;
    final rawMaxBytes = payload['max_file_bytes'];
    final nextMaxFileBytes = rawMaxBytes is int && rawMaxBytes > 0
        ? rawMaxBytes
        : maxFileBytes;
    final rawChunkBytes = payload['chunk_size_bytes'];
    final nextChunkBytes = rawChunkBytes is int && rawChunkBytes > 0
        ? rawChunkBytes
        : chunkSizeBytes;

    return copyWith(
      pcToPhone: nextPcToPhone,
      receiveDir: nextReceiveDir,
      organizeByType: nextOrganize,
      maxFileBytes: nextMaxFileBytes,
      chunkSizeBytes: nextChunkBytes,
    );
  }

  /**
   * Returns a copy of this policy with selected fields replaced.
   */
  TransferPolicySnapshot copyWith({
    bool? phoneToPc,
    bool? pcToPhone,
    String? receiveDir,
    bool? organizeByType,
    int? maxFileBytes,
    int? chunkSizeBytes,
  }) {
    return TransferPolicySnapshot(
      phoneToPc: phoneToPc ?? this.phoneToPc,
      pcToPhone: pcToPhone ?? this.pcToPhone,
      receiveDir: receiveDir ?? this.receiveDir,
      organizeByType: organizeByType ?? this.organizeByType,
      maxFileBytes: maxFileBytes ?? this.maxFileBytes,
      chunkSizeBytes: chunkSizeBytes ?? this.chunkSizeBytes,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is TransferPolicySnapshot &&
        other.phoneToPc == phoneToPc &&
        other.pcToPhone == pcToPhone &&
        other.receiveDir == receiveDir &&
        other.organizeByType == organizeByType &&
        other.maxFileBytes == maxFileBytes &&
        other.chunkSizeBytes == chunkSizeBytes;
  }

  @override
  int get hashCode => Object.hash(
    phoneToPc,
    pcToPhone,
    receiveDir,
    organizeByType,
    maxFileBytes,
    chunkSizeBytes,
  );
}

/**
 * Single file descriptor inside a PC-to-Phone transfer_offer payload.
 */
class TransferOfferItem {
  /**
   * Creates a TransferOfferItem.
   */
  const TransferOfferItem({
    required this.transferId,
    required this.name,
    required this.size,
    required this.mime,
    required this.kind,
    required this.sha256,
  });

  final String transferId;
  final String name;
  final int size;
  final String mime;
  final TransferMediaKind kind;
  final String sha256;

  /**
   * Parses and validates a TransferOfferItem from a JSON map.
   */
  factory TransferOfferItem.fromJson(Map<String, dynamic> json) {
    final transferId = (json['transfer_id'] as String? ?? '').trim();
    final name = (json['name'] as String? ?? '').trim();
    final size = json['size'];
    final mime = (json['mime'] as String? ?? 'application/octet-stream').trim();
    final kindRaw = json['kind'] as String?;
    final sha = normalizeFingerprint(json['sha256'] as String? ?? '');

    if (transferId.isEmpty ||
        name.isEmpty ||
        size is! int ||
        size < 0 ||
        !isValidSha256Hex(sha)) {
      throw const FormatException('Invalid TransferOfferItem JSON');
    }

    return TransferOfferItem(
      transferId: transferId,
      name: name,
      size: size,
      mime: mime.isEmpty ? 'application/octet-stream' : mime,
      kind: kindRaw != null
          ? TransferMediaKind.fromWire(kindRaw)
          : TransferMediaKind.inferFromMime(mime),
      sha256: sha.toLowerCase(),
    );
  }

  /**
   * Serializes this offer item back to wire JSON.
   */
  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'transfer_id': transferId,
      'name': name,
      'size': size,
      'mime': mime,
      'kind': kind.wireValue,
      'sha256': sha256,
    };
  }
}

/**
 * Incoming PC-to-Phone transfer batch offer received over WSS.
 */
class TransferOffer {
  /**
   * Creates an immutable TransferOffer.
   */
  const TransferOffer({
    required this.batchId,
    required this.ticket,
    required this.items,
  });

  final String batchId;
  final String ticket;
  final List<TransferOfferItem> items;

  /**
   * Returns the combined byte size of all files in this offer.
   */
  int get totalBytes {
    var sum = 0;
    for (final item in items) {
      sum += item.size;
    }
    return sum;
  }

  /**
   * Parses and validates a TransferOffer from a transfer_offer envelope payload.
   */
  factory TransferOffer.fromPayload(Map<String, dynamic> payload) {
    final batchId = (payload['batch_id'] as String? ?? '').trim();
    final ticket = (payload['ticket'] as String? ?? '').trim();
    final rawItems = payload['items'];
    if (batchId.isEmpty || ticket.isEmpty || rawItems is! List || rawItems.isEmpty) {
      throw const FormatException('Invalid transfer_offer payload');
    }

    final parsedItems = <TransferOfferItem>[];
    for (final raw in rawItems) {
      if (raw is! Map<String, dynamic>) {
        throw const FormatException('transfer_offer item must be a JSON object');
      }
      parsedItems.add(TransferOfferItem.fromJson(raw));
    }

    return TransferOffer(
      batchId: batchId,
      ticket: ticket,
      items: List<TransferOfferItem>.unmodifiable(parsedItems),
    );
  }
}

/**
 * Incoming or outgoing transfer_status control message aligned with protocol/schema.json.
 */
class TransferStatusUpdate {
  /**
   * Creates a TransferStatusUpdate.
   */
  const TransferStatusUpdate({
    required this.transferId,
    required this.state,
    this.direction,
    this.name,
    this.bytesDone,
    this.totalBytes,
    this.errorCode,
  });

  final String transferId;
  final TransferItemState state;
  final TransferDirection? direction;
  final String? name;
  final int? bytesDone;
  final int? totalBytes;
  final String? errorCode;

  /**
   * Parses a TransferStatusUpdate from a transfer_status envelope payload.
   */
  factory TransferStatusUpdate.fromPayload(Map<String, dynamic> payload) {
    final transferId = (payload['transfer_id'] as String? ?? '').trim();
    final stateRaw = payload['state'] as String?;
    if (transferId.isEmpty || stateRaw == null || stateRaw.isEmpty) {
      throw const FormatException('Invalid transfer_status payload');
    }
    final dirRaw = payload['direction'] as String?;
    return TransferStatusUpdate(
      transferId: transferId,
      state: TransferItemState.fromWire(stateRaw),
      direction: dirRaw != null ? TransferDirection.fromWire(dirRaw) : null,
      name: payload['name'] as String?,
      bytesDone: payload['bytes_done'] is int ? payload['bytes_done'] as int : null,
      totalBytes: payload['total_bytes'] is int ? payload['total_bytes'] as int : null,
      errorCode: payload['error_code'] as String?,
    );
  }
}

/**
 * Local media or file item selected via Android Photo Picker, SAF, or Share Sheet.
 */
class PickedMediaItem {
  /**
   * Creates an immutable PickedMediaItem.
   */
  const PickedMediaItem({
    required this.uri,
    required this.name,
    required this.size,
    required this.mime,
    required this.kind,
  });

  final String uri;
  final String name;
  final int size;
  final String mime;
  final TransferMediaKind kind;

  /**
   * Parses a PickedMediaItem from a Kotlin MethodChannel map.
   */
  factory PickedMediaItem.fromPlatformMap(Map<Object?, Object?> raw) {
    final uri = (raw['uri'] as String? ?? '').trim();
    final name = (raw['name'] as String? ?? 'file').trim();
    final sizeRaw = raw['size'];
    final size = sizeRaw is int
        ? sizeRaw
        : (sizeRaw is num ? sizeRaw.toInt() : 0);
    final mime = (raw['mime'] as String? ?? 'application/octet-stream').trim();
    final kindRaw = raw['kind'] as String?;

    if (uri.isEmpty) {
      throw const FormatException('PickedMediaItem missing uri');
    }
    return PickedMediaItem(
      uri: uri,
      name: name.isEmpty ? 'file' : name,
      size: size < 0 ? 0 : size,
      mime: mime.isEmpty ? 'application/octet-stream' : mime,
      kind: kindRaw != null
          ? TransferMediaKind.fromWire(kindRaw)
          : TransferMediaKind.inferFromMime(mime),
    );
  }
}

/**
 * Queue item representing an active, completed, failed, or cancelled transfer job.
 */
class TransferQueueItem {
  /**
   * Creates an immutable TransferQueueItem.
   */
  const TransferQueueItem({
    required this.id,
    required this.direction,
    required this.name,
    required this.size,
    required this.mime,
    required this.kind,
    required this.state,
    this.transferId,
    this.batchId,
    this.ticket,
    this.uri,
    this.resumeId,
    this.expectedSha256,
    this.computedSha256,
    this.savedPath,
    this.bytesDone = 0,
    this.speedBytesPerSec = 0.0,
    this.errorCode,
    this.errorDetail,
  });

  final String id;
  final String? transferId;
  final String? batchId;
  final String? ticket;
  final TransferDirection direction;
  final String name;
  final int size;
  final String mime;
  final TransferMediaKind kind;
  final String? uri;
  final String? resumeId;
  final String? expectedSha256;
  final String? computedSha256;
  final String? savedPath;
  final TransferItemState state;
  final int bytesDone;
  final double speedBytesPerSec;
  final String? errorCode;
  final String? errorDetail;

  /**
   * Returns normalized completion progress in [0.0, 1.0].
   */
  double get progress {
    if (state == TransferItemState.completed) {
      return 1.0;
    }
    if (size <= 0) {
      return 0.0;
    }
    final ratio = bytesDone / size;
    if (ratio < 0.0) {
      return 0.0;
    }
    if (ratio > 1.0) {
      return 1.0;
    }
    return ratio;
  }

  /**
   * Creates a copy of this queue item with updated fields.
   */
  TransferQueueItem copyWith({
    String? transferId,
    String? batchId,
    String? ticket,
    TransferItemState? state,
    String? expectedSha256,
    String? computedSha256,
    String? savedPath,
    int? bytesDone,
    double? speedBytesPerSec,
    String? errorCode,
    String? errorDetail,
    bool clearError = false,
  }) {
    return TransferQueueItem(
      id: id,
      transferId: transferId ?? this.transferId,
      batchId: batchId ?? this.batchId,
      ticket: ticket ?? this.ticket,
      direction: direction,
      name: name,
      size: size,
      mime: mime,
      kind: kind,
      uri: uri,
      resumeId: resumeId,
      expectedSha256: expectedSha256 ?? this.expectedSha256,
      computedSha256: computedSha256 ?? this.computedSha256,
      savedPath: savedPath ?? this.savedPath,
      state: state ?? this.state,
      bytesDone: bytesDone ?? this.bytesDone,
      speedBytesPerSec: speedBytesPerSec ?? this.speedBytesPerSec,
      errorCode: clearError ? null : (errorCode ?? this.errorCode),
      errorDetail: clearError ? null : (errorDetail ?? this.errorDetail),
    );
  }
}
