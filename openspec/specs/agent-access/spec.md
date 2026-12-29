# Agent access

## Purpose

Let an AI agent suggest apps to delete, without letting it approve or delete anything.

Regression evidence: [agent tests](../../../native/Tests/AppSnipTests/AgentTests.swift), which run the real helper with made-up apps.

## Requirements

### Requirement: Permission for each app that runs agents

Agent access MUST be off by default and available only for a current scan or the demo. For a real iPhone, AppSnip MUST ask the owner before an agent receives any data. Permission SHALL cover agents started from one running app, or one running agent if no app can be identified. It SHALL end when access is turned off, a new scan starts, the iPhone is disconnected or AppSnip quits.

#### Scenario: First request
- **WHEN** an agent without permission asks for anything about a real iPhone
- **THEN** AppSnip names the app it runs in and says what would be shared
- **AND** the request waits for the owner's answer, up to 45 seconds, without returning app data

#### Scenario: Several helpers from one app
- **WHEN** an allowed app starts another helper
- **THEN** the owner isn't asked again

#### Scenario: Another app or a restart
- **WHEN** an agent in a different app connects, or access is turned off and on again
- **THEN** earlier permission doesn't apply

#### Scenario: Permission refused
- **WHEN** the owner doesn't allow an app
- **THEN** it is refused without another prompt until access is turned off and on

#### Scenario: Demo
- **WHEN** the demo is open and access is on
- **THEN** agents see only made-up apps and no permission is needed

### Requirement: Share only what a suggestion needs

An agent SHALL receive only the names, sizes, known usage and warnings of apps the owner could delete, with overall counts. It MUST NOT receive the iPhone's name or model, app identifiers, or the names of protected and system apps.

#### Scenario: Unknown usage
- **WHEN** an app has no usage information
- **THEN** usage is left out rather than reported as zero

### Requirement: Suggestions are not approval

An agent SHALL be able to show a suggested list. It MUST NOT add apps to the review, approve a list, start authentication or delete anything.

#### Scenario: Valid suggestion
- **WHEN** an allowed agent suggests apps from its current list
- **THEN** the owner sees them and chooses whether to add each one, all or none to Storage Review

#### Scenario: Invalid or old suggestion
- **WHEN** a suggestion includes a duplicate, an unknown or expired reference, or an app the owner now keeps
- **THEN** the whole suggestion is refused and nothing changes

#### Scenario: Owner is confirming a deletion
- **WHEN** a suggestion arrives while the deletion confirmation is open
- **THEN** it is refused and the confirmation doesn't change

#### Scenario: References expire
- **WHEN** 30 minutes pass after the agent first lists apps
- **THEN** its references and suggestion expire, and asking again doesn't extend them

#### Scenario: Unknown result in the demo
- **WHEN** a simulated deletion has an unknown result
- **THEN** agent access turns off and stays unavailable until the owner checks the result and turns it on again
