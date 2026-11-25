/// The feedback rate-limit rules (SEC-RPT-008): a cooldown after each
/// submission and a cap per hourly window. Pure: no I/O, and the clock is a
/// parameter.
library;

import 'dart:math';

import '../core/constants.dart';

/// Submissions counted since [windowStart].
typedef HourWindow = ({int count, DateTime windowStart});

/// Whether a submission may proceed now, and if not, why.
sealed class RateLimitDecision {
  const RateLimitDecision();

  bool get allowed => this is RateLimitAllowed;

  /// How long until a submission is allowed again; zero when it is now.
  Duration retryAfter(DateTime now);
}

final class RateLimitAllowed extends RateLimitDecision {
  /// Submissions left in the hourly window, this one included.
  final int hourlyRemaining;
  const RateLimitAllowed(this.hourlyRemaining);

  @override
  Duration retryAfter(DateTime now) => Duration.zero;

  @override
  String toString() => 'allowed, $hourlyRemaining left this hour';
}

/// The previous submission was less than [kFeedbackCooldownSeconds] ago.
final class RateLimitCoolingDown extends RateLimitDecision {
  final int seconds;
  const RateLimitCoolingDown(this.seconds);

  @override
  Duration retryAfter(DateTime now) => Duration(seconds: seconds);

  @override
  String toString() => 'cooling down for ${seconds}s';
}

/// [kFeedbackMaxPerHour] submissions already fell in the window opened at
/// [windowStart].
final class RateLimitHourlyCapReached extends RateLimitDecision {
  final DateTime windowStart;
  const RateLimitHourlyCapReached(this.windowStart);

  @override
  Duration retryAfter(DateTime now) =>
      Duration(seconds: max(1, 3600 - now.difference(windowStart).inSeconds));

  @override
  String toString() => 'hourly cap reached in the window from $windowStart';
}

/// [stored] while it is under an hour old, otherwise a new empty window
/// opening at [now].
HourWindow liveHourWindow(HourWindow? stored, DateTime now) {
  if (stored != null) {
    // A negative age means the clock was set back; treat the window as
    // expired rather than live until real time catches up (#492).
    final ageMinutes = now.difference(stored.windowStart).inMinutes;
    if (ageMinutes >= 0 && ageMinutes < 60) return stored;
  }
  return (count: 0, windowStart: now);
}

/// Judges a submission at [now], given the time of the last one
/// ([lastSubmitMs], ms since epoch) and the stored hourly [window].
RateLimitDecision evaluateRateLimit({
  required int? lastSubmitMs,
  required HourWindow? window,
  required DateTime now,
}) {
  if (lastSubmitMs != null) {
    final elapsedSeconds = (now.millisecondsSinceEpoch - lastSubmitMs) ~/ 1000;
    // Negative after a clock rollback: no cooldown applies (#492).
    if (elapsedSeconds >= 0 && elapsedSeconds < kFeedbackCooldownSeconds) {
      return RateLimitCoolingDown(kFeedbackCooldownSeconds - elapsedSeconds);
    }
  }
  final live = liveHourWindow(window, now);
  if (live.count >= kFeedbackMaxPerHour) {
    return RateLimitHourlyCapReached(live.windowStart);
  }
  return RateLimitAllowed(kFeedbackMaxPerHour - live.count);
}

/// The hourly window once a submission at [now] is counted in it.
HourWindow windowAfterSubmission(HourWindow? stored, DateTime now) {
  final live = liveHourWindow(stored, now);
  return (count: live.count + 1, windowStart: live.windowStart);
}
