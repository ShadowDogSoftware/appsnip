# Usage insights

## Purpose

Add optional, local evidence of app use to a USB scan without treating missing evidence as inactivity.

Regression evidence: [setup tests](../../../native/Tests/AppSnipTests/UsageSetupTests.swift), [activity tests](../../../native/Tests/AppSnipTests/ActivityTallyTests.swift) and [layout tests](../../../native/Tests/AppSnipTests/RenderingTests.swift). These use fictional stores, not real permission grants.

## Requirements

### Requirement: Optional guided setup

The app SHALL make storage usable without Screen Time, Terminal or automatic permission changes.

#### Scenario: Decline usage
- **WHEN** the owner chooses Not now
- **THEN** storage remains available and a same-session refresh respects the choice
- **AND** refresh by itself is not treated as a decision to skip

#### Scenario: Access denied or activity folder absent
- **WHEN** a required folder is denied
- **THEN** AppSnip offers owner-initiated access only to the specified folder or continuation without usage
- **WHEN** the activity directory is absent
- **THEN** AppSnip explains how to check sync rather than creating it or requesting broader access

### Requirement: Associate the confirmed phone

The reader MUST offer only synced devices that could be the scanned iPhone, and the owner MUST confirm one before activity is read, unless they remembered it earlier. A device known to be another model can't be offered. A different name or iOS version, or an unknown model, SHALL be shown rather than hidden, because syncing can lag.

#### Scenario: One possible device
- **WHEN** only one device could be this iPhone
- **THEN** the owner sees how it compares and confirms it

#### Scenario: Several possible devices
- **WHEN** more than one device could be this iPhone
- **THEN** those with synced activity are listed, best match first, with their name and last sync date
- **AND** a missing name is replaced by the model if known, and a single clear match is marked as likely
- **AND** nothing is read until the owner chooses and confirms one

#### Scenario: No possible device
- **WHEN** every device is another model, or none has synced activity
- **THEN** AppSnip says which, and storage stays available

#### Scenario: Remembered association
- **WHEN** the owner opts in to remembering the phone and a read succeeds
- **THEN** its usage loads by itself on later scans, for the same USB identity and confirmed peer only
- **AND** other remembered phones are kept, and no activity history is saved

#### Scenario: Something is in the way
- **WHEN** a remembered phone can't reconnect, or the owner skipped usage earlier
- **THEN** AppSnip asks only about what's in the way, such as a folder, and keeps the saved choice
- **AND** the owner chooses a device again only if the saved one is gone

#### Scenario: Save or reconnect fails
- **WHEN** saving the association fails
- **THEN** current insights remain available and the failure is shown without claiming future reconnection
- **WHEN** saved access is unavailable on a later scan
- **THEN** storage remains usable without an automatic setup prompt

#### Scenario: Forget usage
- **WHEN** the owner disconnects insights for the remembered phone
- **THEN** derived activity is cleared and that phone is forgotten, without affecting other remembered phones, keep rules or macOS permissions

### Requirement: Bounded activity evidence

AppSnip SHALL aggregate validated focus gains for exact inventory IDs over 30 UTC calendar days. It MUST distinguish indexed coverage, matched activity, unmatched events and skipped records.

#### Scenario: Gains, losses and unrelated records
- **WHEN** an app gains focus twice on the same day and another app has no matching gain
- **THEN** the first app has one observed day and the second has unknown use
- **AND** losses and unrelated gains do not add observed days to either app

#### Scenario: Damaged file
- **WHEN** one activity file can't be verified and others can
- **THEN** the whole damaged file is skipped and counted, and the rest are used
- **WHEN** no file can be verified, or no app in the scan has activity
- **THEN** no summary is applied and missing observations do not become zero use

#### Scenario: Files change during the check
- **WHEN** macOS updates the synced data while it's being read
- **THEN** AppSnip tries again a few times before reporting it

### Requirement: Scope reconnection to the confirmed peer

For the same verified USB phone, remembered usage MUST match the exact saved peer and link before considering device hints. It MUST require a unique current identity and no conflicting model before and after reading. It SHALL NOT select a substitute.

#### Scenario: Similar phone later appears
- **GIVEN** an owner-confirmed association for this USB phone
- **WHEN** another peer with the same hardware and build appears
- **THEN** the saved association can reconnect without asking

#### Scenario: Unrelated device has incomplete metadata
- **WHEN** a different peer has no linked model yet
- **THEN** the unique saved match can still be checked without reading that other peer's activity

#### Scenario: Saved identity is no longer trustworthy
- **WHEN** the saved pair is missing, duplicated or belongs to another model
- **THEN** the connection remains unavailable and another matching device is never substituted

### Requirement: Reportable problems

Every usage problem SHALL show its own fixed code. A message MUST NOT include device names, identifiers or activity.

#### Scenario: Something goes wrong
- **WHEN** usage can't be read
- **THEN** the owner sees what to do and a code they can report
