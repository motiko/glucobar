---
name: dev-app
description: Run a local development build of GlucoBar in place of the installed one, and switch back to the installed (Homebrew) app when done. Use when the user wants to try a change in the real menu bar app, says they don't see a change, asks to run/launch/restart the dev build, or after a release asks to update and run the installed version.
---

# Switching between the dev build and the installed GlucoBar

Only one GlucoBar should run at a time (two would poll LibreLinkUp twice and fire Alerts twice).
`scripts/dev-app.sh` handles quitting the running copy and opening the other one.

## While developing

```sh
scripts/dev-app.sh dev
```

Builds the working tree into `build/dev/` (gitignored), signed with the Developer ID certificate
and `Config/GlucoBar_Developer_ID.provisionprofile`, quits whatever GlucoBar is running and opens
the dev build. Run it again after every change you want the user to see.

- Never build with `CODE_SIGNING_ALLOWED=NO` or ad-hoc for this: such a build has no Keychain
  entitlement, can't read the saved LibreLinkUp password and shows
  "Keychain: A required entitlement isn't present" in Settings → Account.
- If the user says they don't see a change, run `scripts/dev-app.sh status` first: the
  installed app in `/Applications` is often the one still running.
- Tell the user their Alerts pause for the few seconds of the switch.

## When done (after a release)

1. Release with `scripts/release.sh <version>` (pick a version higher than every `v*` tag:
   `git tag --sort=-v:refname | head -1`). It needs the `glucobar-notary` notarytool profile.
2. Update the installed app: `brew update && brew upgrade --cask motiko/tap/glucobar`.
3. Switch back: `scripts/dev-app.sh installed`. It prints the installed version; confirm it
   matches the release.

If the user is done without releasing, just run step 3.
