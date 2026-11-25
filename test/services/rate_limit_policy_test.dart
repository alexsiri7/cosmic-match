import 'package:flutter_test/flutter_test.dart';
import 'package:cosmic_match/core/constants.dart';
import 'package:cosmic_match/services/rate_limit_policy.dart';

void main() {
  final now = DateTime(2026, 9, 25, 12);
  int msAgo(Duration ago) => now.subtract(ago).millisecondsSinceEpoch;
  HourWindow windowOf(int count, Duration age) =>
      (count: count, windowStart: now.subtract(age));

  group('evaluateRateLimit', () {
    test('allows the full hourly budget with no history', () {
      final decision =
          evaluateRateLimit(lastSubmitMs: null, window: null, now: now);
      expect(decision, isA<RateLimitAllowed>()
          .having((d) => d.hourlyRemaining, 'hourlyRemaining', kFeedbackMaxPerHour));
    });

    test('cools down for the rest of the cooldown after a submission', () {
      final decision = evaluateRateLimit(
        lastSubmitMs: msAgo(const Duration(seconds: 10)),
        window: windowOf(1, const Duration(seconds: 10)),
        now: now,
      );
      expect(decision, isA<RateLimitCoolingDown>()
          .having((d) => d.seconds, 'seconds', kFeedbackCooldownSeconds - 10));
    });

    test('the cooldown takes precedence over the hourly cap', () {
      final decision = evaluateRateLimit(
        lastSubmitMs: msAgo(const Duration(seconds: 10)),
        window: windowOf(kFeedbackMaxPerHour, const Duration(minutes: 30)),
        now: now,
      );
      expect(decision, isA<RateLimitCoolingDown>());
    });

    test('refuses at the hourly cap, naming the window start', () {
      final window = windowOf(kFeedbackMaxPerHour, const Duration(minutes: 30));
      final decision = evaluateRateLimit(
        lastSubmitMs: msAgo(const Duration(minutes: 5)),
        window: window,
        now: now,
      );
      expect(decision, isA<RateLimitHourlyCapReached>()
          .having((d) => d.windowStart, 'windowStart', window.windowStart));
    });

    test('an hour-old window no longer counts', () {
      final decision = evaluateRateLimit(
        lastSubmitMs: null,
        window: windowOf(kFeedbackMaxPerHour, const Duration(minutes: 60)),
        now: now,
      );
      expect(decision, isA<RateLimitAllowed>()
          .having((d) => d.hourlyRemaining, 'hourlyRemaining', kFeedbackMaxPerHour));
    });
  });

  group('retryAfter', () {
    test('is zero when allowed', () {
      expect(const RateLimitAllowed(3).retryAfter(now), Duration.zero);
    });

    test('is the cooldown left when cooling down', () {
      expect(const RateLimitCoolingDown(7).retryAfter(now),
          const Duration(seconds: 7));
    });

    test('is the time until the capped window is an hour old', () {
      final decision =
          RateLimitHourlyCapReached(now.subtract(const Duration(minutes: 20)));
      expect(decision.retryAfter(now), const Duration(minutes: 40));
    });

    test('is at least a second once the capped window has run out', () {
      final decision =
          RateLimitHourlyCapReached(now.subtract(const Duration(minutes: 61)));
      expect(decision.retryAfter(now), const Duration(seconds: 1));
    });
  });

  group('windowAfterSubmission', () {
    test('counts the submission in a live window', () {
      final window = windowOf(2, const Duration(minutes: 30));
      expect(windowAfterSubmission(window, now),
          (count: 3, windowStart: window.windowStart));
    });

    test('opens a new window at now when the stored one has expired', () {
      expect(windowAfterSubmission(windowOf(4, const Duration(minutes: 61)), now),
          (count: 1, windowStart: now));
    });

    test('opens a new window when the stored one starts in the future (#492)',
        () {
      final future = (count: 4, windowStart: now.add(const Duration(hours: 5)));
      expect(windowAfterSubmission(future, now), (count: 1, windowStart: now));
    });
  });
}
