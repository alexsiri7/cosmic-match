import 'dart:async';
import 'dart:math' show Random;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../core/constants.dart';
import '../core/logger.dart';
import '../models/feedback_result.dart';
import '../models/pending_feedback.dart';
import 'feedback_policy.dart';
import 'feedback_queue.dart';
import 'feedback_worker_client.dart';
import 'rate_limit_service.dart';

class FeedbackService {
  static final _idRng = Random.secure();

  /// 128 random bits, hex — stable for the life of the queued item (#307).
  static String _newFeedbackId() =>
      List.generate(16, (_) => _idRng.nextInt(256).toRadixString(16).padLeft(2, '0')).join();

  /// Null when the configured URL is empty or not HTTPS; nothing is sent then.
  final FeedbackWorkerClient? _worker;
  final RateLimitService? _rateLimitService;
  final FeedbackQueue _queue;
  final Timer Function(Duration, void Function()) _createTimer;
  final DateTime Function() _now;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  Timer? _retryFlushTimer;
  bool _flushing = false;

  FeedbackService({
    required String workerUrl,
    http.Client? httpClient,
    RateLimitService? rateLimitService,
    FeedbackQueue queue = const FeedbackQueue(null),
    String workerHmacSecret = '',
    @visibleForTesting Timer Function(Duration, void Function())? createTimer,
    @visibleForTesting DateTime Function()? now,
  })  : _worker = _workerOrNull(
          workerUrl,
          httpClient ?? http.Client(),
          workerHmacSecret,
          now ?? DateTime.now,
        ),
        _rateLimitService = rateLimitService,
        _queue = queue,
        _createTimer = createTimer ?? Timer.new,
        _now = now ?? DateTime.now;

  // Defence in depth alongside network_security_config.xml (SEC-28): a
  // misconfigured FEEDBACK_WORKER_URL must never carry feedback over cleartext.
  static FeedbackWorkerClient? _workerOrNull(
    String workerUrl,
    http.Client httpClient,
    String hmacSecret,
    DateTime Function() now,
  ) {
    if (workerUrl.isEmpty) return null;
    final uri = Uri.tryParse(workerUrl);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
      gameLogger.e('FeedbackService: workerUrl is not an https URL — feedback disabled');
      return null;
    }
    return FeedbackWorkerClient(
      uri: uri,
      httpClient: httpClient,
      hmacSecret: hmacSecret,
      now: now,
    );
  }

  /// Start listening for connectivity changes to flush queued feedback.
  void listenConnectivity() {
    _connectivitySub = Connectivity().onConnectivityChanged.listen(
      (results) {
        if (!results.contains(ConnectivityResult.none)) {
          flushQueue();
        }
      },
      onError: (Object e, StackTrace s) {
        gameLogger.w('FeedbackService: connectivity stream error', error: e, stackTrace: s);
      },
    );
  }

  /// Cancel connectivity listener and any scheduled retry flush.
  void dispose() {
    _connectivitySub?.cancel();
    _retryFlushTimer?.cancel();
  }

  /// Submit feedback — attempts an immediate POST; queues locally on a
  /// retryable failure (network error, or an HTTP error other than
  /// 400/401/403) for [flushQueue]. An item the worker refused retryably is
  /// queued already backed off, with a flush scheduled for when it is due.
  ///
  /// The outcome is [FeedbackOutcome.sent] on 201, carrying the filed issue's
  /// number when the worker reports one in [kFeedbackIssuesRepo];
  /// [FeedbackOutcome.queued] when the item was stored for retry;
  /// [FeedbackOutcome.rateLimited] when the limiter refused before any POST;
  /// and [FeedbackOutcome.notSent] when the input or worker URL is invalid,
  /// the worker rejected it permanently (400/401/403), or it could not be
  /// stored for retry.
  Future<FeedbackResult> submit({
    required String type,
    required String message,
    required String screenshotB64,
    required String appVersion,
    required String os,
    required String device,
  }) async {
    // Log attempt (not content) for rate-limit analysis (SEC-RPT-008).
    gameLogger.d('FeedbackService.submit: attempt type=$type');
    final worker = _worker;
    if (worker == null) {
      gameLogger.w('FeedbackService.submit: no valid workerUrl — skipping');
      return _notSent;
    }

    final trimmed = message.trim();
    final trimmedLen = trimmed.length;
    switch (checkFeedbackMessage(trimmed)) {
      case FeedbackMessageCheck.tooShort:
        gameLogger.w(
          'FeedbackService.submit: message too short '
          '($trimmedLen < $kMinFeedbackMessageLength) — skipping',
        );
        return _notSent;
      case FeedbackMessageCheck.tooLong:
        gameLogger.w(
          'FeedbackService.submit: message too long '
          '($trimmedLen > $kMaxFeedbackMessageLength) — skipping',
        );
        return _notSent;
      case FeedbackMessageCheck.ok:
        break;
    }

    String effectiveScreenshot = screenshotB64;
    if (!screenshotFits(screenshotB64)) {
      gameLogger.w(
        'FeedbackService.submit: screenshot exceeds ${kMaxScreenshotB64Bytes}B '
        '(actual=${screenshotB64.length}) — omitting screenshot',
      );
      effectiveScreenshot = '';
    }

    final item = PendingFeedback(
      id: _newFeedbackId(),
      type: type,
      message: trimmed,
      screenshotB64: effectiveScreenshot,
      appVersion: appVersion,
      os: os,
      device: device,
      createdAt: _now(),
    );

    // Every POST is charged, even one that fails and is queued; otherwise
    // toggling connectivity bypasses the limiter (#306).
    if (await _rateLimitRefusal('submit') != null) {
      return (outcome: FeedbackOutcome.rateLimited, issueNumber: null);
    }
    switch (await worker.post(item)) {
      case WorkerAccepted(:final issueNumber):
        return (outcome: FeedbackOutcome.sent, issueNumber: issueNumber);
      case WorkerRejected():
        return _notSent;
      case WorkerUnreachable():
        return await _queue.add(item) ? _queued : _notSent;
      case WorkerRetryable(:final retryAfter):
        final backoff = backedOff(item, retryAfter, _now());
        if (!await _queue.add(backoff.item)) return _notSent;
        _scheduleRetryFlush(backoff.delay.inSeconds);
        return _queued;
    }
  }

  static const FeedbackResult _notSent =
      (outcome: FeedbackOutcome.notSent, issueNumber: null);
  static const FeedbackResult _queued =
      (outcome: FeedbackOutcome.queued, issueNumber: null);

  /// Returns the limiter's refusal, or null when the POST may proceed and has
  /// been charged to the limiter.
  Future<RateLimitStatus?> _rateLimitRefusal(String opLabel) async {
    final rl = _rateLimitService;
    if (rl == null) return null;
    final status = await rl.tryAcquire();
    if (status.allowed) return null;
    gameLogger.w(
      'FeedbackService.$opLabel: rate-limited — '
      'cooldown=${status.cooldownSeconds}s hourlyRemaining=${status.hourlyRemaining}',
    );
    return status;
  }

  /// Seconds until a submission is allowed again (cooldown or hourly cap;
  /// 0 = allowed).
  Future<int> remainingCooldownSeconds() async =>
      await _rateLimitService?.remainingCooldownSeconds() ?? 0;

  /// Flush queued items — called on connectivity change. Items older than
  /// [kFeedbackQueueTtlDays] are deleted unsent, as [expireOldItems] does at
  /// launch, so a long-running session cannot send them (#485). Items still
  /// backing off are skipped. Each POST is rate-limited like a direct
  /// submission; once the limiter refuses, the remaining items stay queued. A cooldown
  /// refusal schedules another flush for when it expires, so the queue keeps
  /// draining without a further connectivity event; an hourly-cap refusal
  /// waits for the next one.
  ///
  /// The flush stops at the first retryable failure. A network error or
  /// timeout leaves the item as it was, to be retried on the next
  /// connectivity event. A retryable worker response backs the item off
  /// (honouring `Retry-After`) and schedules a flush for when it is due; after
  /// [kFeedbackMaxAttempts] such responses the item is dropped (#327).
  Future<void> flushQueue() async {
    final worker = _worker;
    if (worker == null || _flushing) return;
    _flushing = true;
    gameLogger.d('FeedbackService.flushQueue');
    try {
      for (final key in await _queue.expireOlderThan(_ttlCutoff(kFeedbackQueueTtlDays))) {
        // Re-read: a concurrent submit may have dropped it to make room.
        final item = await _queue.read(key);
        if (item == null || !_isDue(item)) continue;
        if (!await _deliverQueued(worker, key, item)) break;
      }
    } finally {
      _flushing = false;
    }
  }

  bool _isDue(PendingFeedback item) {
    final due = item.nextRetryAt;
    return due == null || !due.isAfter(_now());
  }

  /// Posts the queued [item] and applies the outcome to the queue. Returns
  /// whether the flush may go on to the next item.
  Future<bool> _deliverQueued(
    FeedbackWorkerClient worker,
    Object key,
    PendingFeedback item,
  ) async {
    final refusal = await _rateLimitRefusal('flushQueue');
    if (refusal != null) {
      _scheduleRetryFlush(refusal.cooldownSeconds);
      return false;
    }
    switch (await worker.post(item)) {
      case WorkerAccepted() || WorkerRejected():
        await _queue.delete(key);
        return true;
      case WorkerUnreachable():
        return false;
      case WorkerRetryable(:final retryAfter):
        final backoff = backedOff(item, retryAfter, _now());
        if (backoff.item.attempts >= kFeedbackMaxAttempts) {
          gameLogger.w(
            'FeedbackService.flushQueue: dropping item key=$key '
            'after ${backoff.item.attempts} attempts',
          );
          await _queue.delete(key);
        } else {
          await _queue.put(key, backoff.item);
          _scheduleRetryFlush(backoff.delay.inSeconds);
        }
        return false;
    }
  }

  void _scheduleRetryFlush(int cooldownSeconds) {
    if (cooldownSeconds <= 0) return;
    _retryFlushTimer?.cancel();
    _retryFlushTimer = _createTimer(Duration(seconds: cooldownSeconds), flushQueue);
  }

  /// Clear all queued feedback items.
  Future<bool> clearQueue() async {
    gameLogger.d('FeedbackService.clearQueue');
    final cleared = await _queue.clear();
    if (cleared) gameLogger.i('FeedbackService.clearQueue: queue cleared');
    return cleared;
  }

  /// Remove items older than [ttlDays] or with invalid integrity.
  Future<void> expireOldItems(int ttlDays) async {
    gameLogger.d('FeedbackService.expireOldItems: ttlDays=$ttlDays');
    await _queue.expireOlderThan(_ttlCutoff(ttlDays));
  }

  DateTime _ttlCutoff(int ttlDays) => _now().subtract(Duration(days: ttlDays));
}
