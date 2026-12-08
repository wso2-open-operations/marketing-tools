# ADR-051: Employees write their own post in Amplify; Amplify publishes it and awards the points

Status: Accepted (2026-12-08)

## Context

Since phase 1 an employee's own post was a claim: they posted on LinkedIn themselves, pasted the link in Amplify
(`POST /external-shares`, V005/V024) and the PO team, later Marketing, reviewed it before any points were awarded.
Amplify could not see the post, so a person had to confirm it was real and theirs. Marketing asked to drop that
review: let people write and publish the post from Amplify, track it, and award points automatically.

Amplify already publishes to LinkedIn as the employee for campaign shares (`w_member_social`, `POST /rest/posts`,
ADR-034), through the outbox and amplify-jobs with per-employee pacing, daily and hourly ceilings, the in-flight
marker and retries. A post Amplify publishes comes back with its URN, so Amplify knows it exists, who wrote it and
when, without a reviewer.

## Decision

- **`POST /own-posts {text}`** queues the employee's own post. It is a `sharing_share_request` of kind `OWN_POST`
  with no campaign and no target (V033); the text is the commentary, kept only until published and cleared by
  erasure, as for a share with thoughts. amplify-jobs publishes it through the same `RepostRequested` handler, found
  by id, with no campaign spread. LinkedIn gets the text alone; a `#tag` becomes a LinkedIn hashtag
  (`{hashtag|\#|tag}`), everything else is escaped as typed.
- **Points with no review.** Publishing records an engagement of action `OWN_POST` on the new post itself
  (target = activity URN), and `EngagementRecorded` prices it with the `OWN_POST` rule (10 points), as for reposts.
- **Deleted posts.** Being an engagement, an own post goes through the pre-coin verification (V027) like a repost:
  still on LinkedIn converts, gone is reversed "No longer on LinkedIn", can't be checked is action required.
- **Rules the PO team sets** (`PUT /po/settings`, S020): `own_post.weekly_limit` (default 3 posts that didn't fail in
  any 7 days, checked under a per-employee lock; 429 `WEEKLY_LIMIT_REACHED`), `own_post.min_length` (default 50
  characters) and `own_post.required_text` (default none; for example `#ChoreoLabs`, compared without case).
  The same text while an earlier one still waits to be posted is refused (409 `DUPLICATE_ACTION`): the portal can't
  send an `Idempotency-Key` through the gateway's CORS list, so this stops a double click posting twice.
  amplify-jobs re-checks an own post's row before posting (kind, no campaign or target, text within the limit), as it
  re-checks a campaign share against its campaign.
  `GET /me/own-posts` lists the caller's posts with a link to each published one, and the rules with the weekly
  count used.
- **Pasting a link is retired.** `POST /external-shares` is removed, with `external_share.daily_limit` (no longer
  read or listed). Claims already submitted keep their review (`/po/external-shares/*`, including "amplified").
- **Not reviewed before posting.** Marketing handles anything inaccurate after the fact; the PO team can reverse the
  points on the Team page.
- Both new routes and the `own_post.*` settings are behind the phase 2–4 release switch (ADR-049) until go-live.

## Consequences

- An own post uses the employee's LinkedIn pacing and the shared daily and hourly ceilings like any share.
- The "amplified" top-up (`OWN_POST_AMPLIFIED`) exists only for reviewed claims. Featuring an own post written in
  Amplify needs its own flow if Marketing wants it.
- Per-campaign reports don't count own posts (no campaign). "Took part" counts and the activity export include them,
  as they include reactions and comments.
- The hashtag template is not covered by the D5 spike: check one own post with a hashtag on staging against real
  LinkedIn before go-live.
- No images or link cards in this version; a link in the text shows as a link.
