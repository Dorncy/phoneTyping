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
