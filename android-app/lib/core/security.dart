import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/**
 * Computes the uppercase 64-character hexadecimal SHA-256 fingerprint of a DER-encoded X.509 certificate.
 */
String computeCertSha256Hex(Uint8List der) {
  final digest = sha256.convert(der);
  final buffer = StringBuffer();
  for (final byte in digest.bytes) {
    buffer.write(byte.toRadixString(16).padLeft(2, '0').toUpperCase());
  }
  return buffer.toString();
}

/**
 * Normalizes a SHA-256 fingerprint string by removing whitespace and colons and converting to uppercase.
 */
String normalizeFingerprint(String raw) {
  return raw.replaceAll(RegExp(r'[\s:]+'), '').toUpperCase();
}

/**
 * Returns true when the given string is a valid 64-character uppercase hexadecimal SHA-256 digest.
 */
bool isValidSha256Hex(String value) {
  if (value.length != 64) {
    return false;
  }
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    final isDigit = code >= 0x30 && code <= 0x39;
    final isUpperHex = code >= 0x41 && code <= 0x46;
    if (!isDigit && !isUpperHex) {
      return false;
    }
  }
  return true;
}

/**
 * Compares two ASCII strings in constant time to prevent timing leaks.
 */
bool constantTimeEquals(String a, String b) {
  if (a.length != b.length) {
    return false;
  }
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return diff == 0;
}

/**
 * Strictly verifies that the DER certificate matches the expected SHA-256 fingerprint using constant-time comparison.
 */
bool verifyCertFingerprint(Uint8List der, String expectedHex) {
  if (der.isEmpty) {
    return false;
  }
  final normalizedExpected = normalizeFingerprint(expectedHex);
  if (!isValidSha256Hex(normalizedExpected)) {
    return false;
  }
  final actualHex = computeCertSha256Hex(der);
  return constantTimeEquals(actualHex, normalizedExpected);
}
