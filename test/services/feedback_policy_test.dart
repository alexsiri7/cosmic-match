import 'dart:io' show HttpDate;

import 'package:flutter_test/flutter_test.dart';
import 'package:cosmic_match/core/constants.dart';
import 'package:cosmic_match/models/pending_feedback.dart';
import 'package:cosmic_match/services/feedback_policy.dart';

void main() {
  group('checkFeedbackMessage', () {
    test('judges the trimmed length against both bounds', () {
      final min = 'a' * kMinFeedbackMessageLength;
      final max = 'a' * kMaxFeedbackMessageLength;
      expect(checkFeedbackMessage(min), FeedbackMessageCheck.ok);
      expect(checkFeedbackMessage(max), FeedbackMessageCheck.ok);
      expect(checkFeedbackMessage('  ${min.substring(1)}  '), FeedbackMessageCheck.tooShort);
      expect(checkFeedbackMessage('  $max  '), FeedbackMessageCheck.ok);
      expect(checkFeedbackMessage('${max}a'), FeedbackMessageCheck.tooLong);
    });
  });

  group('screenshotFits', () {
    test('accepts up to kMaxScreenshotB64Bytes', () {
      expect(screenshotFits(''), isTrue);
      expect(screenshotFits('A' * kMaxScreenshotB64Bytes), isTrue);
      expect(screenshotFits('A' * (kMaxScreenshotB64Bytes + 1)), isFalse);
    });
  });

  group('backedOff', () {
    final now = DateTime.utc(2026, 1, 1);
    PendingFeedback item({int attempts = 0}) => PendingFeedback(
          id: 'id',
          type: 'bug',
          message: 'message',
          screenshotB64: '',
          appVersion: '1.0.0',
          os: 'android',
          device: 'device',
          createdAt: now,
          attempts: attempts,
        );

    test('doubles from kFeedbackRetryBaseSeconds per attempt', () {
      for (final (attempts, multiple) in [(0, 1), (1, 2), (2, 4)]) {
        final result = backedOff(item(attempts: attempts), null, now);
        final delay = Duration(seconds: kFeedbackRetryBaseSeconds * multiple);
        expect(result.delay, delay);
        expect(result.item.attempts, attempts + 1);
        expect(result.item.nextRetryAt, now.add(delay));
      }
    });

    test('caps the delay at kFeedbackRetryMaxSeconds', () {
      expect(
        backedOff(item(attempts: 30), null, now).delay,
        const Duration(seconds: kFeedbackRetryMaxSeconds),
      );
      expect(
        backedOff(item(), const Duration(days: 30), now).delay,
        const Duration(seconds: kFeedbackRetryMaxSeconds),
      );
    });

    test('Retry-After only lengthens the delay', () {
      const longer = Duration(seconds: kFeedbackRetryBaseSeconds * 3);
      expect(backedOff(item(), longer, now).delay, longer);
      expect(
        backedOff(item(), const Duration(seconds: 1), now).delay,
        const Duration(seconds: kFeedbackRetryBaseSeconds),
      );
    });
  });

  group('parseRetryAfter', () {
    final now = DateTime.utc(2026, 1, 1, 12);

    test('reads delta-seconds', () {
      expect(parseRetryAfter(' 120 ', now), const Duration(seconds: 120));
      expect(parseRetryAfter('0', now), Duration.zero);
      expect(parseRetryAfter('-5', now), isNull);
    });

    test('reads an HTTP-date relative to now, never negative', () {
      final later = now.add(const Duration(minutes: 10));
      expect(parseRetryAfter(HttpDate.format(later), now), const Duration(minutes: 10));
      final earlier = now.subtract(const Duration(minutes: 10));
      expect(parseRetryAfter(HttpDate.format(earlier), now), Duration.zero);
    });

    test('is null when absent or unparseable', () {
      expect(parseRetryAfter(null, now), isNull);
      expect(parseRetryAfter('soon', now), isNull);
    });
  });
}
