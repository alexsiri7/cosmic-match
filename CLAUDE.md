# CLAUDE.md

## Commands

```bash
# Analyse
flutter analyze

# Test
flutter test

# Build (debug APK)
flutter build apk --debug

# Build (release AAB) — requires android/key.properties (see android/key.properties.example)
flutter build appbundle --release
# To enable Sentry crash reporting, add: --dart-define=SENTRY_DSN=<your-dsn>
# (CI injects this automatically via the SENTRY_DSN secret)
# To override the feedback worker endpoint, add: --dart-define=FEEDBACK_WORKER_URL=<your-worker-url>
# (CI reads this from the FEEDBACK_WORKER_URL repository variable; defaults to https://feedback.alexsiri7.workers.dev/)
# To sign feedback requests (timestamp + body) with HMAC-SHA256, add: --dart-define=FEEDBACK_HMAC_SECRET=<your-secret>
# (CI injects this automatically via the FEEDBACK_HMAC_SECRET secret; if omitted, feedback is sent unsigned; the production worker will reject it once server-side verification lands)

# Generate Hive adapters (run after adding new Hive types)
dart run build_runner build --delete-conflicting-outputs

# Dependency changes — always recommit pubspec.lock after running pub get/upgrade
# (see SECURITY.md §11.1 for full lockfile policy)
flutter pub get
# Gradle/Android-plugin/Flutter bumps — also regenerate android/gradle/verification-metadata.xml
# (see SECURITY.md §11.1 for the command)
```

## Project Layout

```
lib/
  core/           # Cross-cutting primitives shared across layers
                  #   logger.dart — `gameLogger` (single project-wide logger instance)
                  #   constants.dart — `kTransparentPng` (1×1 PNG fallback for screenshot capture)
                  #   sentry_filters.dart — `dropUnactionableEvents` composite beforeSend filter; delegates to
                  #     `dropUnactionableAbort` (#145, channel-buffer Abort),
                  #     `dropSyscallAbort` (#197, syscall native-abort frames) and
                  #     `dropGoogleFontsFetchFailure` (#140, google_fonts CDN fetch failures)
                  #   crc_integrity.dart — `canonicalizeMap()` / `computeHmac()` / `isValidHmac()` shared
                  #     HMAC-SHA256 integrity utilities (file name is historical; CRC32 was replaced in #201)
  game/           # Flame game, FSM, world, components
                  #   Input/FSM enums (GamePhase, SwipeDirection) defined in match3_game.dart
                  #   grid_logic.dart — pure grid-data operations (gravity, refill, swap); no Flame deps
                  #   turn_resolver.dart — pure scoring (CM-011) and swap-revert / cascade-continue /
                  #     best-score rules; GridWorld drives it step by step; no Flame deps
    theme/        # Tile color palette constants (kTilePalette — derived from TileType.colorValue;
                  #   kTileGlowPalette — derived from TileType.glowValue, used for selection border;
                  #   kTileSelectedOverlay — transparent, selection drawn by _GlowBorder stroke;
                  #   cosmic_theme.dart — Lyra galaxy tokens: kCosmicInk, kCosmicNebulaA/B, kCosmicAccent, kCosmicWarning, kBoardBackdrop, kGridLine)
  models/         # Pure data: Score, TileType, LevelProgress, PendingFeedback (offline queue item),
                  #   FeedbackResult (submit outcome) and feedbackOutcomeMessage (outcome → player copy),
                  #   ScreenshotAnnotation (feedback strokes + pan; preview → image transform)
  screens/        # Flutter screens: HomeScreen, MapScreen, GameScreen, modals
                  #   FeedbackSheet — bottom-sheet with screenshot annotation overlay
                  # Navigation: _Screen enum + _buildScreen() in main.dart
  services/       # Hive persistence (ProgressService) and key management (KeyService)
                  #   FeedbackService — orchestrates submit/offline queue (connectivity-triggered flush)
                  #   FeedbackQueue — the encrypted, HMAC-verified Hive box of queued feedback: the one
                  #     place invalid rows are rejected; size/byte cap on add, TTL expiry sweep
                  #   FeedbackWorkerClient — encodes, signs, POSTs to the Cloudflare Worker; classifies the
                  #     reply as a sealed WorkerResponse (Accepted/Rejected/Retryable/Unreachable)
                  #   feedback_policy.dart — pure message/screenshot validation (shared with FeedbackSheet),
                  #     retry backoff and Retry-After parsing
                  #   rate_limit_policy.dart — pure feedback rate-limit rules (30 s cooldown, 5/hour cap;
                  #     SEC-RPT-008): sealed RateLimitDecision (Allowed/CoolingDown/HourlyCapReached)
                  #   RateLimitService — loads/saves the limiter state through a RateLimitStore
                  #     (FlutterSecureStorage in production) and applies the policy; fails open on storage error
  widgets/        # Flutter overlay widgets (HudOverlay — driven by Match3Game.scoreNotifier)
test/             # Unit tests mirror lib/ structure
```

## Architecture Invariants

### FSM Transitions (`lib/game/match3_game.dart`)

`_validTransitions` is the single source of truth for legal `GamePhase` transitions made
via `transitionTo`. When adding a new phase, update the map — illegal transitions assert in
debug and reset to idle in release builds. Recovery paths that must never fail their own
reset use the non-validating `resetToIdle()` instead (CM-013, CM-042).

```
idle → swapping → matching → falling → cascading → matching
                ↳ idle (invalid swap)              ↳ falling → idle (no new matches)
```

Note: there is no `cascading → idle` direct edge by design. A cascade that ends cleanly
must pass through `matching → falling → idle`.

### Pattern Detection Priority (`lib/game/pattern_detector.dart`)

Detection passes run in strict priority order. **Do NOT reorder**:

1. 5-in-a-row → Supernova
2. L/T shape → Black Hole
3. 4-in-a-row → Pulsar
4. 3-in-a-row → basic clear

Tiles consumed by a higher-priority pass are added to the `claimed` set and skipped by
lower-priority passes, preventing double-counting.

### HMAC-SHA256 Persistence Contract (`lib/models/level_progress.dart`, `lib/services/progress_service.dart`; `lib/models/pending_feedback.dart`, `lib/services/feedback_queue.dart`)

Any Hive-backed model must include an `hmac` field in its `toMap(hmacKey)` output, computed
over all other fields using a key-sorted canonical representation (`canonicalizeMap()`) and
signed with HMAC-SHA256 using the device-local key from `KeyService`. The class that reads
the box must reject any map with a missing or mismatched signature. When the
HMAC key or the cipher is unavailable, the box is never opened: saves are skipped and loads
return initial values (fail-safe).

- `LevelProgress.toMap()` / `ProgressService._isValid()` — resets to `LevelProgress.initial()` on tamper
- `PendingFeedback.toMap()` / `FeedbackQueue._readValid()` — drops the invalid worker-queue entry on tamper

When adding new fields to either model:
- Include them in `toMap()` before computing the HMAC
- The canonicalized format sorts keys alphabetically, so insertion order does not matter

Do not reintroduce plain CRC32: it was replaced in #201 because it is forgeable (see CM-016 in
`requirements/requirements.yaml`).

**Cipher invariant**: `ProgressService` and `FeedbackQueue` both take an optional
`HiveAesCipher` (SEC-004; `FeedbackQueue` via its `StorageKeys`). A box opened with a cipher
cannot later be opened without one (and vice-versa): Hive's crash recovery truncates it. Both
therefore pair the cipher
and HMAC key via `StorageKeys.of()` (`lib/services/key_service.dart`) and never open their box
unless both are available (#317). For V1 there are no existing users, so this is safe. In
future migrations, ensure the cipher parameter is consistent across all instantiation sites.

### SEC-008 Integrity Controls

SECURITY.md §1.1 is the single reference for the client-side integrity controls: what each
does, where it lives, and its limits. Update that table when a control changes; do not copy
it here.
