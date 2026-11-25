import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../core/constants.dart';
import '../core/crc_integrity.dart';
import '../core/logger.dart';
import '../models/pending_feedback.dart';
import 'feedback_policy.dart';

/// The issue number in [url] when it names an issue in [kFeedbackIssuesRepo],
/// else null. The worker supplies the URL, so only a number in the expected
/// shape is kept and nothing else from the response reaches the user.
@visibleForTesting
int? feedbackIssueNumber(String? url) {
  if (url == null) return null;
  final match = RegExp(
    '^https://github\\.com/${RegExp.escape(kFeedbackIssuesRepo)}/issues/(\\d+)\$',
  ).firstMatch(url);
  return match == null ? null : int.tryParse(match.group(1)!);
}

/// What the feedback worker made of one POST.
sealed class WorkerResponse {
  const WorkerResponse();
}

/// 201: the worker filed the report.
final class WorkerAccepted extends WorkerResponse {
  /// Null when the worker reported no issue URL in the expected repository.
  final int? issueNumber;
  const WorkerAccepted(this.issueNumber);
}

/// 400/401/403: refused for good; resending the same request cannot succeed.
final class WorkerRejected extends WorkerResponse {
  final int statusCode;
  const WorkerRejected(this.statusCode);
}

/// Any other status: the worker saw the request and asks for a later retry.
final class WorkerRetryable extends WorkerResponse {
  /// The worker's `Retry-After`, when it sent a parseable one.
  final Duration? retryAfter;
  const WorkerRetryable(this.retryAfter);
}

/// The request failed or timed out, so the worker saw no load.
final class WorkerUnreachable extends WorkerResponse {
  const WorkerUnreachable();
}

/// Encodes, signs and POSTs one feedback item to the worker and classifies
/// the response.
class FeedbackWorkerClient {
  final Uri _uri;
  final http.Client _httpClient;
  final String _hmacSecret;
  final DateTime Function() _now;

  FeedbackWorkerClient({
    required Uri uri,
    required http.Client httpClient,
    required String hmacSecret,
    required DateTime Function() now,
  })  : _uri = uri,
        _httpClient = httpClient,
        _hmacSecret = hmacSecret,
        _now = now;

  Future<WorkerResponse> post(PendingFeedback item) async {
    try {
      final body = _encodeBody(item);
      final response = await _httpClient
          .post(_uri, headers: _headers(body), body: body)
          .timeout(const Duration(seconds: 15));
      return _classify(response);
    } catch (e, stack) {
      gameLogger.w('FeedbackService: POST failed — queuing', error: e, stackTrace: stack);
      return const WorkerUnreachable();
    }
  }

  // `id` is stable across retries of the same queued item, so the signed
  // body identifies one submission and the worker can de-duplicate replays.
  static String _encodeBody(PendingFeedback item) => jsonEncode({
        'id': item.id,
        'repo': kFeedbackIssuesRepo,
        'type': item.type,
        'message': item.message,
        'screenshot': item.screenshotB64,
        'context': {
          'appVersion': item.appVersion,
          'os': item.os,
          'device': item.device,
        },
      });

  Map<String, String> _headers(String body) {
    final headers = <String, String>{'Content-Type': 'application/json'};
    // Unsigned when no secret is configured (dev builds); the production worker
    // will reject these with 401 once it enforces signatures (see CM-024).
    if (_hmacSecret.isNotEmpty) {
      final ts = (DateTime.now().millisecondsSinceEpoch ~/ 1000).toString();
      final sig = computeHmac('$ts.$body', utf8.encode(_hmacSecret));
      headers['X-Feedback-Timestamp'] = ts;
      headers['X-Feedback-Signature'] = 'sha256=$sig';
    }
    return headers;
  }

  WorkerResponse _classify(http.Response response) {
    final status = response.statusCode;
    if (status == 201) {
      // Best-effort: extract issue URL for logs, but never let a body-parse
      // failure flip a confirmed 201 success into a retry (would create
      // duplicate GitHub issues on the next flush).
      String? issueUrl;
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is Map) issueUrl = decoded['url'] as String?;
      } catch (e) {
        gameLogger.d('FeedbackService: 201 body parse failed — treating as success', error: e);
      }
      gameLogger.i('FeedbackService: posted successfully. Issue: ${issueUrl ?? '(url unavailable)'}');
      return WorkerAccepted(feedbackIssueNumber(issueUrl));
    }

    // 400 = bad body — permanent failure, do not retry
    if (status == 400) {
      gameLogger.w('FeedbackService: worker returned 400 — dropping item');
      return const WorkerRejected(400);
    }

    // 401/403 = auth failure — permanent, wrong HMAC key will never self-heal on retry
    if (status == 401 || status == 403) {
      gameLogger.e('FeedbackService: worker returned $status — auth failure, dropping item (check FEEDBACK_HMAC_SECRET)');
      return WorkerRejected(status);
    }

    gameLogger.w('FeedbackService: worker returned $status — will retry');
    return WorkerRetryable(parseRetryAfter(response.headers['retry-after'], _now()));
  }
}
