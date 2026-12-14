# An always-on Relay owns Alert state and remote Actions; config lives in the app's iCloud container

GlucoBar is getting an iPhone app (and later a Watch app) with one set of Alert settings and Snooze from any device. iOS can't poll LibreLinkUp reliably in the background, so a Relay (`glucobard`, a signed daemon on an always-on Mac on the user's tailnet) polls 24/7, owns the Alert episodes and Snooze, and alone sends remote Actions (Push, ntfy, Telegram, Webhook); Macs keep polling for display but only play sounds, honoring the Relay's Snooze, and take over the full pipeline only when the Relay has been unreachable for a while. Config stays a human-editable JSON file (ADR 0002) but moves from the generic iCloud Drive folder, which iOS apps can't read, to the app's own iCloud container, which every GlucoBar app and the Relay share; Snooze does not go through iCloud because its sync lag could let an Action repeat after the user snoozed.

## Considered Options

- **Relay owns config too** (edited only through its API): simplest consistency, but no editing while the Relay or Tailscale is down, and it drops the file-based config.
- **Everything in iCloud** (Snooze in CloudKit/key-value store): no custom API, but Snooze propagation is too slow and a headless daemon can't use CloudKit easily.
- **Every device alerts, deduped**: more resilient, much more complex; rejected for "Relay remote, devices local, Macs fall back".

## Consequences

- *(Config location superseded by [ADR 0006](0006-settings-sync-through-cloudkit-local-file-stays.md): each device keeps its own config.json, synced through CloudKit instead of the iCloud container.)*

- The Relay's API listens only on its Tailscale address behind a bearer token kept in the shared iCloud Keychain group; the only public route is a Snooze endpoint (Tailscale Funnel) that accepts signed, per-episode tokens carried in Alert pushes, so Snooze works when the phone's VPN is off. *(Superseded by [ADR 0005](0005-relay-public-through-funnel-watch-and-live-activity-by-push.md): the whole API is public through Funnel, behind the bearer token.)*
- Readings reach the phone via APNs (Live Activity and widget pushes), so the glanceable display works without Tailscale; history and Settings need the tailnet or iCloud respectively.
- The Relay must be an app bundle with an embedded provisioning profile: bare executables can't hold the keychain-group or iCloud-container entitlements.
- GlucoBarCore stays Linux-clean (ADR 0003); Keychain, APNs signing and iCloud access live in the macOS host around it, so a Linux Relay remains possible with a file-based secret store.
