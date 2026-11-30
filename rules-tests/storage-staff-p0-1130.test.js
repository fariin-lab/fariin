// Staff access phase 0 (2026-11-30), storage.rules officialStories/{id}/{file}: a suspended admin
// (adminSuspensions/{uid} exists) is refused, and a file once uploaded is never replaced (create-only,
// except a retry of the same bytes). Run before and after, like storage-audit-1110.test.js:
//
//   node fetch-live.js is Firestore only; fetch the live Storage ruleset the same way, then
//   node storage-staff-p0-1130.test.js <live storage rules> <candidate storage rules>
//
// The rules test API does NOT enforce Storage's two cross-service lookup cap. The candidate uses
// exactly two (admins/{uid} and adminSuspensions/{uid}); after deploying, the owner uploads one real
// Official Story to prove it.
//
// Nothing is deployed and nothing is written; this only asks Google's rules engine what it would do.
const fs = require('fs');
const { token } = require('./auth');

const BEFORE = process.argv[2], AFTER = process.argv[3] || '../storage.rules';
if (!BEFORE) { console.error('usage: node storage-staff-p0-1130.test.js <before.rules> [after.rules]'); process.exit(2); }

const O = '/b/kulan-2ef85.appspot.com/o';
const D = '/databases/(default)/documents';
const OWNER = 'ownerUID01', ADMIN = 'adminUID01', SUSP = 'suspUID001', USER = 'plainUser01';
const mocks = [
  ...[OWNER, ADMIN, SUSP].map((u) => ({ function: 'firestore.exists', args: [{ exactValue: `${D}/admins/${u}` }], result: { value: true } })),
  { function: 'firestore.exists', args: [{ exactValue: `${D}/adminSuspensions/${SUSP}` }], result: { value: true } },
  { function: 'firestore.exists', args: [{ anyValue: {} }], result: { value: false } },
];
const jpg = (size = 500000, md5 = 'a') => ({ size, contentType: 'image/jpeg', md5Hash: md5 });
const mp4 = (size = 9000000, md5 = 'b') => ({ size, contentType: 'video/mp4', md5Hash: md5 });
const P = (f) => `${O}/officialStories/abc123/${f}`;

// [name, before, after, uid, path, method, newObject, existingObject]
const cases = [
  ['OK   owner uploads media.jpg', 'ALLOW', 'ALLOW', OWNER, P('media.jpg'), 'create', jpg(), null],
  ['OK   owner uploads media.mp4', 'ALLOW', 'ALLOW', OWNER, P('media.mp4'), 'create', mp4(), null],
  ['OK   owner uploads thumb.jpg', 'ALLOW', 'ALLOW', OWNER, P('thumb.jpg'), 'create', jpg(), null],
  ['OK   admin uploads media.jpg', 'ALLOW', 'ALLOW', ADMIN, P('media.jpg'), 'create', jpg(), null],
  ['OK   owner reads media.mp4', 'ALLOW', 'ALLOW', OWNER, P('media.mp4'), 'get', null, mp4()],
  ['OK   owner re-sends the same bytes (panel retry)', 'ALLOW', 'ALLOW', OWNER, P('media.mp4'), 'update', mp4(), mp4()],
  ['FIX  suspended admin uploads media.jpg', 'ALLOW', 'DENY', SUSP, P('media.jpg'), 'create', jpg(), null],
  ['FIX  suspended admin reads media.mp4', 'ALLOW', 'DENY', SUSP, P('media.mp4'), 'get', null, mp4()],
  ['FIX  suspended admin re-sends same bytes', 'ALLOW', 'DENY', SUSP, P('media.mp4'), 'update', mp4(), mp4()],
  ['FIX  admin replaces media.jpg', 'ALLOW', 'DENY', ADMIN, P('media.jpg'), 'update', jpg(600000, 'z'), jpg()],
  ['FIX  owner replaces media.mp4', 'ALLOW', 'DENY', OWNER, P('media.mp4'), 'update', mp4(9000000, 'z'), mp4()],
  ['FIX  admin replaces with same size, other bytes', 'ALLOW', 'DENY', ADMIN, P('thumb.jpg'), 'update', jpg(500000, 'z'), jpg()],
  ['OK   plain user uploads media.jpg', 'DENY', 'DENY', USER, P('media.jpg'), 'create', jpg(), null],
  ['OK   plain user reads media.jpg', 'DENY', 'DENY', USER, P('media.jpg'), 'get', null, jpg()],
  ['OK   signed out reads media.jpg', 'DENY', 'DENY', null, P('media.jpg'), 'get', null, jpg()],
  ['OK   owner uploads another name', 'DENY', 'DENY', OWNER, P('evil.html'), 'create', { size: 10, contentType: 'text/html', md5Hash: 'c' }, null],
  ['OK   owner uploads png as media.jpg', 'DENY', 'DENY', OWNER, P('media.jpg'), 'create', { size: 10, contentType: 'image/png', md5Hash: 'c' }, null],
  ['OK   owner uploads 51 MB video', 'DENY', 'DENY', OWNER, P('media.mp4'), 'create', mp4(51 * 1024 * 1024), null],
  ['OK   owner uploads into a sub-folder', 'DENY', 'DENY', OWNER, `${O}/officialStories/abc123/x/media.jpg`, 'create', jpg(), null],
  ['OK   owner deletes media.jpg', 'DENY', 'DENY', OWNER, P('media.jpg'), 'delete', null, jpg()],
  // isAdminUser() itself is unchanged: announcements behave as before.
  ['OK   admin uploads an announcement picture', 'ALLOW', 'ALLOW', ADMIN, `${O}/announcements/a1/image.jpg`, 'create', jpg(), null],
];

async function ask(t, content, testCase) {
  const r = await fetch('https://firebaserules.googleapis.com/v1/projects/kulan-2ef85:test', {
    method: 'POST',
    headers: { Authorization: `Bearer ${t}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ source: { files: [{ name: 'storage.rules', content }] }, testSuite: { testCases: [testCase] } }),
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
      const request = { path, method, time: new Date().toISOString(),
        auth: uid ? { uid, token: { firebase: { sign_in_provider: 'password' } } } : undefined };
      if (after) request.resource = after;
      const st = await ask(t, src[label], { expectation: want, request, resource: before || null, functionMocks: mocks });
      const ok = st === 'SUCCESS'; ok ? pass++ : fail++;
      console.log(`${ok ? 'PASS' : 'FAIL'}  ${label.padEnd(6)} want ${want.padEnd(5)}  ${name}${ok ? '' : '  ' + st}`);
    }
  }
  console.log(`\n${pass} passed, ${fail} failed`);
  if (fail) process.exitCode = 1;
})();
