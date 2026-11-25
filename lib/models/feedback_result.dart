/// What happened to a feedback submission, as reported to the player.
enum FeedbackOutcome {
  /// The worker accepted the report (201).
  sent,

  /// The POST failed in a retryable way; the report is stored for a later flush.
  queued,

  /// The rate limiter refused the submission before any POST; nothing was stored.
  rateLimited,

  /// The report was rejected or could not be stored; nothing will retry it.
  notSent,
}

/// [issueNumber] is set only for [FeedbackOutcome.sent] when the worker linked
/// an issue in `kFeedbackIssuesRepo`.
typedef FeedbackResult = ({FeedbackOutcome outcome, int? issueNumber});

/// What the feedback sheet tells the player about a submission.
sealed class FeedbackOutcomeMessage {
  final String text;
  const FeedbackOutcomeMessage(this.text);
}

/// The report was sent or queued: the sheet closes and a SnackBar says which,
/// with a link to [issueNumber] when it is known.
final class FeedbackConfirmation extends FeedbackOutcomeMessage {
  final int? issueNumber;
  const FeedbackConfirmation(super.text, {this.issueNumber});
}

/// Nothing was sent or stored: the sheet stays open, says why, and refreshes
/// the cooldown.
final class FeedbackRefusal extends FeedbackOutcomeMessage {
  const FeedbackRefusal(super.text);
}

/// The copy for [result]. [screenshotLost] is whether the player asked to
/// attach the screenshot but it could not be.
FeedbackOutcomeMessage feedbackOutcomeMessage(
  FeedbackResult result, {
  required bool screenshotLost,
}) {
  String withScreenshotNote(String text) =>
      screenshotLost ? "$text The screenshot couldn't be attached." : text;
  return switch (result) {
    (outcome: FeedbackOutcome.sent, issueNumber: final int issueNumber) =>
      FeedbackConfirmation(
        withScreenshotNote('Feedback sent as issue #$issueNumber.'),
        issueNumber: issueNumber,
      ),
    (outcome: FeedbackOutcome.sent, issueNumber: null) =>
      FeedbackConfirmation(withScreenshotNote('Feedback sent.')),
    (outcome: FeedbackOutcome.queued, issueNumber: _) => FeedbackConfirmation(
        withScreenshotNote(
          "Couldn't reach the server — your feedback will be sent "
          'automatically later.',
        ),
      ),
    (outcome: FeedbackOutcome.rateLimited, issueNumber: _) =>
      const FeedbackRefusal(
          'Too many reports — please wait before sending again.'),
    (outcome: FeedbackOutcome.notSent, issueNumber: _) =>
      const FeedbackRefusal("Feedback couldn't be sent."),
  };
}
