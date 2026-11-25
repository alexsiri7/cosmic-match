import 'dart:typed_data';

/// 1x1 transparent PNG used as a fallback for screenshots.
final kTransparentPng = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D,
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0B, 0x49, 0x44, 0x41, 0x54, 0x78, 0xDA, 0x63, 0x60, 0x00, 0x02, 0x00,
  0x00, 0x05, 0x00, 0x01, 0xE9, 0xFA, 0xDC, 0xD8, 0x00, 0x00, 0x00, 0x00,
  0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

/// Minimum length (after trim) for a user-supplied feedback description.
/// Enforced both in the UI (`FeedbackSheet`) and the service (`FeedbackService`)
/// to keep low-signal reports out of the GitHub pipeline.
const int kMinFeedbackMessageLength = 10;

/// Maximum length (after trim) for a user-supplied feedback description (SEC-RPT-003).
/// Enforced both in the UI (`FeedbackSheet` via `TextField.maxLength`) and the
/// service (`FeedbackService`) — the UI cap prevents entry; the service guard
/// is belt-and-suspenders for any caller that bypasses the UI.
const int kMaxFeedbackMessageLength = 500;

/// Maximum size in bytes of the base64-encoded screenshot payload sent to the
/// Cloudflare Worker (SEC-RPT-003). 2 MB accommodates a typical annotated
/// screenshot with room to spare while preventing resource exhaustion.
const int kMaxScreenshotB64Bytes = 2 * 1024 * 1024; // 2 MB

/// Upper bound on the approximate total size of the offline feedback queue
/// (#495). The queue box is loaded whole when opened, so this bounds startup
/// memory; the oldest items are evicted to stay under it.
const int kMaxFeedbackQueueBytes = 10 * 1024 * 1024; // 10 MB

/// Number of days after which feedback queue items are automatically
/// expired on app startup. Limits retention of user-generated content
/// in line with GDPR/CCPA data-minimisation principles.
const int kFeedbackQueueTtlDays = 7;

/// GitHub repository the feedback worker files reports into. Shown to the
/// user in the consent text and sent in the worker payload; keep the two in
/// sync (SEC-02). The payload field is client-supplied, but the worker
/// validates it against a hardcoded allowlist and its GitHub token is scoped
/// to only the allowlisted repos, so a forged value cannot route an issue
/// elsewhere (verified against alexsiri7/interstellarai.net
/// workers/feedback/src/index.ts — `ALLOWED_REPOS`, #307, #474).
const String kFeedbackIssuesRepo = 'alexsiri7/cosmic-match';

/// Published from `docs/privacy.html` via GitHub Pages; shown in the feedback
/// sheet (#313).
const String kPrivacyPolicyUrl = 'https://alexsiri7.github.io/cosmic-match/privacy.html';

/// Minimum seconds between feedback submissions on the same device (SEC-RPT-008).
const int kFeedbackCooldownSeconds = 30;

/// Maximum feedback submissions allowed per hour per device (SEC-RPT-008).
const int kFeedbackMaxPerHour = 5;

/// First backoff delay after a retryable worker response to queued feedback (#327).
const int kFeedbackRetryBaseSeconds = 300;

/// Upper bound on any feedback retry backoff delay, including one from `Retry-After` (#327).
const int kFeedbackRetryMaxSeconds = 86400;

/// A queued feedback item is dropped after this many retryable worker responses (#327).
const int kFeedbackMaxAttempts = 10;
