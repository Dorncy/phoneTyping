import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:phone_typing/core/security.dart';

void main() {
  group('SHA-256 certificate pinning', () {
    final sampleDer = Uint8List.fromList(utf8.encode('abc'));
    // Standard FIPS 180-4 SHA-256 test vector for "abc".
    const expectedHex =
        'BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD';

    test('computes uppercase 64-character SHA-256 hex digest', () {
      final computed = computeCertSha256Hex(sampleDer);
      expect(computed, expectedHex);
      expect(computed.length, 64);
    });

    test('accepts matching fingerprint regardless of case, colons, or whitespace', () {
      final formatted =
          'ba:78:16:bf 8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
      expect(verifyCertFingerprint(sampleDer, expectedHex), isTrue);
      expect(verifyCertFingerprint(sampleDer, formatted), isTrue);
    });

    test('rejects single-character difference, empty inputs, and invalid lengths', () {
      final oneCharChanged = '${expectedHex.substring(0, 63)}E';
      expect(verifyCertFingerprint(sampleDer, oneCharChanged), isFalse);
      expect(verifyCertFingerprint(Uint8List(0), expectedHex), isFalse);
      expect(verifyCertFingerprint(sampleDer, ''), isFalse);
      expect(verifyCertFingerprint(sampleDer, expectedHex.substring(0, 62)), isFalse);
      expect(
        verifyCertFingerprint(sampleDer, '${expectedHex.substring(0, 63)}G'),
        isFalse,
      );
    });
  });
}
