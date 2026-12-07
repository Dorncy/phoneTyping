import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:phone_typing/core/backoff.dart';

void main() {
  group('BackoffPolicy', () {
    test('follows exact 0.5s -> 1s -> 2s -> 4s -> 5s cap without jitter', () {
      final policy = BackoffPolicy(jitterRatio: 0.0);

      expect(policy.nextDelay(), const Duration(milliseconds: 500));
      expect(policy.nextDelay(), const Duration(milliseconds: 1000));
      expect(policy.nextDelay(), const Duration(milliseconds: 2000));
      expect(policy.nextDelay(), const Duration(milliseconds: 4000));
      expect(policy.nextDelay(), const Duration(milliseconds: 5000));
      expect(policy.nextDelay(), const Duration(milliseconds: 5000));

      policy.reset();
      expect(policy.attempt, 0);
      expect(policy.nextDelay(), const Duration(milliseconds: 500));
    });

    test('produces identical deterministic jitter sequence with fixed Random seed', () {
      final policyA = BackoffPolicy(jitterRatio: 0.15, random: Random(2026));
      final policyB = BackoffPolicy(jitterRatio: 0.15, random: Random(2026));

      final seqA = List<Duration>.generate(6, (_) => policyA.nextDelay());
      final seqB = List<Duration>.generate(6, (_) => policyB.nextDelay());

      expect(seqA, seqB);
      expect(seqA[0].inMilliseconds, inInclusiveRange(425, 575));
      expect(seqA[4].inMilliseconds, inInclusiveRange(4250, 5750));
    });
  });
}
