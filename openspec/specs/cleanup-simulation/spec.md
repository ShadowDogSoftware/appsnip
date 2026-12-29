# Cleanup simulation

## Purpose

Exercise owner review and serial cleanup on built-in fictional data. No simulated action or receipt is evidence of a real removal.

Regression evidence: [workflow tests](../../../native/Tests/AppSnipTests/WorkflowTests.swift) and [rendering tests](../../../native/Tests/AppSnipTests/RenderingTests.swift).

## Requirements

### Requirement: Owner-controlled demo selection

Only eligible built-in demo apps SHALL be selectable. Owner intent MAY make an eligible fictional app reviewable but MUST NOT select it or override protection.

#### Scenario: Intent is not approval
- **WHEN** the owner marks an eligible demo app as no longer needed
- **THEN** the suggestion appears unchecked and protected apps remain unavailable

#### Scenario: Cancel or change the review
- **WHEN** the owner cancels, refreshes or changes a keep
- **THEN** the previous selection cannot be reused for sign-off

### Requirement: Exact demo sign-off

The simulator MUST require owner confirmation of the full selection, recovery acknowledgment for every selected app, acceptance of data loss and a valid fictional backup attestation for the same demo phone. The attestation MUST describe a successful encrypted backup covering the latest important changes. Its completion time MUST NOT be in the future and its age MUST be less than 24 hours. The simulator MUST revalidate it before each step without inspecting real backups.

#### Scenario: Incomplete sign-off
- **WHEN** recovery acknowledgments differ from the selection or either global acknowledgment is missing
- **THEN** no simulated change occurs

#### Scenario: Hidden items
- **WHEN** a filter hides a selected app
- **THEN** the final review still includes the app and requires its recovery acknowledgment

#### Scenario: Invalid backup evidence
- **WHEN** an attestation is missing, future-dated, at least 24 hours old, for another phone, unsuccessful, unencrypted or predates important changes
- **THEN** sign-off is blocked, the owner sees the reason and zero steps start

#### Scenario: Valid attestation
- **GIVEN** the remaining checks pass for an unexpired review
- **WHEN** the owner confirms a qualifying demo backup completed 23 hours and 59 minutes ago
- **THEN** only the individually selected demo targets may proceed

#### Scenario: Attestation changes after review
- **WHEN** the evidence changes before the owner confirms the final list
- **THEN** the pending confirmation is invalidated and a new review is required

#### Scenario: Backup expires between steps
- **GIVEN** the first of two approved fictional changes was verified
- **WHEN** the backup reaches exactly 24 hours before the next step
- **THEN** the first outcome is preserved, the second is skipped and the receipt explains the stop
- **AND** the simulator neither retries nor resumes automatically

### Requirement: Serial simulation and receipts

The simulator SHALL process one target at a time and verify the next fictional inventory before continuing. The review expires 30 minutes after the first selection. Results MUST remain in memory only.

#### Scenario: Expired or stopped run
- **WHEN** review expires or the owner stops the run during a step
- **THEN** no next step starts and the receipt distinguishes verified changes from skipped work

#### Scenario: Unknown outcome
- **WHEN** a step is interrupted or the observed inventory differs from the expected change
- **THEN** the current result is unknown, remaining targets are skipped and there is no automatic retry
- **AND** the last verified inventory and partial results remain visible until disconnect

### Requirement: Bind sign-off to one review

AppSnip MUST reject a stale or changed demo review even when the requested identifiers still match. The confirmation MUST refer to the current selection revision, fictional phone, scan, exact app records and recovery evidence.

#### Scenario: Reselect the same app
- **WHEN** the owner cancels a review and selects the same app again
- **THEN** the first confirmation cannot dispatch the new selection

#### Scenario: Reviewed record changes
- **WHEN** the phone, scan, selected version, build, measurements or decision differ from the reviewed snapshot
- **THEN** zero simulated steps start and the owner must review again

### Requirement: Checkpoint demo outcomes

The simulator MUST record intent before each dispatch and record verification before advancing. A record failure MUST stop the run without automatic retry. Reconciliation MUST return at most one receipt per run.

#### Scenario: Cannot record intent
- **WHEN** recording a step's intent fails
- **THEN** no request for that step is made and it and any subsequent targets are skipped

#### Scenario: Interrupted worker
- **GIVEN** the first of three steps is verified and the second intent is recorded
- **WHEN** the simulated worker is interrupted before verification or cannot record the outcome
- **THEN** the first result is verified, the second is unknown and the third is skipped
- **AND** no request is resumed when the checkpoint is reconciled

#### Scenario: Duplicate result
- **WHEN** the same checkpoint is reconciled twice
- **THEN** the owner sees one receipt and the verified inventory does not change again

### Requirement: Positive evidence before demo selection

The simulator MUST require explicit fictional evidence of ordinary personal ownership, an unmanaged installation, recoverability and owner intent. A recommendation, app identifier, lack of observations or size alone MUST NOT make an app selectable. The same check SHALL govern owner selection, agent suggestions and dispatch.

#### Scenario: Missing or conflicting evidence
- **WHEN** an otherwise eligible row lacks a required fact, has recent activity or has a keep
- **THEN** neither a removal label nor an intent change makes it selectable

#### Scenario: Owner confirms remaining intent
- **WHEN** only the owner's intent is missing for an eligible fictional app
- **THEN** confirming it makes the app reviewable without selecting it or approving removal

#### Scenario: Keyboard cancellation
- **WHEN** the owner presses Escape on the demo review page outside the final sheet
- **THEN** the selection is cleared without dispatch or receipt

### Requirement: Complete and correlated simulation results

Sign-off MUST bind the reviewed inventory, including unselected records. Only an explicit completion with a complete response for the same fictional phone and current step containing exactly the prior inventory minus the target SHALL count as a verified removal. A refusal MUST be explicit, correlated, supported by a complete unchanged inventory and recorded before it is reported.

#### Scenario: Incorrect response context
- **WHEN** a returned list looks correct but the phone or step differs or the inventory is incomplete
- **THEN** the current outcome is unknown, the previous inventory remains and later targets are skipped

#### Scenario: Unexpected app changes
- **WHEN** a claimed removal leaves the target present, a duplicate appears or another record changes or disappears
- **THEN** the simulation stops without advancing verification or retrying

#### Scenario: Enumeration order changes
- **WHEN** the complete result contains exactly the expected remaining records in another order
- **THEN** the step is verified and the app preserves its previous display order

#### Scenario: Explicit refusal with unchanged evidence
- **WHEN** the current step reports refusal and a complete observation confirms all records unchanged
- **THEN** the receipt separates the refused target from previous removals and later skipped targets
- **AND** the run stops without counting the refusal as a removal or retrying it

#### Scenario: Refusal cannot be confirmed
- **WHEN** the response contradicts a refusal or the refusal cannot be recorded
- **THEN** the receipt shows an unknown outcome and the last verified inventory remains unchanged

### Requirement: Abrupt worker exit rehearsal

The offline suite SHALL exercise abrupt exit of a fictional worker on both sides of a verification write. Only the last complete checkpoint received by the test harness may be reconciled. Reconciliation MUST NOT restore approval or restart dispatch.

#### Scenario: Verification not recorded
- **WHEN** the second simulated request has returned but the worker exits before recording verification
- **THEN** only the first target is verified, the second is unknown and remaining targets are skipped

#### Scenario: Verification already recorded
- **WHEN** the worker exits immediately after recording the second verification
- **THEN** the first two targets are verified and all later targets are skipped
- **AND** repeating reconciliation produces one receipt and no active run

### Requirement: Optional Mac owner check for a fictional review

AppSnip SHALL offer a fresh macOS owner check only on explicit opt-in at final demo confirmation. A selected check MUST succeed for that exact review before starting any journal or simulated request. No result may be reused or authorize a change to a real iPhone.

#### Scenario: No unsolicited authentication
- **WHEN** the owner opens review, uses the default simulation or only looks at a scanned iPhone
- **THEN** AppSnip doesn't ask for authentication

#### Scenario: Valid owner check
- **WHEN** the owner opts in and confirms a valid fictional review
- **THEN** exactly one system check starts and duplicate submissions cannot start another check or bypass it
- **AND** a successful check starts at most one simulation after revalidating selection, evidence and expiry

#### Scenario: Denial or unavailable policy
- **WHEN** authentication is cancelled, unsuccessful or unavailable
- **THEN** no dispatch, checkpoint or receipt is created and the app does not retry or fall back automatically

#### Scenario: Stale response
- **WHEN** the sheet closes, the selection, backup or session changes, or a deadline expires while authentication is pending
- **THEN** a late success cannot start a run or authorize a subsequent review

### Requirement: Read-only reconciliation after uncertainty

After an unknown simulated result AppSnip SHALL prevent further selections, approvals and drafts until a fresh owner-requested read of the same fictional phone establishes the target's current listing or the demo is discarded. It MUST NOT resume, retry, reclassify the original outcome or credit additional removals.

#### Scenario: Lost reply after a change
- **WHEN** the owner chooses the lost-reply exercise and the first fictional step changes the phone before the response is lost
- **THEN** history shows the first step as unknown and later steps as skipped
- **AND** rechecking reports the target no longer listed without changing the original verified counts, footprint or skipped rows

#### Scenario: Unchanged listing
- **WHEN** the recheck returns the complete prior records including the unknown target, possibly reordered
- **THEN** the receipt reports it still listed and future actions require a new review

#### Scenario: Untrustworthy recheck
- **WHEN** a recheck fails, names a different phone, lacks complete coverage, duplicates records or changes any unrelated record
- **THEN** the previous inventory and original receipt remain unchanged and the review block remains

#### Scenario: Old receipt or repeated action
- **WHEN** a recheck is requested for an old, already checked or disconnected receipt
- **THEN** no new read, write, selection or dispatch occurs
