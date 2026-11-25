import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:cosmic_match/core/constants.dart';
import 'package:cosmic_match/core/crc_integrity.dart';
import 'package:cosmic_match/models/feedback_result.dart';
import 'package:cosmic_match/models/pending_feedback.dart';
import 'package:cosmic_match/services/feedback_service.dart';
import 'package:cosmic_match/services/feedback_worker_client.dart' show feedbackIssueNumber;
import 'package:cosmic_match/services/rate_limit_service.dart';

import 'throwing_storage.dart';

final _testKey = List<int>.generate(32, (i) => i);
final _testCipher = HiveAesCipher(List<int>.generate(32, (i) => i + 100));

/// Holds the first [checkStatus] open until a second one starts (or a short
/// timeout passes), so a check and charge split into separate calls would let
/// both callers read the same "allowed" state.
class _OverlapProbeRateLimiter extends RateLimitService {
  _OverlapProbeRateLimiter({required super.now}) : super(testStorage: {});

  final _secondCheck = Completer<void>();
  var _checks = 0;

  @override
  Future<RateLimitStatus> checkStatus() async {
    if (++_checks == 1) {
      await Future.any([
        _secondCheck.future,
        Future<void>.delayed(const Duration(milliseconds: 200)),
      ]);
    } else if (!_secondCheck.isCompleted) {
      _secondCheck.complete();
    }
    return super.checkStatus();
  }
}

class _FakeTimer implements Timer {
  bool cancelled = false;

  @override
  void cancel() => cancelled = true;

  @override
  bool get isActive => !cancelled;

  @override
  int get tick => 0;
}

void main() {
  group('PendingFeedback', () {
    test('toMap/fromMap round-trips correctly', () {
      final now = DateTime(2025, 1, 15, 10, 30);
      final original = PendingFeedback(
        id: 'test-1',
        type: 'bug',
        message: 'Something broke',
        screenshotB64: 'abc123',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel 7',
        createdAt: now,
      );

      final map = original.toMap(_testKey);
      final restored = PendingFeedback.fromMap(map);

      expect(restored.id, original.id);
      expect(restored.type, original.type);
      expect(restored.message, original.message);
      expect(restored.screenshotB64, original.screenshotB64);
      expect(restored.appVersion, original.appVersion);
      expect(restored.os, original.os);
      expect(restored.device, original.device);
      expect(restored.createdAt, original.createdAt);
    });

    test('toMap stores createdAt as ISO 8601 string', () {
      final item = PendingFeedback(
        id: 'test-2',
        type: 'feature',
        message: 'Add dark mode',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel 7',
        createdAt: DateTime(2025, 3, 1),
      );

      final map = item.toMap(_testKey);
      expect(map['createdAt'], isA<String>());
      expect(DateTime.parse(map['createdAt'] as String), item.createdAt);
    });

    test('toMap includes all fields', () {
      final item = PendingFeedback(
        id: 'test-3',
        type: 'other',
        message: 'msg',
        screenshotB64: 'data',
        appVersion: '2.0.0+5',
        os: 'ios',
        device: 'iPhone 15',
        createdAt: DateTime(2025, 6, 1),
      );

      final map = item.toMap(_testKey);
      expect(map.keys, containsAll([
        'id', 'type', 'message', 'screenshotB64',
        'appVersion', 'os', 'device', 'createdAt',
      ]));
    });
  });

  group('feedbackIssueNumber', () {
    const base = 'https://github.com/$kFeedbackIssuesRepo/issues';

    test('returns the number of an issue in the feedback repo', () {
      expect(feedbackIssueNumber('$base/42'), 42);
    });

    for (final (label, url) in [
      ('null', null),
      ('empty', ''),
      ('another repo', 'https://github.com/someone/else/issues/42'),
      ('http scheme', 'http://github.com/$kFeedbackIssuesRepo/issues/42'),
      ('trailing path', '$base/42/comments'),
      ('query string', '$base/42?x=1'),
      ('non-numeric id', '$base/abc'),
      ('pull request', 'https://github.com/$kFeedbackIssuesRepo/pull/42'),
      ('lookalike host', 'https://github.com.evil.example/$kFeedbackIssuesRepo/issues/42'),
    ]) {
      test('returns null for $label', () {
        expect(feedbackIssueNumber(url), isNull);
      });
    }
  });

  group('FeedbackService.submit', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('submit_test_');
      Hive.init(tempDir.path);
    });

    tearDown(() async {
      await Hive.deleteBoxFromDisk('feedback_worker_queue');
      await Hive.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('returns issue number when 201 links an issue in the feedback repo', () async {
      final client = MockClient((_) async => http.Response(
          '{"url":"https://github.com/$kFeedbackIssuesRepo/issues/42"}', 201));
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
      );

      final result = await service.submit(
        type: 'bug',
        message: 'test message',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      expect(result.outcome, FeedbackOutcome.sent);
      expect(result.issueNumber, 42);
      final box = await Hive.openBox('feedback_worker_queue');
      expect(box.length, 0);
    });

    test('does not enqueue when POST succeeds (201)', () async {
      final client = MockClient((_) async => http.Response('{"url": "https://github.com/issue/1"}', 201));
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
      );

      final result = await service.submit(
        type: 'bug',
        message: 'test message',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      expect(result.outcome, FeedbackOutcome.sent);
      expect(result.issueNumber, isNull,
          reason: 'url is outside the feedback repo');
      final box = await Hive.openBox('feedback_worker_queue');
      expect(box.length, 0);
    });

    test('treats 201 with empty body as success — does not enqueue', () async {
      // Regression guard: a 201 means the worker accepted the request, regardless
      // of body shape. If body parsing flipped a 201 to "failed", flushQueue would
      // re-POST and create a duplicate GitHub issue.
      final client = MockClient((_) async => http.Response('', 201));
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
      );

      await service.submit(
        type: 'bug',
        message: 'test message',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      final box = await Hive.openBox('feedback_worker_queue');
      expect(box.length, 0);
    });

    test('treats 201 with non-JSON body as success — does not enqueue', () async {
      final client = MockClient((_) async => http.Response('<html>OK</html>', 201));
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
      );

      await service.submit(
        type: 'bug',
        message: 'test message',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      final box = await Hive.openBox('feedback_worker_queue');
      expect(box.length, 0);
    });

    test('treats 201 with JSON missing url key as success — does not enqueue', () async {
      final client = MockClient((_) async => http.Response('{"id": 42}', 201));
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
      );

      await service.submit(
        type: 'bug',
        message: 'test message',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      final box = await Hive.openBox('feedback_worker_queue');
      expect(box.length, 0);
    });

    test('enqueues when POST fails (5xx)', () async {
      final client = MockClient((_) async => http.Response('', 503));
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      final result = await service.submit(
        type: 'bug',
        message: 'offline test',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      expect(result.outcome, FeedbackOutcome.queued);
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      expect(box.length, 1);
    });

    Future<FeedbackResult> submitOnce(FeedbackService service) => service.submit(
          type: 'bug',
          message: 'retry state test',
          screenshotB64: '',
          appVersion: '1.0.0+1',
          os: 'android',
          device: 'Pixel',
        );

    test('a retryable worker response queues the item backed off and schedules a flush (#327)', () async {
      final now = DateTime(2026, 9, 25, 12);
      final scheduled = <Duration>[];
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: MockClient((_) async => http.Response('', 503)),
        cipher: _testCipher,
        hmacKey: _testKey,
        createTimer: (d, cb) {
          scheduled.add(d);
          return Timer(const Duration(days: 1), () {});
        },
        now: () => now,
      );
      addTearDown(service.dispose);

      final result = await submitOnce(service);

      expect(result.outcome, FeedbackOutcome.queued);
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final item = PendingFeedback.fromMap(Map<String, dynamic>.from(box.values.single as Map));
      expect(item.attempts, 1);
      expect(item.nextRetryAt, now.add(const Duration(seconds: kFeedbackRetryBaseSeconds)));
      expect(scheduled, [const Duration(seconds: kFeedbackRetryBaseSeconds)]);
    });

    test('a submit honours the worker\'s Retry-After when backing the item off (#327)', () async {
      final now = DateTime(2026, 9, 25, 12);
      final scheduled = <Duration>[];
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: MockClient(
          (_) async => http.Response('', 429, headers: {'retry-after': '3600'}),
        ),
        cipher: _testCipher,
        hmacKey: _testKey,
        createTimer: (d, cb) {
          scheduled.add(d);
          return Timer(const Duration(days: 1), () {});
        },
        now: () => now,
      );
      addTearDown(service.dispose);

      final result = await submitOnce(service);

      expect(result.outcome, FeedbackOutcome.queued);
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final item = PendingFeedback.fromMap(Map<String, dynamic>.from(box.values.single as Map));
      expect(item.nextRetryAt, now.add(const Duration(seconds: 3600)));
      expect(scheduled, [const Duration(seconds: 3600)]);
    });

    test('a network error queues the item due immediately, with no attempt counted (CM-025, #327)', () async {
      final scheduled = <Duration>[];
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: MockClient((_) async => throw const SocketException('offline')),
        cipher: _testCipher,
        hmacKey: _testKey,
        createTimer: (d, cb) {
          scheduled.add(d);
          return Timer(const Duration(days: 1), () {});
        },
      );
      addTearDown(service.dispose);

      final result = await submitOnce(service);

      expect(result.outcome, FeedbackOutcome.queued);
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final item = PendingFeedback.fromMap(Map<String, dynamic>.from(box.values.single as Map));
      expect(item.attempts, 0);
      expect(item.nextRetryAt, isNull);
      expect(scheduled, isEmpty);
    });

    test('does not retry on 400 response (permanent failure)', () async {
      final client = MockClient((_) async => http.Response('bad request', 400));
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
      );

      final result = await service.submit(
        type: 'bug',
        message: 'test message',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
      );

      expect(result.outcome, FeedbackOutcome.notSent);
      final box = await Hive.openBox('feedback_worker_queue');
      expect(box.length, 0); // dropped, not queued
    });

    for (final status in [401, 403]) {
      test('does not retry on $status response (auth failure)', () async {
        final client = MockClient((_) async => http.Response('', status));
        final service = FeedbackService(
          workerUrl: 'https://example.com/feedback',
          httpClient: client,
          cipher: _testCipher,
          hmacKey: _testKey,
        );

        final result = await service.submit(
          type: 'bug',
          message: 'test message',
          screenshotB64: '',
          appVersion: '1.0.0+1',
          os: 'android',
          device: 'test',
        );

        expect(result.outcome, FeedbackOutcome.notSent);
        final box = await Hive.openBox(
          'feedback_worker_queue',
          encryptionCipher: _testCipher,
        );
        expect(box.length, 0);
      });
    }

    test('returns early without enqueue when workerUrl is empty', () async {
      final service = FeedbackService(workerUrl: '');

      final result = await service.submit(
        type: 'bug',
        message: 'test message',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      expect(result.outcome, FeedbackOutcome.notSent);
      final box = await Hive.openBox('feedback_worker_queue');
      expect(box.length, 0);
    });

    for (final (label, url) in [
      ('http scheme', 'http://worker.test'),
      ('no scheme', 'worker.test/feedback'),
      ('no host', 'https:///feedback'),
    ]) {
      test('sends nothing when workerUrl is not https ($label)', () async {
        var requests = 0;
        final client = MockClient((_) async {
          requests++;
          return http.Response('{}', 201);
        });
        final service = FeedbackService(
          workerUrl: url,
          httpClient: client,
          hmacKey: _testKey,
          cipher: _testCipher,
        );

        final result = await service.submit(
          type: 'bug',
          message: 'test message',
          screenshotB64: '',
          appVersion: '1.0.0+1',
          os: 'android',
          device: 'Pixel',
        );

        expect(result.outcome, FeedbackOutcome.notSent);
        expect(requests, 0);
        final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
        expect(box.length, 0);
      });
    }

    test('enforces 20-item cap — drops oldest by createdAt when full', () async {
      final client = MockClient((_) async => http.Response('', 503));
      var now = DateTime(2026, 1, 1);
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
        cipher: _testCipher,
        hmacKey: _testKey,
        now: () => now,
      );

      // Fill queue to 20 items, each with a distinct, increasing createdAt.
      // Ids are random (SEC-01/C1), so Hive's sorted-key iteration order no
      // longer lines up with insertion/creation order — eviction must key
      // off createdAt instead of box.keys position.
      for (int i = 0; i < 20; i++) {
        await service.submit(
          type: 'bug',
          message: 'queued msg $i',
          screenshotB64: '',
          appVersion: '1.0.0+1',
          os: 'android',
          device: 'test',
        );
        now = now.add(const Duration(minutes: 1));
      }

      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      expect(box.length, 20);

      // Submit one more — oldest by createdAt ('queued msg 0') should be evicted.
      await service.submit(
        type: 'bug',
        message: 'overflow item',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
      );

      expect(box.length, 20);
      final messages = box.values.map((v) => (v as Map)['message']).toSet();
      expect(messages.contains('overflow item'), isTrue);
      expect(messages.contains('queued msg 0'), isFalse);
    });

    test('enforces kMaxFeedbackQueueBytes — evicts oldest when total would exceed it',
        () async {
      final client = MockClient((_) async => http.Response('', 503));
      var now = DateTime(2026, 1, 1);
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
        cipher: _testCipher,
        hmacKey: _testKey,
        now: () => now,
      );
      final screenshot = 'A' * kMaxScreenshotB64Bytes;
      final submitted = kMaxFeedbackQueueBytes ~/ kMaxScreenshotB64Bytes + 1;

      for (int i = 0; i < submitted; i++) {
        await service.submit(
          type: 'bug',
          message: 'large msg $i',
          screenshotB64: screenshot,
          appVersion: '1.0.0+1',
          os: 'android',
          device: 'test',
        );
        now = now.add(const Duration(minutes: 1));
      }

      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final screenshotBytes = box.values
          .map((v) => ((v as Map)['screenshotB64'] as String).length)
          .fold(0, (a, b) => a + b);
      expect(screenshotBytes, lessThanOrEqualTo(kMaxFeedbackQueueBytes));
      expect(box.length, lessThan(submitted));
      final messages = box.values.map((v) => (v as Map)['message']).toSet();
      expect(messages, contains('large msg ${submitted - 1}'));
      expect(messages, isNot(contains('large msg 0')));
      expect(
        File(box.path!).lengthSync(),
        lessThan(kMaxFeedbackQueueBytes + kMaxScreenshotB64Bytes),
      );
    });

    test('compacts the box file after queued items are sent', () async {
      var online = false;
      final client = MockClient((_) async {
        if (!online) throw const SocketException('offline');
        return http.Response('', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
        cipher: _testCipher,
        hmacKey: _testKey,
      );
      final screenshot = 'A' * kMaxScreenshotB64Bytes;

      // The service must open the box first: the test then shares its
      // instance, compaction strategy included.
      for (int i = 0; i < 3; i++) {
        await service.submit(
          type: 'bug',
          message: 'large msg $i',
          screenshotB64: screenshot,
          appVersion: '1.0.0+1',
          os: 'android',
          device: 'test',
        );
      }
      online = true;
      await service.flushQueue();

      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      expect(box.length, 0);
      expect(File(box.path!).lengthSync(), lessThan(kMaxScreenshotB64Bytes));
    });

    test('skips POST and does not enqueue when message is too short', () async {
      var posted = false;
      final client = MockClient((_) async {
        posted = true;
        return http.Response('', 201);
      });
      final storage = <String, String>{};
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
        rateLimitService: RateLimitService(testStorage: storage),
      );

      final result = await service.submit(
        type: 'bug',
        message: 'too short', // 9 chars after trim
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      expect(result.outcome, FeedbackOutcome.notSent);
      expect(posted, isFalse);
      expect(storage, isEmpty, reason: 'a rejected message must not use a rate-limit slot');
      final box = await Hive.openBox('feedback_worker_queue');
      expect(box.length, 0);
    });

    test('skips POST and does not enqueue when message is whitespace-only', () async {
      // Pins the trim() contract: 10 spaces trim to 0 chars and must be
      // rejected. Without this test, swapping `.trim().length` for `.length`
      // in the guard would slip past the suite.
      var posted = false;
      final client = MockClient((_) async {
        posted = true;
        return http.Response('', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
      );

      final result = await service.submit(
        type: 'bug',
        message: '          ', // 10 spaces — trims to 0
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      expect(result.outcome, FeedbackOutcome.notSent);
      expect(posted, isFalse);
      final box = await Hive.openBox('feedback_worker_queue');
      expect(box.length, 0);
    });

    test('accepts message at the exact minimum length boundary', () async {
      // Pins the `<` boundary: an off-by-one regression to `<=` would silently
      // drop 10-char submissions that the UI accepts.
      var posted = false;
      final client = MockClient((_) async {
        posted = true;
        return http.Response('{"url": "https://github.com/issue/1"}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
      );

      await service.submit(
        type: 'bug',
        message: 'just right', // exactly 10 chars
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      expect(posted, isTrue);
      final box = await Hive.openBox('feedback_worker_queue');
      expect(box.length, 0);
    });

    test('does not POST and does not enqueue when rate-limited', () async {
      var posted = false;
      final client = MockClient((_) async {
        posted = true;
        return http.Response('{"url": "https://github.com/issue/1"}', 201);
      });

      // Simulate a submission 5 seconds ago (within the 30 s cooldown).
      final fixedNow = DateTime(2026, 9, 25, 12);
      final storage = <String, String>{
        'feedback_last_submit_ms': fixedNow
            .subtract(const Duration(seconds: 5))
            .millisecondsSinceEpoch
            .toString(),
      };
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
        rateLimitService:
            RateLimitService(testStorage: storage, now: () => fixedNow),
      );

      final result = await service.submit(
        type: 'bug',
        message: 'rate limit test message',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      expect(result.outcome, FeedbackOutcome.rateLimited);
      expect(posted, isFalse, reason: 'should not POST when rate-limited');
      final box = await Hive.openBox('feedback_worker_queue');
      expect(box.length, 0, reason: 'should not enqueue when rate-limited');
    });

    test('submits when rate-limit storage throws', () async {
      var posted = false;
      final client = MockClient((_) async {
        posted = true;
        return http.Response('{"url": "https://github.com/issue/1"}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
        rateLimitService: RateLimitService(testStorage: ThrowingStorage()),
      );

      await service.submit(
        type: 'bug',
        message: 'rate limiter storage is broken',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      expect(posted, isTrue,
          reason: 'fail-open rate limiter must not block submission');
    });

    test('charges the rate limit after a successful POST (201)', () async {
      final fixedNow = DateTime(2026, 9, 25, 12);
      final client = MockClient(
          (_) async => http.Response('{"url": "https://github.com/issue/1"}', 201));

      // Cooldown already expired so submit is allowed.
      final storage = <String, String>{
        'feedback_last_submit_ms': fixedNow
            .subtract(const Duration(seconds: kFeedbackCooldownSeconds + 1))
            .millisecondsSinceEpoch
            .toString(),
      };
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
        rateLimitService:
            RateLimitService(testStorage: storage, now: () => fixedNow),
      );

      await service.submit(
        type: 'bug',
        message: 'submission that should count',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      // After a successful POST, a new cooldown must be active.
      expect(
        storage['feedback_last_submit_ms'],
        fixedNow.millisecondsSinceEpoch.toString(),
        reason: 'the charge must update last-submit timestamp on 201',
      );
    });

    test('charges the rate limit when POST fails (503) and the item is queued', () async {
      final client = MockClient((_) async => http.Response('', 503));

      // Cooldown already expired.
      final fixedNow = DateTime(2026, 9, 25, 12);
      final originalMs = fixedNow
          .subtract(const Duration(seconds: kFeedbackCooldownSeconds + 1))
          .millisecondsSinceEpoch;
      final storage = <String, String>{
        'feedback_last_submit_ms': originalMs.toString(),
      };
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
        rateLimitService:
            RateLimitService(testStorage: storage, now: () => fixedNow),
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      await service.submit(
        type: 'bug',
        message: 'failed submission message',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      expect(
        storage['feedback_last_submit_ms'],
        fixedNow.millisecondsSinceEpoch.toString(),
        reason: 'a failed POST must still be charged, or going offline bypasses the limiter (#306)',
      );
      // Item must be queued for retry.
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      expect(box.length, 1);
    });

    test('rejects message longer than kMaxFeedbackMessageLength', () async {
      final capturedRequests = <http.Request>[];
      final client = MockClient((req) async {
        capturedRequests.add(req);
        return http.Response('{"url":"http://x"}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://worker.test',
        httpClient: client,
        hmacKey: _testKey,
        cipher: _testCipher,
      );
      final result = await service.submit(
        type: 'bug',
        message: 'x' * (kMaxFeedbackMessageLength + 1),
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );
      expect(result.outcome, FeedbackOutcome.notSent);
      expect(capturedRequests, isEmpty,
          reason: 'oversized message must be rejected without making a network call');
    });

    test('accepts message at the exact maximum length boundary', () async {
      // Pins the `>` boundary: an off-by-one regression to `>=` would silently
      // drop 500-char submissions that the UI TextField permits.
      var posted = false;
      final client = MockClient((_) async {
        posted = true;
        return http.Response('{"url": "https://github.com/issue/1"}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://worker.test',
        httpClient: client,
        hmacKey: _testKey,
        cipher: _testCipher,
      );

      await service.submit(
        type: 'bug',
        message: 'x' * kMaxFeedbackMessageLength, // exactly 500 chars
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      expect(posted, isTrue,
          reason: 'a message of exactly kMaxFeedbackMessageLength must be accepted');
    });

    test('omits screenshot when base64 exceeds kMaxScreenshotB64Bytes', () async {
      http.Request? captured;
      final client = MockClient((req) async {
        captured = req;
        return http.Response('{"url":"http://x"}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://worker.test',
        httpClient: client,
        hmacKey: _testKey,
        cipher: _testCipher,
      );
      final oversized = 'A' * (kMaxScreenshotB64Bytes + 1);
      await service.submit(
        type: 'bug',
        message: 'Valid feedback message',
        screenshotB64: oversized,
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );
      expect(captured, isNotNull, reason: 'submission should proceed (screenshot dropped)');
      final body = jsonDecode(captured!.body) as Map;
      expect(body['screenshot'], isEmpty,
          reason: 'oversized screenshot must be replaced with empty string');
    });

    test('passes through screenshot at exactly kMaxScreenshotB64Bytes', () async {
      // Pins the `>` boundary: an off-by-one regression to `>=` would silently
      // drop at-limit screenshots that are within the allowed threshold.
      http.Request? captured;
      final client = MockClient((req) async {
        captured = req;
        return http.Response('{"url":"http://x"}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://worker.test',
        httpClient: client,
        hmacKey: _testKey,
        cipher: _testCipher,
      );
      final atLimit = 'A' * kMaxScreenshotB64Bytes; // exactly at limit
      await service.submit(
        type: 'bug',
        message: 'Valid feedback message',
        screenshotB64: atLimit,
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );
      expect(captured, isNotNull);
      final body = jsonDecode(captured!.body) as Map;
      expect(
        (body['screenshot'] as String).length,
        kMaxScreenshotB64Bytes,
        reason: 'screenshot at exactly the limit must be sent unchanged',
      );
    });

    test('signs timestamp.body and attaches timestamp + signature headers when workerHmacSecret is set', () async {
      http.Request? captured;
      final client = MockClient((req) async {
        captured = req;
        return http.Response('{"url":"https://github.com/issue/1"}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
        workerHmacSecret: 'test-secret',
      );

      await service.submit(
        type: 'bug',
        message: 'message with signature 🚀 ünïcode',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      expect(captured, isNotNull);
      final ts = captured!.headers['x-feedback-timestamp'];
      expect(ts, isNotNull, reason: 'POST must include X-Feedback-Timestamp when workerHmacSecret is set');
      final nowSeconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      expect((int.parse(ts!) - nowSeconds).abs(), lessThanOrEqualTo(60));
      expect(
        captured!.headers['x-feedback-signature'],
        'sha256=${computeHmac('$ts.${captured!.body}', utf8.encode('test-secret'))}',
        reason: 'signature must cover exactly "<timestamp>.<raw body>" — the string the worker verifies',
      );
    });

    test('does not attach X-Feedback-Signature when workerHmacSecret is empty', () async {
      http.Request? captured;
      final client = MockClient((req) async {
        captured = req;
        return http.Response('{"url":"https://github.com/issue/1"}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
        // workerHmacSecret defaults to ''
      );

      await service.submit(
        type: 'bug',
        message: 'message without signature',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      expect(captured, isNotNull);
      expect(
        captured!.headers.containsKey('x-feedback-signature'),
        isFalse,
        reason: 'POST must omit X-Feedback-Signature when workerHmacSecret is empty',
      );
      expect(captured!.headers.containsKey('x-feedback-timestamp'), isFalse);
    });

    test('signature changes when body changes (HMAC correctness)', () async {
      final signatures = <String>[];
      final messages = ['first message here!', 'different message!!'];
      for (final msg in messages) {
        http.Request? captured;
        final client = MockClient((req) async {
          captured = req;
          return http.Response('{"url":"x"}', 201);
        });
        final service = FeedbackService(
          workerUrl: 'https://example.com/feedback',
          httpClient: client,
          workerHmacSecret: 'test-secret',
        );
        await service.submit(
          type: 'bug',
          message: msg,
          screenshotB64: '',
          appVersion: '1.0.0+1',
          os: 'android',
          device: 'Pixel',
        );
        signatures.add(captured!.headers['x-feedback-signature']!);
      }
      expect(signatures[0], isNot(equals(signatures[1])),
          reason: 'different bodies must produce different HMAC signatures');
    });

    test('sends correct POST body structure to worker', () async {
      Map<String, dynamic>? capturedBody;
      final client = MockClient((request) async {
        capturedBody = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response('{"url": "https://github.com/issue/1"}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
      );

      await service.submit(
        type: 'bug',
        message: 'detailed bug report here',
        screenshotB64: 'base64img',
        appVersion: '2.0.0+3',
        os: 'android',
        device: 'Pixel 8',
      );

      expect(capturedBody, isNotNull);
      expect(capturedBody!['id'], isA<String>());
      expect(capturedBody!['repo'], 'alexsiri7/cosmic-match');
      expect(capturedBody!['type'], 'bug');
      expect(capturedBody!['message'], 'detailed bug report here');
      expect(capturedBody!['screenshot'], 'base64img');
      final context = capturedBody!['context'] as Map<String, dynamic>;
      expect(context['appVersion'], '2.0.0+3');
      expect(context['os'], 'android');
      expect(context['device'], 'Pixel 8');
    });

    test('generates unguessable 32-character hex ids (#307, SEC-26)', () async {
      final ids = <String>[];
      final client = MockClient((request) async {
        ids.add((jsonDecode(request.body) as Map)['id'] as String);
        return http.Response('{"url": "https://github.com/issue/1"}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
      );

      for (var i = 0; i < 2; i++) {
        await service.submit(
          type: 'bug',
          message: 'detailed bug report here',
          screenshotB64: '',
          appVersion: '1.0.0+1',
          os: 'android',
          device: 'Pixel',
        );
      }

      expect(ids, hasLength(2));
      expect(ids[0], isNot(equals(ids[1])));
      for (final id in ids) {
        expect(RegExp(r'^[0-9a-f]{32}$').hasMatch(id), isTrue,
            reason: 'id must be 128 random bits as hex, got: $id');
      }
    });

    test('dispose() cancels the scheduled retry timer', () async {
      _FakeTimer? fake;
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: MockClient((_) async => http.Response('', 503)),
        cipher: _testCipher,
        hmacKey: _testKey,
        createTimer: (d, cb) => fake = _FakeTimer(),
      );

      await submitOnce(service);

      expect(fake, isNotNull);
      service.dispose();
      expect(fake!.cancelled, isTrue);
    });

    test('scheduling a second retry timer cancels the first one', () async {
      final fakes = <_FakeTimer>[];
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: MockClient((_) async => http.Response('', 503)),
        cipher: _testCipher,
        hmacKey: _testKey,
        createTimer: (d, cb) {
          final fake = _FakeTimer();
          fakes.add(fake);
          return fake;
        },
      );

      await submitOnce(service);
      await submitOnce(service);

      expect(fakes, hasLength(2));
      expect(fakes[0].cancelled, isTrue);
      expect(fakes[1].cancelled, isFalse);
    });
  });

  group('FeedbackService.remainingCooldownSeconds', () {
    test('returns 0 when no rateLimitService provided', () async {
      final service = FeedbackService(workerUrl: 'https://example.com/');
      expect(await service.remainingCooldownSeconds(), 0);
    });

    test('delegates to rateLimitService when provided', () async {
      final fixedNow = DateTime(2026, 9, 25, 12);
      final storage = <String, String>{
        'feedback_last_submit_ms': fixedNow
            .subtract(const Duration(seconds: 5))
            .millisecondsSinceEpoch
            .toString(),
      };
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        rateLimitService:
            RateLimitService(testStorage: storage, now: () => fixedNow),
      );
      final secs = await service.remainingCooldownSeconds();
      expect(secs, kFeedbackCooldownSeconds - 5);
    });
  });

  group('FeedbackService.flushQueue', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('flush_test_');
      Hive.init(tempDir.path);
    });

    tearDown(() async {
      await Hive.deleteBoxFromDisk('feedback_worker_queue');
      await Hive.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('leaves queued items unsent when workerUrl is not https', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final item = PendingFeedback(
        id: 'flush-http',
        type: 'bug',
        message: 'queued',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now(),
      );
      await box.put(item.id, item.toMap(_testKey));

      var requests = 0;
      final client = MockClient((_) async {
        requests++;
        return http.Response('{}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'http://worker.test',
        httpClient: client,
        hmacKey: _testKey,
        cipher: _testCipher,
      );
      await service.flushQueue();

      expect(requests, 0);
      expect(box.length, 1);
    });

    test('removes successfully sent items from queue', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final item = PendingFeedback(
        id: 'flush-1',
        type: 'bug',
        message: 'queued',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now(),
      );
      await box.put(item.id, item.toMap(_testKey));
      expect(box.length, 1);

      final client = MockClient((_) async => http.Response('{"url": "https://github.com/issue/1"}', 201));
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      await service.flushQueue();
      expect(box.length, 0);
    });

    test('retains items in queue when POST fails', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final item = PendingFeedback(
        id: 'flush-2',
        type: 'bug',
        message: 'offline',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now(),
      );
      await box.put(item.id, item.toMap(_testKey));

      final client = MockClient((_) async => http.Response('', 503));
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      await service.flushQueue();
      expect(box.length, 1); // still in queue for next flush
    });

    test('flushed queued item carries a timestamp header and a valid signature over its own body', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final item = PendingFeedback(
        id: 'flush-signed',
        type: 'bug',
        message: 'queued signed',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now(),
      );
      await box.put(item.id, item.toMap(_testKey));

      http.Request? captured;
      final client = MockClient((req) async {
        captured = req;
        return http.Response('{"url": "https://github.com/issue/1"}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        cipher: _testCipher,
        hmacKey: _testKey,
        workerHmacSecret: 'test-secret',
      );

      await service.flushQueue();

      expect(captured, isNotNull);
      final ts = captured!.headers['x-feedback-timestamp'];
      expect(ts, isNotNull);
      final nowSeconds = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      expect((int.parse(ts!) - nowSeconds).abs(), lessThanOrEqualTo(60));
      expect(
        captured!.headers['x-feedback-signature'],
        'sha256=${computeHmac('$ts.${captured!.body}', utf8.encode('test-secret'))}',
      );
      expect((jsonDecode(captured!.body) as Map)['id'], 'flush-signed',
          reason: 'the signed body must identify the queued item (#307)');
      expect(box.length, 0);
    });

    test('a failed submit and its flushed retry send the same body id (#307)', () async {
      final ids = <Object?>[];
      var online = false;
      final client = MockClient((req) async {
        ids.add((jsonDecode(req.body) as Map)['id']);
        return online
            ? http.Response('{"url": "https://github.com/issue/1"}', 201)
            : http.Response('', 503);
      });
      var now = DateTime(2026, 9, 25, 12);
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        cipher: _testCipher,
        hmacKey: _testKey,
        workerHmacSecret: 'test-secret',
        createTimer: (d, cb) => Timer(const Duration(days: 1), () {}),
        now: () => now,
      );
      addTearDown(service.dispose);

      await service.submit(
        type: 'bug',
        message: 'retry me later',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
      );
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      expect(box.length, 1);

      online = true;
      now = now.add(const Duration(seconds: kFeedbackRetryBaseSeconds));
      await service.flushQueue();

      expect(ids, hasLength(2));
      expect(ids.first, isA<String>());
      expect(ids.last, ids.first);
      expect(box.length, 0);
    });

    test('drops items with tampered HMAC on flush (CLAUDE.md persistence contract)', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final item = PendingFeedback(
        id: 'tampered-1',
        type: 'bug',
        message: 'original',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now(),
      );
      // Write a valid map, then mutate `message` without recomputing HMAC.
      final map = item.toMap(_testKey);
      map['message'] = 'tampered';
      await box.put(item.id, map);
      expect(box.length, 1);

      var posts = 0;
      final client = MockClient((_) async {
        posts++;
        return http.Response('{"url":"x"}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      await service.flushQueue();
      expect(posts, 0, reason: 'a tampered row must never reach the worker');
      expect(box.length, 0,
          reason: 'tampered item should be dropped, not sent to worker');
    });

    test('drops items whose tampered field JSON cannot encode on flush', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final item = PendingFeedback(
        id: 'tampered-date',
        type: 'bug',
        message: 'original',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now(),
      );
      final map = item.toMap(_testKey);
      map['message'] = DateTime(2020, 1, 1);
      await box.put(item.id, map);

      final client = MockClient((_) async => http.Response('{"url":"x"}', 201));
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      await service.flushQueue();
      expect(box.length, 0);
    });

    test('drops items missing HMAC on flush (CLAUDE.md persistence contract)', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      // Legacy/tampered row without an `hmac` key.
      await box.put('no-hmac', {
        'id': 'no-hmac',
        'type': 'bug',
        'message': 'no-hmac',
        'screenshotB64': '',
        'appVersion': '1.0.0+1',
        'os': 'android',
        'device': 'test',
        'createdAt': DateTime(2025, 1, 1).toIso8601String(),
      });
      expect(box.length, 1);

      var posts = 0;
      final client = MockClient((_) async {
        posts++;
        return http.Response('{"url":"x"}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      await service.flushQueue();
      expect(posts, 0, reason: 'a tampered row must never reach the worker');
      expect(box.length, 0,
          reason: 'item missing HMAC should be dropped without retry');
    });

    test('data written with cipher is not accessible without one (SEC-RPT-005 encryption-at-rest guard)', () async {
      // Guard: if cipher were silently dropped from _openBox(), Hive would store
      // data in plaintext and this test would fail — catching the regression.
      final client = MockClient((_) async => http.Response('', 503));
      final service = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: client,
        cipher: _testCipher,
        hmacKey: _testKey,
      );
      await service.submit(
        type: 'bug',
        message: 'encryption test message',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );

      // Flush all boxes so the encrypted file is fully written to disk.
      await Hive.close();

      // Re-opening the AES-encrypted box without the cipher must not expose data.
      // hive_ce refuses to open it (HiveError) rather than returning plaintext,
      // proving the data is not accessible without the key (SEC-RPT-005).
      await expectLater(
        Hive.openBox('feedback_worker_queue'),
        throwsA(isA<HiveError>()),
        reason: 'Encrypted box must not expose data without the cipher (SEC-RPT-005)',
      );
    });

    test('queue operations without the cipher fail safe and leave queued items intact',
        () async {
      await FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: MockClient((_) async => http.Response('', 503)),
        cipher: _testCipher,
        hmacKey: _testKey,
      ).submit(
        type: 'bug',
        message: 'queued before the cipher went missing',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'Pixel',
      );
      await Hive.close();

      var posts = 0;
      final mismatched = FeedbackService(
        workerUrl: 'https://example.com/feedback',
        httpClient: MockClient((_) async {
          posts++;
          return http.Response('{"url":"x"}', 201);
        }),
        hmacKey: _testKey,
      );
      await mismatched.flushQueue();
      await mismatched.expireOldItems(0);
      expect(await mismatched.clearQueue(), isFalse);
      expect(posts, 0);
      await Hive.close();

      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      expect(box.length, 1,
          reason: 'a cipher-mismatched open must not destroy queued feedback');
    });

    test('a malformed row does not strand later valid items', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);

      // Row 1: malformed createdAt — fromMap would throw.
      await box.put('bad', {
        'id': 'bad',
        'type': 'bug',
        'message': 'malformed',
        'screenshotB64': '',
        'appVersion': '1.0.0+1',
        'os': 'android',
        'device': 'test',
        'createdAt': 'not-a-date',
        // crc is wrong relative to canonicalised data, so _isValid drops it
        // before fromMap is reached anyway.
      });

      // Row 2: valid item.
      final good = PendingFeedback(
        id: 'good',
        type: 'bug',
        message: 'valid',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now(),
      );
      await box.put(good.id, good.toMap(_testKey));
      expect(box.length, 2);

      final bodies = <String>[];
      final client = MockClient((request) async {
        bodies.add(request.body);
        return http.Response('{"url":"x"}', 201);
      });
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      await service.flushQueue();
      // Both rows should be removed: the bad one as invalid, the good one as sent.
      expect(box.length, 0,
          reason: 'a bad row must not abort the loop and strand later valid items');
      expect(bodies, hasLength(1),
          reason: 'only the good row should ever reach the worker');
      expect(jsonDecode(bodies.single)['id'], 'good');
    });

    test('stops posting once the rate limiter refuses and leaves the rest queued', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      for (var i = 0; i < 3; i++) {
        final item = PendingFeedback(
          id: 'rl-$i',
          type: 'bug',
          message: 'queued $i',
          screenshotB64: '',
          appVersion: '1.0.0+1',
          os: 'android',
          device: 'test',
          createdAt: DateTime.now(),
        );
        await box.put(item.id, item.toMap(_testKey));
      }

      var posts = 0;
      final client = MockClient((_) async {
        posts++;
        return http.Response('{"url":"x"}', 201);
      });
      final fixedNow = DateTime(2026, 9, 25, 12);
      final storage = <String, String>{};
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        rateLimitService:
            RateLimitService(testStorage: storage, now: () => fixedNow),
        cipher: _testCipher,
        hmacKey: _testKey,
        createTimer: (d, cb) => Timer(const Duration(days: 1), () {}),
      );
      addTearDown(service.dispose);

      await service.flushQueue();

      expect(posts, 1, reason: 'the cooldown after the first POST must stop the drain');
      expect(box.length, 2, reason: 'items the limiter refused stay queued');
      expect(storage['feedback_last_submit_ms'], fixedNow.millisecondsSinceEpoch.toString());
    });

    test('a concurrent submit and flush admit only one POST past the limiter (#491)', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final queued = PendingFeedback(
        id: 'race-queued',
        type: 'bug',
        message: 'queued',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now(),
      );
      await box.put(queued.id, queued.toMap(_testKey));

      var posts = 0;
      final client = MockClient((_) async {
        posts++;
        return http.Response('{"url":"x"}', 201);
      });
      final fixedNow = DateTime(2026, 9, 25, 12);
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        rateLimitService: _OverlapProbeRateLimiter(now: () => fixedNow),
        cipher: _testCipher,
        hmacKey: _testKey,
        createTimer: (d, cb) => Timer(const Duration(days: 1), () {}),
      );
      addTearDown(service.dispose);

      await Future.wait([
        service.submit(
          type: 'bug',
          message: 'direct submission',
          screenshotB64: '',
          appVersion: '1.0.0+1',
          os: 'android',
          device: 'test',
        ),
        service.flushQueue(),
      ]);

      expect(posts, 1,
          reason: 'submit and flush must not both pass on the same allowed state');
    });

    test('posts nothing when the rate limiter already refuses', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final item = PendingFeedback(
        id: 'rl-blocked',
        type: 'bug',
        message: 'queued',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now(),
      );
      await box.put(item.id, item.toMap(_testKey));

      var posted = false;
      final client = MockClient((_) async {
        posted = true;
        return http.Response('{"url":"x"}', 201);
      });
      final fixedNow = DateTime(2026, 9, 25, 12);
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        rateLimitService: RateLimitService(
          testStorage: {
            'feedback_hour_window': jsonEncode({
              'count': kFeedbackMaxPerHour,
              'windowStart': fixedNow.toIso8601String(),
            }),
          },
          now: () => fixedNow,
        ),
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      await service.flushQueue();

      expect(posted, isFalse);
      expect(box.length, 1);
      // The hourly cap gives no expiry time; the next connectivity event retries.
    });

    Future<void> queueItems(Box box, int n) async {
      for (var i = 0; i < n; i++) {
        final item = PendingFeedback(
          id: 'q-$i',
          type: 'bug',
          message: 'queued $i',
          screenshotB64: '',
          appVersion: '1.0.0+1',
          os: 'android',
          device: 'test',
          createdAt: DateTime(2026, 9, 25),
        );
        await box.put(item.id, item.toMap(_testKey));
      }
    }

    test('a cooldown refusal schedules a flush that resumes the drain when it expires', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      await queueItems(box, 2);

      var posts = 0;
      final client = MockClient((_) async {
        posts++;
        return http.Response('{"url":"x"}', 201);
      });
      var now = DateTime(2026, 9, 25, 12);
      final storage = <String, String>{
        // A failed submit 10 s ago left 20 s of cooldown.
        'feedback_last_submit_ms':
            now.subtract(const Duration(seconds: 10)).millisecondsSinceEpoch.toString(),
      };
      final scheduled = <(Duration, void Function())>[];
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        rateLimitService: RateLimitService(testStorage: storage, now: () => now),
        cipher: _testCipher,
        hmacKey: _testKey,
        createTimer: (d, cb) {
          scheduled.add((d, cb));
          return Timer(const Duration(days: 1), () {});
        },
        now: () => now,
      );
      addTearDown(service.dispose);

      await service.flushQueue();
      expect(posts, 0);
      expect(scheduled.map((t) => t.$1), [const Duration(seconds: 20)]);

      now = now.add(const Duration(seconds: 20));
      scheduled.last.$2();
      for (var i = 0; i < 200 && scheduled.length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(posts, 1);
      expect(box.length, 1);
      expect(scheduled.map((t) => t.$1).last, const Duration(seconds: kFeedbackCooldownSeconds),
          reason: 'the next item is retried after the cooldown its own POST started');
    });

    test('charges a failed flush POST so it blocks the next item in the same drain', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      await queueItems(box, 2);

      var posts = 0;
      final client = MockClient((_) async {
        posts++;
        return http.Response('unavailable', 503);
      });
      final fixedNow = DateTime(2026, 9, 25, 12);
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        rateLimitService: RateLimitService(testStorage: {}, now: () => fixedNow),
        cipher: _testCipher,
        hmacKey: _testKey,
        createTimer: (d, cb) => Timer(const Duration(days: 1), () {}),
        now: () => fixedNow,
      );
      addTearDown(service.dispose);

      await service.flushQueue();

      expect(posts, 1);
      expect(box.length, 2);
    });

    PendingFeedback storedItem(Box box, String key) =>
        PendingFeedback.fromMap(Map<String, dynamic>.from(box.get(key) as Map));

    ({FeedbackService service, List<Duration> scheduled, int Function() posts}) retryService(
      http.Response Function() respond, {
      required DateTime Function() now,
      RateLimitService? rateLimitService,
    }) {
      var posts = 0;
      final scheduled = <Duration>[];
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: MockClient((_) async {
          posts++;
          return respond();
        }),
        rateLimitService: rateLimitService,
        cipher: _testCipher,
        hmacKey: _testKey,
        createTimer: (d, cb) {
          scheduled.add(d);
          return Timer(const Duration(days: 1), () {});
        },
        now: now,
      );
      addTearDown(service.dispose);
      return (service: service, scheduled: scheduled, posts: () => posts);
    }

    test('a retryable worker response backs the item off, schedules a flush and stops the drain (#327)', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      await queueItems(box, 2);
      final now = DateTime(2026, 9, 25, 12);
      final r = retryService(() => http.Response('', 503), now: () => now);

      await r.service.flushQueue();

      expect(r.posts(), 1);
      expect(box.length, 2);
      final item = storedItem(box, 'q-0');
      expect(item.attempts, 1);
      expect(item.nextRetryAt, now.add(const Duration(seconds: kFeedbackRetryBaseSeconds)));
      expect(storedItem(box, 'q-1').attempts, 0);
      expect(r.scheduled, [const Duration(seconds: kFeedbackRetryBaseSeconds)]);
    });

    test('the backoff doubles with each attempt', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final item = PendingFeedback(
        id: 'q-0',
        type: 'bug',
        message: 'failing',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime(2026, 9, 25),
        attempts: 2,
      );
      await box.put(item.id, item.toMap(_testKey));
      final now = DateTime(2026, 9, 25, 12);
      final r = retryService(() => http.Response('', 503), now: () => now);

      await r.service.flushQueue();

      expect(storedItem(box, 'q-0').attempts, 3);
      expect(r.scheduled, [const Duration(seconds: kFeedbackRetryBaseSeconds * 4)]);
    });

    for (final (header, expected) in [
      ('3600', const Duration(seconds: 3600)),
      ('999999', const Duration(seconds: kFeedbackRetryMaxSeconds)),
      (HttpDate.format(DateTime.utc(2026, 9, 25, 14)), const Duration(hours: 2)),
      ('10', const Duration(seconds: kFeedbackRetryBaseSeconds)),
      ('soon', const Duration(seconds: kFeedbackRetryBaseSeconds)),
      ('-5', const Duration(seconds: kFeedbackRetryBaseSeconds)),
      (
        HttpDate.format(DateTime.utc(2026, 9, 25, 11)),
        const Duration(seconds: kFeedbackRetryBaseSeconds),
      ),
    ]) {
      test('Retry-After "$header" sets a ${expected.inSeconds}s backoff', () async {
        final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
        await queueItems(box, 1);
        final now = DateTime.utc(2026, 9, 25, 12);
        final r = retryService(
          () => http.Response('', 429, headers: {'retry-after': header}),
          now: () => now,
        );

        await r.service.flushQueue();

        expect(storedItem(box, 'q-0').nextRetryAt, now.add(expected));
        expect(r.scheduled, [expected]);
      });
    }

    test('an item still backing off is skipped without charging the limiter, then posted once due', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      var now = DateTime(2026, 9, 25, 12);
      final item = PendingFeedback(
        id: 'q-0',
        type: 'bug',
        message: 'backing off',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime(2026, 9, 25),
        attempts: 1,
        nextRetryAt: now.add(const Duration(minutes: 5)),
      );
      await box.put(item.id, item.toMap(_testKey));
      final storage = <String, String>{};
      final r = retryService(
        () => http.Response('{"url":"x"}', 201),
        now: () => now,
        rateLimitService: RateLimitService(testStorage: storage, now: () => now),
      );

      await r.service.flushQueue();
      expect(r.posts(), 0);
      expect(storage, isEmpty);
      expect(box.length, 1);

      now = now.add(const Duration(minutes: 5, seconds: 1));
      await r.service.flushQueue();
      expect(r.posts(), 1);
      expect(box.length, 0);
    });

    test('an item still backing off does not hold up a due item behind it', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      await queueItems(box, 2);
      final now = DateTime(2026, 9, 25, 12);
      final waiting = storedItem(box, 'q-0')
          .afterFailedAttempt(now.add(const Duration(minutes: 5)));
      await box.put('q-0', waiting.toMap(_testKey));
      final before = Map<String, dynamic>.from(box.get('q-0') as Map);
      final r = retryService(() => http.Response('{"url":"x"}', 201), now: () => now);

      await r.service.flushQueue();

      expect(r.posts(), 1);
      expect(box.keys, ['q-0']);
      expect(Map<String, dynamic>.from(box.get('q-0') as Map), before);
    });

    test('an item that outlived the TTL since launch is deleted unsent and the drain continues (#485)', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      await queueItems(box, 1);
      final now = DateTime(2026, 9, 25).add(const Duration(days: kFeedbackQueueTtlDays + 1));
      final fresh = PendingFeedback(
        id: 'q-fresh',
        type: 'bug',
        message: 'recent',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: now,
      );
      await box.put(fresh.id, fresh.toMap(_testKey));
      final bodies = <String>[];
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: MockClient((request) async {
          bodies.add(request.body);
          return http.Response('{"url":"x"}', 201);
        }),
        cipher: _testCipher,
        hmacKey: _testKey,
        now: () => now,
      );
      addTearDown(service.dispose);

      await service.flushQueue();

      expect(bodies, [contains('recent')]);
      expect(box.length, 0);
    });

    test('an expired item is deleted even when a failing item ahead of it stops the flush (#485)', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      await queueItems(box, 1);
      final now = DateTime(2026, 9, 25).add(const Duration(days: kFeedbackQueueTtlDays + 1));
      final failing = PendingFeedback(
        id: 'a-failing',
        type: 'bug',
        message: 'keeps failing',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: now,
      );
      await box.put(failing.id, failing.toMap(_testKey));
      final r = retryService(() => http.Response('', 503), now: () => now);

      await r.service.flushQueue();

      expect(r.posts(), 1);
      expect(box.keys, ['a-failing']);
    });

    test('an item is dropped after kFeedbackMaxAttempts retryable responses', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final item = PendingFeedback(
        id: 'q-0',
        type: 'bug',
        message: 'never accepted',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime(2026, 9, 25),
        attempts: kFeedbackMaxAttempts - 1,
      );
      await box.put(item.id, item.toMap(_testKey));
      final r = retryService(() => http.Response('', 503), now: () => DateTime(2026, 9, 25, 12));

      await r.service.flushQueue();

      expect(r.posts(), 1);
      expect(box.length, 0);
      expect(r.scheduled, isEmpty);
    });

    test('a network error leaves the item unchanged and stops the drain without a timer', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      await queueItems(box, 2);
      final before = Map<String, dynamic>.from(box.get('q-0') as Map);
      final r = retryService(
        () => throw const SocketException('offline'),
        now: () => DateTime(2026, 9, 25, 12),
      );

      await r.service.flushQueue();

      expect(r.posts(), 1);
      expect(box.length, 2);
      expect(Map<String, dynamic>.from(box.get('q-0') as Map), before);
      expect(r.scheduled, isEmpty);
    });

    test('a concurrent flushQueue call does not double-POST the same item', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      await queueItems(box, 1);

      var posts = 0;
      final gate = Completer<void>();
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: MockClient((_) async {
          posts++;
          await gate.future;
          return http.Response('{"url":"x"}', 201);
        }),
        cipher: _testCipher,
        hmacKey: _testKey,
        now: () => DateTime(2026, 9, 25, 12),
      );

      final a = service.flushQueue();
      final b = service.flushQueue();
      for (var i = 0; i < 100 && posts == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      gate.complete();
      await Future.wait([a, b]);

      expect(posts, 1, reason: 'a duplicate POST means a duplicate GitHub issue');
      expect(box.length, 0);

      await service.flushQueue();
      expect(posts, 1,
          reason: 'the _flushing guard must release once the first flush completes');
    });

    for (final status in [400, 401, 403]) {
      test('a permanent $status rejection during flush drops the item and the drain continues',
          () async {
        final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
        await queueItems(box, 2);
        var calls = 0;
        final r = retryService(
          () => http.Response('', calls++ == 0 ? status : 201),
          now: () => DateTime(2026, 9, 25, 12),
        );

        await r.service.flushQueue();

        expect(r.posts(), 2);
        expect(box.length, 0);
        expect(r.scheduled, isEmpty);
      });
    }
  });

  group('FeedbackService.expireOldItems', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('expire_test_');
      Hive.init(tempDir.path);
    });

    tearDown(() async {
      await Hive.deleteBoxFromDisk('feedback_worker_queue');
      await Hive.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    final neverCalled = MockClient(
        (_) async => throw StateError('expireOldItems must not POST'));

    test('deletes items older than the TTL and keeps newer ones', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final old = PendingFeedback(
        id: 'old',
        type: 'bug',
        message: 'stale item',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now().subtract(const Duration(days: kFeedbackQueueTtlDays + 1)),
      );
      final fresh = PendingFeedback(
        id: 'fresh',
        type: 'bug',
        message: 'recent item',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now().subtract(const Duration(days: 1)),
      );
      await box.put(old.id, old.toMap(_testKey));
      await box.put(fresh.id, fresh.toMap(_testKey));

      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: neverCalled,
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      await service.expireOldItems(kFeedbackQueueTtlDays);

      expect(box.keys.toList(), ['fresh']);
    });

    test('drops tampered items during the sweep regardless of age', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final fresh = PendingFeedback(
        id: 'fresh',
        type: 'bug',
        message: 'recent item',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now().subtract(const Duration(days: 1)),
      );
      final map = fresh.toMap(_testKey);
      map['message'] = 'tampered';
      await box.put(fresh.id, map);

      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: neverCalled,
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      await service.expireOldItems(kFeedbackQueueTtlDays);

      expect(box.length, 0);
    });

    test('a tampered field JSON cannot encode does not abort the sweep', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final fresh = PendingFeedback(
        id: 'fresh',
        type: 'bug',
        message: 'recent item',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now().subtract(const Duration(days: 1)),
      );
      final old = PendingFeedback(
        id: 'old',
        type: 'bug',
        message: 'stale item',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now().subtract(const Duration(days: kFeedbackQueueTtlDays + 1)),
      );
      final map = fresh.toMap(_testKey);
      map['message'] = DateTime(2020, 1, 1);
      await box.put(fresh.id, map);
      await box.put(old.id, old.toMap(_testKey));

      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: neverCalled,
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      await service.expireOldItems(kFeedbackQueueTtlDays);

      expect(box.length, 0);
    });

    test('drops non-Map rows', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      await box.put('junk', 'not-a-map');
      final fresh = PendingFeedback(
        id: 'fresh',
        type: 'bug',
        message: 'recent item',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now().subtract(const Duration(days: 1)),
      );
      await box.put(fresh.id, fresh.toMap(_testKey));

      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: neverCalled,
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      await service.expireOldItems(kFeedbackQueueTtlDays);

      expect(box.keys.toList(), ['fresh']);
    });

    test('with a null hmacKey the box is left untouched (fail-safe)', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      final fresh = PendingFeedback(
        id: 'fresh',
        type: 'bug',
        message: 'recent item',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now().subtract(const Duration(days: 1)),
      );
      await box.put(fresh.id, fresh.toMap(_testKey));

      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: neverCalled,
        cipher: _testCipher,
        // hmacKey: null
      );

      await service.expireOldItems(kFeedbackQueueTtlDays);

      expect(box.keys.toList(), ['fresh'],
          reason: 'an unavailable key must not destroy queued feedback');
    });
  });

  group('FeedbackService.clearQueue', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('clear_queue_test_');
      Hive.init(tempDir.path);
    });

    tearDown(() async {
      await Hive.deleteBoxFromDisk('feedback_worker_queue');
      await Hive.close();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('clears a populated queue and returns true', () async {
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      for (int i = 0; i < 3; i++) {
        final item = PendingFeedback(
          id: 'item-$i',
          type: 'bug',
          message: 'queued msg $i',
          screenshotB64: '',
          appVersion: '1.0.0+1',
          os: 'android',
          device: 'test',
          createdAt: DateTime(2025, 1, 1),
        );
        await box.put(item.id, item.toMap(_testKey));
      }
      expect(box.length, 3);

      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      final result = await service.clearQueue();

      expect(result, isTrue);
      expect(box.length, 0);
    });

    test('returns true on an empty queue', () async {
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        cipher: _testCipher,
        hmacKey: _testKey,
      );

      final result = await service.clearQueue();

      expect(result, isTrue);
      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      expect(box.length, 0);
    });

    test('queue remains usable after clear', () async {
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        cipher: _testCipher,
        hmacKey: _testKey,
      );
      await service.clearQueue();

      final client = MockClient((_) async => http.Response('', 503));
      final submittingService = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        cipher: _testCipher,
        hmacKey: _testKey,
      );
      await submittingService.submit(
        type: 'bug',
        message: 'after clear message',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
      );

      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      expect(box.length, 1);
    });
  });

  group('FeedbackService null-hmacKey fail-safe', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('hive_feedback_service_null_key_test_');
      Hive.init(tempDir.path);
    });

    tearDown(() async {
      await Hive.close();
      await tempDir.delete(recursive: true);
    });

    test('_enqueue with null hmacKey skips persist — flushQueue sees nothing', () async {
      // Simulates secure storage failure: FeedbackService constructed with hmacKey: null.
      // submit() will try to POST; on failure it calls _enqueue, which must be a no-op.
      final client = MockClient((_) async => throw Exception('network error'));
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: client,
        // hmacKey: null — simulates storage failure
      );
      final result = await service.submit(
        type: 'bug',
        message: 'test message for null key path',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
      );

      expect(result.outcome, FeedbackOutcome.notSent,
          reason: 'nothing was stored, so it must not be reported as queued');
      final box = await Hive.openBox('feedback_worker_queue');
      expect(box.length, 0,
          reason: '_enqueue must skip write when hmacKey is null');
    });

    test('with hmacKey but no cipher nothing is written and the encrypted queue survives (#317)',
        () async {
      final queued = PendingFeedback(
        id: 'queued',
        type: 'bug',
        message: 'queued before the Keystore failed',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
        createdAt: DateTime.now(),
      );
      final encrypted = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      await encrypted.put(queued.id, queued.toMap(_testKey));
      await Hive.close();

      // Transient Keystore failure: the cipher is unavailable, the HMAC key is not.
      final service = FeedbackService(
        workerUrl: 'https://example.com/',
        httpClient: MockClient((_) async => throw Exception('network error')),
        hmacKey: _testKey,
      );
      await service.submit(
        type: 'bug',
        message: 'submitted while the cipher is unavailable',
        screenshotB64: '',
        appVersion: '1.0.0+1',
        os: 'android',
        device: 'test',
      );
      await service.flushQueue();
      await service.expireOldItems(kFeedbackQueueTtlDays);
      expect(await service.clearQueue(), isFalse);
      await Hive.close();

      final box = await Hive.openBox('feedback_worker_queue', encryptionCipher: _testCipher);
      expect(box.keys.toList(), ['queued'],
          reason: 'no plaintext write, and opening without the cipher must not truncate the box');
    });
  });
}
