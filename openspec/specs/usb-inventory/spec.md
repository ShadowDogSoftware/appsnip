# USB inventory

## Purpose

Read one trusted iPhone without changing it, and compare consecutive scans without confusing devices.

Regression evidence: [end-to-end tests](../../../native/Tests/AppSnipTests/EndToEndTests.swift), [USB helper tests](../../../src/bin/appsnip-usb.rs), [workflow tests](../../../native/Tests/AppSnipTests/WorkflowTests.swift) and [decoder tests](../../../native/Tests/AppSnipTests/InventoryReaderTests.swift).

## Requirements

### Requirement: Explicit read-only scan

AppSnip SHALL scan only on owner request, using one unambiguous wired iPhone with existing trust. It MUST NOT pair a device, fall back to wireless, or expose hardware identifiers in the inventory.

#### Scenario: Launch without a scan
- **WHEN** AppSnip opens normally
- **THEN** it offers connection and demo choices without querying a phone

#### Scenario: Ambiguous or untrusted phone
- **WHEN** no wired phone, multiple wired devices, a conflicting device identity or missing trust prevents verification
- **THEN** the scan fails without accepting a new inventory or changing trust

### Requirement: Identify user apps conservatively

AppSnip SHALL separate explicit user applications from system and unclassified records. System and unclassified records MUST remain protected from removal.

#### Scenario: Mixed inventory
- **WHEN** a scan returns user apps, services and records with no application type
- **THEN** only user apps contribute to the user app total and suggestions
- **AND** the other records appear in System & Other

#### Scenario: Missing metadata
- **WHEN** the display name is unsafe or absent
- **THEN** a safe bundle name or labeled identifier suffix is used
- **AND** an unavailable or invalid device icon uses initials, not a network lookup

#### Scenario: Conflicting identity
- **WHEN** the inventory is empty, includes invalid IDs or contains duplicate IDs even with different capitalization
- **THEN** AppSnip rejects the entire replacement

### Requirement: Refresh and switch are different operations

AppSnip MUST require a fresh device choice and compare only successful same-phone scans using exact app IDs. A switch MUST discard the previous session before attempting the next scan.

#### Scenario: Cancel or fail refresh
- **WHEN** the owner cancels the device choice
- **THEN** the inventory and storage review list remain intact
- **WHEN** an attempted refresh instead fails or returns a different phone
- **THEN** the last successful inventory is marked stale, without a new comparison or active review list

#### Scenario: Compare two successful scans
- **GIVEN** 145 fictional user apps with complete version and build information
- **WHEN** 139 remain unchanged, six disappear and two new IDs appear
- **THEN** the new inventory has 141 apps, including the two new listings
- **AND** six absent listings are not reported as verified deletions or freed space

#### Scenario: Compare version evidence
- **WHEN** a retained ID has a changed known version or build
- **THEN** it is marked updated
- **AND** incomplete evidence without a known change is uncertain, not unchanged

#### Scenario: Switch fails
- **WHEN** the owner explicitly switches phones and the replacement scan fails
- **THEN** the previous phone's apps, activity and comparison are not presented as the new phone's data

### Requirement: Actionable USB failures

The scanner MUST distinguish Mac service access errors, discovery, phone lock, pairing or trust, session, inventory and final verification failures. It SHALL expose only fixed categories and MUST NOT forward raw provider messages or recommend resetting trust.

#### Scenario: Local access denied
- **WHEN** a USB transport operation returns permission denied
- **THEN** the app reports a Mac-side access denial without asking the owner to trust the phone again

#### Scenario: Other stages fail
- **WHEN** no explicit cause is known
- **THEN** the app reports the failed stage rather than claiming the phone is untrusted
- **AND** a failed scan does not publish a new inventory

#### Scenario: Interrupted helper
- **WHEN** a helper exits because of a signal
- **THEN** its signal number is not interpreted as a normal device status code

### Requirement: Complete read-only inventory exchange

The USB reader MUST require contiguous, bounded Browse pages and explicit successful completion before publishing any inventory. It SHALL check the declared page index and amount against actual records, reconcile any supplied total, and reject service errors even on a completion frame. It MUST NOT infer a deletion from a completed response.

#### Scenario: Complete listing
- **WHEN** contiguous data pages are followed by a completion marker or the last data page declares completion
- **THEN** the reader returns the complete nonempty response for normal identity, protection and record validation

#### Scenario: Partial listing appears plausible
- **WHEN** a valid page is followed by a nonterminal response without a list, a truncated frame, a disconnect or a service error
- **THEN** no accumulated rows are published and the prior same-phone inventory remains stale

#### Scenario: Inconsistent page evidence
- **WHEN** page indexes skip or overlap, a declared amount differs from the list, a total changes or is not reached, or a frame exceeds the bounds
- **THEN** the scan fails without comparing or publishing the candidate inventory

### Requirement: Exclude reported nonstandard installs from ordinary review

The USB reader SHALL retain optional App Clip and demoted-installation evidence for the current scan only. Neither a missing nor a negative flag may establish removability, management status or permission to delete.

#### Scenario: App Clip or demoted installation
- **WHEN** a user record is explicitly flagged as an App Clip or demoted app
- **THEN** it remains protected and excluded from storage review and deletion

#### Scenario: Missing or malformed flags
- **WHEN** the fields are absent
- **THEN** no affirmative eligibility evidence is created
- **WHEN** a field is present with a non-boolean value
- **THEN** the malformed response is not used for comparison

### Requirement: Sensitive identity protection

The USB helper MUST flag known sensitive bundle identifiers independent of the displayed name. Risk signals in a safe fallback bundle name SHALL also flag the app. A flag SHALL warn the owner and require an extra confirmation before deletion. Absence of a match MUST NOT establish eligibility.

#### Scenario: Unrecognized or misleading label
- **WHEN** a known sensitive identifier has a generic, missing or misleading display name or uses different capitalization
- **THEN** it is flagged as sensitive even when a weaker access keyword is present

#### Scenario: Fallback name identifies a sensitive function
- **WHEN** the display name is unavailable and the safe bundle name indicates a sensitive function
- **THEN** the app is flagged as sensitive
