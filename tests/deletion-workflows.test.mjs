import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import Module from 'node:module';
import ts from 'typescript';

// Compile only these pure modules in memory. No .env, HTTP, DB, Auth or Storage.
function load(file) {
  const name = path.resolve(file);
  const instance = new Module(name);
  instance.paths = Module._nodeModulePaths(path.dirname(name));
  instance._compile(ts.transpileModule(fs.readFileSync(name, 'utf8'), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 },
  }).outputText, name);
  return instance.exports;
}
const { parseOperationChains } = load('src/lib/financial-transaction-chain.ts');
const { runMemberDeletionBatch } = load('src/lib/member-deletion-runner.ts');
const uuid = 'a2000000-0000-4000-8000-000000000001';
const rpcRow = { root_id: uuid, transaction_id: uuid, depth: 0, occurred_on: '2026-01-01', direction: 'income',
  label: 'Test', amount_fcfa: null, amount_inr: 700, currency_code: 'INR', correction_of: null, correction_kind: null,
  is_published: true, corrected_at: null, corrected_by: null, corrected_by_name: null, correction_reason: null };

test('A2 maps the actual RPC column transaction_id to the preview id', () => {
  const [row] = parseOperationChains([rpcRow]);
  assert.equal(row.id, uuid);
  assert.deepEqual(JSON.parse(JSON.stringify([row.id])), [rpcRow.transaction_id]);
});
test('A2 rejects missing IDs, wrong types and duplicate chain entries', () => {
  assert.throws(() => parseOperationChains([{ ...rpcRow, transaction_id: undefined, id: uuid }]));
  assert.throws(() => parseOperationChains([{ ...rpcRow, depth: '0' }]));
  assert.throws(() => parseOperationChains([rpcRow, rpcRow]));
});

function fixture() {
  const targets = [ { id: 'photo', kind: 'storage', bucket: 'member-photos', target: `${uuid}/photo.jpg` },
    { id: 'account', kind: 'auth', bucket: '', target: uuid } ];
  const state = { databaseCommits: 0, databaseDone: false, done: new Set(), absent: new Set(),
    result: null, error: null, failAck: false, lease: true, failures: new Set() };
  const adapter = {
    renew: async () => { if (!state.lease) throw Object.assign(new Error('Lease held by another worker'), { code: '55P03' }); },
    database: async () => { if (!state.databaseDone) { state.databaseDone = true; state.databaseCommits++; } },
    targets: async () => targets.filter(t => !state.done.has(t.id)),
    remove: async t => { if (state.failures.has(t.kind)) throw new Error(`${t.kind} unavailable`); state.absent.add(t.id); },
    acknowledge: async t => { if (state.failAck) { state.failAck = false; throw new Error('Connection lost after deletion'); } assert(state.absent.has(t.id)); state.done.add(t.id); },
    finish: async () => { assert.equal(state.done.size, 2); state.result = 'completed'; },
    pause: async error => { state.error = error; },
  };
  return { state, adapter };
}
test('B checkpoints SQL and Storage, resumes only pending Auth, then verifies', async () => {
  const { state, adapter } = fixture();
  assert.equal(await runMemberDeletionBatch(adapter), 'paused');
  assert.deepEqual([...state.done], ['photo']); assert.equal(state.result, null);
  assert.equal(await runMemberDeletionBatch(adapter), 'completed');
  assert.equal(state.databaseCommits, 1); assert.equal(state.result, 'completed');
});
test('B survives lost acknowledgement after an external delete', async () => {
  const { state, adapter } = fixture(); state.failAck = true;
  assert.equal(await runMemberDeletionBatch(adapter), 'failed');
  assert(state.absent.has('photo')); assert.equal(state.done.size, 0);
  assert.equal(await runMemberDeletionBatch(adapter), 'paused');
  assert.equal(await runMemberDeletionBatch(adapter), 'completed');
  assert.equal(state.databaseCommits, 1);
});
test('B never reports success on Storage or Auth failure', async () => {
  for (const kind of ['storage', 'auth']) {
    const { state, adapter } = fixture(); state.failures.add(kind);
    if (kind === 'auth') await runMemberDeletionBatch(adapter);
    assert.equal(await runMemberDeletionBatch(adapter), 'failed');
    assert.equal(state.result, null); assert.equal(state.error.step, kind);
    state.failures.clear();
    while (await runMemberDeletionBatch(adapter) === 'paused') { /* bounded fixture */ }
    assert.equal(state.result, 'completed');
  }
});
test('B does not begin a destructive step when the lease is rejected', async () => {
  const { state, adapter } = fixture(); state.lease = false;
  assert.equal(await runMemberDeletionBatch(adapter), 'failed');
  assert.equal(state.databaseCommits, 0); assert.equal(state.absent.size, 0); assert.equal(state.error.code, '55P03');
});
test('B final verification failure remains incomplete', async () => {
  const { state, adapter } = fixture(); adapter.finish = async () => { throw new Error('A target still exists'); };
  await runMemberDeletionBatch(adapter);
  assert.equal(await runMemberDeletionBatch(adapter), 'failed');
  assert.equal(state.result, null); assert.equal(state.error.step, 'verification');
});
test('B yields at the execution deadline without starting a new external step', async () => {
  const { state, adapter } = fixture();
  assert.equal(await runMemberDeletionBatch(adapter, 20, () => true), 'paused');
  assert.equal(state.databaseCommits, 1); assert.equal(state.absent.size, 0);
  assert.equal(await runMemberDeletionBatch(adapter, 20), 'completed');
});

test('SQL: latest plan guard is preserved verbatim except the scoped term detach', () => {
  const read = name => fs.readFileSync(`supabase/migrations/${name}`, 'utf8').replaceAll('\r\n', '\n');
  const extract = source => {
    const start = source.indexOf('create or replace function public.guard_contribution_plan_term()');
    return source.slice(start, source.indexOf('$$;', start) + 3);
  };
  const baseline = extract(read('20261201000600_contribution_plan_preparation.sql'));
  let current = extract(read('20261202000400_finalize_financial_and_deletion_workflows.sql'));
  const start = current.indexOf('  if old.executive_term_id is not null');
  const end = current.indexOf('  setup_change :=', start);
  const exception = current.slice(start, end);
  assert.match(exception, /new\.first_due_period_start is not distinct from old\.first_due_period_start/);
  assert.match(exception, /public\.is_super_admin\(\)/);
  current = current.slice(0, start) + current.slice(end);
  assert.equal(current, baseline);
});
test('SQL: helper arity, external buckets and immutable audit invariants', () => {
  const sql = fs.readFileSync('supabase/migrations/20261202000500_durable_member_deletion.sql', 'utf8');
  const calls = [...sql.matchAll(/perform public\.member_deletion_check_account\(([^;]+)\);/g)];
  assert.equal(calls.length, 4);
  for (const call of calls) assert.equal(call[1].split(',').length, 2);
  assert.match(sql, /bucket in \('member-photos','financial-attachments'\)/);
  assert.doesNotMatch(sql, /delete\s+from\s+(?:public\.)?audit_log/i);
  assert.match(sql, /guard_member_deletion_audit/);
  assert.match(sql, /revoke all on function public\.anonymize_member/);
  assert.match(sql, /2390db40-e9a5-4574-a90e-cdfca7c61455/);
});
test('SQL: function delimiters and rollback boundaries are intact', () => {
  for (const name of ['supabase/migrations/20261202000400_finalize_financial_and_deletion_workflows.sql',
    'supabase/migrations/20261202000500_durable_member_deletion.sql',
    'supabase/tests/verify_a2.sql', 'supabase/tests/verify_deletion_workflows.sql']) {
    const sql = fs.readFileSync(name, 'utf8');
    assert.doesNotMatch(sql, /\bas \$(?!\$)|\bdo \$(?!\$)|(?<!\$)\$;/);
    assert.equal((sql.match(/\$\$/g) ?? []).length % 2, 0, name);
    if (name.includes('/tests/')) {
      assert.match(sql, /set constraints all immediate;\s*rollback;\s*$/i);
      assert.doesNotMatch(sql, /^commit;/im);
    }
  }
});
