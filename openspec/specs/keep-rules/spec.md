# Keep rules

## Purpose

Respect the owner's exclusions without letting any rule authorize removal.

Regression evidence: [workflow tests](../../../native/Tests/AppSnipTests/WorkflowTests.swift), [usage isolation tests](../../../native/Tests/AppSnipTests/UsageSetupTests.swift) and [USB identity tests](../../../src/bin/appsnip-usb.rs). Local tests substitute an in-memory store for the Mac Keychain.

## Requirements

### Requirement: Temporary keeps

A connection keep SHALL exclude the app from suggestions and storage review for the current phone session.

#### Scenario: Refresh and switch
- **WHEN** a kept app disappears and returns during same-phone refreshes
- **THEN** the temporary exclusion still applies
- **WHEN** the owner switches phones or disconnects
- **THEN** temporary keeps are discarded

### Requirement: Independent saved keeps

Always Keep SHALL remember an owner-confirmed exclusion for the verified phone and app on this Mac, without persisting raw app or device identifiers. It MUST operate independently of remembered usage.

#### Scenario: Relaunch and reinstall
- **WHEN** the app reappears under the same ID on the same phone after relaunch or reinstall
- **THEN** it remains excluded and appears under Always Keep
- **AND** an identically named different phone does not inherit that exclusion

#### Scenario: Case-only conflict
- **WHEN** an ID differs from a saved rule only by capitalization
- **THEN** it stays protected but cannot edit the original rule

#### Scenario: Forget one rule
- **WHEN** the owner confirms forgetting an exact saved keep
- **THEN** the current connection still excludes that app
- **AND** other keeps and mandatory protections are unchanged

#### Scenario: Persistence unavailable
- **WHEN** a save fails
- **THEN** the previous rule and review state are preserved and the error is shown
- **WHEN** existing rules cannot be read
- **THEN** storage remains visible but inspection choices are blocked until a successful refresh
