import 'package:flutter_test/flutter_test.dart';

import 'package:cosmic_match/models/feedback_result.dart';

void main() {
  group('feedbackOutcomeMessage', () {
    FeedbackOutcomeMessage messageFor(
      FeedbackOutcome outcome, {
      int? issueNumber,
      bool screenshotLost = false,
    }) =>
        feedbackOutcomeMessage(
          (outcome: outcome, issueNumber: issueNumber),
          screenshotLost: screenshotLost,
        );

    test('a sent report with an issue names it and links to it', () {
      final message = messageFor(FeedbackOutcome.sent, issueNumber: 42);

      expect(
        message,
        isA<FeedbackConfirmation>()
            .having((m) => m.text, 'text', 'Feedback sent as issue #42.')
            .having((m) => m.issueNumber, 'issueNumber', 42),
      );
    });

    test('a sent report without an issue just says it was sent', () {
      expect(
        messageFor(FeedbackOutcome.sent),
        isA<FeedbackConfirmation>()
            .having((m) => m.text, 'text', 'Feedback sent.')
            .having((m) => m.issueNumber, 'issueNumber', isNull),
      );
    });

    test('a queued report says it will be sent later', () {
      expect(
        messageFor(FeedbackOutcome.queued, issueNumber: 7),
        isA<FeedbackConfirmation>()
            .having(
              (m) => m.text,
              'text',
              "Couldn't reach the server — your feedback will be sent "
                  'automatically later.',
            )
            .having((m) => m.issueNumber, 'issueNumber', isNull),
      );
    });

    test('sent and queued reports say when the screenshot was lost', () {
      expect(
        messageFor(FeedbackOutcome.sent, screenshotLost: true).text,
        "Feedback sent. The screenshot couldn't be attached.",
      );
      expect(
        messageFor(FeedbackOutcome.queued, screenshotLost: true).text,
        endsWith(" The screenshot couldn't be attached."),
      );
    });

    test('rate-limited and not-sent reports are refusals with no note', () {
      expect(
        messageFor(FeedbackOutcome.rateLimited, screenshotLost: true),
        isA<FeedbackRefusal>().having((m) => m.text, 'text',
            'Too many reports — please wait before sending again.'),
      );
      expect(
        messageFor(FeedbackOutcome.notSent, screenshotLost: true),
        isA<FeedbackRefusal>()
            .having((m) => m.text, 'text', "Feedback couldn't be sent."),
      );
    });
  });
}
