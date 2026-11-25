/// The single authority on which feedback input may be sent and how a refused
/// submission is retried. Pure: no I/O, and the clock is a parameter.
library;

import 'dart:io' show HttpDate, HttpException;

import '../core/constants.dart';
import '../models/pending_feedback.dart';

/// Why a feedback description cannot be sent, judged on its trimmed length.
enum FeedbackMessageCheck { ok, tooShort, tooLong }

FeedbackMessageCheck checkFeedbackMessage(String message) {
  final length = message.trim().length;
  if (length < kMinFeedbackMessageLength) return FeedbackMessageCheck.tooShort;
  if (length > kMaxFeedbackMessageLength) return FeedbackMessageCheck.tooLong;
  return FeedbackMessageCheck.ok;
}

/// Whether a base64 screenshot is small enough to send; one that is not is
/// left out of the report rather than refusing it.
bool screenshotFits(String screenshotB64) =>
    screenshotB64.length <= kMaxScreenshotB64Bytes;

/// [item] after one more retryable worker response, due again after
/// exponential backoff from [kFeedbackRetryBaseSeconds]. [retryAfter] can
/// only lengthen the delay; [kFeedbackRetryMaxSeconds] bounds it.
({PendingFeedback item, Duration delay}) backedOff(
  PendingFeedback item,
  Duration? retryAfter,
  DateTime now,
) {
  final attempts = item.attempts + 1;
  var seconds = kFeedbackRetryBaseSeconds << (attempts.clamp(1, 20) - 1);
  if (retryAfter != null && retryAfter.inSeconds > seconds) {
    seconds = retryAfter.inSeconds;
  }
  final delay = Duration(seconds: seconds.clamp(0, kFeedbackRetryMaxSeconds));
  return (item: item.afterFailedAttempt(now.add(delay)), delay: delay);
}

/// A `Retry-After` value as delta-seconds or an HTTP-date; null when absent
/// or unparseable.
Duration? parseRetryAfter(String? value, DateTime now) {
  if (value == null) return null;
  final seconds = int.tryParse(value.trim());
  if (seconds != null) return seconds >= 0 ? Duration(seconds: seconds) : null;
  try {
    final wait = HttpDate.parse(value).difference(now);
    return wait.isNegative ? Duration.zero : wait;
  } on HttpException {
    return null;
  }
}
