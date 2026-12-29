# App removal

## Purpose

Delete an owner-approved list of apps from a connected iPhone and report only what fresh scans show.

Regression evidence: [helper tests](../../../src/bin/appsnip-remove.rs), [app tests](../../../native/Tests/AppSnipTests/RemovalTests.swift) and [end-to-end tests](../../../native/Tests/AppSnipTests/EndToEndTests.swift).

## Requirements

### Requirement: Approve one exact list

AppSnip SHALL offer deletion only for apps in Storage Review that it can delete. The confirmation MUST name every app with its size and warnings, and require that the apps are personal and unmanaged, that an encrypted backup was made within 24 hours and that data loss is accepted, followed by fresh Mac authentication. An approval MUST apply once, to those exact apps, phone and scan, and expire after 30 minutes.

#### Scenario: Several apps
- **WHEN** the owner confirms a list and authenticates
- **THEN** that one approval covers every app shown and no others
- **AND** protected and kept apps, and apps with missing details, are left out with a reason in Storage Review

#### Scenario: Approval does not hold
- **WHEN** a confirmation is missing, authentication fails or is cancelled, or the list, a keep, the scan or the phone changes before it finishes
- **THEN** nothing is sent and the owner must start again

#### Scenario: Demo or agent draft
- **WHEN** the source is the demo or an agent draft
- **THEN** no deletion can be started

#### Scenario: Sensitive app in the list
- **WHEN** the list includes an app that may hold money, sign-in codes, records, messages or access
- **THEN** that app comes first with a warning
- **AND** deletion stays unavailable until the owner also confirms they can do without it

### Requirement: Check the phone before sending

The removal helper MUST verify the same phone, the same complete app list and an unprotected user app before sending. It MUST accept an app with a sensitive, VPN or mail signal only if the request states that the extra confirmation was given. It MUST send at most one request and MUST NOT retry it.

#### Scenario: Something changed
- **WHEN** the phone differs, any app was added, removed or updated, or the target is protected, an App Clip or demoted
- **THEN** the helper exits without sending and the app says nothing was deleted

### Requirement: Report only what a fresh scan shows

AppSnip MUST report an app as deleted only if iOS completed the request and a fresh scan of the same phone shows that app gone and every other app unchanged.

#### Scenario: Verified deletion
- **WHEN** all of those hold
- **THEN** history shows it as deleted, with free space before and after if iOS reports both, and the remaining apps can be deleted without another scan

#### Scenario: Refused or uncertain
- **WHEN** iOS declines, the reply is lost, the app is still listed or other apps changed
- **THEN** history separates a refusal from an unknown result, and an unknown result requires a new scan

### Requirement: Record before sending

AppSnip MUST save a local record before starting the helper. If it cannot, or if existing history is unreadable, it MUST NOT send a request.

#### Scenario: App quits during a deletion
- **WHEN** AppSnip reopens with an unfinished record
- **THEN** it shows the result as unknown and does not resume or repeat the request

#### Scenario: Clear history
- **WHEN** the owner clears the history
- **THEN** only the local records are erased

### Requirement: Delete the list one app at a time

AppSnip MUST send one request at a time and check each against the app list left by the previous result. It SHALL continue only after a verified deletion, or a refusal that changed nothing.

#### Scenario: One app is declined
- **WHEN** iOS declines an app and a fresh scan shows nothing changed
- **THEN** AppSnip records it, leaves it in the review and continues with the next app

#### Scenario: Uncertain result
- **WHEN** a result is unknown, a check fails or a record can't be saved
- **THEN** no further request is sent and AppSnip says how many apps were left untouched

#### Scenario: Owner stops the run
- **WHEN** the owner chooses to stop during a request
- **THEN** that request finishes and is verified, and no other request is sent

#### Scenario: Scan again after an uncertain result
- **WHEN** the owner refreshes the same iPhone
- **THEN** the remaining apps that can still be reviewed stay in the list
- **AND** deleting them needs a new confirmation and authentication
