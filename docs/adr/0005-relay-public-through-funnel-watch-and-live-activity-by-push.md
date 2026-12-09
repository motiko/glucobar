# The Relay's API is public through Tailscale Funnel; the Watch and the Live Activity get state by push

ADR 0004 kept the Relay's API on the tailnet, with only a Snooze route meant to be public. The Watch can't run Tailscale and the iPhone often has it off, so Readings went stale on both: background pushes to the Watch app are throttled by watchOS (we saw 15 minutes), and the iPhone app only refreshed while open. We now expose the whole Relay API through Tailscale Funnel (`relay.publicURL`, HTTPS, every route but `/health` behind the 256-bit bearer token, compared in constant time), and Devices prefer that URL. The iPhone hands the URL and token to the Watch over WatchConnectivity; the Watch keeps them in its own keychain and fetches on open, in background refreshes and for Snooze, falling back to the iPhone. For the glanceable display the Relay drives a Live Activity on the iPhone by APNs (updates each new Reading, push-to-start before iOS' 8-hour limit), which iOS also shows in the Watch's Smart Stack; the Watch app keeps its own background state pushes for its complications.

## Considered Options

- **Signed per-episode Snooze tokens only** (ADR 0004): smallest public surface, but doesn't let the Watch fetch Readings or the iPhone refresh without Tailscale.
- **A cloud-hosted Relay**: reachable without Funnel, but moves the LibreLinkUp credentials and health data off the user's own Mac.
- **Live Activity only, Relay stays private**: fixes the lock screen and Smart Stack, but not the Watch app or Snooze away from the iPhone.

## Consequences

- The Relay is reachable from the internet; the bearer token is the only lock. Rotating it means deleting `relay.token` from iCloud Keychain and restarting the Relay; turning Funnel off (`tailscale funnel --https=443 off`) and removing `publicURL` returns to tailnet-only.
- A Live Activity started by push needs an alert, so a silent "Live glucose is on" notification appears about every 7.5 hours. The Live Activity toggle in the iPhone app ends it and tells the Relay to forget its tokens.
- The watch-face complication is still limited by watchOS' push and reload budgets; the Smart Stack Live Activity is the fresh glance on the Watch.
