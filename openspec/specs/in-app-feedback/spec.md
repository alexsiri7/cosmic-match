# In-App Feedback

## Purpose

Players and testers can report bugs and ideas without leaving the game, with an annotated screenshot of what they were looking at. Reports reach the developer as GitHub issues through a feedback worker, survive being offline, and are collected with consent, minimal data and abuse limits.

## Requirements

### Requirement: Feedback opens with an annotatable screenshot

Send feedback SHALL be reachable from the home screen and the game screen. It SHALL capture the current screen and open a sheet with a type choice (bug, feature, other), a description field and the screenshot, on which the player can draw red freehand marks. The marks SHALL be composited onto the screenshot that is sent, at the screenshot's resolution. The preview SHALL show the whole screenshot that is sent. If capture fails, the sheet SHALL still open, with a blank screenshot.

#### Scenario: Marking a bug
- GIVEN the game screen
- WHEN the player opens feedback and circles a tile on the screenshot
- THEN the submitted screenshot shows the red circle in the same place

#### Scenario: Marking beside the screenshot
- GIVEN the preview shows a screenshot narrower or shorter than the preview box
- WHEN the player draws in the empty band beside it
- THEN the mark is shown neither in the preview nor in the submitted screenshot

#### Scenario: Marking past the preview's edge
- GIVEN the player has panned the screenshot
- WHEN a mark is dragged past the edge of the preview box
- THEN the part past the edge is in neither the preview nor the submitted screenshot

#### Scenario: Unreadable screenshot
- GIVEN a screenshot the sheet cannot read
- WHEN the sheet opens
- THEN the preview says the screenshot won't be attached, and it is not sent

#### Scenario: Capture fails
- GIVEN screenshot capture throws
- WHEN the player opens feedback
- THEN the sheet opens and can be submitted

### Requirement: The screenshot can be panned while marking it

A toggle SHALL switch the screenshot preview between drawing and panning. A mark SHALL land on the sent screenshot where it was drawn, however far the screenshot was panned.

#### Scenario: Marking a panned screenshot
- GIVEN the player switched to pan mode, moved the screenshot, and switched back to drawing
- WHEN the player circles a tile on the screenshot
- THEN the submitted screenshot shows the red circle on that tile

### Requirement: Submission requires a real description and consent

Submit SHALL be enabled only when the trimmed description is 10 to 500 characters, the player has ticked a consent box that states exactly what is sent (type, description, app version, OS, plus screenshot and device model unless left out) and where it goes (a public GitHub issue) and for how long, no submission is in flight and no cooldown is active. The service SHALL independently reject descriptions outside those bounds. The sheet SHALL show the privacy policy's address and offer to copy it.

#### Scenario: Too short
- GIVEN a description of "bad"
- WHEN the sheet is shown
- THEN Submit is disabled

#### Scenario: No consent
- GIVEN a 40-character description and the consent box unticked
- WHEN the sheet is shown
- THEN Submit is disabled

### Requirement: The player can leave out the screenshot and device model

The sheet SHALL let the player leave out the screenshot and the device model, both included by default. A screenshot left out SHALL be sent empty and a device model left out SHALL be replaced by the OS name, and the consent text SHALL no longer name what was left out.

#### Scenario: Leaving out the screenshot and device model
- GIVEN the player turns off both the screenshot and the device model
- WHEN feedback is submitted
- THEN no screenshot is sent, the OS name is sent in place of the device model, and the consent text names neither

### Requirement: An oversized screenshot is left out, not the report

When the annotated screenshot's base64 encoding is larger than 2 MB, the system SHALL send the report with an empty screenshot rather than refusing or truncating it, and the sheet SHALL tell the player the screenshot couldn't be attached. The service SHALL apply the same limit to every report it is given.

#### Scenario: Screenshot too large
- GIVEN an annotated screenshot whose base64 encoding is just over 2 MB
- WHEN feedback is submitted
- THEN the report is sent without a screenshot
- AND the player is told the screenshot couldn't be attached

### Requirement: Feedback is sent to the worker and signed

Submitting SHALL send the type, description, screenshot, app version, OS and a human-readable device model to the configured feedback worker, timing out after 15 seconds. A screenshot or device model the player left out SHALL be sent as described above. When a signing secret is configured at build time, each request SHALL carry a timestamp and an HMAC-SHA256 signature over the timestamp and the exact body.

#### Scenario: Signed submission
- GIVEN a signing secret configured at build time
- WHEN feedback is submitted
- THEN the type, description, screenshot, app version, OS and device model are sent to the configured feedback worker, timing out after 15 seconds
- AND the request carries a timestamp and an HMAC-SHA256 signature over the timestamp and the exact body

### Requirement: Worker responses decide success, drop or retry

A created response SHALL count as success even if its body cannot be read; a bad-request, unauthorised or forbidden response SHALL be dropped for good; any other failure SHALL be retried later. On an immediate created response whose body links an issue in the feedback repository, the player SHALL be shown the issue number. The sheet SHALL tell the player whether the report was sent, queued to be sent later, or not sent; when it was not sent, the sheet SHALL stay open with the description kept.

#### Scenario: Created response
- GIVEN the worker answers 201 with an unreadable body
- WHEN feedback is submitted
- THEN the submission counts as a success

#### Scenario: Issue reference shown
- GIVEN the worker answers 201 with the URL of an issue in the feedback repository
- WHEN feedback is submitted from the sheet
- THEN the player is shown that issue's number and can copy its link

#### Scenario: Rejected signature
- GIVEN the worker answers 401
- WHEN feedback is submitted
- THEN the report is dropped and never queued for retry

#### Scenario: Worker down
- GIVEN the worker answers 503
- WHEN feedback is submitted
- THEN the report is queued for retry

#### Scenario: Report not delivered
- GIVEN the worker answers 503
- WHEN feedback is submitted from the sheet
- THEN the player is told it will be sent later

### Requirement: Unsent feedback waits offline, briefly

A report that fails retryably SHALL be kept in an encrypted, signed local queue of at most 20 reports and about 10 MB in total, dropping the oldest when either limit would be exceeded. When connectivity returns, the system SHALL attempt to send the queued reports, one flush at a time, discarding any corrupt entry without stopping the rest, deleting each one that is sent, and stopping that flush at the first report that cannot be sent, to be retried later.

#### Scenario: Back online
- GIVEN three queued reports, one of them corrupt
- WHEN connectivity returns
- THEN the two valid reports are sent and removed
- AND the corrupt one is discarded

#### Scenario: Queue full by size
- GIVEN queued reports whose screenshots total nearly 10 MB
- WHEN another report with a large screenshot is queued
- THEN the oldest reports are dropped until the queue fits within 10 MB

### Requirement: Stale queued reports expire

At every launch, and whenever the queue is flushed, queued reports older than 7 days SHALL be deleted without being sent. The home screen SHALL offer to clear the queue, after confirmation, reporting whether it worked.

#### Scenario: Stale report
- GIVEN a report queued 8 days ago
- WHEN the app starts
- THEN the report is deleted without being sent

#### Scenario: Report goes stale while the app runs
- GIVEN a report queued 6 days ago and the app left running
- WHEN connectivity returns 2 days later
- THEN the report is deleted without being sent

### Requirement: Feedback is rate limited per device

The system SHALL block a submission within 30 seconds of the previous one, and after 5 submissions in a fixed 60-minute window that opens at the first submission made while no window is open, showing a live "Try again in N seconds" countdown while blocked. If the rate-limit record cannot be read or written, the submission SHALL be allowed.

#### Scenario: Sixth report in an hour
- GIVEN five reports sent in the last 40 minutes
- WHEN the player tries to send another
- THEN it is blocked until the hour window allows it

#### Scenario: Blocked submission keeps the report
- GIVEN a cooldown or hourly cap is active when Submit is tapped
- WHEN the limiter refuses
- THEN the sheet stays open with the description kept and the countdown shown

#### Scenario: Storage fault
- GIVEN the rate-limit storage throws
- WHEN the player submits
- THEN the submission goes ahead

### Requirement: Reports left without detail are closed

Once a day, an issue labelled as needing more information that has had no activity for 7 days SHALL be marked stale with a comment saying it will be closed, and SHALL be closed after 7 more days without activity. Pull requests, issues without that label, and issues labelled security, human-needed or pinned SHALL never be marked or closed.

#### Scenario: No reply
- GIVEN a feedback issue labelled as needing more information, untouched for 7 days
- WHEN the daily triage runs
- THEN it is marked stale with a warning comment
- AND it is closed if still untouched 7 days later

#### Scenario: Security report
- GIVEN an idle issue labelled both as needing more information and security
- WHEN the daily triage runs
- THEN it is left alone
