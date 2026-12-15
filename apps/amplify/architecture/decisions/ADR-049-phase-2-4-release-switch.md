# ADR-049: One release switch keeps phases 2–4 off until go-live

Status: Accepted (2026-12-03)

## Context

Phases 2–4 (Coins, own posts reviewed by Marketing, page connection and Community Management sync, native reposts,
reach) merge to `main` before the 17 Dec 2026 go-live and must be tested in staging first. Choreo builds one image
from `main` and promotes it, so production receives the same code as staging. Most new jobs already wait for a
setting (`coin.wallets_enabled`, `engagement.sync_enabled`, `reach.enabled`), but one mistaken setting change, or an
employee calling a new route directly, would start them in production before the business has agreed.

## Decision

- **amplify-api and amplify-jobs each have `configurable boolean phase3Enabled = false`**
  (`BAL_CONFIG_VAR_PHASE3ENABLED`). Absent means off, so a deployment nobody configured stays phase 1.
- **amplify-api:** `Phase3RouteGate` runs before authentication and answers 404 `NOT_FOUND` for the phase 2–4
  routes (`release_gate.bal`, `PHASE3_ROUTES`). A change to a phase 2–4 setting through `PUT /admin/settings` is
  refused as `UNKNOWN_SETTING` (`PHASE3_SETTINGS`). Phase 1 routes and settings are untouched.
- **amplify-jobs:** `Phase3JobGate` runs after the key check and answers 200 `{"status":"SKIPPED","reason":
  "PHASE3_DISABLED"}` for `POST /engagement/sync`, `/reach/refresh`, `/coins/verify` and `/coins/convert`, doing no
  work. The scheduler records a success instead of a failure.
- **The portal has its own preview flag** for the screens. Both are off in production until go-live.
- Matching is by path string, so the switch compiles and works whether or not a given phase 2–4 route is merged yet.

## Consequences

- Staging sets `BAL_CONFIG_VAR_PHASE3ENABLED=true` on both components; production leaves it unset until go-live,
  then sets it on both (a config change and restart, no build).
- Changes to phase 1 routes that phases 2–4 extend (for example the own-post note or the decline reason) are not
  gated; they are backwards compatible with the phase 1 screens.
- A new phase 2–4 route must be added to `PHASE3_ROUTES` (or the jobs list) until go-live.
- **Remove the switch after go-live**, with the two gates and their tests, so the list does not outlive its purpose.

## Amendment 2026-12-15: referral switch

The referral question and the Influence board (#2576) go to production before the rest of phases 2–4. amplify-api has a second switch, `configurable boolean referralEnabled = false` (`BAL_CONFIG_VAR_REFERRALENABLED`), for their routes only (`REFERRAL_ROUTES` in `release_gate.bal`). Either switch turns them on; `referralEnabled` opens nothing else. amplify-jobs has no referral work, so it has no such switch. The portal mirrors it with the `amplifyReferral` preview flag. Delete both with `phase3Enabled` at the phase 2–4 go-live.
