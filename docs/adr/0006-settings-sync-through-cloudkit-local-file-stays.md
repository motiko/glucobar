# Settings sync through CloudKit; each device keeps its own config.json

ADR 0004 put config.json in GlucoBar's iCloud container and made the usual path on each Mac a symlink to it. That ties settings, and with them the Follower email, to iCloud Drive: when iCloud Drive was turned off, macOS deleted the container's local files, the symlink dangled, GlucoBar started from defaults and showed the user signed out after a restart. Now every device (Mac app, Relay, iPhone) keeps a plain config.json of its own, and sync copies it to and from one CloudKit record (private database, zone `glucobar`, record `config`, the file end-to-end encrypted). CloudKit needs only an iCloud account, not iCloud Drive, and while iCloud is unavailable each device simply goes on with its own file. On each sync, a side that changed since the last sync wins; if both changed, the later edit wins (the file's modification time against the record's `editedAt`), so edits made offline go up once iCloud is back. A device that has never synced takes the cloud copy unless the user chose to replace it, and untouched defaults are never uploaded, so a fresh or reset device can't wipe the shared settings. Secrets likewise keep a local Keychain copy beside the iCloud Keychain item.

## Considered Options

- **Keep the container, add a local mirror** used while iCloud Drive is unavailable: smallest change, but sync still needs iCloud Drive and the symlink keeps confusing editors.
- **NSUbiquitousKeyValueStore**: least code, but Apple doesn't promise when it syncs, and it's less dependable in a background daemon like the Relay.
- **CloudKit with push subscriptions**: changes would arrive in seconds, but subscriptions in a Production container must first be created from a Development build (a known CloudKit quirk); devices poll the one small record instead (Macs and the Relay every minute, the iPhone when it refreshes).

## Consequences

- The `Config` record type (Config/CloudKit.ckdb) must be deployed to the Production schema before any device can sync; until then devices keep their local files and report the error.
- All three apps carry the CloudKit service; the iPhone app pins `icloud-container-environment` to Production like the Developer ID Mac app and Relay, or it would use a separate database. Ad-hoc Mac builds lack the entitlement and don't sync.
- Macs set up the old way get a plain copy of the linked file on first launch and keep syncing. The Relay seeds its copy from the container's file once, so the first upgraded Relay or Mac uploads the real settings; deploy the Relay first. The container's file stays for devices on older builds.
- Sign-out on one Mac no longer signs out the others: each keeps its local Keychain copy.
