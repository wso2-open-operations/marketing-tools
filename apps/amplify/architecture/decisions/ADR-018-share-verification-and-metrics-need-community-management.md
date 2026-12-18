# ADR-018: Share verification and share metrics wait for Community Management

- **Status:** Accepted
- **Date:** 2026-10-16
- **Source:** M0b research (2026-10-15 design review), C6

## Context

Pre-coin verification (C6) has to confirm that an employee's repost still exists before points become Coins. The share-metrics pass wants impressions, reactions, comments and reshares per share. Phase 1 asks members for `w_member_social` only.

Research ([2026-10-16-linkedin-deletion-and-analytics.md](../../docs/research/2026-10-16-linkedin-deletion-and-analytics.md)) found:

- Reading a member's post (`GET /rest/posts/{urn}`) needs `r_member_social`, which is restricted and closed to new requests. `w_member_social` is write-only.
- Per-share metrics come from `GET /memberCreatorPostAnalytics?q=entity` with `r_member_postAnalytics`, part of the vetted Community Management API (202506+). LinkedIn calls the counts best-effort.

## Decision

1. Phase 1 does **not** verify that shares still exist. The M6 pre-coin verification pass stays in the design and is built once Community Management access is approved. Then we live-test whether `memberCreatorPostAnalytics?q=entity` on a deleted post is a reliable existence probe.
2. Phase 1 points stay `HELD`. No Coins are issued until verification works (already true: Coins are phase 2).
3. The share-metrics pass and `sharing.engagement_metric` are phase 2. The UI keeps a slot for them.
4. Metrics are for display and reporting only. They never feed points.
5. We don't apply for `r_member_social` (closed). We apply for Community Management on its own developer app when phase 2 starts.

## Consequences

- In phase 1, an employee can delete a repost and keep the points. The DB unique keys still stop delete-and-repost from scoring twice. The PO can reverse points by hand on the Team page (D14).
- The `ENGAGEMENT_DELETED` reversal path and `engagement_verification` table stay in the model, so turning verification on later needs no schema change.
- Community Management adds a vetting step (legal entity, privacy policy, screen recording) and dev-tier limits (500 calls/app/day, 100/member/day, no BATCH_GET) to phase 2 planning.

## Amendment 2026-11-26: post reach is read with each employee's consent (#1781, #1780)

The share-metrics part of decision 3 is built on the Community Management app that the page connection (V025) already
uses, so no new app or config:

- An employee connects **Reach** (`/me/connections/reach`): an OAuth grant of `r_member_postAnalytics` only, on the
  member callback page with a `reach-` state (`connection_oauth_state.purpose = REACH`). The tokens are sealed as
  `MEMBER_ANALYTICS` in `connection_provider_token` and pointed at by `connection_member_analytics`; disconnect revokes
  and deletes them, and erasure deletes them.
- amplify-jobs `POST /reach/refresh` (daily, off until `reach.enabled`) reads `IMPRESSION` and `MEMBERS_REACHED` with
  `TOTAL` aggregation for in-app shares of the last `reach.window_days` days, two calls per post against the same daily
  budget as the engagement sync (`sharing_api_usage`).
- `sharing_engagement_metric` keeps the latest reading per engagement per UTC day: impressions and members reached only.
  Reactions and comments are the engagement sync's rows, not metrics.
- Reach is display and reporting only (decision 4 holds). The boards call it approximate and show how many employees
  consented: only their shares are measured, and one member reached by two shares counts twice.
- Verification (decision 1) is still not built: a deleted post now shows as a refused reading, which is logged as
  skipped and not acted on.

## Amendment 2026-12-18: per-person post totals for the dashboard roles (#2673, #2676)

- The reach refresh also reads `REACTION`, `COMMENT` and `RESHARE` (five calls per post) and measures own posts
  written in Amplify as well as in-app shares (V041 adds the three counts to `sharing_engagement_metric`).
- **Per person, not only in totals.** The Reach consent no longer promises "team totals only": it tells the employee
  that the PO team (the `CAN_DASHBOARD` roles) sees the likes, comments, reshares and reach of each of their Amplify
  reposts and own posts. Post Performance's post detail lists them per member for campaign reposts
  (`selected.members[].shareMetrics`); own posts have no campaign, so their counts are in the history rows
  (`shareMetrics`, the employee and the PO team), as are the employee's own reposts'. Before this, only Reach's totals were shown, and prod had no Reach
  connections when it changed, so no one consented under the old wording there.
- Still totals from LinkedIn only: never who reacted or commented on an employee's post (that needs
  `r_member_social`, which the app doesn't have), and no points depend on these counts.

## Links

- [Research note](../../docs/research/2026-10-16-linkedin-deletion-and-analytics.md)
- [Phase 1 plan](../../docs/requirements/phase1-planned-todos.md) (M0b, M6)
- [phase1-data-model.md](../solution/Phase%201/phase1-data-model.md) (`EngagementDeleted`, `engagement_metric`)
