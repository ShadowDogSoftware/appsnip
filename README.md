# AppSnip

See which apps take up space on your iPhone, then delete the ones you don't need, all at once, from your Mac.

AppSnip is a free, open-source Mac app. It works over a USB cable, with no account, no iPhone app and no internet connection.

![AppSnip listing ten made-up apps ready to delete, with their sizes](./docs/review.png)

## Download

Get the latest version from [Releases](https://github.com/ShadowDogSoftware/appsnip/releases/latest), open the disk image and drag AppSnip to Applications. It's signed by Shadow Dog Software LLC and checked by Apple.

You need a Mac with Apple silicon, macOS 14 or later, and an iPhone that already trusts your Mac.

## Delete apps you don't need

1. **Back up your iPhone.** In Finder, select it, turn on **Encrypt local backup** and choose **Back Up Now**.
2. Connect and unlock the iPhone, open AppSnip and choose **Analyze connected iPhone**.
3. In **User Apps**, choose **Add to review** next to each app you don't need.
4. Open **Storage Review** and choose the red **Delete** button. Check the list, confirm it, then use Touch ID or your Mac password.
5. Keep the iPhone connected and unlocked until AppSnip finishes. **History** shows what happened to each app.

To look around without a phone, choose **Start demo**. It uses made-up apps.

**Using an AI agent?** It can [suggest apps to delete](./docs/how-it-works.md#connect-an-ai-agent) if you allow it. Only you can approve and delete them.

## Before you delete anything

- **Deleting an app erases its data on the iPhone.** AppSnip can't undo it. It doesn't cancel subscriptions or close accounts either.
- **Move money, sign-in codes and messages first.** AppSnip warns about apps that look sensitive, but it guesses from their names and can miss some.
- **Check apps that control something**, such as a car, a lock or an alarm. Make sure you have another way in.
- **Check for work or school apps** in Settings → General → VPN & Device Management. iOS doesn't always tell AppSnip that an app is managed.
- **Use Keep for apps you never want to delete.** AppSnip also won't delete built-in apps or apps iOS reports as managed or restricted.

AppSnip uses an iPhone interface that Apple doesn't document, so an iOS update could break it. So far, deletion has been tested on an iPhone 13 Pro and an iPhone 16 Pro. AppSnip comes with no warranty.

## Privacy

AppSnip makes no internet connections and collects nothing. If you connect an AI agent, it may send your app list to its own service. Deletion history, kept apps and an optional link to Screen Time stay on your Mac. See [what it reads and stores](./docs/how-it-works.md#what-it-reads-and-stores).

## Build it yourself

You need a recent Xcode and Rust 1.100.1 with `rustfmt` and `clippy`. Tested with Xcode 27.3.

```sh
git clone https://github.com/ShadowDogSoftware/appsnip.git
cd appsnip
cargo +1.100.1 fetch --locked
./scripts/build-app.sh
open dist/AppSnip.app
```

The build runs all the tests first, so it takes a few minutes.

## More

- [How it works](./docs/how-it-works.md): design, safety checks, known limits and error codes
- [Contributing](./CONTRIBUTING.md)
- [Report a problem](https://github.com/ShadowDogSoftware/appsnip/issues). Don't include your app list, screenshots of your apps or device identifiers.

Made by Shadowdog. Licensed under [GPL-3.0](./LICENSE). AppSnip isn't affiliated with Apple.
