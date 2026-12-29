# How AppSnip works

AppSnip is a SwiftUI app with small helper programs inside it. The app starts its scanner and remover only when it needs them and talks to each through a private pipe.

| Part | What it does |
|---|---|
| [AppSnip](../native/Sources/AppSnip/) | Interface, choices, confirmation and history |
| [USB scanner](../src/bin/appsnip-usb.rs) | Reads the app list, sizes and icons. It contains no deletion code |
| [Remover](../src/bin/appsnip-remove.rs) | Deletes one approved app, then checks the result |
| [Agent helper](../native/Sources/AppSnipAgent/main.swift) | Lets an AI agent you allow see your app list and suggest apps. It can't delete |

The scanner and the remover share the [code that verifies the phone](../src/usb.rs). Both are written in Rust to use the open-source [`idevice`](https://github.com/jkcoxson/idevice) library, which handles the encrypted connection. Everything else is Swift. They use the trust your Mac already has. They never pair a phone.

## Scanning

The scanner needs exactly one connected iPhone. It checks the phone's identity before and after reading, and discards an incomplete or inconsistent list instead of reporting missing apps.

AppSnip warns about apps whose name or ID suggests money, sign-in, health, messages, work, VPN or mail. These are keyword guesses. The labels mean:

| Label | Can it be deleted? |
|---|---|
| **Sensitive** or **Check access** | Yes, after one extra confirmation |
| **Protected** | No. You kept it, or iOS reports it as restricted or not fully installed |
| Listed under **System & Other** | No. It's built in or managed, or iOS didn't identify it as a user app |

An app must also have a name, version, build and size to be deleted.

## Deleting

1. You confirm the exact list once and authenticate on the Mac. The approval works once, for that list, iPhone and scan, and lasts 30 minutes.
2. AppSnip deletes one app at a time. Before each request, the remover checks that it's the same iPhone and that no app has changed since the last check.
3. AppSnip saves a record on the Mac, then sends a single request. It never repeats one.
4. The remover reads the app list again. AppSnip reports an app as deleted only if iOS completed the request, the app is gone and every other app is unchanged.

| Result | Meaning | What happens next |
|---|---|---|
| Deleted | A fresh scan confirms it | Continues with the next app |
| Not deleted · iOS declined | The app is still installed | Continues if nothing else changed |
| Not deleted · nothing was sent | A check failed first | Stops |
| Result unknown | The request was sent but couldn't be confirmed | Stops. Scan again to see what's installed |

If AppSnip stops early, the remaining apps stay in your list, but deleting them needs a new confirmation.

## Usage insights

Usage insights are optional. If your iPhone shares Screen Time across devices, your Mac may already hold a synced copy. You confirm which synced device is your iPhone, choosing from a list if more than one could be it. AppSnip then [counts the days](../native/Sources/AppSnip/ActivityTally.swift) each app was opened in the last 30 days. macOS may ask you to allow access to one folder. AppSnip never needs Full Disk Access.

An app with no recorded activity may still have been used. The sync can be incomplete.

## What it reads and stores

AppSnip has no analytics and makes no internet connections. If you [connect an AI agent](#connect-an-ai-agent), what you share with it is up to that agent.

| Data | Where it lives |
|---|---|
| App list, sizes, icons and usage summary | In memory until you disconnect or quit |
| Deletion history, including app names and the iPhone's name | `~/Library/Application Support/com.shadowdog.appsnip/removals.json`. Clear it in **History** |
| Apps you always keep | Keychain, as keyed fingerprints rather than names |
| Remembered iPhones for usage insights | Keychain, only if you turn it on for each one. Remove them in **Privacy** |

## How it's tested

Every build runs the full test suite, including [end-to-end tests](../native/Tests/AppSnipTests/EndToEndTests.swift). They run the app's logic with the scanner and remover against a [pretend iPhone](../examples/fake-phone.rs) that speaks the same protocol as a real one, including pairing and encryption. The tests cover complete deletions, refusals, a cable pulled halfway, a different or locked iPhone, apps that change after the scan and phones with hundreds of apps.

The helpers in these tests are separate builds that can connect only to the pretend iPhone. The [package check](../scripts/verify-app.sh) rejects an app that contains one.

These tests can't show how a particular iPhone or iOS version behaves. That still needs a real device.

## Known limits

- **Undocumented interfaces.** Reading and deleting apps this way works today, but Apple doesn't document or guarantee it. The same is true of the synced Screen Time data.
- **Freed space can lag.** iOS may take a while to report it. App sizes are what iOS measures, not a promise of space you'll get back.
- **Management isn't always visible.** iOS doesn't tell AppSnip about every managed app.
- **No Mac App Store version.** Store apps must run in Apple's App Sandbox, which blocks the service used to reach a wired iPhone.

## Error codes

An error doesn't mean your iPhone stopped trusting your Mac. Don't reset trust unless Finder asks you to.

| Code | Meaning |
|---|---|
| USB-12 | The iPhone didn't accept this Mac's pairing. Unlock it and check Finder |
| USB-16 | macOS blocked access to the USB service |
| USB-17, USB-18 | The Mac's USB service didn't respond or didn't list any devices |
| USB-19 | The connection to the iPhone failed. Reconnect it and try again |
| USB-20 | The app list was incomplete. Keep the iPhone unlocked and try again |
| USB-21 | The iPhone is locked |
| USB-22 | The final check failed, so the scan was discarded |
| USB-23 | The Mac couldn't read its pairing record. Check Finder for a Trust prompt |

Usage insights have their own codes. Storage and deletion work without them.

| Code | Meaning |
|---|---|
| ST-1 | Your remembered iPhones couldn't be read from the Keychain. Set this one up again |
| ST-2 | macOS needs you to allow a folder |
| ST-3 | This Mac has no folder for synced activity. Check Screen Time sharing |
| ST-4 | The scan is out of date. Scan the iPhone again |
| ST-5 | No activity from this iPhone has synced yet |
| ST-6 | Screen Time lists the same device twice. Try again after it syncs |
| ST-7 | None of the synced devices could be this iPhone |
| ST-8 | The data kept changing. Try again in a moment |
| ST-9 | The activity format wasn't recognized |
| ST-10 | The chosen device has no activity for the apps in this scan |

## Connect an AI agent

An AI agent can look at your apps and suggest what to delete. This is off by default and works with any agent that supports [MCP](https://modelcontextprotocol.io).

1. Scan your iPhone or start the demo, then open **Agent Access** and turn on **Allow agents to connect**.
2. Pick your agent, choose **Copy settings**, add them to its MCP settings and restart it. For Codex, that's `~/.codex/config.toml`.
3. Ask your agent something like "Which iPhone apps could I delete to free up space?"
4. When AppSnip asks, choose **Allow**. The agent waits for your answer.
5. Check its suggestions in AppSnip and add the ones you agree with to **Storage Review**.

| Tool | What it does |
|---|---|
| `get_summary` | Counts your apps and their total size |
| `list_apps` | Lists the apps you could delete, with sizes, warnings and any usage |
| `suggest_apps` | Shows you a suggested list in AppSnip |

**What an agent sees:** names, sizes, warnings and any usage of the apps you could delete. If the agent uses an online AI service, that service may see them too. AppSnip never shares your iPhone's name, app IDs or protected apps.

**What it can't do:** approve or delete. There's no tool for that, and every deletion still needs your confirmation and Mac authentication.

You allow one app at a time, such as Claude, Codex or your terminal, and that covers every agent running in it. Permission ends when you turn access off, scan again, disconnect, or quit AppSnip or that app. Choose **Allow** only if you just asked an agent for something.

**If the agent says access is unavailable**, make sure it's set up as an MCP server. Some agents block the helper when they run it as a shell command.
