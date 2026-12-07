import 'dart:math';

/**
 * Deterministic exponential backoff calculator with injectable Random jitter.
 */
class BackoffPolicy {
  /**
   * Creates a BackoffPolicy with default steps 0.5s -> 1s -> 2s -> 4s -> 5s.
   */
  BackoffPolicy({
    List<int> baseDelaysMs = const <int>[500, 1000, 2000, 4000, 5000],
    this.jitterRatio = 0.15,
    Random? random,
  }) : assert(baseDelaysMs.isNotEmpty),
       assert(jitterRatio >= 0.0 && jitterRatio <= 0.5),
       _baseDelaysMs = List<int>.unmodifiable(baseDelaysMs),
       _random = random ?? Random();

  final List<int> _baseDelaysMs;
  final double jitterRatio;
  final Random _random;
  int _attempt = 0;

  /**
   * Returns the current zero-based attempt count.
   */
  int get attempt => _attempt;

  /**
   * Computes the delay for the given zero-based attempt index with deterministic jitter.
   */
  Duration delayForAttempt(int attemptIndex) {
    final clampedIndex = attemptIndex < 0
        ? 0
        : (attemptIndex >= _baseDelaysMs.length
              ? _baseDelaysMs.length - 1
              : attemptIndex);
    final baseMs = _baseDelaysMs[clampedIndex];
    if (jitterRatio == 0.0) {
      return Duration(milliseconds: baseMs);
    }
    final offsetRatio = (_random.nextDouble() * 2.0 - 1.0) * jitterRatio;
    final adjustedMs = max(100, (baseMs * (1.0 + offsetRatio)).round());
    return Duration(milliseconds: adjustedMs);
  }

  /**
   * Returns the next backoff delay and increments the internal attempt counter.
   */
  Duration nextDelay() {
    final delay = delayForAttempt(_attempt);
    _attempt++;
    return delay;
  }

  /**
   * Resets the attempt counter back to zero after a successful connection.
   */
  void reset() {
    _attempt = 0;
  }
}
