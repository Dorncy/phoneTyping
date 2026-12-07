import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'models.dart';
import 'security.dart';

/**
 * Abstract WebSocket transport client interface for dependency injection and testing.
 */
abstract class TransportClient {
  /**
   * Stream of incoming validated protocol envelopes from the remote peer.
   */
  Stream<ProtocolEnvelope> get messages;

  /**
   * Future that completes when the underlying transport closes.
   */
  Future<void> get done;

  /**
   * Returns true while the transport socket remains open for writing.
   */
  bool get isOpen;

  /**
   * Sends a protocol envelope over the transport.
   */
  Future<void> send(ProtocolEnvelope envelope);

  /**
   * Gracefully closes the transport connection.
   */
  Future<void> close();
}

/**
 * Factory function signature used by ConnectionManager to establish a pinned WSS transport.
 */
typedef TransportConnector =
    Future<TransportClient> Function({
      required String host,
      required int port,
      required String expectedCertSha256,
      required Duration timeout,
    });

/**
 * Secure WebSocket transport implementing strict SHA-256 certificate pinning independent of IP SANs.
 */
class WssTransportClient implements TransportClient {
  WssTransportClient._(this._socket, this._httpClient) {
    _subscription = _socket.listen(
      _handleRawData,
      onError: (Object error, StackTrace stackTrace) {
        developer.log(
          'WSS stream error: $error',
          name: 'phoneTyping.wss',
          error: error,
          stackTrace: stackTrace,
        );
        _completeDone();
      },
      onDone: _completeDone,
      cancelOnError: false,
    );
  }

  final WebSocket _socket;
  final HttpClient _httpClient;
  final StreamController<ProtocolEnvelope> _messageController =
      StreamController<ProtocolEnvelope>.broadcast();
  final Completer<void> _doneCompleter = Completer<void>();
  StreamSubscription<dynamic>? _subscription;
  bool _closed = false;

  /**
   * Connects to `wss://<host>:<port>/ws` and enforces SHA-256 certificate pinning via badCertificateCallback.
   */
  static Future<WssTransportClient> connect({
    required String host,
    required int port,
    required String expectedCertSha256,
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final normalizedExpected = normalizeFingerprint(expectedCertSha256);
    if (!isValidSha256Hex(normalizedExpected)) {
      throw const FormatException('Expected SHA-256 fingerprint is invalid');
    }

    final securityContext = SecurityContext(withTrustedRoots: false);
    final httpClient = HttpClient(context: securityContext)
      ..connectionTimeout = timeout;
    httpClient.badCertificateCallback =
        (X509Certificate cert, String certHost, int certPort) {
          final matched = verifyCertFingerprint(cert.der, normalizedExpected);
          if (!matched) {
            developer.log(
              'Certificate pinning mismatch for $certHost:$certPort',
              name: 'phoneTyping.wss',
            );
          }
          return matched;
        };

    final uri = Uri(
      scheme: 'wss',
      host: host,
      port: port,
      path: '/ws',
    );

    try {
      final socket = await WebSocket.connect(
        uri.toString(),
        customClient: httpClient,
      ).timeout(timeout);
      return WssTransportClient._(socket, httpClient);
    } catch (error) {
      httpClient.close(force: true);
      rethrow;
    }
  }

  void _handleRawData(dynamic raw) {
    if (raw is! String) {
      return;
    }
    try {
      final envelope = ProtocolEnvelope.fromJsonString(raw);
      if (!_messageController.isClosed) {
        _messageController.add(envelope);
      }
    } catch (error) {
      developer.log(
        'Ignored malformed protocol message: $error',
        name: 'phoneTyping.wss',
      );
    }
  }

  void _completeDone() {
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete();
    }
  }

  @override
  Stream<ProtocolEnvelope> get messages => _messageController.stream;

  @override
  Future<void> get done => _doneCompleter.future;

  @override
  bool get isOpen => !_closed && _socket.readyState == WebSocket.open;

  @override
  Future<void> send(ProtocolEnvelope envelope) async {
    if (!isOpen) {
      throw StateError('Cannot send message on a closed WSS transport');
    }
    _socket.add(envelope.toJsonString());
  }

  @override
  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    await _subscription?.cancel();
    try {
      await _socket.close(WebSocketStatus.normalClosure, 'client_closed');
    } catch (_) {
      // Ignore socket close errors during teardown.
    }
    _httpClient.close(force: true);
    _completeDone();
    if (!_messageController.isClosed) {
      await _messageController.close();
    }
  }
}
