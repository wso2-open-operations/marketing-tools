# ADR-053: Check recent posts for deletion every few minutes, not only before Coins

Status: Accepted (2026-12-11)

## Context

Points for an in-app repost, a repost with thoughts, a native reshare, a reaction, a comment or an own post written in
Amplify are awarded when Amplify records the engagement. If the employee then deletes the post on LinkedIn, the only
check today is the pre-coin verification (V027, ADR-048 amendment), which runs an hour before the conversion: once a
month by default. Until then the points stay on Celebrate, the leaderboards and the employee's history, and a
deleted post keeps counting for weeks. The product owner asked for the reversal to show up soon after the deletion.

LinkedIn sends no event when a member deletes a post, so Amplify has to ask. The reads already exist
(`LinkedInChecker`: the employee's own token for their post, the page token for reactions and comments), and so does
the reversal ("No longer on LinkedIn", written with recognition in one transaction).

## Decision

- **A deletion check job.** amplify-jobs `POST /engagement/recheck`, called by the scheduler job
  `amplify-deletion-check` every `engagement.recheck_schedule` (default `@every 15m`, at least every minute), runs
  `scoring:checkForDeletions` with the pre-coin verification's checker.
- **Which rows.** HELD engagement rows not yet taken by a conversion and not reversed, earned in the last
  `engagement.recheck_window_days` days (default 7), never checked or verified more than
  `engagement.recheck_interval_minutes` ago (default 30), newest first, at most `engagement.recheck_max_per_run`
  (default 40) per run. A deletion soon after posting, the common case, is found on the next tick.
- **Outcomes.** Gone: the same system reversal as the pre-coin verification, so Celebrate, the leaderboards and the
  history show it at once. Still there: VERIFIED (the conversion can use that if it is recent enough). Can't be
  checked (no usable token, 403): left as it was. A job this frequent must not flood the PO team with action-required
  rows; the pre-coin verification still decides those rows before any Coins are paid.
- **Budget.** The check stops at `engagement.recheck_daily_call_budget` (default 300) calls per API per UTC day,
  never above that API's own budget (`engagement.daily_call_budget` for the page token,
  `coin.verify_member_daily_call_budget` for members' tokens). The day's counters are shared, so the engagement sync,
  the reach refresh and the pre-coin verification keep the rest.
- **No overlap with Coins.** It takes the Coins advisory lock on its own connection, like the verification, so a row
  is never reversed under a conversion that already planned it (202 `COINS_IN_PROGRESS`). On a conversion day (per
  `coin.schedule`, while wallets are on) it skips 00:50-03:00 UTC (202 `COINS_WINDOW`), so it never makes the
  verification or the conversion skip.
- **On by default** (`engagement.recheck_enabled`, S022), behind the phase 2-4 release switch (ADR-049) like the other
  phase 2-4 jobs.

## Consequences

- A deleted post loses its points within minutes of the next tick that reaches it, instead of at the next Coins run.
- About 4 reads per row per two hours at the defaults while a row is in the window; the per-run cap and the daily
  budget bound the cost whatever the number of rows. When the budget is spent, the rest of the day's deletions wait
  for the next day or the pre-coin verification.
- A post deleted more than `engagement.recheck_window_days` after it was earned is still caught by the pre-coin
  verification, as before.
- Reactions and comments need the page connection; without it they are skipped by this job and left to the pre-coin
  verification.
