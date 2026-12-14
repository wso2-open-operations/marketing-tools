# ADR-052: Tagging colleagues and the company page in posts, only with the colleague's consent

Status: Proposed (2026-12-11)

## Context

Employees asked to tag people in the posts they write in Amplify (ADR-051) and in a repost's thoughts. On LinkedIn a
tag is a mention written in little text as `@[<name>](urn:li:person:<id>)` or `@[<name>](urn:li:organization:<id>)`;
LinkedIn links the name and notifies the person. LinkedIn's API has no people search for us (it is a restricted
partner product), so the only members Amplify can tag are the ones whose member URN it already holds: colleagues who
linked LinkedIn in Amplify. The page's organization URN is configured (`wso2OrganizationUrn`).

Tagging puts a colleague's name on someone else's public post and makes LinkedIn notify them. Linking LinkedIn to
Amplify was consent to post on their own behalf, not to be tagged by others. The approach of marketing-tools #289 and
one-wso2 #574 (BechtelCanDoIt) informed this design; this is a separate, consent-based implementation on current main.

## Decision

1. **Opt-in consent.** "Let colleagues tag me in their Amplify posts" in My Connections, off until the person turns it
   on (`connection_mention_consent`, V037; no row = not allowed). Changing it is audited (`MentionConsentChanged`) and
   uses the row's version. Turning it off applies at once, including to posts still queued; posts already published
   stay as they are (LinkedIn owns them).
2. **Who can be tagged.** A colleague who allows it and whose LinkedIn link is good (not removed, not revoked), never
   the author; and the company page when its exact LinkedIn name is configured (`linkedinOrgName` on amplify-api and
   amplify-jobs; empty = the page can't be tagged, because LinkedIn links an organization mention only with the exact
   name). `GET /mentions?q=` returns names and teams only, never a LinkedIn id or an email.
3. **Tokens, not URNs, in stored text.** The portal writes a tag as `@[<label>](amplify:person:<employeeId>)` or
   `@[<label>](amplify:org)`. amplify-api checks every tag on submit: at most 5 (`TOO_MANY_MENTIONS`), each allowed
   (`MENTION_NOT_ALLOWED`, naming who). Each tag's label is then replaced by the name it will be published with, so
   lengths, the minimum and the required text count the names readers will see, not the tokens or a typed label; a
   tag is never counted as the employee's own words. The 3000 limit is on that visible text; the stored text may be
   longer by the tokens (V037 widens `sharing_share_request.commentary` to 5000).
4. **Resolved again at publish.** amplify-jobs looks the tags up again right before the LinkedIn call. A tag that
   can no longer be made (consent withdrawn, link removed) is written as the plain name; the post never fails over a
   tag, and a failed lookup writes every person tag as its name. Text right after a tag is not the start of a
   hashtag (`Jane#Choreo` stays text). A member tag carries the LinkedIn name from connect (`connection_member_connection.member_name`, V037), which
   is what LinkedIn matches, else the directory name. Everything around the tags stays escaped, so a typed
   `@[x](urn:li:person:y)` is shown as text and can't forge a mention.

## Consequences

- No mention without consent: the default is off, and the check runs at both submit and publish.
- Queued text holds a tagged colleague's employee id and name until it is published. An own post's text is also
  cleared when it fails (ADR-051); a campaign repost's thoughts are kept after a failure, as before tagging, so they
  keep the tagged colleague's id and name until the author is erased. Erasing the colleague deletes their consent,
  so a queued tag of them is then written as plain text.
- Erasure deletes the consent row; `member_name` goes with the connection row erasure already deletes.
- Not supported: tagging people who never linked LinkedIn in Amplify, people outside WSO2, other companies' pages.

## Amendment 2026-12-14: the tag limit is a setting (S023)

- The most tags in one post or one repost's thoughts is `mention.max_per_post` (S023, default 5, 1 to 20), a PO
  setting on Amplify Admin, instead of the fixed 5. amplify-api checks it on submit (`TOO_MANY_MENTIONS` names the
  limit) and returns it in `GET /me/own-posts` `rules.maxMentions`, which the composer and the share dialog count
  against. A stored value outside 1 to 20 is clamped.
- The stored text: `sharing:STORED_TEXT_MAX_LENGTH` (5000, V037) leaves 2000 characters beyond the 3000 visible
  ones. A tag adds its token around the name: about 56 characters with a uuid employee id (Asgardeo's `sub`), so 20
  tags fit; the token format allows ids up to 255 characters (about 275), which fit only 7. So the length is enforced,
  not assumed: amplify-api refuses a text whose tokens take it past 5000 with `TOO_MANY_MENTIONS` ("These tags don't
  fit with this much text"), before any lookup, and `sharing` checks it again. Nothing reaches the database
  constraint, and no migration is needed. Widening it is the option if longer ids ever appear.
- LinkedIn shows posts that tag many people to fewer people; the default stays 5.
