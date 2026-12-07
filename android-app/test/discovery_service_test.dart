import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:phone_typing/core/discovery_service.dart';
import 'package:phone_typing/core/models.dart';

void main() {
  const validSha =
      'ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789';

  group('DiscoveryService pure packet functions', () {
    test('builds valid probe JSON with and without target_device_id', () {
      final broadcastProbe =
          jsonDecode(buildDiscoveryProbe()) as Map<String, dynamic>;
      expect(broadcastProbe['magic'], kDiscoveryMagic);
      expect(broadcastProbe['v'], kProtocolVersion);
      expect(broadcastProbe['action'], 'probe');
      expect(broadcastProbe.containsKey('target_device_id'), isFalse);

      final targetedProbe =
          jsonDecode(buildDiscoveryProbe(targetDeviceId: 'pc-42'))
              as Map<String, dynamic>;
      expect(targetedProbe['target_device_id'], 'pc-42');
    });

    test('parses valid announce packet and filters by target_device_id', () {
      final packet = utf8.encode(
        jsonEncode(<String, dynamic>{
          'magic': kDiscoveryMagic,
          'v': 1,
          'action': 'announce',
          'device_id': 'pc-42',
          'pc_name': 'Studio-PC',
          'port': 17890,
          'cert_sha256': validSha.toLowerCase(),
        }),
      );

      final matched = parseDiscoveryPacket(
        packet,
        senderIp: '192.168.50.88',
        targetDeviceId: 'pc-42',
      );
      expect(matched, isNotNull);
      expect(matched!.deviceId, 'pc-42');
      expect(matched.pcName, 'Studio-PC');
      expect(matched.port, 17890);
      expect(matched.senderIp, '192.168.50.88');
      expect(matched.certSha256, validSha);

      final filteredOut = parseDiscoveryPacket(
        packet,
        senderIp: '192.168.50.88',
        targetDeviceId: 'other-pc',
      );
      expect(filteredOut, isNull);

      final certMatched = parseDiscoveryPacket(
        packet,
        senderIp: '192.168.50.88',
        targetDeviceId: 'pc-42',
        expectedCertSha256: validSha,
      );
      expect(certMatched, isNotNull);

      final spoofedCert = '${validSha.substring(0, 63)}0';
      final certRejected = parseDiscoveryPacket(
        packet,
        senderIp: '192.168.50.88',
        targetDeviceId: 'pc-42',
        expectedCertSha256: spoofedCert,
      );
      expect(certRejected, isNull);
    });

    test('ignores invalid JSON, wrong magic, probe echoes, and invalid fields', () {
      expect(
        parseDiscoveryPacket(utf8.encode('{bad-json'), senderIp: '192.168.1.9'),
        isNull,
      );

      final wrongMagic = utf8.encode(
        jsonEncode(<String, dynamic>{
          'magic': 'WRONG_MAGIC',
          'v': 1,
          'action': 'announce',
          'device_id': 'pc-42',
          'pc_name': 'Studio-PC',
          'port': 17890,
          'cert_sha256': validSha,
        }),
      );
      expect(
        parseDiscoveryPacket(wrongMagic, senderIp: '192.168.1.9'),
        isNull,
      );

      final probeEcho = utf8.encode(
        jsonEncode(<String, dynamic>{
          'magic': kDiscoveryMagic,
          'v': 1,
          'action': 'probe',
          'device_id': 'pc-42',
          'pc_name': 'Studio-PC',
          'port': 17890,
          'cert_sha256': validSha,
        }),
      );
      expect(
        parseDiscoveryPacket(probeEcho, senderIp: '192.168.1.9'),
        isNull,
      );
    });
  });
}
