import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';
import 'security.dart';

/**
 * Builds a UDP discovery probe JSON payload compliant with protocol/schema.json.
 */
String buildDiscoveryProbe({String? targetDeviceId}) {
  final map = <String, dynamic>{
    'magic': kDiscoveryMagic,
    'v': kProtocolVersion,
    'action': 'probe',
    if (targetDeviceId != null && targetDeviceId.trim().isNotEmpty)
      'target_device_id': targetDeviceId.trim(),
  };
  return jsonEncode(map);
}

/**
 * Parses and validates a raw UDP discovery datagram from a PC agent.
 * Returns null if the packet is malformed, fails validation, or does not match targetDeviceId / expectedCertSha256.
 */
DiscoveryResponse? parseDiscoveryPacket(
  List<int> datagram, {
  required String senderIp,
  String? targetDeviceId,
  String? expectedCertSha256,
}) {
  if (datagram.isEmpty || senderIp.trim().isEmpty) {
    return null;
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(datagram));
  } catch (_) {
    return null;
  }
  if (decoded is! Map<String, dynamic>) {
    return null;
  }

  if (decoded['magic'] != kDiscoveryMagic) {
    return null;
  }
  if (decoded['v'] != kProtocolVersion) {
    return null;
  }
  if (decoded['action'] != 'announce') {
    return null;
  }

  final deviceId = decoded['device_id'];
  final pcName = decoded['pc_name'];
  final port = decoded['port'];
  final rawCert = decoded['cert_sha256'];

  if (deviceId is! String || deviceId.trim().isEmpty) {
    return null;
  }
  if (pcName is! String || pcName.trim().isEmpty) {
    return null;
  }
  if (port is! int || port < 1024 || port > 65535) {
    return null;
  }
  if (rawCert is! String) {
    return null;
  }

  final normalizedCert = normalizeFingerprint(rawCert);
  if (!isValidSha256Hex(normalizedCert)) {
    return null;
  }

  final normalizedDeviceId = deviceId.trim();
  if (targetDeviceId != null &&
      targetDeviceId.trim().isNotEmpty &&
      normalizedDeviceId != targetDeviceId.trim()) {
    return null;
  }

  if (expectedCertSha256 != null && expectedCertSha256.trim().isNotEmpty) {
    final normalizedExpected = normalizeFingerprint(expectedCertSha256);
    if (!isValidSha256Hex(normalizedExpected) ||
        !constantTimeEquals(normalizedCert, normalizedExpected)) {
      return null;
    }
  }

  return DiscoveryResponse(
    deviceId: normalizedDeviceId,
    pcName: pcName.trim(),
    port: port,
    certSha256: normalizedCert,
    senderIp: senderIp.trim(),
  );
}

/**
 * Abstract discovery service interface to support mock injection in unit tests.
 */
abstract class DiscoveryServiceBase {
  /**
   * Broadcasts a discovery probe and returns matching PC announce responses.
   */
  Future<List<DiscoveryResponse>> discover({
    String? targetDeviceId,
    String? expectedCertSha256,
    Duration timeout = const Duration(milliseconds: 1500),
  });
}

/**
 * UDP broadcast discovery service using RawDatagramSocket on port 17891.
 */
class DiscoveryService implements DiscoveryServiceBase {
  /**
   * Creates a DiscoveryService targeting the given UDP discovery port.
   */
  const DiscoveryService({
    this.udpPort = kDefaultDiscoveryUdpPort,
  });

  final int udpPort;

  @override
  Future<List<DiscoveryResponse>> discover({
    String? targetDeviceId,
    String? expectedCertSha256,
    Duration timeout = const Duration(milliseconds: 1500),
  }) async {
    RawDatagramSocket? socket;
    final foundByKey = <String, DiscoveryResponse>{};
    final completer = Completer<void>();

    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;

      final probeBytes = utf8.encode(
        buildDiscoveryProbe(targetDeviceId: targetDeviceId),
      );

      final timer = Timer(timeout, () {
        if (!completer.isCompleted) {
          completer.complete();
        }
      });

      final hasTargetDevice =
          targetDeviceId != null && targetDeviceId.trim().isNotEmpty;
      final hasExpectedCert =
          expectedCertSha256 != null && expectedCertSha256.trim().isNotEmpty;

      final subscription = socket.listen((event) {
        if (event != RawSocketEvent.read) {
          return;
        }
        final datagram = socket?.receive();
        if (datagram == null) {
          return;
        }
        final parsed = parseDiscoveryPacket(
          datagram.data,
          senderIp: datagram.address.address,
          targetDeviceId: targetDeviceId,
          expectedCertSha256: expectedCertSha256,
        );
        if (parsed != null) {
          final key = '${parsed.deviceId}@${parsed.senderIp}:${parsed.port}';
          foundByKey[key] = parsed;
          if (hasTargetDevice &&
              (!hasExpectedCert ||
                  constantTimeEquals(
                    parsed.certSha256,
                    normalizeFingerprint(expectedCertSha256),
                  )) &&
              !completer.isCompleted) {
            completer.complete();
          }
        }
      });

      final broadcastAddr = InternetAddress('255.255.255.255');
      socket.send(probeBytes, broadcastAddr, udpPort);

      await completer.future;
      timer.cancel();
      await subscription.cancel();
    } catch (_) {
      // Network interfaces may be unavailable on offline devices or restricted test environments.
    } finally {
      socket?.close();
    }

    final results = foundByKey.values.toList();
    results.sort((a, b) {
      final ipCompare = a.senderIp.compareTo(b.senderIp);
      if (ipCompare != 0) {
        return ipCompare;
      }
      return a.deviceId.compareTo(b.deviceId);
    });
    return results;
  }
}
