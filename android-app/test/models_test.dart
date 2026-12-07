import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:phone_typing/core/models.dart';

void main() {
  const validSha256 =
      '0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF';

  group('QrPairingPayload', () {
    test('parses valid QR payload and converts to PairedPc cleanly', () {
      final raw = jsonEncode(<String, dynamic>{
        'v': 1,
        'device_id': 'pc-uuid-001',
        'pc_name': 'Workstation-01',
        'port': 17890,
        'token': 'secret_token_abc123',
        'cert_sha256': validSha256.toLowerCase(),
        'ips': <String>['192.168.1.25', '10.0.0.12'],
      });

      final payload = QrPairingPayload.parse(raw);
      expect(payload.version, 1);
      expect(payload.deviceId, 'pc-uuid-001');
      expect(payload.pcName, 'Workstation-01');
      expect(payload.port, 17890);
      expect(payload.token, 'secret_token_abc123');
      expect(payload.certSha256, validSha256);
      expect(payload.ips, <String>['192.168.1.25', '10.0.0.12']);

      final pc = payload.toPairedPc(pairedAtMs: 1700000000000);
      final roundTrip = PairedPc.fromJson(pc.toJson());
      expect(roundTrip.deviceId, pc.deviceId);
      expect(roundTrip.pcName, pc.pcName);
      expect(roundTrip.port, pc.port);
      expect(roundTrip.token, pc.token);
      expect(roundTrip.certSha256, validSha256);
      expect(roundTrip.lastConnectedIp, '192.168.1.25');
      expect(roundTrip.shortFingerprint, '0123456789AB');
    });

    test('rejects unsupported protocol version', () {
      final raw = jsonEncode(<String, dynamic>{
        'v': 2,
        'device_id': 'pc-1',
        'pc_name': 'PC',
        'port': 17890,
        'token': 'tok',
        'cert_sha256': validSha256,
        'ips': <String>['192.168.1.2'],
      });

      expect(
        () => QrPairingPayload.parse(raw),
        throwsA(
          isA<PairingPayloadException>().having(
            (e) => e.code,
            'code',
            'UNSUPPORTED_VERSION',
          ),
        ),
      );
    });

    test('rejects invalid port, bad fingerprint, and malformed JSON', () {
      expect(
        () => QrPairingPayload.parse('not-json'),
        throwsA(
          isA<PairingPayloadException>().having(
            (e) => e.code,
            'code',
            'INVALID_JSON',
          ),
        ),
      );

      final badPort = jsonEncode(<String, dynamic>{
        'v': 1,
        'device_id': 'pc-1',
        'pc_name': 'PC',
        'port': 80,
        'token': 'tok',
        'cert_sha256': validSha256,
        'ips': <String>['192.168.1.2'],
      });
      expect(
        () => QrPairingPayload.parse(badPort),
        throwsA(
          isA<PairingPayloadException>().having(
            (e) => e.code,
            'code',
            'INVALID_PORT',
          ),
        ),
      );

      final badCert = jsonEncode(<String, dynamic>{
        'v': 1,
        'device_id': 'pc-1',
        'pc_name': 'PC',
        'port': 17890,
        'token': 'tok',
        'cert_sha256': '1234',
        'ips': <String>['192.168.1.2'],
      });
      expect(
        () => QrPairingPayload.parse(badCert),
        throwsA(
          isA<PairingPayloadException>().having(
            (e) => e.code,
            'code',
            'INVALID_CERT_SHA256',
          ),
        ),
      );

      final missingIps = jsonEncode(<String, dynamic>{
        'v': 1,
        'device_id': 'pc-1',
        'pc_name': 'PC',
        'port': 17890,
        'token': 'tok',
        'cert_sha256': validSha256,
      });
      expect(
        () => QrPairingPayload.parse(missingIps),
        throwsA(
          isA<PairingPayloadException>().having(
            (e) => e.code,
            'code',
            'MISSING_IPS',
          ),
        ),
      );
    });
  });

  group('ProtocolEnvelope & AckMessage', () {
    test('round-trips valid envelope JSON', () {
      const env = ProtocolEnvelope(
        type: 'text_commit',
        msgId: 'msg-001',
        ts: 1700000000123,
        payload: <String, dynamic>{
          'text': 'Hello Taiwan',
          'mode': 'unicode',
          'append_enter': true,
        },
      );

      final decoded = ProtocolEnvelope.fromJsonString(env.toJsonString());
      expect(decoded.type, 'text_commit');
      expect(decoded.msgId, 'msg-001');
      expect(decoded.ts, 1700000000123);
      expect(decoded.payload['text'], 'Hello Taiwan');
      expect(decoded.payload['append_enter'], true);
    });

    test('rejects unknown envelope type and malformed ack status', () {
      expect(
        () => ProtocolEnvelope.fromJson(<String, dynamic>{
          'type': 'unknown_cmd',
          'msg_id': 'm1',
          'ts': 100,
        }),
        throwsFormatException,
      );

      expect(
        () => AckMessage.fromPayload(<String, dynamic>{
          'ref_msg_id': 'm1',
          'status': 'invalid_status',
        }),
        throwsFormatException,
      );

      final ack = AckMessage.fromPayload(<String, dynamic>{
        'ref_msg_id': 'm1',
        'status': 'dedup',
      });
      expect(ack.isSuccess, isTrue);
    });
  });

  group('PairedPc host ordering', () {
    test('places lastConnectedIp first without duplicates', () {
      const pc = PairedPc(
        deviceId: 'dev-1',
        pcName: 'PC',
        port: 17890,
        token: 'tok',
        certSha256: validSha256,
        ips: <String>['192.168.1.10', '192.168.1.20', '192.168.1.10'],
        lastConnectedIp: '192.168.1.20',
      );

      expect(pc.candidateWifiHosts(), <String>['192.168.1.20', '192.168.1.10']);
    });
  });
}
