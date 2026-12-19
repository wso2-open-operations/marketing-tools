# ADR-048: Automatic Coins conversion via the WSO2 Coins transaction service

Status: Proposed (2026-11-26); amended 2026-11-26 (pre-coin verification) and 2026-12-09 (fractional Coins), below

## Context

Phase 2 turns Amplify points into WSO2 Coins. The settings exist since S012 (`coin.block_points = 100`,
`coin.block_coins = 10`, `coin.schedule = MONTHLY`, `coin.wallets_enabled = false`) and the ledger has had the
settlement columns (`status`, `paid_at`, `coin_reference`) since V006, with PAID blocked by a phase 1 check.

The WSO2 Coins transaction service (wso2-coin `operations/transaction-service`) is the ledger for Coins. What it offers
a calling application, from its code:

- `POST /wallets/master/transfer {toAddress, amount}` moves Coins from the master wallet mapped to the caller's client id
  (`client_master_wallet`). It answers 201 with a reference the service generates; it takes **no caller reference**, so
  a repeated call is a second transfer.
- `GET /wallets/master/balance`, `GET /transactions/{reference}` and `POST /transactions/search` (from and to wallets,
  date range, paged).
- `GET /wallets/me` lists the signed-in user's wallets (address, balance, default flag). It needs the service token and
  the user's own token in `X-User-Assertion`; the Swag Store forwards its caller's Choreo `x-jwt-assertion` the same
  way. `GET /wallets` has no email, so it can't map employees to wallets.
- Service calls authenticate with a client-credentials token through the Choreo gateway.

## Decision

1. **Automatic, once a period.** No approval step. The scheduler calls amplify-jobs `POST /coins/convert` on
   `coin.schedule` (MONTHLY: the 1st, 02:00 UTC; WEEKLY: Mondays; DAILY), only while `coin.wallets_enabled` is true.
   Points keep counting while it is off.
2. **Whole blocks, carry, caps.** Per employee: eligible = the carry of their last paid conversion + their HELD ledger
   points no conversion has taken (reversals count negative). Coins = floor(eligible / `coin.block_points`) ×
   `coin.block_coins`, within `coin.max_coins_per_person` (one run) and `coin.max_coins_per_run` (the period, everyone,
   oldest waiting first); everything else carries over. Only HELD rows convert: a row flagged action required
   (status NULL) does not, which is the seam for the pre-coin verification that comes later.
3. **Wallet capture with the user's own token.** `POST /me/coins/wallet` (amplify-api) calls `GET /wallets/me` with
   Amplify's service token and the caller's backend JWT as `X-User-Assertion` (as the Swag Store does), takes the
   default wallet (else the first) and stores it in `scoring_coin_wallet`. The conversion only pays captured wallets;
   others are `SKIPPED_NO_WALLET` and keep their points. Erasure deletes the captured wallet.
4. **Three steps per employee, money outside the transaction.** (1) One transaction writes the issue
   (`scoring_coin_issue`) PENDING with our own `CNV-` reference and sets that reference on exactly the ledger rows it
   takes. (2) The transfer, outside any transaction. (3) One transaction marks the rows PAID (final from then on: the
   V021 guard refuses any change to a PAID row) and the issue SENT with the service's transfer reference.
5. **Retry safety without a caller reference.** A definite refusal (4xx, nothing reached the service) marks the issue
   FAILED and gives the rows back; they convert in a later run. No clear answer (timeout, 5xx, an unreadable 201)
   marks it UNKNOWN, keeps the rows tagged so nothing can take them twice, and stops the run. Before anything is sent
   again, the next run (at least 10 minutes later) reconciles every open issue with `POST /transactions/search`:
   master wallet → that wallet, from the attempt on, the same amount, a transfer reference no other issue holds. One
   match is SENT, none is FAILED, more than one stays UNKNOWN (`RECONCILE_AMBIGUOUS`) for an operator. An issue left
   PENDING (a crash between steps) is reconciled the same way.
6. **No partial sends.** The run checks the master balance against the whole run before the first transfer and stops
   (`INSUFFICIENT_BALANCE`) when it can't cover it. Re-running a period sends nothing for its SENT issues.

## Consequences

- New tables (V026): `scoring_coin_wallet`, `scoring_coin_run`, `scoring_coin_issue`; PAID allowed on the ledger and
  final. Seed S014 adds the two caps (admin settings). The scoring context owns all of it (ADR-005, ADR-043).
- New egress from amplify-api and amplify-jobs to the Coins service (config `COINS*`, secret as a secret).
- `GET /me/points` shows Coins received, the carry and the captured wallet (masked).
- Reconciling depends on Amplify's master wallet being Amplify's alone: a transfer from it by anyone else to the same
  wallet, for the same amount, in the window, could be taken for Amplify's. Ambiguity is never guessed.

## Open asks to the Coins team

1. **A caller reference on `POST /wallets/master/transfer`** (an idempotency key, as `POST /payments` has), so a retry
   can be replayed instead of reconciled. With it, step 5 becomes a plain retry with the issue's `CNV-` reference.
2. **An Amplify client application** subscribed to the Coins API, mapped to a **funded master wallet** used by Amplify
   only.
3. **Amplify's backend JWT accepted as the user assertion** on `GET /wallets/me` (issuer and audience of the Choreo
   gateway in front of Amplify), as for the Swag Store.

## Rejected alternatives

- **Approval step per conversion:** S012 already fixed the conversion as automatic; an admin changes the rate and schedule (amended 2026-12-08, below).
- **Mapping employees to wallets with `GET /wallets`:** it carries no email.
- **Retrying a timed-out transfer at once:** without a caller reference it can pay twice.

## Amendment 2026-11-26: verify engagement before Coins are issued (Task #1767, V027, S015)

Points from LinkedIn activity can outlive the activity: an employee can delete a repost, a reaction or a comment after
it was scored. Before Coins are paid, the activity behind every engagement row the conversion could take is checked
again.

1. **A separate scheduler job, an hour before the conversion.** `amplify-coins-verify` calls amplify-jobs
   `POST /coins/verify` at 01:00 UTC on the conversion day (`coin.schedule`: the 1st, Mondays or daily), only while
   `coin.wallets_enabled` is true. Chosen over the conversion calling verification first: the LinkedIn calls (budgets,
   429s, an outage) never eat the conversion's time limit or block it, and the conversion stays one thing. Both take
   the Coins advisory lock (`COINS_LOCK_KEY`) on their own connections, so a verification never reverses a row under a
   conversion that already planned it.
2. **The conversion takes only recently verified engagement rows.** An ENGAGEMENT row converts while its LinkedIn
   activity was seen within `coin.verify_max_age_hours` (default 48, at least 2), or after a PO cleared it. Own posts
   (EXTERNAL_SHARE: a PO approved the evidence), adjustments and reversals are never checked. A reversed row converts
   with its reversal (they net to zero); a reversal waits while the row it reverses is action required. A row no run
   reached is simply left for the next conversion.
3. **Outcomes** (ledger columns `verification`, `verified_at`, `verification_reason`; the V021/V026 guard allows them):
   still there → `VERIFIED`; gone (404/410) → `REMOVED`, and the system appends the reversal with the reason "No longer
   on LinkedIn" in the same transaction (recognition updates, B12); can't be checked → `UNVERIFIABLE` with a reason
   (`NO_TOKEN`, `TOKEN_EXPIRED`, `NOT_PERMITTED`, `NO_ACTIVITY`, `SOURCE_NOT_FOUND`, `MEMBER_ERASED`) and the row
   becomes action required (status NULL). The PO clears it on Points & corrections (`POST /po/points/{reference}/settlement`
   `HELD`, recorded as `PO_CLEARED`, never re-checked) or reverses it; `GET /po/points/action-required` lists them.
   A row verified more than half the max age ago is checked again.
4. **Which read.** An in-app share or a native reshare: `GET /rest/posts/{urn}` with the employee's own Share on
   LinkedIn token, else (no usable token, or 401/403) with the page token. A reaction: `GET /rest/reactions/(actor,entity)`
   with the page token. A comment: `GET /rest/socialActions/{post}/comments/{id}` with the page token. A 429 or LinkedIn
   being down stops the run without recording anything for the row.
5. **Budgets.** Page-token reads count against `engagement.daily_call_budget` with the engagement sync; member-token
   reads against `coin.verify_member_daily_call_budget` (default 1000), both in `sharing_api_usage` per UTC day. A spent
   budget stops the run (`BUDGET_REACHED`); a manual re-run later carries on with what is still due.
6. **Contexts (ADR-005).** Scoring owns the ledger side (`verifyForCoins`, `PgVerificationRepository`) and never reads
   sharing tables. The check is a port (`EngagementChecker`) that amplify-jobs builds from sharing (the engagement, the
   record of each answer in `sharing_engagement_verification` / `last_verified_at` / `deleted_at`, the budgets),
   connection (the tokens) and LinkedIn, like the engagement sync.

Consequence: until the page connection or an employee's own connection can read a member's post (LinkedIn may answer
403 for both), such rows land with the PO team as `NOT_PERMITTED`, which is the designed fallback, not an outage.

## Amendment (2026-12-08): no second transfer, no payment to leavers, rate and schedule are an admin's

From the security review of threat model v0.6 (rows 18.2 and 18.6):

1. **Only a clear refusal gives the rows back.** A transfer answered 401/403, 404, 429, or a 4xx naming one of the
   service's own refusals (insufficient funds, recipient wallet not found, same wallet) moved nothing and is FAILED.
   Every other answer the client does not expect (another 2xx, a redirect, a bare 400, a gateway 408 or 409) is
   `OUTCOME_UNKNOWN`: the rows stay tagged and the next run reconciles the issue. FAILED therefore always means "nothing
   moved", so FAILED issues are not reconciled.
2. **No resend in the reconciling run.** A reconcile that finds no transfer marks the issue FAILED with the usual
   back-off (15 minutes, doubling), not "due now", so a transfer the search had not listed yet gets time to show up.
3. **One conversion at a time, also in one process.** `POST /coins/convert` takes an in-process flag before the
   database lock (the lock sits on a one-connection client and a PostgreSQL session lock is re-entrant, so it only kept
   other replicas out). A plan that uses a carry locks the employee's last SENT issue and refuses when another
   conversion has started from that carry, so two calls straddling a period boundary cannot both pay it.
4. **Leavers are not paid.** Each run reads the people directory (the leaver sweep's reader) and passes over everyone
   it no longer lists, whatever `leaverSweepMode` is. A directory that fails, or lists fewer than
   `leaverMinDirectorySize` people, skips the run (`DIRECTORY_UNAVAILABLE`). No directory configured: nobody is passed
   over, and the run logs a warning.
5. **The rate and the schedule are admin settings.** `coin.block_points`, `coin.block_coins` and `coin.schedule` left
   `PO_SETTINGS`; only `PUT /admin/settings` changes them. The PO team keeps the own-post rules (`own_post.*`).

## Amendment (2026-12-08): one Coins application per component; wallet copies end

From the security review of threat model v0.6 (rows 18.1, 18.7, 18.8):

1. **amplify-api has its own Coins application**, subscribed to the Coins API for `GET /wallets/me` only and not mapped
   to the master wallet. Only amplify-jobs' application is mapped to it. A compromise of the internet-facing component
   then can't move Coins. The descriptor and the runbook said the shared application was fine; both are corrected.
2. **The wallet audit shows a change.** `CoinWalletCaptured` keeps the new masked address and, when there was one, the
   masked address it replaced, with `changed`. Amplify has no channel to message one employee yet (Novera broadcasts),
   so a notice to the employee on a change is a follow-up.
3. **Settled issues lose the full address.** Daily maintenance masks `wallet_address` on SENT, FAILED and
   SKIPPED_NO_WALLET issues older than `coinWalletRetentionDays` (30): the reconcile needs it only while an issue is
   open. Erasure already deletes the captured wallet.

## Amendment 2026-12-09: fractional Coins (V034)

The PO team wants rates such as 1 point = 0.01 Coins. Coins are now amounts with 2 decimal places; points stay whole.

- `coin.block_coins` takes 0.01 to 1000 with at most 2 decimal places; `coin.block_points` goes down to 1. 1 point =
  0.01 Coins is `block_points = 1`, `block_coins = 0.01`, so every point converts and nothing carries. The pair check
  (at most 1 Coin per point) still applies.
- The conversion is unchanged in shape: whole blocks, the rest carries, caps in whole blocks. A block's Coins may now
  be a fraction, so a run can send 0.37 Coins. A cap that isn't a whole number of blocks rounds down to whole blocks.
- V034: `scoring_coin_issue.coins` and `block_coins` are `numeric(14,2)`, `scoring_coin_run.coins_sent`
  `numeric(16,2)`; `coin_issue_blocks_ck` no longer uses integer division.
- The transfer amount goes to the Coins service as plain decimal text (`0.37`, `10`), within its 9 decimal places.
  The reconcile compares amounts as decimals.
- `GET /me/points` (`coins.blockCoins`, `coins.coinsReceived`) and history (`coins`) are numbers, not integers.
- Open ask to the Coins team: confirm wallets show and spend fractional Coins.

## Amendment 2026-12-14: two searches before a resend, a back-off across periods, the carry after a retry

From the review of #318:

1. **Two empty searches before anything is resent.** A reconcile that finds no transfer keeps the issue `UNKNOWN`
   (`NOT_FOUND_YET`, rows still tagged) with a recheck time (the back-off). The first run after that searches again:
   a transfer the service listed late is found then and the issue is SENT. Only a second empty search marks it FAILED
   (`NOT_SENT`) and gives the rows back. Item 2 of the 2026-12-08 amendment still holds: nothing is resent in that run.
2. **The back-off holds across periods.** Planning passes over every employee with a FAILED issue whose
   `next_attempt_at` has not passed, in any run (`backedOff`), not only the current run's. A December issue found
   unsent in January's run is not resent by January's run.
3. **The carry after a retry.** A FAILED issue retried and paid after a later issue of another run keeps its first
   `created_at`. The carry check no longer compares `created_at` with the last SENT issue's own; a competing SENT issue
   is one of another run that took a carry and was created after the last SENT issue was paid (which a paid issue
   cannot be, as the last SENT issue is the latest paid). Open PENDING or UNKNOWN issues of other runs still block it.
4. **Erased people are not paid.** The directory check used by the conversion includes erased employees: their
   placeholder email is never in the directory, so a wallet captured again after erasure is passed over.

## Amendment 2026-12-14 (b): the pre-coin verification is off by default

LinkedIn refuses member-post reads with the tokens Amplify holds (the Share on LinkedIn app has `w_member_social` only;
reading needs `r_member_social`), so the verification marked every share and own post `UNVERIFIABLE`, and nothing
converted until a PO cleared each row.

- New admin setting `coin.verification_enabled` (S024, default **false**). Off: the scheduler's verification job is
  disabled, `POST /coins/verify` skips (`VERIFICATION_OFF`), and the conversion takes HELD engagement rows without a
  verification (`CoinRepository.candidates(())`). A reversed row still goes only with its reversal. On: as before.
- Deletions are handled by the PO: a post found deleted is reversed in Points & corrections. Before the conversion
  the pair nets to zero; after it, the reversal is negative and reduces the next conversion (Coins already sent are
  not taken back).
- The deletion check (ADR-053) stays off for the same reason.


## Amendment 2026-12-18: a monthly threshold, no carry-over (V043, S025)

Decided by the product owner: Coins reward a month of activity, not a running total.

- **Once a month, for the month just ended.** On `coin.conversion_day` (S025, default the 5th, 1-28, 00:00 UTC) the
  run decides the month before. A run before that day does nothing (`202 SKIPPED NOT_DUE`). The scheduler fires the
  conversion every day from that day to the 28th (`0 2 <day>-28 * *`; the verification job an hour earlier): the
  first run decides the month, the later ones only finish it (refused transfers retried, wallets captured since,
  a run stopped at its time limit, reconciles). The days between the month's end and the conversion day give the PO
  team time to correct the month (reversals, settlements) before it is decided. `coin.schedule` is no longer read.
- **Threshold, then all of it.** An employee whose convertible points earned in the month reach
  `coin.month_threshold_points` (S025, default 100) gets all of them as Coins at the rate (`coin.block_points` =
  `coin.block_coins`, 100 = 10 today): 150 points are 15 Coins, truncated to whole cents. Below the threshold nothing
  converts.
- **No carry-over.** Nothing is carried in or out (`scoring_coin_issue.rule = 'MONTHLY_THRESHOLD'`, carry 0; V043's
  check). Within one bucket the person cap truncates as before (the rows go with the capped amount); someone a cap
  leaves nothing for is not decided, so their bucket stays open for a later run (or a raised cap), never closed.
- **Which rows count is unchanged.** The same eligibility as before (`isConvertible`, the V027 pairs,
  `coin.verification_enabled` as configured); the rule only adds the month. A row counts in the month it was earned
  (`created_at`, UTC, as the monthly leaderboard counts it); a reversal of points not yet paid counts in the month of
  the row it reverses, so a pair stays together. A reversal of points already paid counts in its own month and lowers
  that month's total (Coins sent are never taken back).
- **A closed month is marked; qualified points are never forfeited** (product owner's decision, 2026-12-19, PR #350
  review). When a run decides a month and ends DONE, the unpaid rows of everyone with nothing left to settle (below
  the threshold, not eligible, a SENT issue's leftovers) get `coin_reference = 'EXP-YYYY-MM'`. Points of someone who
  **qualified** are kept until they are paid, whatever held the payout up: an empty master wallet
  (`INSUFFICIENT_BALANCE`), a refused transfer (`REJECTED`, `RECIPIENT_NOT_FOUND`), a lost one (`UNKNOWN`, then
  `FAILED` after two empty searches), no wallet captured yet (`SKIPPED_NO_WALLET`), a cap. A month is closed only by
  a run that decided it: a run that stopped before deciding it closes nothing. Every run first decides again each
  earlier month that still holds unpaid rows (`openMonths`, oldest first, each under its own run and run cap): a
  qualified person's FAILED or skipped issue is retried with the same reference (attempts + 1), so a payout is
  never doubled, and the rest of an undecided month is decided then. There is no deadline to capture a wallet for
  points already qualified. An expired row is never paid (every conversion query takes rows without a
  coin_reference), the PO can no longer settle it, history shows it as `EXPIRED` and `GET /me/points` counts it in
  `expiredPoints`. Each expiry writes a `CoinPointsExpired` audit row.
- **Rollout: a one-time catch-up** (product owner's decision, 2026-12-18). The first run that decides a month (with
  wallets on) records that month as the **cutover**: a run of its own, period `CATCHUP`, with
  `covers_before` = the month's start (V043; one row ever, so the cutover never moves and is recorded, not a
  setting). In that month's window, before the month itself, each employee's eligible points earned before the
  cutover (phase 1 included, every earlier month), plus the `carry_out` of their last paid block-rule conversion,
  are one bucket under the same threshold and rate: at or above it all of it converts (`rule = 'CATCH_UP'`,
  reference `CNV-EARLIER-…`, the carry as `carry_in`), same caps, all-or-nothing balance check, retries and
  reconciles; below it, it closes as `EXP-EARLIER`. Issues are unique per run and employee, so a rerun pays nobody
  twice. The catch-up and its cutover month share **one budget** (PR #350 review): together they stay within
  `coin.max_coins_per_run`, and each person within `coin.max_coins_per_person`, across both; what doesn't fit waits
  for a later run of the window (or a raised cap), as caps work. After the window, a qualified person's unpaid
  catch-up is retried like a month, and earlier points that still turn up are decided by the same rule (an old carry
  counts until the catch-up settles that person).
  History labels them "Converted: earlier points" or "Not converted: earlier points under the target"
  (`earlierPoints` on the history row). From then on only the monthly rule runs.
