# Fariin channel articles: wire contract v1

Copied from SPEC.md sections 1.1-1.10 (2026-12-01). The same text belongs in Kulan-iOS/docs/articles/CONTRACT.md.
Fixtures: functions-groups/functions/test/fixtures/articles/*.json (written by scripts/articleFixtures.js).
Section 11 pins down the points the spec left open; the validator (lib/articles.js) follows it.

## 1.1 Units

- **Positions** (span start/len) count UTF-16 code units: JS `string.length`, Swift `utf16`, Kotlin `String` index.
- **Limits** count Unicode scalars: JS `[...s].length`, Swift `unicodeScalars.count`, Kotlin `codePointCount`.
- All text is NFC. The APP normalises the WHOLE text of a block (never per attribute run, which can leave a
  combining mark split from its base, as in Arabic script) and remaps span offsets through an index map: one
  function, `ArticleNFC`, tested on an Arabic fixture with a span edge before a combining mark (R23).
  The server REFUSES non-NFC (`s.normalize('NFC') !== s`) with `ART_BAD_TEXT {blockId}` and never rewrites
  text, because rewriting would shift span offsets. On that reason the app re-normalises that block once and
  retries.

## 1.2 Body document

Stored at `conversations/{cid}/articles/{aid}` (live) and `conversations/{cid}/articleDrafts/{aid}`
(draft or working copy). All fields written by the server.

| Field | Type | Rule |
|---|---|---|
| `v` | int | body major version. Only `1` is accepted on write |
| `rev` | int | live revision, 1 at publish, +1 per Update. (Draft docs: absent) |
| `title` | string | 1-120 scalars to publish (0-120 in a draft), one line, trimmed |
| `sum` | string | 0-280 scalars, one line. Empty at publish = server builds it (3.3 step 14) |
| `sumAuto` | bool | true when the server built `sum`; the reader shows the dek only when false |
| `cover` | Cover or null | see 1.5 |
| `blocks` | Block[] | 0-1,000 in a draft; 1-1,000 at publish |
| `dir` | `"ltr"` or `"rtl"` | server, from the title's first strong character (fallback: first text block) |
| `stats` | `{chars, words, imgs, mins}` | server computed, never taken from the app |
| `files` | string[] | server: every file name the live body references (cover + pictures). Used by `mediaSign get` |
| `by` | uid | first publisher (draft: creator) |
| `eb` | uid | last editor; absent until edited |
| `publishedAt`, `editedAt` | timestamp, timestamp or null | server time |

Draft-only fields: `mode: "new" | "edit"`, `baseRev` (edit only), `drev` (int, +1 per save), `localId`
(string <= 40, the app's local draft uuid), `savedAt`, `savedBy`, `dev` (string <= 40, device label for
the conflict message, e.g. "iPhone"), `createdAt`, `lastSaveId` (the `saveId` of the last accepted save,
R11), `takenFrom` + `takenAt` (set by a takeover: the uid that lost the copy, R18).
Live-only field: `lastOpId` (the `opId` of the publish or update that wrote this revision, R13).

## 1.3 Block

Every block: `t` (type) and `id` (`^[A-Za-z0-9]{6,12}$`, unique in the article, made by the app, kept
forever across edits; a paste gets fresh ids). Keys are an ALLOWLIST per type; any other key is refused
on write and ignored on read.

| `t` | Meaning (app name) | Keys | `x` max (scalars) | `\n` in `x` | Spans |
|---|---|---|---|---|---|
| `p` | paragraph ("Text") | `t, id, x, s?` | 5,000 | yes, max 50 | yes |
| `h1` | section heading ("Heading") | `t, id, x` | 200 | no | no |
| `h2` | subheading ("Subheading") | `t, id, x` | 200 | no | no |
| `quote` | block quote ("Quote") | `t, id, x, s?, by?` (`by` <= 120, one line) | 2,000 | yes, max 50 | yes |
| `pull` | pull quote ("Pull quote") | `t, id, x` | 280 | no | no |
| `ul` | bullet item, one item per block | `t, id, x, s?, lvl?` | 2,000 | no | yes |
| `ol` | numbered item, one item per block | `t, id, x, s?, lvl?, n?` | 2,000 | no | yes |
| `code` | preformatted text | `t, id, x` (`\t` allowed here only) | 5,000 | yes, unlimited | no |
| `img` | picture | `t, id, k, w, h, bh?, cap?, cr?, alt?, wide?` | `cap` 300, `cr` 120, `alt` 300 (one line each) | no | no |
| `hr` | section break ("Divider") | `t, id` | - | - | - |

- `x` may be empty in a draft. At publish and update the SERVER drops text blocks whose `x` is empty after
  trim (whole blocks only, so no span moves) before validating; writers are never blocked by a stray empty
  paragraph (R21).
- `lvl`: int 0, 1 or 2; absent = 0.
- `n`: int 1-9,999, only meaningful on the FIRST `ol` of a run (lets numbering continue after a picture).
  On any other `ol` the server drops it before validating (structure canonicalisation, 1.4, R22).
- Numbering is computed by readers: consecutive `ol` blocks at the same `lvl` form one run; any non-list
  block ends all runs; a deeper `ul`/`ol` inside does not break the outer run. Markers: lvl 0 `1.`,
  lvl 1 `a.`, lvl 2 `i.` (lower roman).
- `img.k`: exactly `r2:chat/{cid}/{aid}-a{N}.enc` for THIS cid and aid, N 1-399, and the name must be one
  the server issued for this aid (1.7). No `https://` pictures in the body, ever.
- `img.w`, `img.h`: int 1-10,000 (pixel size of the uploaded file). `bh`: blurhash `^[0-9A-Za-z#$%*+,\-.:;=?@\[\]^_{|}~]{6,40}$`.
- `img.wide`: bool, true = full bleed in the reader.
- The same `k` may appear at most once in a body.
- Title is NOT a block (top-level `title`), so card, push, report and old-app text never walk blocks.

## 1.4 Spans

`s` = array of `[start, len, kind]` or `[start, len, "l", url]`, at most 200 per block and 5,000 per article.

| kind | Meaning |
|---|---|
| `b` | bold (drawn semibold) |
| `i` | italic |
| `u` | underline |
| `st` | strikethrough |
| `c` | inline code |
| `l` | link; 4th element is the URL (rules in 3.4) |

- `start >= 0`, `len >= 1`, `start + len <= x.utf16.length`, ints only.
- A span may not start or end inside a surrogate pair.
- Canonical order: sorted by `start` ascending, then by kind in the order `b, i, u, st, c, l`.
- Same-kind spans may not overlap. Same-kind spans of kinds `b i u st c` may not touch either. Two `l` spans
  may touch only if their URLs differ. `c` may not overlap `l`.
- The server canonicalises STRUCTURE before validating (R22): it sorts spans, merges touching or overlapping
  same-kind spans of kinds `b i u st c`, and drops `n` on a non-first `ol`. Text is never rewritten. Still
  refused: spans out of range, splitting a surrogate, overlapping `l` spans, `c` over `l`, a bad link. The
  stored doc is the canonical one; apps encode canonically anyway (fixtures give the canonical output).
- Readers ignore unknown kinds (text stays plain), as `fmt` readers do today.

## 1.5 Cover

`{k, w, h, bh, fx?, fy?, tint?, cap?, cr?, alt?}`
- `k`: the cover file reference exactly as a normal channel photo post would store it after upload through
  the current backend switch: `r2:chat/{cid}/{aid}-c{N}.enc`, OR the Firebase Storage download URL whose
  bucket is the project's default bucket and whose decoded object path is `chat/{cid}/{aid}-c{N}.enc`.
  N 1-99, server issued for this aid.
- `w`, `h` 1-10,000; `bh` blurhash as above; `fx`, `fy` numbers 0-1 (focus point, default 0.5/0.5);
  `tint` `^#[0-9A-F]{6}$` (average colour, made by the app, used for the placeholder); `cap` <= 300,
  `cr` <= 120, `alt` <= 300.

## 1.6 Text hygiene (server on every write; apps apply the same rules in the editor and paste)

- Valid UTF-16, no lone surrogates. NFC (1.1).
- Refused anywhere: C0 controls except `\n` (where 1.3 allows it) and `\t` (code only), U+007F, C1 controls U+0080-U+009F (U+0085 breaks a line in some text engines), U+202D,
  U+202E. U+2028/U+2029 refused on the wire (the editor uses U+2028 internally and maps it to `\n`).
- Format characters (`\p{Cf}`: LRM, RLM, isolates U+2066-2069, ZWJ, ZWNJ) are allowed in body text (Arabic
  and mixed-direction lines need them) but at most 10 in a row.
- Title and summary: one line; no bidi controls except one leading or trailing LRM/RLM; ZWJ (U+200D) only
  between two non-format characters (emoji sequences such as a profession emoji); VS15/VS16 allowed; no
  other zero-width characters (R36).
- Never fix text silently. Refuse with a reason and the block id; the app shows its own words. (Structure
  canonicalisation in 1.4 and empty-block dropping in 1.3 change no text.)

## 1.7 Limits (all in `config/limits`, apps read them through `ConfigClient` keys of the same name)

| Key | Value | Notes |
|---|---|---|
| `art_chars_max` | 50,000 | sum of scalars of every string value in the doc except `k`, `id`, `bh`, `tint`, URLs |
| `art_blocks_max` | 1,000 | |
| `art_imgs_max` | 30 | body pictures; the cover is extra |
| `art_bytes_max` | 524,288 | `Buffer.byteLength(JSON.stringify(doc))`, checked BEFORE the deep walk |
| `art_title_max` / `art_sum_max` | 120 / 280 | |
| `art_spans_max` | 5,000 | per article (200 per block is fixed in the contract) |
| `art_img_bytes_max` | 15,728,640 | each picture: capped at upload by `mediaSign put` (R31) and HEADed at publish/update |
| `art_files_max` | 400 | file names issued per article over its whole life (`a` 1-399 + `c` 1-99, checked separately) |
| `art_drafts_channel` / `art_drafts_account` | 20 / 50 | open drafts (new + edit) |
| `art_pub_hour` / `art_pub_day` | 10 / 30 | per channel |
| `art_pub_day_uid` | 50 | per account across channels |
| `art_edit_hour` | 30 | Updates per article |
| `art_save_min` | 60 | draft saves per uid per minute (app sends at most 1 per 3-15 s per draft, 4.3.7) |
| `art_list_min` | 60 | `articleList` per uid per minute |

The callable rejects a request whose JSON is over 1 MB before parsing it.

## 1.8 Read rules for apps (forward compatibility)

- Body `v` > supported: show the header from the card + "Update Fariin to read this article." + Update
  button. No body.
- Unknown `t`: one quiet row per RUN of consecutive unknown blocks: "Part of this article needs a newer
  Fariin." + "Update". Later blocks keep rendering.
- Known `t` with a bad required field (wrong type, missing `x`, bad `k`): the block is treated as unknown.
- Bad span (out of range, splits a surrogate, bad URL by the app's own `cleanURL`): that span is dropped.
- Caps on read: stop after 1,000 blocks, 50,000 scalars, 30 pictures, 200 spans per block, 512 KB raw
  JSON; then one row "Part of this article could not be shown."
- Card `article.v` > 1: still draw the card from the fields that are understood.
- JSON nesting deeper than body -> blocks -> block -> spans -> span (depth 5) is refused on write and
  ignored on read.

## 1.9 Read time and counts (server only; apps show `stats`)

- `words`: tokens split on whitespace that contain at least one `\p{L}` or `\p{N}`, over `x` of all text
  blocks (code included) plus captions.
- `mins = clamp(round(words / 200 + imgs / 6), 1, 250)`.
- `chars` as `art_chars_max` counts.

## 1.10 Example

```json
{"v":1,"title":"How the Shabelle floods are measured","sum":"Three stations, one river.","sumAuto":false,
 "cover":{"k":"r2:chat/C1/A1-c1.enc","w":2400,"h":1500,"bh":"LKO2?U%2Tw=w]~RBVZRi};RPxuwH","fx":0.5,"fy":0.4,"tint":"#5B6E7A"},
 "blocks":[
  {"t":"p","id":"k2Jd8sQa","x":"The river rose 2 m in a week.","s":[[4,5,"b"],[19,9,"l","https://example.org/data"]]},
  {"t":"h1","id":"Hq81mZpr","x":"The stations"},
  {"t":"ol","id":"aa11bb22","x":"Beledweyne"},{"t":"ol","id":"aa11bb23","x":"Jowhar","lvl":0},
  {"t":"img","id":"Pp0xx9Lm","k":"r2:chat/C1/A1-a3.enc","w":2048,"h":1365,"bh":"L6PZfSi_.AyE_3t7t7R**0o#DgR4","cap":"Jowhar gauge","cr":"Photo: Ayaan"},
  {"t":"quote","id":"Qq19Lm2a","x":"We measure twice a day.\nIn the rains, four times.","by":"Station keeper"},
  {"t":"hr","id":"Zz0Zz0Zz"},
  {"t":"code","id":"Cc77Cc77","x":"06:00  4.10 m\n18:00  4.35 m"}]}
```

## 11. Server readings of open points (binding for all three validators)

1. Counted characters (`art_chars_max`, `stats.chars`): the scalars of `title`, `sum`, every block `x`, `by`,
   `cap`, `cr`, `alt`, and the cover `cap`, `cr`, `alt`. Never `t`, `id`, `k`, `bh`, `tint`, span kinds,
   URLs or `dir`.
2. Title and summary: every `\p{Cf}` character is refused except (a) U+200E or U+200F as the very first or
   the very last character, (b) U+200D with a non-format, non-newline character on both sides,
   (c) emoji tag characters U+E0020-E007F directly after U+1F3F4 or another tag character (flags).
   At publish the title must have at least one character that is not white space or `\p{Cf}`, and must
   equal its own trim. Variation selectors (U+FE0E, U+FE0F) are not format characters and are allowed.
3. `by`, `cap`, `cr`, `alt` (block and cover): one line (no `\n`); otherwise the body rules (format
   characters allowed, at most 10 in a row).
4. Links: rule 1 (no white space) applies to every scheme, so a `tel:` link has no spaces.
   `fariin:` links are exactly `fariin://u/<name>` and `fariin://g/<code>` with `<name>`, `<code>`
   matching `[A-Za-z0-9_-]{1,64}`. http/https need `//` after the scheme; an IPv6 host is refused;
   the stored form keeps the raw text and only replaces a non-ASCII host with its punycode.
   `mailto:` has exactly one `@` in the whole link (so no `cc=` with another address).
5. `dir`: the first `\p{L}` of the title decides: Arabic, Hebrew, Syriac, Thaana, NKo, Samaritan, Mandaic,
   Adlam or Hanifi Rohingya script = `rtl`, any other letter = `ltr`. A title with no letter uses the
   first text block that has one; none at all = `ltr`.
6. Automatic summary (publish, `sum` empty): the first `p` whose `x` is not blank; `\n` becomes a space;
   trimmed; kept whole when it is 160 scalars or less; otherwise the first 160 scalars, cut back to the
   last white space unless the 161st scalar is white space (one word longer than 160 is cut hard),
   trailing white space and format characters removed, then `...` (three full stops) added.
   No `p` with text = empty `sum`; `sumAuto` is true either way. Drafts never build a summary.
7. Words (`stats.words`): over every text block `x` (code included), every picture `cap` and the cover
   `cap`. Pictures (`stats.imgs`): body `img` blocks only.
8. `n` canonicalisation: walking the blocks, a `ul` or `ol` at level L ends every run deeper than L; a `ul`
   at level L also ends the `ol` run at L; any other block ends all runs. An `ol` that finds no open run
   at its level opens one (and keeps its `n`); one that finds an open run loses `n`.
9. Spans after canonicalisation: same-kind `b i u st c` spans never touch or overlap (merged); a request
   that still has them after merging is impossible. `l` spans are never merged.
10. Cover `bh` is required; block `bh` is optional. A Storage cover URL must be
    `https://firebasestorage.googleapis.com/v0/b/kulan-2ef85.firebasestorage.app/o/<path>` with only the
    query keys `alt=media` (required) and `token`, no fragment, and `<path>` decoding to
    `chat/<cid>/<aid>-c<N>.enc`.
11. Card fixtures carry `ed` as milliseconds; the server writes a Firestore timestamp in `article.ed`.
12. Fixture files: `{name, about, ctx: {cid, aid, mode, issued}, doc, expect, out?}`; `out` is the stored
    canonical body (`v, title, sum, sumAuto, cover, blocks, dir, stats, files`). Card files:
    `{name, kind: "card", ctx: {cid, aid, rev, ed}, body, card}`.

## 12. Reason codes (SPEC 3.2) and links (SPEC 3.4)

Reasons from the validator: `ART_BAD_DOC`, `ART_BAD_BLOCK` (+`blockId`, `field`), `ART_BAD_SPAN` (+`blockId`),
`ART_BAD_LINK` (+`blockId`, `host`), `ART_BAD_TEXT` (+`blockId`), `ART_TOO_LONG` (+`over`), `ART_TOO_BIG`,
`ART_TOO_MANY_BLOCKS`, `ART_TOO_MANY_IMGS`, `ART_TITLE` (empty or too long), `ART_EMPTY` (no text block with
a letter or digit), `ART_BAD_FILE` (+`blockId`).
Flow reasons: `ART_STALE`, `ART_STALE_LIVE`, `ART_TAKEN_OVER`, `ART_GONE`, `ART_NOT_WRITER`, `ART_NOT_EDITOR`,
`ART_OFF`, `ART_DRAFT_CAP`, `ART_FILES_CAP`, `ART_IMG_MISSING`, `ART_NO_ACCESS`. (`ART_HELD` is gone, R28.)
Gate reasons: `ART_NOT_ADMIN`, `ART_CHANNEL_BLOCKED`, `ART_ACCOUNT`, `ART_RATE`.

### 3.4 Links (`cleanLink`; mirrors iOS `TextLink.cleanURL` Models.swift:3223 and Android `TextFormat.cleanUrl`)

1. 1-2,048 chars; no whitespace, controls, zero-width (U+200B-200D, U+2060, U+FEFF) or bidi characters.
2. The raw string must start with `^[a-z][a-z0-9+.-]*:` literally (lower case, no leading space, no
   percent tricks). Scheme in `https, http, mailto, tel, fariin`. Everything else refused (`javascript`,
   `data`, `file`, `blob`, `vbscript`, `about`, `intent`, `sms`, `kulan`, ...).
3. http/https: parsed host with a dot, no userinfo (`https://fariin.com@evil.com` refused), no backslash anywhere (parsers disagree on it, so the shown host could differ from the opened one), port none, 80
   or 443, host <= 253. The server converts the host to punycode (`url.domainToASCII`) and stores that form;
   the URL is not part of `x`, so no offset moves. Apps convert too and lower-case the scheme before
   sending (R37).
4. `fariin:` only paths the apps already route (channel, post, user, group link).
5. `mailto:` exactly one `@`. `tel:` only digits, `+`, space, dash, <= 32.
Refusal: `ART_BAD_LINK` with the block id and host so the editor can jump to it.
