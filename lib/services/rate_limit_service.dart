import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../core/constants.dart';
import '../core/logger.dart';
import 'rate_limit_policy.dart';

/// The string key-value storage [RateLimitService] keeps its state in.
abstract interface class RateLimitStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

/// [RateLimitStore] backed by [FlutterSecureStorage].
final class SecureRateLimitStore implements RateLimitStore {
  final FlutterSecureStorage _storage;
  const SecureRateLimitStore([this._storage = const FlutterSecureStorage()]);

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);
}

/// Client-side rate limiter for feedback submissions (SEC-RPT-008).
///
/// Loads and saves the limiter's state in a [RateLimitStore] and leaves the
/// limits themselves to [evaluateRateLimit]. On any storage error the limiter
/// fails open — legitimate users are never silently blocked due to a storage
/// fault.
class RateLimitService {
  static const _keyLastSubmit = 'feedback_last_submit_ms';
  static const _keyHourWindow = 'feedback_hour_window';

  final RateLimitStore _store;
  final DateTime Function() _now;

  /// Completes when the last [tryAcquire] has finished; each one waits for it.
  Future<void> _lastAcquire = Future.value();

  RateLimitService({
    RateLimitStore store = const SecureRateLimitStore(),
    @visibleForTesting DateTime Function()? now,
  })  : _store = store,
        _now = now ?? DateTime.now;

  Future<int?> _readLastSubmitMs() async {
    final value = await _store.read(_keyLastSubmit);
    return value == null ? null : int.tryParse(value);
  }

  /// The stored hourly window, or null when there is none or it is malformed.
  Future<HourWindow?> _readHourWindow() async {
    final windowJson = await _store.read(_keyHourWindow);
    if (windowJson == null) return null;
    try {
      final map = jsonDecode(windowJson) as Map<String, dynamic>;
      final windowStart = DateTime.tryParse(map['windowStart'] as String? ?? '');
      final count = map['count'] as int?;
      if (windowStart != null && count != null) {
        return (count: count, windowStart: windowStart);
      }
    } catch (e) {
      gameLogger.d('RateLimitService: malformed hour-window JSON — resetting', error: e);
    }
    return null;
  }

  /// Whether a submission is currently allowed.
  Future<RateLimitDecision> checkStatus() async {
    try {
      return evaluateRateLimit(
        lastSubmitMs: await _readLastSubmitMs(),
        window: await _readHourWindow(),
        now: _now(),
      );
    } catch (e, stack) {
      gameLogger.w('RateLimitService.checkStatus: storage error — failing open',
          error: e, stackTrace: stack);
      return const RateLimitAllowed(kFeedbackMaxPerHour);
    }
  }

  /// Checks the limits and, when allowed, records the submission before
  /// returning, so the returned decision is a claim on that submission.
  ///
  /// Calls run one at a time: [checkStatus] and the record both await
  /// storage, so two overlapping callers (a direct submit and a queue flush)
  /// could otherwise both read the same "allowed" state before either
  /// records (#491).
  Future<RateLimitDecision> tryAcquire() {
    final acquired = _lastAcquire.then((_) => _checkAndRecord());
    _lastAcquire = acquired;
    return acquired;
  }

  Future<RateLimitDecision> _checkAndRecord() async {
    final decision = await checkStatus();
    if (decision.allowed) await _recordSubmission();
    return decision;
  }

  /// Updates the cooldown timestamp and hourly count.
  Future<void> _recordSubmission() async {
    try {
      final now = _now();
      await _store.write(_keyLastSubmit, now.millisecondsSinceEpoch.toString());

      final window = windowAfterSubmission(await _readHourWindow(), now);
      await _store.write(
        _keyHourWindow,
        jsonEncode({
          'count': window.count,
          'windowStart': window.windowStart.toIso8601String(),
        }),
      );
    } catch (e, stack) {
      gameLogger.w('RateLimitService._recordSubmission: storage error',
          error: e, stackTrace: stack);
    }
  }

  /// Seconds until a submission is allowed again (cooldown or hourly cap;
  /// 0 = allowed).
  Future<int> remainingCooldownSeconds() async =>
      (await checkStatus()).retryAfter(_now()).inSeconds;
}
