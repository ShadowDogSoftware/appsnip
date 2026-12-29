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

The reader MUST find one consistent remote peer with matching hardware and a matching name or software build, rejecting conflicts in available fields. Activity requires owner confirmation or a previously confirmed association.

#### Scenario: Several synced phones
- **WHEN** exactly one peer matches and the other devices can be excluded
- **THEN** the owner can confirm the matching phone before activity is read
- **AND** ambiguous links, conflicting evidence or a changed peer prevent applying activity

#### Scenario: Remembered association
- **WHEN** the owner opts in to remembering the phone and a read succeeds
- **THEN** future requested scans can reconnect only for the same USB identity and confirmed peer
- **AND** no activity history is saved with that association

#### Scenario: Save or reconnect fails
- **WHEN** saving the association fails
- **THEN** current insights remain available and the failure is shown without claiming future reconnection
- **WHEN** saved access is unavailable on a later scan
- **THEN** storage remains usable without an automatic setup prompt

#### Scenario: Forget usage
- **WHEN** the owner disconnects insights for the remembered phone
- **THEN** derived activity is cleared and automatic reuse is disabled without deleting keep rules or changing macOS permissions

### Requirement: Bounded activity evidence

AppSnip SHALL aggregate validated focus gains for exact inventory IDs over 30 UTC calendar days. It MUST distinguish indexed coverage, matched activity, unmatched events and skipped records.

#### Scenario: Gains, losses and unrelated records
- **WHEN** an app gains focus twice on the same day and another app has no matching gain
- **THEN** the first app has one observed day and the second has unknown use
- **AND** losses and unrelated gains do not add observed days to either app

#### Scenario: Insufficient or invalid evidence
- **WHEN** a segment index or checksum is corrupt, or no matching gains exist
- **THEN** no positive summary is applied and missing observations do not become zero use

### Requirement: Scope reconnection to the confirmed peer

For the same verified USB phone, remembered usage MUST match the exact saved peer and link before considering device hints. It MUST require a unique current identity, valid model and consistent name or build before and after reading. It SHALL NOT select a substitute.

#### Scenario: Similar phone later appears
- **GIVEN** an owner-confirmed association for this USB phone
- **WHEN** another peer with the same hardware and build appears
- **THEN** the saved association can reconnect while first-time discovery still rejects ambiguous results

#### Scenario: Unrelated device has incomplete metadata
- **WHEN** a different peer has no linked model yet
- **THEN** the unique saved match can still be checked without reading that other peer's activity

#### Scenario: Saved identity is no longer trustworthy
- **WHEN** the saved pair is missing, duplicated, conflicting or inconsistent with the phone
- **THEN** the connection remains unavailable and another matching device is never substituted
