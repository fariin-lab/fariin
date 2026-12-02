// Builds the News S3/S4 deploy candidate: LIVE rules + lane R's three hunks only.
//   node nf34-mkcandidate.js <live.rules> <branch firestore.rules> <out>
// Hunks: (1) 'newsCategory' in the conversations CREATE server-only hasAny list,
//        (2) 'newsCategory' + its 2 comment lines in the conversations UPDATE server-only list,
//        (3) the newsPool deny block after match /config/features.
// Every anchor must occur exactly once in live, or nothing is written.
const fs = require('fs');
const [livePath, repoPath, outPath] = process.argv.slice(2);
let live = fs.readFileSync(livePath, 'utf8');
const repo = fs.readFileSync(repoPath, 'utf8');
const crlf = live.includes('\r\n');
const L = s => (crlf ? s.replace(/\r?\n/g, '\r\n') : s);
function once(hay, needle, name) {
  const n = hay.split(needle).length - 1;
  if (n !== 1) throw new Error(`${name}: anchor found ${n} times`);
}

// (1) create list
// Live's create list has drifted from the repo's (live also lists 'archivedAt'), so the one line is
// found by its head and 'newsCategory' goes in before its closing "])"; nothing else on it changes.
const createHead = "!request.resource.data.keys().hasAny(['isPublic', 'username'";
once(live, createHead, 'create list');
{
  const at = live.indexOf(createHead);
  const close = live.indexOf('])', at);
  const eol = live.indexOf('\n', at);
  if (close < 0 || close > eol) throw new Error('create list: no "])" on its line');
  if (live.slice(at, close).includes('newsCategory')) throw new Error('create list already has newsCategory');
  live = live.slice(0, close) + ", 'newsCategory'" + live.slice(close);
}

// (2) update list, with the repo's two comment lines above it
const updOld = "'uncountedDeletes', 'quotesOff', 'sharedWallpaper'])";
once(live, updOld, 'update list');
const lineStart = live.lastIndexOf('\n', live.indexOf(updOld)) + 1;
const lineEnd = live.indexOf(updOld) + updOld.length;
const oldLine = live.slice(lineStart, lineEnd);
const ri = repo.indexOf('        // News S3 (2026-12-02): `newsCategory`');
if (ri < 0) throw new Error('repo update comment missing');
const re = repo.indexOf("'newsCategory'])", ri) + "'newsCategory'])".length;
const block1 = L(repo.slice(ri, re).replace(/\r\n/g, '\n'));
// The repo's list line must equal live's line plus 'newsCategory' (no other drift carried over).
const repoListLine = block1.slice(block1.lastIndexOf(crlf ? '\r\n' : '\n') + (crlf ? 2 : 1));
if (repoListLine !== oldLine.replace(updOld, "'uncountedDeletes', 'quotesOff', 'sharedWallpaper', 'newsCategory'])")) {
  throw new Error('update list: repo line differs from live beyond newsCategory');
}
live = live.slice(0, lineStart) + block1 + live.slice(lineEnd);

// (3) newsPool block after config/features
const fa = L("    match /config/features {\n      allow read: if signedIn();\n      allow write: if false;\n    }\n");
once(live, fa, 'config/features');
const rn = repo.replace(/\r\n/g, '\n');
const s = rn.indexOf('\n    // NEWS STAGES 3 + 4');
const e = rn.indexOf('    }\n', rn.indexOf('match /newsPool/{doc}')) + 6;
if (s < 0 || e < 6) throw new Error('repo newsPool block missing');
live = live.replace(fa, fa + L(rn.slice(s, e)));

once(live, 'match /newsPool/{doc}', 'newsPool result');
fs.writeFileSync(outPath, live);
console.log(`ok ${outPath} ${Buffer.byteLength(live)} bytes`);
