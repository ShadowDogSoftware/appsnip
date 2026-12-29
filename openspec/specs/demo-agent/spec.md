# Demo agent

## Purpose

Permit optional local analysis and unselected drafts for the fictional demo. AppSnip does not authenticate agent clients and must not expose real inventories.

Regression evidence: [agent subprocess tests](../../../native/Tests/AppSnipTests/AgentTests.swift) and [source isolation tests](../../../native/Tests/AppSnipTests/WorkflowTests.swift).

## Requirements

### Requirement: Demo-only access

The local adapter MUST default to disabled. When enabled for the demo it SHALL expose only `analysis.summary`, `recommendations.list` and `review.draft`.

#### Scenario: No grant or wrong data source
- **WHEN** access is disabled, disconnected or the inventory is not the demo
- **THEN** no inventory data is returned and no draft is created

#### Scenario: Redacted recommendations
- **WHEN** a client lists eligible demo suggestions
- **THEN** it receives temporary references and coarse evidence, not app names or bundle IDs

### Requirement: Short-lived drafts confer no authority

Drafts MUST remain unselected and expire with their references 30 minutes after the first list or preview. Requests MUST NOT extend the deadline.

#### Scenario: Refresh, expiry or revocation
- **WHEN** a client reuses a reference after refresh, cancellation, a keep change, simulation, expiry or revocation
- **THEN** AppSnip rejects it even after access is enabled again

#### Scenario: Invalid draft or attempted action
- **WHEN** a client sends duplicates, raw app IDs, unknown references or a removal request
- **THEN** the request fails without changing selections, inventory or receipts

#### Scenario: Valid draft
- **WHEN** a valid draft arrives with no active owner selection
- **THEN** AppSnip presents the proposed apps for the owner to review without approving or selecting them

### Requirement: Revoke drafts on an unknown result

The demo SHALL revoke agent access and refuse new drafts after an unknown simulated result. A successful inventory recheck MUST NOT restore the grant.

#### Scenario: Lost reply with drafts enabled
- **WHEN** the demo cannot verify a step while agent drafts are enabled
- **THEN** the bridge is stopped and cannot be enabled while the result awaits recheck
- **AND** the owner must explicitly opt in again after a successful check
