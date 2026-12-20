# amplify_domain.scoring

Core context: point rules, the append-only points ledger and the automatic Coins conversion (ADR-048). Tables: `scoring_point_rule`, `scoring_points_ledger`, `scoring_coin_wallet`, `scoring_coin_run`, `scoring_coin_issue` (V026). Points are `HELD` until a conversion pays them (`PAID`, final).

## Types and ports

File: `modules/scoring/types.bal`.

- `PointRule` (versioned by `effectiveFrom`, one row per action per effective time), `EngagementFact` (from `EngagementRecorded`), `ExternalShareFact`, `LedgerAppend` (a ledger row plus its event).
- `LedgerRepository` port: `append`, `findByReference`, `findReversalOf`, `updateSettlement`. There is no update of facts, only `append` (`ON CONFLICT DO NOTHING`) and the settlement columns.
- `PointRuleRepository` port: `all`, `insert`.
- The ledger row type `types:LedgerEntry` and the `AMP-`, `ADJ-`, `REV-` references are in `amplify_common.types`.

## Service and use cases

File: `modules/scoring/service.bal`.

- Pure rules: `ruleInForce` (latest `effectiveFrom` not after the time), `newRuleVersion` (cannot be backdated, cannot repeat `(action, effectiveFrom)`), `awardForEngagement`, `awardForExternalShare`, `ownPostNet`, `amplifiedTopUp` (`OWN_POST_AMPLIFIED` points minus the net `OWN_POST` points on the ledger), `reversal` (a reason is required, a row is reversed once, a reversal cannot be reversed), `removal` (an engagement award only, reason code, note for `OTHER`, not own; writes `ActivityRemoved` with the row), `adjustment`.
- Use cases: `setPointRule`, `appendAward` (re-running the same fact is a no-op), `reverseEntry`, `removeInvalidActivity` (ADR-010 amendment 2026-11-26; C1 flags the engagement from `ActivityRemoved`), `adjustPoints`.

## Coins conversion

File: `modules/scoring/coins.bal` (rules, port, use cases) and `modules/scoring/coin_repository.bal` (PostgreSQL).

- Pure rules (monthly rule, V043): `conversionMonth` (the month a run decides: the one before, from `coin.conversion_day` 00:00 UTC; `()` before that), `nextConversionDate`, `planCatchUp` (the one-time catch-up's bucket: points earned before the cutover plus an old carry, same threshold and rate), `planMonth` (the month's convertible rows, reversals negative: when they reach `coin.month_threshold_points`, all of them at the rate, truncated to whole cents, within the person cap and what is left of the run cap; nothing carries), `retryAt` (15 min doubling, at most a day), `isConvertible` (HELD and untaken, and for an engagement row verified within `coin.verify_max_age_hours` or cleared by a PO, V027), `changeSettlement` (`PAID` only to a HELD row and naming its `CNV-` reference; a PAID row is final, `ALREADY_PAID`), `maskWallet`, `sameAmount`.
- Ports: `CoinRepository` (`openRun`, `openIssues`, `issuesOf`, `candidates(verifiedSince)` (`isConvertible`, plus a reversed engagement row goes with its reversal and a reversal waits while its original is action required), `committedCoins`, `transferTaken`, `begin`, `skipNoWallet`, `deferQualified`, `markSent`, `markFailed`, `markUnknown`, `finishRun`) and `CoinWalletRepository` (`walletOf`, `saveWallet`). PostgreSQL: `PgCoinRepository`, `PgCoinWalletRepository`; each multi-statement write runs through `store:inTransaction` with an audit row (`CoinsIssued`, `CoinIssueFailed`, `CoinIssueUnknown`, `CoinWalletCaptured` with the masked address).
- Use cases: `convertCoins(repo, port, settings, options, now)` (the jobs' `POST /coins/convert`): reconcile open issues of earlier runs (search the Coins ledger by master wallet, recipient, amount and time; one match SENT; none UNKNOWN `NOT_FOUND_YET` with a recheck time, and none again after it FAILED; more UNKNOWN `RECONCILE_AMBIGUOUS`), the catch-up, earlier months still open and the month just ended, each a bucket: plan, check the master balance covers the whole bucket (else `STOPPED INSUFFICIENT_BALANCE`: nothing sent for that bucket, earlier buckets keep what they sent), record wallet-less employees `SKIPPED_NO_WALLET` and qualified ones the caps hold back `deferQualified` (FAILED `DEFERRED`, no back-off), then per employee `begin` (issue PENDING + rows tagged) -> transfer -> `markSent` (rows PAID). A refusal is `markFailed` (rows untagged; `backedOff` holds the employee in every run, of any period, until `retryAt`); no clear answer is `markUnknown` and stops the run; either keeps the employee out of the run's later buckets. Expiry (`expireMonth`, `expireCatchUp`) closes only people below the threshold: it spares anyone the run did not decide or holds an unsent issue for, and checks the threshold again in its own transaction. The catch-up, once DONE, stays DONE. `captureWallet(repo, port, employeeId, userAssertion, ...)`: the default wallet, else the first.
- Queries: `coinSummaryOf` (Coins received, captured wallet, `legacyCarry`: an old block-rule carry the catch-up hasn't paid, left out of `convertedPoints`) and `pointsSummaryOf` (`expired`: what closed months left, `EXP-` rows) for `GET /me/points`; `timelineOf` (ledger rows and SENT / in-progress conversions, `CoinConversion`, in one paged newest-first list) for the history.

## Pre-coin verification (V027, ADR-048 amendment)

File: `modules/scoring/verification.bal` (rules, ports, use cases) and `modules/scoring/verification_repository.bal` (PostgreSQL).

- Ledger columns `verification` (`VERIFIED`, `REMOVED`, `UNVERIFIABLE`, `PO_CLEARED`), `verified_at`, `verification_reason` on `types:LedgerEntry`.
- Pure rules: `verificationCurrent(entry, since)`, `verifiedSince(settings, now)` (now - `coin.verify_max_age_hours`), `recheckBefore(maxAge, now)` (half the max age).
- Ports: `EngagementChecker` (`verify(candidate, now)`: `PRESENT`, `GONE`, `UNVERIFIABLE` with a reason, or `VerifyStop` to end the run; amplify-jobs builds it from sharing, connection and LinkedIn, so scoring never reads sharing tables, ADR-005) and `VerificationRepository` (`dueForCheck`, `markVerified`, `markUnverifiable` (status NULL = action required), `reverseRemoved` (REMOVED + the system reversal "No longer on LinkedIn" in one transaction, with recognition)). `PgVerificationRepository(db, actor, topN)`; every write has an audit row (`PointsVerified`, `PointsSettlementChanged`, `PointsReversed`).
- Use cases: `verifyForCoins(repo, checker, options, now)` (the jobs' `POST /coins/verify`: batches until nothing is due, `PARTIAL` at the time limit, `STOPPED` on a budget, 429 or outage) and `settleEntry(repo, reference, status, actor, now)` (`POST /po/points/{reference}/settlement`: a PO clears or holds back a row; not their own; PAID final). `PgLedgerRepository.updateSettlement` records `PO_CLEARED` when a row goes from action required to HELD.
- Query: `actionRequiredOf(db, page, size)` (rows with status NULL, oldest first) for `GET /po/points/action-required`.

## Events

File: `modules/scoring/events.bal`. `pointsChangedEvent(entry)` wraps `events:newPointsChanged`.

## Repository and tables

File: `modules/scoring/repository.bal`.

- `PgLedgerRepository(db, actor, topN)` and `PgPointRuleRepository(db, actor)`.
- `appendInTransaction(db, actor, append, ...)` is the transactional append other modules call. It takes `store:lockRecognition` first, then calls the SQL function `recognition_apply_ledger_entry` (B12), so the ledger and the leaderboard tables change together.

## Queries

File: `modules/scoring/queries.bal`. `historyOf` (a `LedgerPage`), `pointsByAction` (`ActionPoints`), `actionRequiredCount`, `recentCorrections`, `DASHBOARD_ACTIONS`.

## Config

None. `scoring.bal` holds `MODULE`.

## Depends on

`amplify_common.types`, `amplify_common.events`, `amplify_common.coins` (the Coins port), `amplify_common.resilience` (log hygiene), `amplify_domain.store`.

## Does not do

- No reads of the sharing or external-sharing tables. Facts come in as `EngagementFact` and `ExternalShareFact`.
- No HTTP: the Coins service is reached only through `coins:CoinsPort`, which the caller passes in.
- No update or delete of a ledger fact. Corrections are new `ADJ-` and `REV-` rows.

## Tests

`modules/scoring/tests/scoring_test.bal` (in-memory ledger), `modules/scoring/tests/coins_test.bal` (the conversion on an in-memory repository and Coins service). `tests/integration_coins_test.bal` runs the Coins repositories against PostgreSQL. The package `tests/lock_order_test.bal` checks the recognition lock order. Integration tests are in the package `tests/` directory (see the component README).
