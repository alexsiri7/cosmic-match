import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:cosmic_match/core/constants.dart';
import 'package:cosmic_match/services/rate_limit_service.dart';

import 'throwing_storage.dart';

void main() {
  group('RateLimitService', () {
    final fixedNow = DateTime(2026, 9, 25, 12);
    late Map<String, String> storage;
    late RateLimitService service;

    setUp(() {
      storage = {};
      service = RateLimitService(testStorage: storage, now: () => fixedNow);
    });

    test('checkStatus returns allowed when storage is empty', () async {
      final status = await service.checkStatus();
      expect(status.allowed, isTrue);
      expect(status.cooldownSeconds, 0);
      expect(status.hourlyRemaining, kFeedbackMaxPerHour);
    });

    test('checkStatus returns not-allowed when within cooldown window',
        () async {
      // Simulate a submission 10 seconds ago.
      storage['feedback_last_submit_ms'] = fixedNow
          .subtract(const Duration(seconds: 10))
          .millisecondsSinceEpoch
          .toString();

      final status = await service.checkStatus();
      expect(status.allowed, isFalse);
      expect(status.cooldownSeconds, 20);
    });

    test('checkStatus returns allowed when cooldown has elapsed', () async {
      storage['feedback_last_submit_ms'] = fixedNow
          .subtract(const Duration(seconds: kFeedbackCooldownSeconds + 1))
          .millisecondsSinceEpoch
          .toString();

      final status = await service.checkStatus();
      expect(status.allowed, isTrue);
      expect(status.cooldownSeconds, 0);
    });

    test('checkStatus cooldownSeconds is the correct remaining value',
        () async {
      final submittedAt = fixedNow.subtract(const Duration(seconds: 20));
      storage['feedback_last_submit_ms'] =
          submittedAt.millisecondsSinceEpoch.toString();

      final status = await service.checkStatus();
      // 10 seconds remaining (30 - 20).
      expect(status.cooldownSeconds, 10);
    });

    test('checkStatus returns not-allowed when hourly cap reached', () async {
      // No cooldown active.
      storage['feedback_last_submit_ms'] = fixedNow
          .subtract(const Duration(seconds: kFeedbackCooldownSeconds + 1))
          .millisecondsSinceEpoch
          .toString();
      // Hourly window with max submissions.
      storage['feedback_hour_window'] = jsonEncode({
        'count': kFeedbackMaxPerHour,
        'windowStart': fixedNow
            .subtract(const Duration(minutes: 30))
            .toIso8601String(),
      });

      final status = await service.checkStatus();
      expect(status.allowed, isFalse);
      expect(status.cooldownSeconds, 0);
      expect(status.hourlyRemaining, 0);
    });

    test('checkStatus returns allowed after hourly window resets', () async {
      // No cooldown.
      storage['feedback_last_submit_ms'] = fixedNow
          .subtract(const Duration(seconds: kFeedbackCooldownSeconds + 1))
          .millisecondsSinceEpoch
          .toString();
      // Stale window (older than 1 hour).
      storage['feedback_hour_window'] = jsonEncode({
        'count': kFeedbackMaxPerHour,
        'windowStart': fixedNow
            .subtract(const Duration(minutes: 61))
            .toIso8601String(),
      });

      final status = await service.checkStatus();
      expect(status.allowed, isTrue);
      expect(status.hourlyRemaining, kFeedbackMaxPerHour);
    });

    test('tryAcquire records the submission when allowed', () async {
      final status = await service.tryAcquire();
      expect(status.allowed, isTrue);
      expect(
        storage['feedback_last_submit_ms'],
        fixedNow.millisecondsSinceEpoch.toString(),
      );
      final window =
          jsonDecode(storage['feedback_hour_window']!) as Map<String, dynamic>;
      expect(window['count'], 1);
    });

    test('tryAcquire records nothing when refused', () async {
      final lastMs = fixedNow
          .subtract(const Duration(seconds: 10))
          .millisecondsSinceEpoch
          .toString();
      storage['feedback_last_submit_ms'] = lastMs;

      final status = await service.tryAcquire();
      expect(status.allowed, isFalse);
      expect(storage['feedback_last_submit_ms'], lastMs);
      expect(storage.containsKey('feedback_hour_window'), isFalse);
    });

    test('tryAcquire increments the hourly count of a live window', () async {
      final windowStart =
          fixedNow.subtract(const Duration(minutes: 30)).toIso8601String();
      storage['feedback_hour_window'] =
          jsonEncode({'count': 2, 'windowStart': windowStart});

      await service.tryAcquire();
      final window =
          jsonDecode(storage['feedback_hour_window']!) as Map<String, dynamic>;
      expect(window, {'count': 3, 'windowStart': windowStart});
    });

    test('tryAcquire resets hourly count when window is stale', () async {
      storage['feedback_hour_window'] = jsonEncode({
        'count': 4,
        'windowStart': fixedNow
            .subtract(const Duration(minutes: 61))
            .toIso8601String(),
      });

      await service.tryAcquire();
      final window =
          jsonDecode(storage['feedback_hour_window']!) as Map<String, dynamic>;
      expect(window['count'], 1);
    });

    test('overlapping tryAcquire calls admit only one submission (#491)',
        () async {
      final statuses = await Future.wait([
        service.tryAcquire(),
        service.tryAcquire(),
      ]);

      expect(statuses.where((s) => s.allowed), hasLength(1));
      final window =
          jsonDecode(storage['feedback_hour_window']!) as Map<String, dynamic>;
      expect(window['count'], 1);
    });

    test('checkStatus tolerates malformed stored values', () async {
      // Corrupt the last-submit value (non-numeric).
      storage['feedback_last_submit_ms'] = 'not-a-number';
      // Corrupt the hour window (non-JSON).
      storage['feedback_hour_window'] = '{broken';

      final status = await service.checkStatus();
      // Non-numeric lastMs is handled by int.tryParse returning null,
      // and broken JSON is caught — both should still allow.
      expect(status.allowed, isTrue);
    });

    test('remainingCooldownSeconds returns 0 when no cooldown active',
        () async {
      final secs = await service.remainingCooldownSeconds();
      expect(secs, 0);
    });

    test('remainingCooldownSeconds returns positive value when in cooldown',
        () async {
      storage['feedback_last_submit_ms'] = fixedNow
          .subtract(const Duration(seconds: 5))
          .millisecondsSinceEpoch
          .toString();

      final secs = await service.remainingCooldownSeconds();
      expect(secs, 25);
    });

    test(
        'remainingCooldownSeconds returns the time until the hourly window '
        'resets when capped', () async {
      storage['feedback_hour_window'] = jsonEncode({
        'count': kFeedbackMaxPerHour,
        'windowStart': fixedNow
            .subtract(const Duration(minutes: 20))
            .toIso8601String(),
      });

      final secs = await service.remainingCooldownSeconds();
      expect(secs, 2400);
    });

    test('checkStatus fails open when storage read throws', () async {
      final throwingService =
          RateLimitService(testStorage: ThrowingStorage(), now: () => fixedNow);

      final status = await throwingService.checkStatus();
      expect(status.allowed, isTrue);
      expect(status.cooldownSeconds, 0);
      expect(status.hourlyRemaining, kFeedbackMaxPerHour);
    });

    test('tryAcquire fails open when storage throws', () async {
      final throwingService =
          RateLimitService(testStorage: ThrowingStorage(), now: () => fixedNow);

      final status = await throwingService.tryAcquire();
      expect(status.allowed, isTrue);
    });

    test('checkStatus allowed when elapsed equals the cooldown exactly',
        () async {
      storage['feedback_last_submit_ms'] = fixedNow
          .subtract(const Duration(seconds: kFeedbackCooldownSeconds))
          .millisecondsSinceEpoch
          .toString();

      final status = await service.checkStatus();
      expect(status.allowed, isTrue);
      expect(status.cooldownSeconds, 0);
    });

    test('checkStatus blocked with 1 second remaining just under the cooldown',
        () async {
      storage['feedback_last_submit_ms'] = fixedNow
          .subtract(Duration(milliseconds: kFeedbackCooldownSeconds * 1000 - 1))
          .millisecondsSinceEpoch
          .toString();

      final status = await service.checkStatus();
      expect(status.allowed, isFalse);
      expect(status.cooldownSeconds, 1);
    });

    test('checkStatus hourly window exactly 60 minutes old is reset', () async {
      storage['feedback_last_submit_ms'] = fixedNow
          .subtract(const Duration(seconds: kFeedbackCooldownSeconds + 1))
          .millisecondsSinceEpoch
          .toString();
      storage['feedback_hour_window'] = jsonEncode({
        'count': kFeedbackMaxPerHour,
        'windowStart':
            fixedNow.subtract(const Duration(minutes: 60)).toIso8601String(),
      });

      final status = await service.checkStatus();
      expect(status.allowed, isTrue);
      expect(status.hourlyRemaining, kFeedbackMaxPerHour);
    });

    test('checkStatus one submission below the hourly cap is still allowed',
        () async {
      storage['feedback_last_submit_ms'] = fixedNow
          .subtract(const Duration(seconds: kFeedbackCooldownSeconds + 1))
          .millisecondsSinceEpoch
          .toString();
      storage['feedback_hour_window'] = jsonEncode({
        'count': kFeedbackMaxPerHour - 1,
        'windowStart':
            fixedNow.subtract(const Duration(minutes: 30)).toIso8601String(),
      });

      final status = await service.checkStatus();
      expect(status.allowed, isTrue);
      expect(status.hourlyRemaining, 1);
    });

    test('checkStatus resets the hourly window after a clock rollback (#492)',
        () async {
      storage['feedback_last_submit_ms'] = fixedNow
          .subtract(const Duration(seconds: kFeedbackCooldownSeconds + 1))
          .millisecondsSinceEpoch
          .toString();
      storage['feedback_hour_window'] = jsonEncode({
        'count': kFeedbackMaxPerHour,
        'windowStart': fixedNow.add(const Duration(hours: 5)).toIso8601String(),
      });

      final status = await service.checkStatus();
      expect(status.allowed, isTrue);
      expect(status.hourlyRemaining, kFeedbackMaxPerHour);
    });

    test('tryAcquire starts a fresh window after a clock rollback (#492)',
        () async {
      storage['feedback_hour_window'] = jsonEncode({
        'count': kFeedbackMaxPerHour,
        'windowStart': fixedNow.add(const Duration(hours: 5)).toIso8601String(),
      });

      await service.tryAcquire();

      final window =
          jsonDecode(storage['feedback_hour_window']!) as Map<String, dynamic>;
      expect(window['count'], 1);
      expect(window['windowStart'], fixedNow.toIso8601String());
    });

    test('checkStatus applies no cooldown after a clock rollback (#492)',
        () async {
      storage['feedback_last_submit_ms'] = fixedNow
          .add(const Duration(hours: 5))
          .millisecondsSinceEpoch
          .toString();

      final status = await service.checkStatus();
      expect(status.allowed, isTrue);
      expect(status.cooldownSeconds, 0);
    });
  });
}
