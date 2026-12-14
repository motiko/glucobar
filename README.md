# GlucoBar

A macOS menu bar app that shows your current glucose next to the clock, using Abbott's
LibreLinkUp follower service, and raises Alerts (sounds, Webhook, Telegram) when it goes out of range.

> **Not a medical device.** GlucoBar uses an unofficial, undocumented API that may stop
> working at any time, and it only runs while your Mac is awake. Keep your phone's CGM app as
> your primary alarm.

## Install

```sh
brew install motiko/tap/glucobar
```

Requires macOS 14+ (Apple Silicon or Intel). Open GlucoBar, choose **Settings…** in its menu, and
sign in with the LibreLinkUp account your Libre app shares its data with.

## Release (maintainers)

`scripts/release.sh <version>` builds a universal app, signs it, publishes a GitHub release and
updates the cask in `motiko/homebrew-tap`. With a Developer ID certificate it also notarizes the
app; without one it signs with Apple Development and the cask clears the quarantine flag on
install. See the script header for the one-time setup. `DRY_RUN=1` builds without publishing.

## Layout

| Path | What |
|---|---|
| `GlucoBarCore/` | SwiftPM library: Glucose Source, Readings, Alerts, Actions, config. Must build on Linux ([ADR 0003](docs/adr/0003-platform-independent-core-package.md)). |
| `App/` | The macOS app (SwiftUI `MenuBarExtra`, Settings, Keychain, sounds). |
| `Relay/` | The always-on Relay ([ADR 0004](docs/adr/0004-relay-owns-alert-state-config-in-icloud-container.md)); deploy with `scripts/relay-deploy.sh`. |
| `Phone/`, `PhoneWidgets/` | The iPhone app and its Live Activity (lock screen, Dynamic Island, Watch Smart Stack), which the Relay updates by push; install with `scripts/phone-install.sh`. Run with `-demo` for a Live Activity with fake Readings. |
| `Watch/` | The Watch app and its complications, embedded in the iPhone app. The Relay sends it its state as background pushes (the Watch can't reach the tailnet); Snooze goes through the iPhone. Run with `-demo` for fake Readings. |
| `project.yml` | XcodeGen spec for `GlucoBar.xcodeproj` (generated, not committed). |
| `GLOSSARY.md`, `docs/adr/` | Domain language and decisions. |

## Build

Requires macOS 14+, Xcode, and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
swift test --package-path GlucoBarCore   # core tests
xcodegen generate                         # create GlucoBar.xcodeproj
open GlucoBar.xcodeproj                   # or: xcodebuild -scheme GlucoBar build
```

Run with the `-demo` launch argument to see fake Readings without signing in.

## Config

`~/.config/glucobar/config.json` (or `$XDG_CONFIG_HOME/glucobar/config.json`) is the source of
truth; the Settings window edits the same file. Secrets (LibreLinkUp password, bot tokens) live in
the Keychain and the file refers to them by name.

**Sync between devices:** Settings → General → *Sync settings via iCloud* keeps this file in step with
your other Macs, the iPhone app and the Relay through CloudKit ([ADR 0006](docs/adr/0006-settings-sync-through-cloudkit-local-file-stays.md)).
It needs only an iCloud account, not iCloud Drive; every device keeps its own plain config.json,
keeps working while iCloud is unavailable and uploads changes made meanwhile once it's back (the
later edit wins). The `Config` record type in `Config/CloudKit.ckdb` must be deployed to the
container's Production schema once. Set `relay.publicURL` (e.g. a Tailscale Funnel URL) to let the iPhone and Watch reach the Relay without Tailscale ([ADR 0005](docs/adr/0005-relay-public-through-funnel-watch-and-live-activity-by-push.md)).
Macs that synced through a symlink into iCloud Drive (older releases) get a plain copy of the file
back on their own and keep syncing. Passwords and tokens sync separately through iCloud Keychain
(release builds; turn on iCloud Keychain in System Settings → your name → iCloud → Passwords), with
a copy kept in each device's own keychain so turning iCloud Keychain off doesn't sign GlucoBar out.
Ad-hoc local builds can't use iCloud, so with those sign in once on each Mac.
