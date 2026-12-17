# Release and Distribution

## Purpose

The goal is a polished game on the Google Play Store. Releases must be signed and reproducible with secrets kept out of the repository, every change must pass automated checks first, store imagery must match the real game, and players must receive updates without being interrupted.

## Requirements

### Requirement: The game targets Android and needs almost nothing

The game SHALL run on Android 8 (API 26) and later, SHALL request no permission other than internet access, and SHALL work without accounts, a backend or leaderboards.

#### Scenario: Install
- GIVEN an Android 8 device
- WHEN the game is installed
- THEN the only permission requested is internet access

### Requirement: Network traffic is encrypted and app data stays out of backups

The app SHALL refuse cleartext HTTP, SHALL trust only the system's certificate authorities, SHALL exclude its data from Android backup, since its keys are bound to the device and would not restore elsewhere, and SHALL run its main activity with an empty task affinity and single-top launch mode, so another app cannot slip its own screen into the game's task.

#### Scenario: Plain HTTP
- GIVEN an address using http://
- WHEN the app tries to connect to it
- THEN the connection is refused

#### Scenario: Restoring a backup
- GIVEN a device backup taken with the game installed
- WHEN it is restored onto a new device
- THEN the game starts with no stored data

### Requirement: Configuration is injected at build time

The crash-reporting DSN, the feedback worker address and the feedback signing secret SHALL be supplied only at build time and SHALL NOT be written in the source, apart from the default worker address. A build supplied with none of them SHALL still produce a playable game, with crash reporting off and feedback sent unsigned.

#### Scenario: Bare build
- GIVEN a build with no configuration supplied
- WHEN the game is run
- THEN it plays normally

### Requirement: Releases are signed, obfuscated and free of repository tokens

A release SHALL be a signed Android App Bundle, also built as an APK, with code obfuscated and debug symbols split out. Signing credentials SHALL come only from a local file excluded from the repository, documented by an example file, or from CI secrets. Debug symbols SHALL be uploaded for crash reporting when an upload token is present, and skipped, not failed, when it is not. The release build SHALL fail if a GitHub token is present in its environment.

#### Scenario: Token leak guard
- GIVEN a GitHub token is visible to the release build
- WHEN the release runs
- THEN the build fails

#### Scenario: No symbol token
- GIVEN no symbol upload token
- WHEN the release runs
- THEN the bundle is built and symbol upload is skipped

### Requirement: Every change passes checks before release

Every proposed change SHALL pass static analysis, the unit, widget and golden-image tests, and the integration tests on an Android emulator. Every proposed change SHALL also pass strict validation of these specifications. Dependency changes SHALL commit the updated lockfile with them so builds are reproducible.

#### Scenario: Visual regression
- GIVEN a change that alters how a fresh board renders
- WHEN checks run
- THEN the golden-image test fails

#### Scenario: Requirement without a scenario
- GIVEN a change that adds a requirement with no scenario
- WHEN checks run
- THEN specification validation fails

### Requirement: Screened changes cannot touch sensitive areas

When a pull request closes an issue approved only by automated screening, without the owner's approval, the unsafe-change check SHALL fail if the pull request touches CI, build, signing, secret-handling or agent-instruction paths, adds or downgrades a dependency, or adds code that runs processes, reads environment variables or opens sockets. Every other pull request SHALL pass it. The check SHALL run from the base branch and SHALL NOT run the pull request's code.

#### Scenario: Screened change edits CI
- GIVEN a pull request closing an issue approved only by automated screening
- WHEN it modifies a workflow file
- THEN the unsafe-change check fails

#### Scenario: Owner-approved change
- GIVEN a pull request closing an issue the owner approved
- WHEN it modifies a workflow file
- THEN the unsafe-change check passes

### Requirement: Dependencies are watched and actions are pinned

Dependabot SHALL propose updates weekly for the Dart packages, the GitHub Actions, the Android Gradle build, the store-listing tools and the specification validator. Every GitHub Action used by a workflow SHALL be pinned to a full commit hash.

#### Scenario: Adding a workflow step
- GIVEN a workflow step that uses an action
- WHEN the workflow is read
- THEN the action is referenced by a full commit hash

### Requirement: Release versions come from the tag and the CI run

A CI release build SHALL take its version name from the pushed v* tag without its leading "v", or from the version in the package manifest when no tag was pushed, and its build number from the CI run number plus 1000, so every Play Store version code is higher than the last.

#### Scenario: Tagged release
- GIVEN tag v1.4.0 is pushed and the CI run number is 250
- WHEN the release is built
- THEN its version name is 1.4.0 and its build number is 1250

### Requirement: Builds without the release key are signed with a throwaway key

Only a push to main or of a v* tag SHALL be given the release signing key. Any other CI run, or one whose release key cannot be read, SHALL still build the release, signed with a newly generated key valid for one day; its bundle and APK SHALL be kept for 7 days under names marking them as not for the Play Store, and SHALL never be published. Every release job SHALL delete its signing material when it ends, whether it passed or failed.

#### Scenario: Pull request build
- GIVEN a pull request
- WHEN CI builds the release
- THEN it is signed with a throwaway key, kept for 7 days as not for the Play Store, and not published

#### Scenario: Build fails
- GIVEN a release build that fails partway
- WHEN the job ends
- THEN the keystore and signing properties are deleted

### Requirement: Main goes to internal testing and tags go to production

A push to main built with the release key SHALL upload its bundle to the Play Store internal track as a draft. A v* tag push built with the release key SHALL publish its bundle to the production track and create a GitHub release holding the bundle and APK, first waiting for a reviewer once one is set up on the production environment (SECURITY.md §8.7). A manual dispatch SHALL build but never publish. Only the publishing jobs SHALL receive the Play Store credentials.

#### Scenario: Merge to main
- GIVEN a push to main built with the release key
- WHEN CI finishes
- THEN the bundle is a draft on the internal track

#### Scenario: Dispatched run
- GIVEN CI dispatched by hand on main
- WHEN it runs
- THEN the release is built and nothing is published

### Requirement: The store listing is published from the repository

When the store-listing workflow is run on main, the system SHALL replace the Play Store en-US title, short and full descriptions, phone, 7-inch and 10-inch screenshots, feature graphic and icon with those committed under store-listing/, in a single edit.

#### Scenario: Listing update
- GIVEN new screenshots committed under store-listing/
- WHEN the store-listing workflow is run on main
- THEN the Play Store listing shows only the committed screenshots

### Requirement: Store screenshots come from the real UI

On request, the system SHALL regenerate the phone, 7-inch and 10-inch store screenshots from the game's own rendering tests and propose them as a change to the store listing, proposing nothing when they are unchanged.

#### Scenario: UI unchanged
- GIVEN the rendered screenshots match the stored ones
- WHEN regeneration is requested
- THEN no change is proposed

### Requirement: The privacy policy matches the app

The published privacy policy SHALL describe what the app does with data as shipped: progress kept only on the device; what crash reports carry; feedback sent only when the player submits it, with every field the consent text names; unsent feedback deleted after 7 days; and the home screen control that clears the feedback queue.

#### Scenario: Consent text and policy agree
- GIVEN the feedback consent text names a field that is sent
- WHEN the privacy policy is read
- THEN it names that field too

### Requirement: Updates install without interrupting play

On Android, when a newer version is available on the Play Store, the app SHALL download it in the background and then show a lasting "Update ready" notice with a Restart action that installs it. A failure anywhere in the update check SHALL NOT affect the game.

#### Scenario: Update downloaded
- GIVEN a newer version finishes downloading
- WHEN the player is on any screen
- THEN an "Update ready" notice with Restart is shown until acted on

#### Scenario: Update check fails
- GIVEN the Play Store cannot be reached
- WHEN the app starts
- THEN the game starts normally
