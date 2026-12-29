# Contributing

Bug reports and small, focused pull requests are welcome. Please open an issue before starting a large change. [How AppSnip works](./docs/how-it-works.md) explains the design.

## Set up

You need a recent Xcode and Rust 1.100.1 with `rustfmt` and `clippy`. Run `cargo +1.100.1 fetch --locked` once; the scripts then work offline.

| Command | What it does |
|---|---|
| `./scripts/check.sh` | Checks formatting and lint, and runs all tests, including the [end-to-end tests](./docs/how-it-works.md#how-its-tested) |
| `./scripts/build-app.sh` | Runs the checks, then builds `dist/AppSnip.app` for this Mac. Add `--fast` to skip the checks |
| `swift run --package-path native AppSnip --demo` | Opens the demo without packaging |

To save pictures of the main screens, set `APPSNIP_RENDER_DEMO` to an existing empty folder and run `swift test --package-path native` after `./scripts/check.sh`.

## Rules

- **Never test with a real iPhone's data.** Use made-up apps, such as `example.puzzle`. Don't put app lists, device names, identifiers or crash logs from a real phone in code, issues or pull requests.
- **Don't run the remover by hand.** Tests use the [pretend iPhone](./examples/fake-phone.rs). If iOS does something it doesn't, teach it that behavior first.
- **Keep the scanner read-only.** Deletion code belongs only in the remover.
- **If in doubt, don't delete.** Missing or changed information must stop a deletion, and an unconfirmed result must never be shown as deleted. Add a test for any change to these checks.
- **Agents only suggest.** Never give them a way to approve, authenticate or delete.
- **No analytics or internet connections.**
- **Check interface changes** in light and dark mode, at the smallest window size, with the keyboard and with VoiceOver.

## Specs

The [specs](./openspec/specs/) describe what AppSnip does today, including what must happen when something goes wrong. If you change behavior, update the matching spec in the same pull request. They follow the [OpenSpec](https://github.com/Fission-AI/OpenSpec) format, but you don't need the tool to edit them.

Contributions are licensed under [GPL-3.0](./LICENSE).

## Release

Only a maintainer with the Shadowdog Apple Developer account can do this.

Once per Mac:

1. In Xcode → Settings → Accounts → Manage Certificates, add a **Developer ID Application** certificate.
2. Create an app-specific password at [account.apple.com](https://account.apple.com). Run `xcrun notarytool store-credentials appsnip-notary` and follow the prompts.

For each release:

1. Raise `CFBundleShortVersionString` and `CFBundleVersion` in [Info.plist](./native/Info.plist).
2. Run `./scripts/release-app.sh`. It runs the checks, signs the app, has Apple notarize it and saves a disk image in `dist/release/`. Add `--dry-run` to try it without a certificate.
3. Install the disk image on a Mac and open it.
4. Create a GitHub release and attach the disk image.
