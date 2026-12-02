// 2026-12-02 News, the "Added" read mark (newsfeed SPEC 4.4): users/{uid}/news/added = {pk, at,
// updatedAt, v}. Mine only, News switch on (config/features newsFeedUsers, not newsFeedOff),
// forward only, no future marks. Run it BEFORE and AFTER: every news row is DENY before (no rule
// matched the path), and the GUARD rows must hold on both sides.
//
//   node fetch-live.js live.rules
//   node news-1202.test.js live.rules news-1202-live-candidate.rules     # the deploy candidate
//   git show HEAD:firestore.rules > old.rules
//   node news-1202.test.js old.rules ../firestore.rules                  # the repo copy
//
// resource.data is PLAIN JSON (README, trap 1). Timestamps go in as ISO strings: that is the only
// form the engine reads as a timestamp.
const fs = require('fs');
const { token } = require('./auth');

const BEFORE = process.argv[2], AFTER = process.argv[3] || '../firestore.rules';
if (!BEFORE) { console.error('usage: node news-1202.test.js <before.rules> [after.rules]'); process.exit(2); }

const D = '/databases/(default)/documents';
const ME = 'uidOwner', OTHER = 'uidOther';
const REQ_TIME = new Date().toISOString();
const NOW = Date.parse(REQ_TIME);
const MARK = `${D}/users/${ME}/news/added`;

// A post a little in the past, and a newer one. `at` is the post's createdAt; pk carries its ms.
const pkOf = (ms, cid, mid) => String(ms).padStart(13, '0') + '!' + cid + '!' + mid;
const iso = (ms) => new Date(ms).toISOString();
const T1 = NOW - 3600e3, T2 = NOW - 600e3;
const mark = (ms, cid = 'chanA', mid = 'msg1', extra = {}) =>
  ({ pk: pkOf(ms, cid, mid), at: iso(ms), updatedAt: REQ_TIME, v: 1, ...extra });
const OLD = mark(T1);                      // what the server holds before an update
const NEW = mark(T2, 'chanB', 'msg9');     // a forward move

// config/features in its three states.
const featuresGet = (data) => ([
  { function: 'get', args: [{ exactValue: `${D}/config/features` }], result: { value: data === null ? null : { data } } },
  { function: 'exists', args: [{ exactValue: `${D}/config/features` }], result: { value: data !== null } },
]);
const ON = featuresGet({ newsFeedUsers: [ME] });
const UNLISTED = featuresGet({ newsFeedUsers: [OTHER] });
const OFF = featuresGet({ newsFeedUsers: [ME], newsFeedOff: true });
const MISSING = featuresGet(null);

// [name, before, after, caller, path, method, newData, oldData, mocks]
const w = (caller, method, data, old, mocks = ON, path = MARK) => [caller, path, method, data, old, mocks];
const cases = [
  // The phone's own path.
  ['OK      create my mark',                         'DENY', 'ALLOW', ...w(ME, 'create', OLD, null)],
  ['OK      move my mark forward',                   'DENY', 'ALLOW', ...w(ME, 'update', NEW, OLD)],
  ['OK      forward in the same ms, later cid',      'DENY', 'ALLOW', ...w(ME, 'update', mark(T1, 'chanB', 'msg1'), OLD)],
  ['OK      forward: a cid that is a prefix sorts first', 'DENY', 'ALLOW',
    ...w(ME, 'update', mark(T1, 'chanAB', 'msg1'), mark(T1, 'chanA', 'zzz'))],
  ['OK      a mark 60 s ahead (clock slack)',        'DENY', 'ALLOW', ...w(ME, 'create', mark(NOW + 60e3), null)],
  ['OK      read my mark',                           'DENY', 'ALLOW', ...w(ME, 'get', null, OLD)],
  ['OK      delete my mark (reset)',                 'DENY', 'ALLOW', ...w(ME, 'delete', null, OLD)],
  ['OK      delete my mark with News off',           'DENY', 'ALLOW', ...w(ME, 'delete', null, OLD, OFF)],
  // Order.
  ['DENY    same pk again (no equal-pk loop)',       'DENY', 'DENY', ...w(ME, 'update', { ...OLD }, OLD)],
  ['DENY    move backwards',                         'DENY', 'DENY', ...w(ME, 'update', OLD, NEW)],
  ['DENY    backwards in the same ms',               'DENY', 'DENY', ...w(ME, 'update', mark(T1, 'chanA', 'msg0'), OLD)],
  // A broken stored doc heals with a valid mark (2026-12-02 review): before, the compare errored.
  ['OK      update a stored doc that has no pk',     'DENY', 'ALLOW', ...w(ME, 'update', NEW, { at: OLD.at, updatedAt: REQ_TIME, v: 1 })],
  ['OK      update a stored doc whose pk is a number', 'DENY', 'ALLOW', ...w(ME, 'update', NEW, { ...OLD, pk: 5 })],
  ['DENY    a broken stored doc still needs a valid mark', 'DENY', 'DENY', ...w(ME, 'update', { ...NEW, v: 2 }, { ...OLD, pk: 5 })],
  // Shape.
  ['DENY    an extra key',                           'DENY', 'DENY', ...w(ME, 'create', { ...OLD, cid: 'chanA' }, null)],
  ['DENY    missing v',                              'DENY', 'DENY',
    ...w(ME, 'create', { pk: OLD.pk, at: OLD.at, updatedAt: REQ_TIME }, null)],
  ['DENY    v is 2',                                 'DENY', 'DENY', ...w(ME, 'create', { ...OLD, v: 2 }, null)],
  ['DENY    pk with "|" separators',                 'DENY', 'DENY',
    ...w(ME, 'create', { ...OLD, pk: OLD.pk.replace(/!/g, '|') }, null)],
  ['DENY    pk with 12 digits',                      'DENY', 'DENY',
    ...w(ME, 'create', { ...OLD, pk: OLD.pk.slice(1) }, null)],
  ['DENY    pk with a slash in the id',              'DENY', 'DENY',
    ...w(ME, 'create', mark(T1, 'chan/A', 'msg1'), null)],
  ['DENY    pk longer than 200',                     'DENY', 'DENY',
    ...w(ME, 'create', mark(T1, 'c'.repeat(120), 'm'.repeat(120)), null)],
  ['DENY    pk is a number',                         'DENY', 'DENY', ...w(ME, 'create', { ...OLD, pk: 1234 }, null)],
  ['DENY    at does not match pk',                   'DENY', 'DENY',
    ...w(ME, 'create', { ...OLD, at: iso(T1 + 1) }, null)],
  ['DENY    at is a number',                         'DENY', 'DENY', ...w(ME, 'create', { ...OLD, at: T1 }, null)],
  ['DENY    a future mark (10 min ahead)',           'DENY', 'DENY', ...w(ME, 'create', mark(NOW + 600e3), null)],
  ['DENY    a far-future mark bricks nothing',       'DENY', 'DENY', ...w(ME, 'update', mark(9999999999999), OLD)],
  ['DENY    updatedAt is not request.time',          'DENY', 'DENY',
    ...w(ME, 'create', { ...OLD, updatedAt: iso(NOW - 5000) }, null)],
  ['DENY    merge that moves pk only (stale at)',    'DENY', 'DENY',
    ...w(ME, 'update', { ...OLD, pk: NEW.pk }, OLD)],
  // Who.
  ['DENY    someone else creates my mark',           'DENY', 'DENY', ...w(OTHER, 'create', OLD, null, featuresGet({ newsFeedUsers: [ME, OTHER] }))],
  ['DENY    someone else moves my mark',             'DENY', 'DENY', ...w(OTHER, 'update', NEW, OLD, featuresGet({ newsFeedUsers: [ME, OTHER] }))],
  ['DENY    someone else reads my mark',             'DENY', 'DENY', ...w(OTHER, 'get', null, OLD)],
  ['DENY    someone else deletes my mark',           'DENY', 'DENY', ...w(OTHER, 'delete', null, OLD)],
  ['DENY    signed out reads it',                    'DENY', 'DENY', ...w(null, 'get', null, OLD)],
  // The switch.
  ['DENY    I am not on the News list',              'DENY', 'DENY', ...w(ME, 'create', OLD, null, UNLISTED)],
  ['DENY    newsFeedOff is on',                      'DENY', 'DENY', ...w(ME, 'update', NEW, OLD, OFF)],
  ['DENY    config/features is missing',             'DENY', 'DENY', ...w(ME, 'create', OLD, null, MISSING)],
  // Other documents under news/.
  ['DENY    read news/foryou (server only)',         'DENY', 'DENY', ...w(ME, 'get', null, { v: 2 }, ON, `${D}/users/${ME}/news/foryou`)],
  ['DENY    write news/foryou',                      'DENY', 'DENY', ...w(ME, 'create', OLD, null, ON, `${D}/users/${ME}/news/foryou`)],
  ['DENY    delete news/foryou',                     'DENY', 'DENY', ...w(ME, 'delete', null, { v: 2 }, ON, `${D}/users/${ME}/news/foryou`)],
  ['DENY    a mark under another doc name',          'DENY', 'DENY', ...w(ME, 'create', OLD, null, ON, `${D}/users/${ME}/news/added2`)],
  // The light-follow flag is server-only (SPEC 4.2): the existing channels rule must keep refusing it.
  ['GUARD   mark channel posts read',                'ALLOW', 'ALLOW',
    ...w(ME, 'update', { read: 7, muted: false }, { read: 3, muted: false }, ON, `${D}/users/${ME}/channels/chanA`)],
  ['GUARD   set news: true on my channel follow',    'DENY', 'DENY',
    ...w(ME, 'update', { read: 3, muted: true, news: true }, { read: 3, muted: true }, ON, `${D}/users/${ME}/channels/chanA`)],
  ['GUARD   clear news on my channel follow',        'DENY', 'DENY',
    ...w(ME, 'update', { read: 3, muted: true }, { read: 3, muted: true, news: true }, ON, `${D}/users/${ME}/channels/chanA`)],
];

async function run(t, source, [, , , uid, path, method, after, before, mocks], expectation) {
  const request = { path, method, time: REQ_TIME };
  if (uid) request.auth = { uid, token: { firebase: { sign_in_provider: 'password' } } };
  if (after) request.resource = { data: after };
  // Anything else the rules look up answers "no such document", as production does for these rows.
  const testCase = { expectation, request, functionMocks: [...(mocks || []),
    { function: 'exists', args: [{ anyValue: {} }], result: { value: false } }] };
  if (before) testCase.resource = { data: before };
  let j;
  // The test service sometimes answers 503 / 429 for a moment: try again, a few times, slower each time.
  for (let attempt = 0; attempt < 4; attempt++) {
    const r = await fetch('https://firebaserules.googleapis.com/v1/projects/kulan-2ef85:test', {
      method: 'POST',
      headers: { Authorization: `Bearer ${t}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        source: { files: [{ name: 'firestore.rules', content: source }] },
        testSuite: { testCases: [testCase] },
      }),
    });
    j = await r.json();
    if (!(j.error && (j.error.code === 503 || j.error.code === 429))) break;
    await new Promise(res => setTimeout(res, 1000 * (attempt + 1)));
  }
  if (j.error) return { state: 'APIERROR', detail: JSON.stringify(j.error).slice(0, 300) };
  if (j.issues && j.issues.some(i => i.severity === 'ERROR')) return { state: 'COMPILE', detail: JSON.stringify(j.issues).slice(0, 300) };
  const res = j.testResults && j.testResults[0];
  return { state: (res && res.state) || 'NORESULT', detail: ((res && res.debugMessages) || []).join(' | ').slice(0, 300) };
}

(async () => {
  const t = await token();
  const before = fs.readFileSync(BEFORE, 'utf8'), after = fs.readFileSync(AFTER, 'utf8');
  console.log(`before: ${BEFORE}\nafter:  ${AFTER}\n`);
  let pass = 0, fail = 0;
  for (const c of cases) {
    const [name, expBefore, expAfter] = c;
    const o = await run(t, before, c, expBefore);
    const n = await run(t, after, c, expAfter);
    const ok = o.state === 'SUCCESS' && n.state === 'SUCCESS';
    ok ? pass++ : fail++;
    console.log(`${ok ? 'PASS' : 'FAIL'}  ${expBefore.padEnd(5)}→${expAfter.padEnd(5)}  ${name}`);
    if (!ok) {
      if (o.state !== 'SUCCESS') console.log(`        BEFORE was not ${expBefore}: ${o.state} ${o.detail}`);
      if (n.state !== 'SUCCESS') console.log(`        AFTER was not ${expAfter}: ${n.state} ${n.detail}`);
    }
  }
  console.log(`\n${pass} passed, ${fail} failed`);
  process.exitCode = fail ? 1 : 0;
})();
