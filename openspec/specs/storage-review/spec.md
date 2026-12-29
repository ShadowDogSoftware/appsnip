# Storage review

## Purpose

Choose iPhone apps to compare or delete. Being on the list never approves a deletion.

Regression evidence: [workflow](../../../native/Tests/AppSnipTests/WorkflowTests.swift), [measurement and classification](../../../native/Tests/AppSnipTests/InventoryReaderTests.swift), [rendering](../../../native/Tests/AppSnipTests/RenderingTests.swift) and [USB classification](../../../src/bin/appsnip-usb.rs) tests.

## Requirements

### Requirement: Honest storage totals

The app SHALL distinguish missing values from measured zero and sum only complete app and data pairs for combined footprint. It MUST NOT present footprint as device capacity or recoverable space.

#### Scenario: Incomplete measurement
- **WHEN** one app has both measurements and a second has only a measured app size
- **THEN** the total includes only the first and the review indicates incomplete coverage
- **AND** the second app's measured size remains visible with unknown data and total

### Requirement: Composable review filters

Activity, storage, protection, app type and search filters SHALL intersect. Sorting MUST preserve filters and the review list.

#### Scenario: Hide an added app
- **WHEN** the owner adds two apps and narrows the inventory to one
- **THEN** the hidden count reflects the other app and Storage Review still lists both

#### Scenario: Large data or unknown use
- **WHEN** either measured field is at least 500 decimal MB
- **THEN** the app qualifies for the large-size filter
- **AND** missing activity does not qualify it for removal

### Requirement: Inspection is not approval

USB storage review SHALL start empty and accept individual current user apps only. It MUST remain separate from simulation, sign-off and agent drafts.

#### Scenario: Manage the list
- **WHEN** the owner adds, removes or clears list entries
- **THEN** only the inspection list changes, not the phone or a removal selection
- **AND** starting another scan clears the list even if that scan fails, except after an uncertain deletion

#### Scenario: Usage changes
- **WHEN** activity is connected or disconnected for the current inventory
- **THEN** entries show the current evidence without becoming removal candidates

#### Scenario: Access keyword without stronger restrictions
- **WHEN** a user app matches only VPN or mail keywords
- **THEN** it shows Check access and explains what to check before deleting it
- **AND** it is not labeled managed on the basis of the keyword

#### Scenario: Stronger protection
- **WHEN** an app is system, managed, explicitly kept or restricted
- **THEN** it stays out of storage review even if a sensitive or access keyword also matches

### Requirement: Distinguish storage review from removal eligibility

The app SHALL explain which ownership, management and recovery facts depend on the owner. It MUST NOT imply that inspecting storage or observing no activity authorizes deletion.

#### Scenario: Inspect a real device record
- **WHEN** the owner opens a user app's details or storage review
- **THEN** they can see whether AppSnip can delete it and what to check on the phone
- **AND** nothing is deleted without the separate deletion approval

#### Scenario: Unsupported eligibility claims
- **WHEN** scan data claims positive removal evidence or demo status
- **THEN** it cannot create fictional eligibility facts or an executable choice

### Requirement: Recheck chosen apps on the same iPhone

The owner SHALL be able to recheck individually reviewed USB apps against a fresh inventory of the same verified phone. The comparison MUST remain read-only and separate from any active selection or approval.

#### Scenario: Measured change
- **WHEN** a reviewed app has the same exact identifier, version and build with complete measurements in both accepted scans
- **THEN** the owner sees its measurements and footprint change, not a claim about available device space
- **AND** unreviewed apps are excluded from these results and the editable review list is empty

#### Scenario: Ambiguous or missing evidence
- **WHEN** an app is missing, differs only in ID case, changes type or protection, changes release or lacks a measurement
- **THEN** the comparison distinguishes unavailable or conflicting evidence from measured changes and does not claim removal

#### Scenario: Cancel, fail or switch
- **WHEN** the owner cancels the phone choice before a scan
- **THEN** the review remains intact
- **WHEN** a scan fails, the phone identity changes or the owner disconnects or switches phones
- **THEN** no comparison or authority is carried forward

### Requirement: Find apps that can be deleted

The USB review SHALL distinguish apps AppSnip can delete from apps it can only compare. An app MUST have a confirmed name, version, build and complete positive footprint, and no protection to count as deletable. Recent use, large data and sensitive or access signals SHALL warn, not block.

#### Scenario: Add more apps
- **WHEN** the owner chooses to add apps from Storage Review or the last comparison
- **THEN** User Apps shows only apps that can be deleted, without a new scan, and nothing is selected automatically

#### Scenario: App that can't be deleted
- **WHEN** a reviewed app has missing details
- **THEN** it stays available for comparison with the reason it won't be deleted
