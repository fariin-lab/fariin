# Rules changes held back (2026-11-21 rules sync, audit F-13)

The root `firestore.rules` and `storage.rules` were rebuilt from the live rulesets saved here
(`firestore.live-2420025a.rules`, `storage.live-d93524bc.rules`), plus the repo-only changes that both
shipped apps already obey. The changes below were in the old repo files but are NOT in the new root
files, because they would refuse writes the apps make today. Each one needs rework or an app
release first. The original text is in git: `git show 3ad0e7b66:firestore.rules` / `:storage.rules`
(commit 477aab9f9 wrote them).

## Firestore

### M6: story and public-mirror media links must point at the story's own folder
- What it was: `storyMediaUrlOk(id, u)`, required on `stories/{id}` create and update and on
  `users/{uid}/publicStories/{id}` writes. Allowed only `stories%2F<id>%2F(photo.jpg|video.mp4|thumb.jpg)`.
- Why held: Edit Story (live since 2026-11-20) puts new media under `stories/<id>/e<rev>-<tail>/`.
  iOS `StoriesService` edit (`fields["mediaUrl"] = mediaUrl`, the mirror update) writes that link, and
  M6 would refuse both the story update and the mirror write, so every story edit with a new picture
  would fail.
- To bring it back: allow the `e[0-9a-z-]+%2F` folder in the pattern, then re-run story-freeze and
  audit-1110 (their M6 rows).

### L9 + B5-09: a new message may not arrive carrying server or after-the-fact fields
- What it was: 13 more keys on the message create `hasAny` refusal list: chg, postSeq, reactionCounts,
  pollCounts, pollVoters, pollTallyAt, replyFaces, held, reactions, deleted, deletedBy, deletedAt, pollClosed.
- Why held: no app writes any of them on create, but the longer list pushed two real sends past the
  rules engine's 1,000-expression cap on top of today's live rules: a message-request send
  (message-requests "the tenth knock of the day") and a muted member's leave notice
  (group-fixround-1019 "leave notice, muted member"). Both pass on live and with this list removed.
- To bring it back: first make room in the message create path (for example fewer `get()`-backed
  checks on the common path), then re-run message-requests, group-fixround-1019, admin-delete-1018,
  member-send-1019 and stickers-1017. Note stickers-1017 "media-restricted member still sends a
  sticker" already fails at the 1,000 cap on LIVE today.

## Storage

### M5 chat cap of 64 MB (not a hold, live is newer)
- The old repo file capped `chat/` at 64 MB. Live has 102 MB since the owner raised chat video to
  100 MB on 2026-11-13, so the root keeps 102 MB. The rest of M5 for `chat/` IS in the root (real
  account, `.enc` name, `application/octet-stream`): every `chat/` upload in both apps today uses
  that name shape and type, plain group files included (they keep the `.enc` name).

### L10: Official Story media only by an admin with `send`, and only before the story is saved
- What it was: `officialPoster()` (two reads of `admins/{uid}`) plus
  `!firestore.exists(officialStories/{id})` on `officialStories/{id}/{file}` create/update.
- Why held: up to three cross-service Firestore lookups in one Storage request, against Storage's
  cap of two. The rules test API does not enforce that cap (see the 2026-10-23 group story outage),
  so a passing test proves nothing, and a refused lookup would stop the owner posting Official Stories
  from the panel and the app. Behaviour for the apps would otherwise be fine (both upload before the
  first save, with a fresh id).
- To bring it back: one `firestore.get` of the admin row (role or perms from the same result) plus the
  `exists`, then try one real upload right after deploying.

## Not held, noted
- The live-only `isSeededTestAccount()` exception was removed (L1 kept): the six seeded anonymous
  test accounts can no longer use Firestore at all. No shipped app signs in anonymously.
- `fx` is now allowed on the tombstone `hasOnly` list (F-16) but is NOT on the must-be-gone `hasAny`
  list, the same as `origin`: iOS does not strip `fx` yet, so requiring it gone would refuse iOS deletes.
