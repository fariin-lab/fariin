// 2026-12-02 News Stages 3 (For you) and 4 (light follows). Everything new is server-written:
// the For you state (users/{uid}/news/foryou: votes, hidden channels, served keys), the pool
// (newsPool/all + newsPool/lease), the topic list (config/newsCategories), a channel's topic tag
// (conversations/{cid}.newsCategory) and the light follow flag (`news` on followers/{uid} and on
// users/{uid}/channels/{cid}). This suite proves no phone can write any of it, that a light
// follower reads a channel exactly like a normal follower, and that "open the full post" from For
// you still works for a stranger on a public channel (public preview, 1 read).
//
//   node news-s34-1202.test.js                 # against ../firestore.rules
//   node news-s34-1202.test.js old.rules       # control: only the newsCategory cases flip to ALLOW
//
// config/features is mocked in three states (listed, not listed, missing) so the foryou cases
// still hold once the Stage 2 read mark block (users/{uid}/news/{doc}) is merged in.
const fs = require('fs'); const { token } = require('./auth');
const SRC = fs.readFileSync(process.argv[2] || '../firestore.rules', 'utf8');
const D = '/databases/(default)/documents';
const OWNER = 'uidOWNER', F = 'uidFOLLOW', X = 'uidSTRANGER', CID = 'chanCID1';
const T = new Date().toISOString();
const chan = { type: 'group', channel: true, users: [OWNER], admins: [OWNER], createdBy: OWNER, onlyAdminsSend: true, hideMembers: true, e2ee: false, title: 'News', names: {}, photos: {} };
const pub = { ...chan, isPublic: true };
const pubE2ee = { ...pub, e2ee: true };
const pubBanned = { ...pub, bannedUids: [X] };
const tagged = { ...pub, newsCategory: 3 };
const msg = { authorId: OWNER, text: 'hi', createdAt: T };
// As ChatService.createGroup writes a self-only group (Skip on New Group).
const newGroup = { type: 'group', title: 'Plans', users: [OWNER], admins: [OWNER], createdBy: OWNER, createdAt: T, names: { [OWNER]: OWNER }, photos: {}, unreadCount: { [OWNER]: 0 }, typing: { [OWNER]: false }, updatedAt: T };
const lightEntry = { at: T, read: 4, muted: true, news: true };
const normalEntry = { at: T, read: 4, muted: false };

// feat: 'listed' | 'unlisted' | 'missing'
function mocks(conv, followerExists, feat) {
  const features = feat === 'listed' ? { newsFeedUsers: [OWNER, F, X] } : feat === 'unlisted' ? { newsFeedUsers: ['someoneElse'] } : null;
  return [
    ...[OWNER, F, X].flatMap(u => [
      { function: 'exists', args: [{ exactValue: `${D}/users/${u}` }], result: { value: true } },
      { function: 'get', args: [{ exactValue: `${D}/users/${u}` }], result: { value: { data: { name: u } } } },
      { function: 'exists', args: [{ exactValue: `${D}/admins/${u}` }], result: { value: false } },
      { function: 'exists', args: [{ exactValue: `${D}/adminSuspensions/${u}` }], result: { value: false } },
      { function: 'exists', args: [{ exactValue: `${D}/conversations/${CID}/followers/${u}` }], result: { value: followerExists && u === F } },
    ]),
    { function: 'exists', args: [{ exactValue: `${D}/config/features` }], result: { value: features !== null } },
    { function: 'get', args: [{ exactValue: `${D}/config/features` }], result: features ? { value: { data: features } } : { undefined: {} } },
    { function: 'exists', args: [{ exactValue: `${D}/conversations/${CID}` }], result: { value: true } },
    { function: 'get', args: [{ exactValue: `${D}/conversations/${CID}/messages/m1` }], result: { value: { data: msg } } },
    { function: 'get', args: [{ exactValue: `${D}/conversations/${CID}` }], result: { value: { data: conv } } },
  ];
}

// [name, expectation, uid, method, path, resource, newData, conv, followerExists, features]
const S = { served: ['abc'], hidden: [CID], liked: [], disliked: [], v: 2 };
const cases = [
  // ---- Stage 3: For you state is the server's alone (any features state) ----
  ...['listed', 'unlisted', 'missing'].flatMap(ft => [
    [`[${ft}] I read my own For you state`, 'DENY', F, 'get', `users/${F}/news/foryou`, S, null, pub, false, ft],
    [`[${ft}] I list my news docs`, 'DENY', F, 'list', `users/${F}/news`, null, null, pub, false, ft],
    [`[${ft}] I write my own For you state (fake votes)`, 'DENY', F, 'create', `users/${F}/news/foryou`, null, { ...S, liked: ['k1', 'k2'] }, pub, false, ft],
    [`[${ft}] I unhide a channel by hand`, 'DENY', F, 'update', `users/${F}/news/foryou`, S, { ...S, hidden: [] }, pub, false, ft],
    [`[${ft}] I clear my served ring`, 'DENY', F, 'update', `users/${F}/news/foryou`, S, { ...S, served: [] }, pub, false, ft],
    [`[${ft}] I delete my For you state`, 'DENY', F, 'delete', `users/${F}/news/foryou`, S, null, pub, false, ft],
  ]),
  ['someone reads my For you state', 'DENY', X, 'get', `users/${F}/news/foryou`, S, null, pub, false, 'listed'],
  ['I read the pool', 'DENY', F, 'get', 'newsPool/all', { v: 2, rows: [] }, null, pub, false, 'listed'],
  ['I list the pool collection', 'DENY', F, 'list', 'newsPool', null, null, pub, false, 'listed'],
  ['I write a row into the pool', 'DENY', F, 'update', 'newsPool/all', { v: 2, rows: [] }, { v: 2, rows: [{ c: CID, m: 'm1' }] }, pub, false, 'listed'],
  ['I take the build lease', 'DENY', F, 'create', 'newsPool/lease', null, { until: 9e12, by: 'x' }, pub, false, 'listed'],
  ['I read the topic list directly', 'DENY', F, 'get', 'config/newsCategories', { v: 1, list: [] }, null, pub, false, 'listed'],
  ['I write the topic list', 'DENY', OWNER, 'update', 'config/newsCategories', { v: 1, list: [] }, { v: 2, list: [] }, pub, false, 'listed'],
  ['I put myself on the News list', 'DENY', F, 'update', 'config/features', { newsFeedUsers: [OWNER] }, { newsFeedUsers: [OWNER, F] }, pub, false, 'listed'],
  // A channel admin cannot tag their own channel (the For you interests boost).
  ['admin renames the channel (control)', 'ALLOW', OWNER, 'update', `conversations/${CID}`, pub, { ...pub, title: 'News 2' }, pub, false, 'listed'],
  ['admin tags own channel with a topic', 'DENY', OWNER, 'update', `conversations/${CID}`, pub, { ...pub, newsCategory: 3 }, pub, false, 'listed'],
  ['admin changes the server topic tag', 'DENY', OWNER, 'update', `conversations/${CID}`, tagged, { ...tagged, newsCategory: 7 }, tagged, false, 'listed'],
  ['admin removes the server topic tag', 'DENY', OWNER, 'update', `conversations/${CID}`, tagged, pub, tagged, false, 'listed'],
  ['admin renames a tagged channel (tag kept)', 'ALLOW', OWNER, 'update', `conversations/${CID}`, tagged, { ...tagged, title: 'News 3' }, tagged, false, 'listed'],
  ['stranger tags a channel', 'DENY', X, 'update', `conversations/${CID}`, pub, { ...pub, newsCategory: 3 }, pub, false, 'listed'],
  // review 2026-12-02: the create rule refuses the tag too (makeChannel later keeps the field).
  ['I create a group (control)', 'ALLOW', OWNER, 'create', 'conversations/grpNew1', null, newGroup, pub, false, 'listed', true],
  ['I create a group already tagged with a topic', 'DENY', OWNER, 'create', 'conversations/grpNew1', null, { ...newGroup, newsCategory: 3 }, pub, false, 'listed', true],
  // Open the full post from For you (fullPost(for:)): public preview.
  ['stranger opens a public channel post', 'ALLOW', X, 'get', `conversations/${CID}/messages/m1`, msg, null, pub, false, 'listed'],
  ['stranger opens a private channel post', 'DENY', X, 'get', `conversations/${CID}/messages/m1`, msg, null, chan, false, 'listed'],
  ['stranger opens an e2ee public channel post', 'DENY', X, 'get', `conversations/${CID}/messages/m1`, msg, null, pubE2ee, false, 'listed'],
  ['banned stranger opens a public channel post', 'DENY', X, 'get', `conversations/${CID}/messages/m1`, msg, null, pubBanned, false, 'listed'],
  ['stranger reacts to a For you post', 'DENY', X, 'update', `conversations/${CID}/messages/m1`, msg, { ...msg, reactions: { [X]: '👍' } }, pub, false, 'listed'],
  ['stranger bumps views on a For you post', 'DENY', X, 'update', `conversations/${CID}/messages/m1`, msg, { ...msg, views: 999 }, pub, false, 'listed'],

  // ---- Stage 4: light follows ----
  ['light follower reads the channel doc', 'ALLOW', F, 'get', `conversations/${CID}`, pub, null, pub, true, 'listed'],
  ['light follower reads a post (Added)', 'ALLOW', F, 'get', `conversations/${CID}/messages/m1`, msg, null, pub, true, 'listed'],
  ['light follower posts', 'DENY', F, 'create', `conversations/${CID}/messages/m2`, null, { ...msg, authorId: F }, pub, true, 'listed'],
  ['I read my light follow entry', 'ALLOW', F, 'get', `users/${F}/channels/${CID}`, lightEntry, null, pub, true, 'listed'],
  ['I mark read on my light follow entry', 'ALLOW', F, 'update', `users/${F}/channels/${CID}`, lightEntry, { ...lightEntry, read: 9 }, pub, true, 'listed'],
  ['I unmute my light follow entry (push still skips it)', 'ALLOW', F, 'update', `users/${F}/channels/${CID}`, lightEntry, { ...lightEntry, muted: false }, pub, true, 'listed'],
  ['I flip light -> normal by hand', 'DENY', F, 'update', `users/${F}/channels/${CID}`, lightEntry, { ...lightEntry, news: false }, pub, true, 'listed'],
  ['I drop the news flag by hand', 'DENY', F, 'update', `users/${F}/channels/${CID}`, lightEntry, { at: T, read: 4, muted: true }, pub, true, 'listed'],
  ['I demote normal -> light by hand', 'DENY', F, 'update', `users/${F}/channels/${CID}`, normalEntry, { ...normalEntry, news: true }, pub, true, 'listed'],
  ['I create a light follow entry by hand', 'DENY', F, 'create', `users/${F}/channels/${CID}`, null, lightEntry, pub, false, 'listed'],
  ['I delete my light follow entry by hand', 'DENY', F, 'delete', `users/${F}/channels/${CID}`, lightEntry, null, pub, true, 'listed'],
  ['someone marks my light follow entry', 'DENY', X, 'update', `users/${F}/channels/${CID}`, lightEntry, { ...lightEntry, read: 9 }, pub, true, 'listed'],
  ['I create my follower doc with news', 'DENY', X, 'create', `conversations/${CID}/followers/${X}`, null, { at: T, news: true }, pub, false, 'listed'],
  ['I flip my follower doc news flag', 'DENY', F, 'update', `conversations/${CID}/followers/${F}`, { at: T, news: true }, { at: T, news: false }, pub, true, 'listed'],
  ['I delete my follower doc', 'DENY', F, 'delete', `conversations/${CID}/followers/${F}`, { at: T, news: true }, null, pub, true, 'listed'],
  ['admin bumps followerCount for light follows', 'DENY', OWNER, 'update', `conversations/${CID}`, pub, { ...pub, followerCount: 999 }, pub, false, 'listed'],
];

(async () => {
  const t = await token();
  let bad = 0;
  for (const [name, exp, uid, method, path, res, after, conv, fol, feat, anyFalse] of cases) {
    const request = { auth: { uid, token: { firebase: { sign_in_provider: 'password' } } }, path: `${D}/${path}`, method, time: T };
    if (after) request.resource = { data: after };
    const fm = mocks(conv, fol, feat);
    // Create cases: every other lookup (blocks, staff) answers as production does for a plain user.
    if (anyFalse) fm.push({ function: 'exists', args: [{ anyValue: {} }], result: { value: false } });
    const testCase = { expectation: 'ALLOW', request, functionMocks: fm };
    if (res) testCase.resource = { data: res };
    const r = await fetch('https://firebaserules.googleapis.com/v1/projects/kulan-2ef85:test', { method: 'POST', headers: { Authorization: `Bearer ${t}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ source: { files: [{ name: 'firestore.rules', content: SRC }] }, testSuite: { testCases: [testCase] } }) });
    const j = await r.json(); const tr = j.testResults && j.testResults[0];
    const got = (tr && tr.state === 'SUCCESS') ? 'ALLOW' : 'DENY';
    if (got !== exp) bad++;
    console.log(got === exp ? 'ok  ' : 'BAD ', got.padEnd(5), name, j.error ? JSON.stringify(j.error).slice(0, 300) : '',
      got !== exp && tr && tr.debugMessages ? tr.debugMessages.join(' | ').slice(0, 300) : '');
  }
  console.log(bad ? `${bad} WRONG` : 'all as expected');
  process.exitCode = bad ? 1 : 0;
})();
