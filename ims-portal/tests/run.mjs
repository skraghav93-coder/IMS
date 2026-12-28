// Database tests. Needs an empty Postgres 15+ database in TEST_DATABASE_URL (never your live one).
import pg from 'pg'; import { readFileSync, readdirSync } from 'node:fs'; import assert from 'node:assert/strict';
if (!process.env.TEST_DATABASE_URL) { console.error('Set TEST_DATABASE_URL to an empty test database.'); process.exit(1); }
const db = new pg.Client(process.env.TEST_DATABASE_URL); await db.connect();
const q = async (s, v) => (await db.query(s, v)).rows;
await db.query(readFileSync('tests/stub.sql', 'utf8'));
for (const f of readdirSync('supabase/migrations').sort()) await db.query(readFileSync('supabase/migrations/' + f, 'utf8'));
const ids = {};
const user = async (k, email, phone) => { ids[k] = (await q('insert into auth.users(email,phone,email_confirmed_at,phone_confirmed_at) values($1,$2,case when $1::text is null then null else now() end,case when $2::text is null then null else now() end) returning id', [email, phone]))[0].id; };
const as = async (k, sql, v, amr = 'otp') => { await db.query('begin'); try {
  await db.query("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(k ? { sub: ids[k], amr: [{ method: amr }] } : {})]);
  await db.query('set local role ' + (k ? 'authenticated' : 'anon')); const r = await db.query(sql, v); await db.query('commit'); return r.rows; } catch (e) { await db.query('rollback'); throw e; } };
const act = async (k, a, p) => (await as(k, 'select public.ims_do($1,$2) r', [a, p]))[0].r;
const load = async (k, amr) => (await as(k, 'select public.ims_load() r', [], amr))[0].r;
const no = async (p, re) => { try { await p; } catch (e) { return assert.match(e.message, re); } assert.fail('should have been refused: ' + re); };
let n = 0; const t = async (name, f) => { await f(); n++; console.log('ok  ' + name); };

await q("insert into ims.staff(name,email,role) values('Admin','admin@x.in','adm')");
await user('adm', 'admin@x.in'); await user('scm', 'scm@x.in'); await user('wh', 'wh@x.in'); await user('r1', 'r1@x.in'); await user('r2', 'r2@x.in');
await user('v1', null, '919876500001'); await user('v2', null, '919876500002'); await user('out', 'stranger@x.in');
const find = (l, name) => l.find(x => x.name === name).id;
let S, item, item2, fi, pr, v1, v2, c1, r1, r2, code;

await t('strangers, password logins and signed-out visitors get nothing', async () => {
  assert.equal(await load('out'), null); assert.equal(await load('out', 'oauth'), null); assert.equal((await load('adm', 'oauth')).me.role, 'adm'); assert.equal(await load('adm', 'password'), null);
  await no(act('out', 'cancel', { id: 'D-0001' }), /access is not set up/); await no(as(null, 'select public.ims_load()'), /permission denied/);
  await no(as('adm', 'select * from ims.moves'), /permission denied/); await no(as('adm', 'select ims.new_code($1)', ['x']), /permission denied/);
});
await t('admin adds users; one email holds one role; last admin is protected', async () => {
  await act('adm', 'user', { name: 'S', email: 'SCM@x.in', role: 'scm' }); await act('adm', 'user', { name: 'W', email: 'wh@x.in', role: 'wh' });
  await act('adm', 'user', { name: 'R1', email: 'r1@x.in', role: 'field', phone: '9000000001' }); await act('adm', 'user', { name: 'R2', email: 'r2@x.in', role: 'field', phone: '9000000002' });
  await no(act('adm', 'user', { name: 'Z', email: 'scm@x.in', role: 'wh' }), /only one role/); await no(act('scm', 'user', { name: 'Z', email: 'z@x.in', role: 'adm' }), /Only an admin/);
  await no(act('adm', 'switch', { id: (await load('adm')).me.id }), /only admin/); await no(act('adm', 'user', { id: (await load('adm')).me.id, name: 'A', email: 'admin@x.in', role: 'scm' }), /only admin/);
});
await t('lists and stock', async () => {
  for (const p of [{ list: 'projects', name: 'P1' }, { list: 'items', name: 'Scanner', cat: 'bio', qty: '100' }, { list: 'items', name: 'Iris', cat: 'bio', qty: '5' }, { list: 'items', name: 'Metal detector', cat: 'fri', qty: '50' },
    { list: 'vendors', name: 'V1', contact: 'A', phone: '98765 00001', addr: 'x' }, { list: 'vendors', name: 'V2', phone: '9876500002' }, { list: 'centers', name: 'C1', contact: 'Sup', phone: '9876500009', addr: 'Gate' }]) await act('scm', 'master', p);
  await no(act('scm', 'master', { list: 'vendors', name: 'V3', phone: '+91 9876500001' }), /already uses this mobile/); await no(act('scm', 'master', { list: 'centers', name: 'C2' }), /superintendent/);
  await no(act('scm', 'master', { list: 'projects', name: 'p1' }), /already on the list/); await no(act('wh', 'master', { list: 'projects', name: 'P2' }), /Only the SCM/);
  S = await load('scm'); item = find(S.items, 'Scanner'); item2 = find(S.items, 'Iris'); fi = find(S.items, 'Metal detector'); pr = S.projects[0].id; v1 = find(S.vendors, 'V1'); v2 = find(S.vendors, 'V2'); c1 = S.centers[0].id; r1 = find(S.riders, 'R1'); r2 = find(S.riders, 'R2');
  assert.equal(S.users.length, 0);
});
const cons = { name: 'A', phone: '9876500001', addr: 'x' }, D = (l, x = {}) => ({ type: 'D', cat: 'bio', project: pr, party: v1, cons, lines: l, ...x });
const today = (await q('select ims.today()::text d'))[0].d;
await t('requests: role, stock, duplicates, consignee', async () => {
  await no(act('wh', 'request', D([{ item, qty: '1' }])), /Only the SCM/); await no(act('scm', 'request', D([{ item, qty: '101' }])), /Only 100/); await no(act('scm', 'request', D([{ item, qty: '1.5' }])), /whole/);
  await no(act('scm', 'request', D([{ item, qty: '1' }, { item, qty: '1' }])), /listed twice/); await no(act('scm', 'request', D([{ item: fi, qty: '1' }])), /Choose an item/); await no(act('scm', 'request', D([{ item, qty: '1' }], { cons: {} })), /consignee/);
  assert.match((await act('scm', 'request', D([{ item, qty: '60' }]))).msg, /D-0001/); await no(act('scm', 'request', D([{ item, qty: '41' }])), /Only 40/);
  await act('scm', 'request', D([{ item, qty: '70' }], { id: 'D-0001' })); await act('scm', 'request', D([{ item, qty: '5' }])); await act('scm', 'cancel', { id: 'D-0002' });
});
await t('warehouse dispatches and assigns; only that rider sees the job', async () => {
  await no(act('scm', 'send', { id: 'D-0001' }), /Only the warehouse/); await no(act('wh', 'send', { id: 'D-0001', q: { [item]: '70' }, date: today, mins: '60' }), /Choose the field/);
  await no(act('wh', 'send', { id: 'D-0001', q: { [item]: '70' }, date: '2999-01-01', mins: '60', rider: r1 }), /date/);
  await act('wh', 'send', { id: 'D-0001', q: { [item]: '70' }, date: today, mins: '60', rider: r1 });
  assert.equal((await load('r1')).tx.length, 1); assert.equal((await load('r2')).tx.length, 0); await no(act('r2', 'picked', { id: 'D-0001', mins: '60' }), /no longer with you/);
  assert.equal((await load('v2')).tx.length, 0); assert.equal((await load('v2')).vendors.length, 1); assert.equal((await load('v1')).tx.length, 1);
});
await t('code is seen by the vendor and admin, never the rider, SCM or warehouse', async () => {
  await no(act('r1', 'handover', { id: 'D-0001' }), /pick up first/); await act('r1', 'picked', { id: 'D-0001', mins: '60' }); await act('r1', 'located', { id: 'D-0001', lat: 25.6, lng: 85.1, acc: 10 }); await no(act('r2', 'located', { id: 'D-0001', text: 'x' }), /no longer/);
  const c = async k => (await load(k)).tx.find(x => x.id === 'D-0001').code; for (const k of ['r1', 'scm', 'wh']) assert.equal(await c(k), undefined);
  code = await c('v1'); assert.match(code, /^\d{6}$/); assert.equal(await c('adm'), code); assert.equal((await load('scm')).tx.find(x => x.id === 'D-0001').track.length, 1);
});
await t('wrong codes are counted and the 5th replaces the code', async () => {
  const p = { id: 'D-0001', q: { [item]: '50' }, person: 'A', code: code === '111111' ? '222222' : '111111' };
  for (let i = 4; i; i--) assert.match((await act('r1', 'handover', p)).error, new RegExp(i + ' tries left')); assert.match((await act('r1', 'handover', p)).error, /new code/);
  const c2 = (await load('v1')).tx[0].code; assert.notEqual(c2, code); code = c2; await no(act('r1', 'handover', { ...p, q: { [item]: '71' }, code }), /most possible/);
  assert.equal((await act('r1', 'handover', { ...p, code })).msg, 'Handover complete.');
});
await t('a short delivery stays open and needs a new code', async () => {
  let m = (await load('v1')).tx[0]; assert.equal(m.lines[0].got, 50); assert.notEqual(m.code, code); await act('r1', 'handover', { id: 'D-0001', q: { [item]: '20' }, person: 'A', code: m.code });
  m = (await load('v1')).tx[0]; assert.equal(m.lines[0].got, 70); assert.equal(m.code, undefined); assert.equal(m.hand.length, 2); await no(act('r1', 'handover', { id: 'D-0001' }), /no longer/);
});
await t('recovery: limits, warehouse code, then counting', async () => {
  const R = l => ({ ...D(l), type: 'R' }); await no(act('scm', 'request', R([{ item, qty: '71' }])), /Only 70/); await no(act('scm', 'request', { ...R([{ item, qty: '1' }]), party: v2 }), /Only 0/);
  await act('scm', 'request', R([{ item, qty: '30' }])); await no(act('v2', 'ready', { id: 'R-0001' }), /not waiting/); await act('v1', 'ready', { id: 'R-0001' });
  await act('wh', 'assign', { id: 'R-0001', rider: r1, mins: '30' }); await act('wh', 'assign', { id: 'R-0001', rider: r2, mins: '30' }); await act('r2', 'picked', { id: 'R-0001', mins: '30', q: { [item]: '30' } });
  await no(act('scm', 'cancel', { id: 'R-0001' }), /already moved/); await no(act('wh', 'assign', { id: 'R-0001', rider: r1, mins: '30' }), /already been picked/); await no(act('wh', 'counted', { id: 'R-0001', q: { [item]: '30' }, date: today }), /one-time code/);
  assert.equal((await load('v1')).tx.find(x => x.id === 'R-0001').code, undefined); await no(act('adm', 'switch', { id: r2 }), /open jobs/);
  await act('r2', 'handover', { id: 'R-0001', person: 'Desk', code: (await load('wh')).tx.find(x => x.id === 'R-0001').code });
  await no(act('wh', 'counted', { id: 'R-0001', q: { [item]: '29' }, d: { [item]: '2' }, date: today }), /add up/); await act('wh', 'counted', { id: 'R-0001', q: { [item]: '27' }, d: { [item]: '2' }, date: today });
  assert.equal((await q('select ims.in_wh($1) n', [item]))[0].n, 57); assert.equal((await q('select ims.free_party($1,$2,$3,$4) n', ['bio', pr, v1, item]))[0].n, 41);
});
await t('used entries cannot be removed; a switched-off user is locked out', async () => {
  await no(act('scm', 'remove', { list: 'items', id: item }), /already used/); await no(act('scm', 'remove', { list: 'vendors', id: v1 }), /already used/); await act('scm', 'remove', { list: 'vendors', id: v2 });
  await act('adm', 'switch', { id: r2 }); assert.equal(await load('r2'), null);
});
await t('two requests at once cannot take the same stock', async () => {
  const two = await Promise.allSettled([1, 2].map(async () => { const c = new pg.Client(process.env.TEST_DATABASE_URL); await c.connect(); try { await c.query('begin'); await c.query("select set_config('request.jwt.claims',$1,true)", [JSON.stringify({ sub: ids.scm })]); await c.query('select public.ims_do($1,$2)', ['request', D([{ item: item2, qty: '5' }])]); await c.query('commit'); } finally { await c.end(); } }));
  assert.equal(two.filter(x => x.status === 'fulfilled').length, 1);
});
await t('bulk upload: check saves nothing, one bad row stops all, roles still apply', async () => {
  const bulk = async (k, jobs, save) => (await as(k, 'select public.ims_bulk($1,$2) r', [JSON.stringify(jobs), save]))[0].r, P = n => ({ a: 'master', p: { list: 'projects', name: n } }), count = async () => (await load('scm')).projects.length, c0 = await count();
  let r = await bulk('scm', [P('B1'), P('B2')], false); assert.equal(r.errors.length, 0); assert.equal(await count(), c0);
  r = await bulk('scm', [P('B1'), P('b1'), P('')], true); assert.deepEqual(r.errors.map(x => x.i), [1, 2]); assert.equal(r.saved, false); assert.equal(await count(), c0);
  r = await bulk('scm', [P('B1'), P('B2')], true); assert.equal(r.saved, true); assert.equal(await count(), c0 + 2);
  r = await bulk('wh', [P('B3')], true); assert.match(r.errors[0].msg, /Only the SCM/); r = await bulk('r1', [{ a: 'handover', p: {} }], true); assert.match(r.errors[0].msg, /bulk/);
  await no(bulk('out', [P('B4')], true), /access/); await no(as(null, "select public.ims_bulk('[]')"), /permission denied/); await no(bulk('scm', [], true), /1 to 500/);
  const s = Date.now(); r = await bulk('scm', Array.from({ length: 500 }, () => ({ a: 'adjust', p: { item, dir: 'add', qty: '1', note: 'x' } })), true); assert.equal(r.saved, true); console.log('    500 rows in ' + (Date.now() - s) + ' ms');
});
await t('the log keeps who did what, without codes', async () => { const l = await q('select * from ims.log'); assert.ok(l.length > 25); assert.ok(l.every(x => !('code' in x.detail))); });
console.log(n + ' groups passed'); await db.end();
