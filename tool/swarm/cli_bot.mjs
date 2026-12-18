// CLI bot: drives the real compiled `odin` binary against a LOCAL worker, verifies byte for byte.
// node tool/swarm/cli_bot.mjs [--base http://127.0.0.1:8787/] [--n 300] [--conc 6] [--work /tmp/odin-cli-bot]
import { spawn, spawnSync } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const argv = Object.fromEntries(process.argv.slice(2).reduce((a, x, i, r) => (i % 2 === 0 ? [...a, [x.replace(/^--/, ''), r[i + 1]]] : a), []));
const BASE = argv.base ?? 'http://127.0.0.1:8787/';
const N = Number(argv.n ?? 300);
const CONC = Math.min(Number(argv.conc ?? 6), 6);
const WORK = argv.work ?? path.join(os.tmpdir(), 'odin-cli-bot');
const host = new URL(BASE).hostname;
if (host !== '127.0.0.1' && host !== 'localhost') {
  console.error(`refusing non-local base ${BASE}`);
  process.exit(2);
}
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const BUNDLE_OUT = path.join(ROOT, 'tool/swarm/out/odin');
const BIN = path.join(BUNDLE_OUT, 'bundle/bin/odin');
if (!fs.existsSync(BIN) || argv.rebuild) {
  fs.rmSync(BUNDLE_OUT, { recursive: true, force: true });
  fs.mkdirSync(path.dirname(BUNDLE_OUT), { recursive: true });
  const r = spawnSync('fvm', ['dart', 'build', 'cli', '-t', 'bin/odin.dart', '-o', BUNDLE_OUT], { cwd: path.join(ROOT, 'packages/odin_cli'), stdio: 'inherit' });
  if (r.status !== 0) process.exit(3);
}

const MIB = 1024 * 1024;
fs.rmSync(WORK, { recursive: true, force: true });
fs.mkdirSync(path.join(WORK, 'home'), { recursive: true });
const env = { ...process.env, HOME: path.join(WORK, 'home'), NO_COLOR: '1' };
delete env.API_URL;
delete env.API_VERSION;

let seed = 12345;
const rnd = (max) => {
  seed ^= (seed << 13) >>> 0; seed >>>= 0;
  seed ^= seed >>> 17;
  seed ^= (seed << 5) >>> 0; seed >>>= 0;
  return max <= 0 ? 0 : seed % max;
};

function run(args, { timeout = 180000 } = {}) {
  return new Promise((resolve) => {
    const c = spawn(BIN, ['--api-url', BASE, ...args], { env });
    let out = '', err = '';
    const t = setTimeout(() => c.kill('SIGKILL'), timeout);
    c.stdout.on('data', (d) => (out += d));
    c.stderr.on('data', (d) => (err += d));
    c.on('close', (code, sig) => { clearTimeout(t); resolve({ code, sig, out, err }); });
  });
}

const sha = (f) => createHash('sha256').update(fs.readFileSync(f)).digest('hex');
function tree(root) {
  const o = {};
  const st = fs.statSync(root);
  if (st.isFile()) return { [path.basename(root)]: sha(root) };
  const walk = (d) => {
    for (const e of fs.readdirSync(d, { withFileTypes: true })) {
      const p = path.join(d, e.name);
      if (e.isDirectory()) walk(p);
      else if (e.isFile()) o[path.relative(root, p)] = sha(p);
    }
  };
  walk(root);
  return o;
}
function write(f, size) {
  fs.mkdirSync(path.dirname(f), { recursive: true });
  fs.writeFileSync(f, randomBytes(size));
}
const sameTree = (a, b) => Object.keys(a).length === Object.keys(b).length && Object.entries(a).every(([k, v]) => b[k] === v);

// Plan
const singles = [0, 1, MIB - 1, MIB, MIB + 1, 8 * MIB + 1];
const plan = [];
for (let i = 0; i < N; i++) {
  const m = i % 4;
  if (m < 2) {
    const size = i % 8 < 2 && i % 3 === 0 ? singles[i % singles.length] : (i % 5 === 0 ? singles[(i >> 2) % 5] : rnd(50000));
    plan.push({ i, kind: 'single', files: [[`f${i}.bin`, size]] });
  } else if (m === 2) {
    const n = 2 + rnd(5);
    plan.push({ i, kind: 'multi', files: Array.from({ length: n }, (_, j) => [`m${i}_${j}.dat`, rnd(30000)]) });
  } else {
    const n = 5 + rnd(30);
    const dirs = ['', 'sub/', 'sub/deep/x/', 'ü/', 'a b/'];
    plan.push({ i, kind: 'folder', files: Array.from({ length: n }, (_, j) => [`${dirs[j % 5]}f${j}.txt`, rnd(10000)]) });
  }
}

let transfers = 0, files = 0, bytes = 0;
const failures = [];
const fail = (m) => failures.push(m);

async function job(j) {
  const dir = path.join(WORK, `j${j.i}`);
  const src = path.join(dir, 'src');
  const staged = j.kind === 'folder' ? path.join(src, `folder${j.i}`) : src;
  for (const [name, size] of j.files) write(path.join(staged, name), size);
  const inputs = j.kind === 'folder' ? [staged] : j.files.map(([n]) => path.join(src, n));
  const up = await run(['upload', ...inputs, '--json']);
  let uj;
  try { uj = JSON.parse(up.out.trim().split('\n').pop()); } catch { /* handled below */ }
  if (up.code !== 0 || !uj?.link) return fail(`job ${j.i} ${j.kind} upload rc=${up.code} out=${up.out.slice(0, 200)} err=${up.err.slice(-300)}`);
  const ref = j.i % 2 === 0 ? uj.code : uj.link;
  const outDir = path.join(dir, 'out');
  fs.mkdirSync(outDir);
  const dl = await run(['download', ref, '-o', outDir, '--json']);
  let dj;
  try { dj = JSON.parse(dl.out.trim().split('\n').pop()); } catch { /* handled below */ }
  if (dl.code !== 0 || !dj?.path) return fail(`job ${j.i} ${j.kind} download(${j.i % 2 === 0 ? 'code' : 'link'}) rc=${dl.code} out=${dl.out.slice(0, 200)} err=${dl.err.slice(-300)}`);
  const want = tree(j.kind === 'single' ? inputs[0] : staged);
  const got = tree(dj.path);
  const ok = j.kind === 'single'
    ? Object.keys(got).length === 1 && Object.values(got)[0] === Object.values(want)[0]
    : sameTree(want, got);
  if (!ok) return fail(`job ${j.i} ${j.kind} MISMATCH want ${Object.keys(want).length} files got ${Object.keys(got).length} (${dj.path})`);
  const total = j.files.reduce((a, f) => a + f[1], 0);
  if (j.kind === 'single' && dj.size !== total) fail(`job ${j.i} json size ${dj.size} != ${total}`);
  const strays = fs.readdirSync(outDir);
  if (strays.length !== 1) fail(`job ${j.i} unexpected entries in out dir: ${JSON.stringify(strays)}`);
  transfers++; files += j.files.length; bytes += total;
  fs.rmSync(dir, { recursive: true, force: true });
}

let next = 0;
const t0 = Date.now();
await Promise.all(Array.from({ length: CONC }, async () => {
  while (next < plan.length) {
    const j = plan[next++];
    try { await job(j); } catch (e) { fail(`job ${j.i} threw ${e}`); }
  }
}));

// Hostile input
const hostile = [];
function expectErr(name, r, { json = true, exitNot = [0] } = {}) {
  const lines = r.err.trim().split('\n').filter(Boolean);
  const problems = [];
  if (r.sig) problems.push(`killed by ${r.sig} (timeout?)`);
  if (exitNot.includes(r.code)) problems.push(`exit ${r.code}`);
  if (/Unhandled exception|^#\d+\s|\.dart:\d+/m.test(r.err + r.out)) problems.push('stack trace leaked');
  if (json) {
    try {
      const o = JSON.parse(lines[lines.length - 1] ?? '');
      if (!o.error || !o.message) problems.push('json missing error/message');
    } catch { problems.push(`stderr not json: ${r.err.slice(0, 150)}`); }
  }
  hostile.push({ name, ok: problems.length === 0, rc: r.code, detail: problems.join('; ') || (lines[lines.length - 1] ?? '').slice(0, 160) });
}

const hdir = path.join(WORK, 'hostile');
fs.mkdirSync(hdir, { recursive: true });
let share;
for (let k = 0; k < 30; k++) { // find a code with a 0 and a 1 so substitution tests mean something
  const f = path.join(hdir, `h${k}.bin`);
  write(f, 1000 + k);
  const u = JSON.parse((await run(['upload', f, '--json'])).out.trim());
  if (!share || (/0/.test(u.code.slice(9)) && /1/.test(u.code.slice(9)))) share = { ...u, file: f };
  if (/0/.test(u.code.slice(9)) && /1/.test(u.code.slice(9))) break;
}
const wantHash = sha(share.file);
async function expectOk(name, ref) {
  const o = path.join(hdir, `ok-${hostile.length}`);
  fs.mkdirSync(o);
  const r = await run(['download', ref, '-o', o, '--json']);
  let good = false, why = `rc=${r.code} err=${r.err.slice(0, 150)}`;
  if (r.code === 0) { const dj = JSON.parse(r.out.trim()); good = sha(dj.path) === wantHash; why = good ? 'ok' : 'hash mismatch'; }
  hostile.push({ name, ok: good, rc: r.code, detail: why });
}
const typed = share.code;
await expectOk('lowercase typed code', typed.toLowerCase());
await expectOk('O/I/L substitutions', typed.slice(0, 9) + typed.slice(9).replace(/0/g, 'O').replace(/1/g, 'l'));
await expectOk('spaces instead of dashes', typed.replace(/-/g, ' '));
await expectOk('no dashes', typed.replace(/-/g, ''));
let o = path.join(hdir, 'u'); fs.mkdirSync(o);
expectErr('code with U', await run(['download', typed.slice(0, 12) + 'U' + typed.slice(13), '-o', o, '--json']));
expectErr('truncated code', await run(['download', typed.slice(0, 20), '-o', o, '--json']));
expectErr('too long code', await run(['download', typed + 'ABCD', '-o', o, '--json']));
expectErr('link with no fragment', await run(['download', share.link.split('#')[0], '-o', o, '--json']));
expectErr('link with empty fragment', await run(['download', share.link.split('#')[0] + '#', '-o', o, '--json']));
expectErr('empty code arg', await run(['download', '', '-o', o, '--json']));
expectErr('no args', await run(['download', '--json']));
expectErr('garbage', await run(['download', '!!!???', '-o', o, '--json']));
const t1 = Date.now();
const alpha = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
const rs = (n) => Array.from({ length: n }, () => alpha[randomBytes(1)[0] & 31]).join('');
expectErr('nonexistent id', await run(['download', `${rs(8)}-${rs(20)}`, '-o', o, '--json']));
hostile.at(-1).detail += ` (${Date.now() - t1} ms)`;
expectErr('valid id, wrong secret', await run(['download', `${share.id}${rs(20)}`, '-o', o, '--json']));
const afile = path.join(hdir, 'afile'); fs.writeFileSync(afile, 'x');
expectErr('-o is an existing file', await run(['download', typed, '-o', afile, '--json']));
expectErr('-o under an existing file', await run(['download', typed, '-o', path.join(afile, 'sub'), '--json']));
expectErr('upload nonexistent path', await run(['upload', path.join(hdir, 'nope'), '--json']));
expectErr('upload no args', await run(['upload', '--json']));
expectErr('upload bad expiry', await run(['upload', share.file, '--expiry-days', '0', '--json']));
expectErr('upload unsupported expiry', await run(['upload', share.file, '--expiry-days', '99', '--json']));
{ // An empty folder is accepted by design (round-trips as an empty folder); just require a clean success.
  fs.mkdirSync(path.join(hdir, 'empty'));
  const r = await run(['upload', path.join(hdir, 'empty'), '--json']);
  hostile.push({ name: 'upload empty dir (accepted, clean exit)', ok: r.code === 0 && !!JSON.parse(r.out.trim()).link, rc: r.code, detail: r.err.slice(0, 100) });
}
expectErr('unknown command', await run(['frobnicate', '--json']));
expectErr('unknown flag', await run(['upload', '--bogus', '--json']));
expectErr('unreachable server', await spawnBad());
function spawnBad() {
  return new Promise((resolve) => {
    const c = spawn(BIN, ['--api-url', 'http://127.0.0.1:1/', 'download', typed, '-o', hdir, '--json'], { env });
    let out = '', err = '';
    c.stdout.on('data', (d) => (out += d));
    c.stderr.on('data', (d) => (err += d));
    c.on('close', (code, sig) => resolve({ code, sig, out, err }));
  });
}
if (fs.readdirSync(o).length) hostile.push({ name: 'error cases left files in out dir', ok: false, rc: 0, detail: JSON.stringify(fs.readdirSync(o)) });

for (const h of hostile) {
  console.log(`${h.ok ? 'PASS' : 'FAIL'} hostile: ${h.name} (rc=${h.rc}) ${h.detail}`);
  if (!h.ok) fail(`hostile ${h.name}: rc=${h.rc} ${h.detail}`);
}
console.log(JSON.stringify({
  base: BASE, planned: plan.length, transfers, files, bytes, seconds: (Date.now() - t0) / 1000,
  hostileChecks: hostile.length, failures,
}, null, 1));
process.exit(failures.length ? 1 : 0);
