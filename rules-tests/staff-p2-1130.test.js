// Staff access phase 2 (2026-11-30), "close side doors": an admins/{uid} row no longer opens any
// direct Firestore read or write. Staff work goes through adminApi (Cloudflare Access, session,
// audit). Closed: users list, raw reports, telemetry/opsIssues/opsAlerts, announcementLog,
// readShards reads, officialStories and their views, verifications and verificationAudit, client
// announcement writes (broadcast, chosen log, per-person copies), client writes to admins/{uid}
// (owner included), and the moderator clauses on stories and consumed. Kept: the admins self read
// (and the owner's team read), readShards/views/rewatch creates, reports create, and every normal
// user read and write on these paths. Run before and after, like storage-staff-p0-1130.test.js:
//
//   node fetch-live.js (or rulesnow/fetch-both.js) for the live ruleset, then
//   node staff-p2-1130.test.js <live firestore rules> <candidate firestore rules>
//
// The 'before' column is the live rules as of 2026-11-30 (ruleset aca6a62e). Group stories at any
// size for staff (groupPoster's isAdmin clause) is unchanged and is covered by group-story-*.test.js.
//
// Nothing is deployed and nothing is written; this only asks Google's rules engine what it would do.
const fs = require('fs');
const crypto = require('crypto');
const { token } = require('./auth');

const BEFORE = process.argv[2], AFTER = process.argv[3] || '../firestore.rules';
if (!BEFORE) { console.error('usage: node staff-p2-1130.test.js <before.rules> [after.rules]'); process.exit(2); }

const D = '/databases/(default)/documents';
const OWNER = 'ownerUID01', MOD = 'modUID0001', BARE = 'bareAdmin01', USER = 'plainUser01', OTHER = 'otherUser01';
const adminRows = {
  [OWNER]: { role: 'owner' },
  [MOD]: { role: 'admin', perms: ['moderate', 'verify', 'send', 'edit', 'remove', 'targetChosen'] },
  [BARE]: { role: 'admin', perms: [] },
  [OTHER]: { role: 'admin', perms: ['send'] },
};
const mocks = [
  ...Object.keys(adminRows).flatMap((u) => [
    { function: 'exists', args: [{ exactValue: `${D}/admins/${u}` }], result: { value: true } },
    { function: 'get', args: [{ exactValue: `${D}/admins/${u}` }], result: { value: { data: adminRows[u] } } },
  ]),
  { function: 'exists', args: [{ exactValue: `${D}/officialStories/s1` }], result: { value: true } },
  { function: 'exists', args: [{ exactValue: `${D}/officialStories/s1/views/${USER}` }], result: { value: true } },
  { function: 'exists', args: [{ anyValue: {} }], result: { value: false } },
];
const T = '2026-11-30T12:00:00.000Z';
const tok = (uid) => crypto.createHash('sha256').update('fariin-audience-v1:' + uid).digest('hex');
const ann = { title: 'Hello', body: 'Body', audience: { scope: 'all' }, kind: 'info', deleted: false };
const chosen = { ...ann, audience: { scope: 'chosen' }, recipients: [USER] };
const story = { authorUid: OTHER, recipientUids: [tok(USER)], mediaType: 'image' };
const report = { reporterUid: USER, reportedUid: OTHER, cid: 'c1', reason: 'spam', createdAt: T, handled: false };

// [name, before, after, uid, path, method, newData, existingData]
const cases = [
  // users
  ['FIX  bare admin lists users', 'ALLOW', 'DENY', BARE, `${D}/users/x`, 'list', null, { name: 'x' }],
  ['FIX  owner lists users', 'ALLOW', 'DENY', OWNER, `${D}/users/x`, 'list', null, { name: 'x' }],
  ['OK   user lists users', 'DENY', 'DENY', USER, `${D}/users/x`, 'list', null, { name: 'x' }],
  ['OK   user gets a profile', 'ALLOW', 'ALLOW', USER, `${D}/users/${OTHER}`, 'get', null, { name: 'x' }],
  // reports
  ['FIX  moderator reads a report', 'ALLOW', 'DENY', MOD, `${D}/reports/r1`, 'get', null, report],
  ['FIX  owner lists reports', 'ALLOW', 'DENY', OWNER, `${D}/reports/r1`, 'list', null, report],
  ['OK   reporter reads own report', 'DENY', 'DENY', USER, `${D}/reports/r1`, 'get', null, report],
  ['OK   user files a report', 'ALLOW', 'ALLOW', USER, `${D}/reports/r2`, 'create', { ...report, createdAt: T }, null],
  // admins
  ['OK   admin reads own row', 'ALLOW', 'ALLOW', BARE, `${D}/admins/${BARE}`, 'get', null, adminRows[BARE]],
  ['OK   owner reads a team row', 'ALLOW', 'ALLOW', OWNER, `${D}/admins/${BARE}`, 'get', null, adminRows[BARE]],
  ['OK   user reads an admin row', 'DENY', 'DENY', USER, `${D}/admins/${BARE}`, 'get', null, adminRows[BARE]],
  ['FIX  owner appoints an admin', 'ALLOW', 'DENY', OWNER, `${D}/admins/newAdmin01`, 'create', { role: 'admin', perms: ['send'] }, null],
  ['FIX  owner edits perms', 'ALLOW', 'DENY', OWNER, `${D}/admins/${BARE}`, 'update', { role: 'admin', perms: ['moderate'] }, adminRows[BARE]],
  ['FIX  owner removes an admin', 'ALLOW', 'DENY', OWNER, `${D}/admins/${BARE}`, 'delete', null, adminRows[BARE]],
  ['OK   admin grants self perms', 'DENY', 'DENY', BARE, `${D}/admins/${BARE}`, 'update', { role: 'admin', perms: ['moderate'] }, adminRows[BARE]],
  // telemetry / ops
  ...['telemetry', 'opsIssues', 'opsAlerts'].flatMap((c) => [
    [`FIX  bare admin reads ${c}`, 'ALLOW', 'DENY', BARE, `${D}/${c}/e1`, 'get', null, { a: 1 }],
    [`FIX  owner lists ${c}`, 'ALLOW', 'DENY', OWNER, `${D}/${c}/e1`, 'list', null, { a: 1 }],
    [`OK   user reads ${c}`, 'DENY', 'DENY', USER, `${D}/${c}/e1`, 'get', null, { a: 1 }],
  ]),
  // verification
  ['FIX  verifier reads a case file', 'ALLOW', 'DENY', MOD, `${D}/verifications/user:abc`, 'get', null, { status: 'verified' }],
  ['FIX  owner lists verificationAudit', 'ALLOW', 'DENY', OWNER, `${D}/verificationAudit/a1`, 'list', null, { by: OWNER }],
  ['OK   user reads a case file', 'DENY', 'DENY', USER, `${D}/verifications/user:${USER}`, 'get', null, { status: 'verified' }],
  // announcementLog
  ['FIX  bare admin reads announcementLog', 'ALLOW', 'DENY', BARE, `${D}/announcementLog/a1`, 'get', null, chosen],
  ['FIX  owner writes a chosen send', 'ALLOW', 'DENY', OWNER, `${D}/announcementLog/a2`, 'create', chosen, null],
  ['FIX  owner withdraws a chosen send', 'ALLOW', 'DENY', OWNER, `${D}/announcementLog/a1`, 'update', { ...chosen, deleted: true, deletedAt: T }, chosen],
  // per-person copies
  ['OK   person reads own copy', 'ALLOW', 'ALLOW', USER, `${D}/users/${USER}/announcements/a1`, 'get', null, chosen],
  ['FIX  owner writes a person copy', 'ALLOW', 'DENY', OWNER, `${D}/users/${USER}/announcements/a3`, 'create', chosen, null],
  ['FIX  remover writes a tombstone copy', 'ALLOW', 'DENY', MOD, `${D}/users/${USER}/announcements/a4`, 'create', { deleted: true }, null],
  ['OK   person writes own copy', 'DENY', 'DENY', USER, `${D}/users/${USER}/announcements/a1`, 'update', { ...chosen, title: 'x' }, chosen],
  // /announcements + readShards
  ['OK   user reads a broadcast', 'ALLOW', 'ALLOW', USER, `${D}/announcements/b1`, 'get', null, ann],
  ['OK   user lists broadcasts', 'ALLOW', 'ALLOW', USER, `${D}/announcements/b1`, 'list', null, ann],
  ['FIX  owner sends a broadcast', 'ALLOW', 'DENY', OWNER, `${D}/announcements/b2`, 'create', ann, null],
  ['FIX  editor edits a broadcast', 'ALLOW', 'DENY', MOD, `${D}/announcements/b1`, 'update', { ...ann, body: 'Fixed' }, ann],
  ['FIX  remover withdraws a broadcast', 'ALLOW', 'DENY', MOD, `${D}/announcements/b1`, 'update', { ...ann, deleted: true, deletedAt: T }, ann],
  ['OK   user sends a broadcast', 'DENY', 'DENY', USER, `${D}/announcements/b3`, 'create', ann, null],
  ['FIX  bare admin reads a read shard', 'ALLOW', 'DENY', BARE, `${D}/announcements/b1/readShards/7`, 'get', null, { count: 3 }],
  ['FIX  owner lists read shards', 'ALLOW', 'DENY', OWNER, `${D}/announcements/b1/readShards/7`, 'list', null, { count: 3 }],
  ['OK   user starts a read shard', 'ALLOW', 'ALLOW', USER, `${D}/announcements/b1/readShards/7`, 'create', { count: 1 }, null],
  ['OK   user bumps a read shard', 'ALLOW', 'ALLOW', USER, `${D}/announcements/b1/readShards/7`, 'update', { count: 4 }, { count: 3 }],
  ['OK   user bumps a shard by 5', 'DENY', 'DENY', USER, `${D}/announcements/b1/readShards/7`, 'update', { count: 8 }, { count: 3 }],
  // officialStories
  ['FIX  sender reads an official story', 'ALLOW', 'DENY', OTHER, `${D}/officialStories/s1`, 'get', null, { kind: 'image' }],
  ['FIX  owner lists official stories', 'ALLOW', 'DENY', OWNER, `${D}/officialStories/s1`, 'list', null, { kind: 'image' }],
  ['FIX  owner reads a view', 'ALLOW', 'DENY', OWNER, `${D}/officialStories/s1/views/${USER}`, 'get', null, { at: T, named: true }],
  ['OK   user reads an official story', 'DENY', 'DENY', USER, `${D}/officialStories/s1`, 'get', null, { kind: 'image' }],
  ['OK   user records a named view', 'ALLOW', 'ALLOW', USER, `${D}/officialStories/s1/views/${USER}`, 'create', { at: T, named: true }, null],
  ['OK   user records an unnamed view', 'ALLOW', 'ALLOW', USER, `${D}/officialStories/s1/views/${'a'.repeat(64)}`, 'create', { at: T, named: false }, null],
  ['OK   user records a rewatch', 'ALLOW', 'ALLOW', USER, `${D}/officialStories/s1/rewatch/rw1`, 'create', { uid: USER, at: T }, null],
  // stories: no moderator clause
  ['FIX  moderator gets a private story', 'ALLOW', 'DENY', MOD, `${D}/stories/st1`, 'get', null, story],
  ['FIX  moderator lists private stories', 'ALLOW', 'DENY', MOD, `${D}/stories/st1`, 'list', null, story],
  ['OK   recipient gets the story', 'ALLOW', 'ALLOW', USER, `${D}/stories/st1`, 'get', null, story],
  ['OK   author lists own story', 'ALLOW', 'ALLOW', OTHER, `${D}/stories/st1`, 'list', null, story],
  ['OK   bare admin (not recipient) gets it', 'DENY', 'DENY', BARE, `${D}/stories/st1`, 'get', null, story],
  ['FIX  moderator reads a consumed mark', 'ALLOW', 'DENY', MOD, `${D}/stories/st1/consumed/${USER}`, 'get', null, { at: T }],
  ['OK   viewer reads own consumed mark', 'ALLOW', 'ALLOW', USER, `${D}/stories/st1/consumed/${USER}`, 'get', null, { at: T }],
];

async function ask(t, content, testCase) {
  const r = await fetch('https://firebaserules.googleapis.com/v1/projects/kulan-2ef85:test', {
    method: 'POST',
    headers: { Authorization: `Bearer ${t}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ source: { files: [{ name: 'firestore.rules', content }] }, testSuite: { testCases: [testCase] } }),
  });
  const j = await r.json();
  if (j.error) return 'APIERROR ' + JSON.stringify(j.error).slice(0, 200);
  if (j.issues && j.issues.length) return 'COMPILE ' + JSON.stringify(j.issues).slice(0, 300);
  const res = j.testResults && j.testResults[0];
  return (res && res.state) || 'NORESULT';
}

(async () => {
  const t = await token();
  const src = { before: fs.readFileSync(BEFORE, 'utf8'), after: fs.readFileSync(AFTER, 'utf8') };
  let pass = 0, fail = 0;
  for (const [name, wantBefore, wantAfter, uid, path, method, after, before] of cases) {
    for (const [label, want] of [['before', wantBefore], ['after', wantAfter]]) {
      const request = { path, method, time: T,
        auth: uid ? { uid, token: { firebase: { sign_in_provider: 'phone' } } } : undefined };
      if (after) request.resource = { data: after };
      const st = await ask(t, src[label], { expectation: want, request,
        resource: before ? { data: before } : undefined, functionMocks: mocks });
      const ok = st === 'SUCCESS'; ok ? pass++ : fail++;
      console.log(`${ok ? 'PASS' : 'FAIL'}  ${label.padEnd(6)} want ${want.padEnd(5)}  ${name}${ok ? '' : '  ' + st}`);
    }
  }
  console.log(`\n${pass} passed, ${fail} failed`);
  if (fail) process.exitCode = 1;
})();
