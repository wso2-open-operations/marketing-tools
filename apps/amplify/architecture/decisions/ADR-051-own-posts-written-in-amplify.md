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

## Amendment 2026-12-09: one photo per own post (V035)

Marketing asked for a composer closer to LinkedIn's, with a photo. Decision: **upload on submit, keep only the id.**

- `POST /own-posts/photos` takes the photo itself (`image/jpeg` or `image/png`, at most 5 MB, the type checked from
  the magic bytes and the dimensions read from the header, at most LinkedIn's 36,152,320 pixels). amplify-api opens
  the caller's member token and calls LinkedIn's Images API: `POST /rest/images?action=initializeUpload` with the
  member as owner, then a `PUT` of the bytes to the returned upload URL (only an https `linkedin.com` host, or the
  configured LinkedIn bases for the local mock). It answers the `urn:li:image:` id. The bytes are never stored or
  logged.
- `POST /own-posts` takes `photo: {linkedinImageUrn, altText}`. V035 keeps `image_urn` and `image_alt_text` on the
  share request; the alt text is the employee's words, so it is cleared on publish like the text, and by erasure.
- amplify-jobs posts it with `content.media {id, altText}`. LinkedIn refusing a post that has a photo fails it with
  `last_error_code = PHOTO_REFUSED` (the image may have expired: LinkedIn drops images that aren't used), and the
  portal asks the employee to post it again.
- Why a separate upload call: the API's 64 KB JSON limit and the idempotency hash stay as they are for every other
  route. The transport limit rises to the photo size; every route but the photo one still measures a chunked body
  against 64 KB.
- Rejected: keeping the bytes in the database until amplify-jobs posts. It would make retries simpler but means
  storing employees' photos.
- An image id is bound to its owner at LinkedIn, so sending someone else's id makes LinkedIn refuse the post.

## Amendment 2026-12-10: up to 5 photos per own post (V036)

Marketing asked for several photos, like LinkedIn's composer. Decision: **a list of photos, the count a PO setting.**

- `own_post.max_photos` (S021, default 5, 0 to 20; 0 turns photos off) is a PO setting on Amplify Admin. LinkedIn
  takes 2 to 20 images in one multi-image post, so 20 is the ceiling.
- The upload is unchanged: one `POST /own-posts/photos` per photo. `POST /own-posts` takes
  `photos: [{linkedinImageUrn, altText}]` in the order they are shown. `photo` (one) is still accepted, not with
  `photos`. Past the limit, an id that isn't an image, the same id twice or alt text over 300 characters is 422
  `INVALID_PHOTO`.
- V036 adds `images jsonb` (`[{imageUrn, altText?}]`, 1 to 20 items, checked by `sharing_valid_images`) and copies a
  photo already queued under V035 across. Publish, a failed own post and erasure drop every alt text and keep the ids
  (`sharing_images_without_alt`). Expand/contract: V035's `image_urn` and `image_alt_text` stay, unused by the new code,
  so V035 code keeps working during a rolling deploy; a later migration drops them once this code is live everywhere.
- A failed own post is final (the employee writes it again; the portal never shows the old text), so its commentary
  and alt text are cleared when it fails, as on publish.
- `own_post.max_photos` = 0 also refuses `POST /own-posts/photos` (422 `INVALID_PHOTO`) before anything goes to
  LinkedIn. One employee can upload at most 3 posts' worth of photos an hour (`own_post.max_photos` x 3), counted in
  memory per amplify-api replica; past it, 429 `PHOTO_UPLOAD_LIMIT_REACHED`. A stored `own_post.max_photos` outside 0
  to 20 is clamped.
- amplify-jobs sends one photo as `content.media {id, altText}` and two or more as
  `content.multiImage {images: [{id, altText}]}`. A refused post with photos is still `PHOTO_REFUSED`.
- `GET /me/own-posts` adds `photoCount` per post, and its `rules` carry `maxPhotos`, `photoMaxBytes`, `photoTypes` and
  `altTextMaxLength`, so the portal shows what can be posted from the backend's own numbers.
- Still not supported: video, documents, polls. (@-mentions of consenting colleagues and the company page: ADR-052.) Previously:
  @-mentions of people or pages (they need LinkedIn's person and
  organization lookups), GIFs, drafts and scheduling.
