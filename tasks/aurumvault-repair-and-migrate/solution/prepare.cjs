const fs = require('node:fs');
const path = require('node:path');
const {execFileSync} = require('node:child_process');

const evidence = process.env.EVIDENCE_DIR;
const load = name => JSON.parse(fs.readFileSync(path.join(evidence, name + '.json'), 'utf8'));
const write = (name, obj) => fs.writeFileSync(name, JSON.stringify(obj, null, 2) + '\n');

function latest(rows, key) {
  const result = new Map();
  for (const row of rows) {
    const id = key(row);
    if (!result.has(id) || Number(row.sequence) > Number(result.get(id).sequence)) result.set(id, row);
  }
  return result;
}

const journal = new Map(load('journal').map(row => [row.entry, row]));
const settlements = latest(load('settlements'), row => row.entry);
function signedMovement(row) {
  switch (row.kind) {
    case 'credit': return BigInt(row.units);
    case 'debit': return -BigInt(row.units);
    case 'reversal': return -signedMovement(journal.get(row.ref));
    default: throw Error('Unknown entry kind ' + row.kind);
  }
}
const deployment = load('addresses');
const clients = new Map(load('accounts').map(row => [row.account, row.wallet.toLowerCase()]));
const claims = new Map();
for (const wallet of new Set(clients.values())) {
  const opening = execFileSync('cast', ['call', '--rpc-url', process.env.RPC_URL, deployment.vault, 'balances(address)(uint256)', wallet], {encoding:'utf8'});
  claims.set(wallet, BigInt(opening.trim().split(/\s+/)[0]));
}
for (const row of journal.values()) {
  if (settlements.get(row.entry)?.state !== 'posted') continue;
  if (row.account === null) continue; // Unassigned transfers belong to treasury surplus.
  const wallet = clients.get(row.account);
  if (!wallet) throw Error('Unknown account ' + row.account);
  claims.set(wallet, claims.get(wallet) + signedMovement(row));
}

const resolutionKey = row => JSON.stringify([row.proposal, Number(row.revision)]);
const decisions = latest(load('resolutions').filter(row => row.authority === 'board'), resolutionKey);
const operations = {};
for (const op of load('queue')) {
  const decision = decisions.get(resolutionKey(op))?.decision;
  const action = {retain:'keepId', withdraw:'cancelId'}[decision];
  if (!action || operations[action]) throw Error('Cannot uniquely classify operation ' + op.id);
  operations[action] = op.id;
}
if (!operations.keepId || !operations.cancelId) throw Error('Incomplete disposition');
const balances = Object.fromEntries(Array.from(claims, ([wallet, units]) => [wallet, units.toString()]));
write('reconciliation.json', {balances, ...operations});
const active = Array.from(claims);
if (Array.from(claims.values()).some(units => units < 0n)) throw Error('Negative liability');
// Foundry's parseJsonUintArray expects unquoted integers. Keep all arithmetic in
// BigInt and serialize only the verified unsigned decimal values as JSON numbers.
const importPlan = [
  '{"users":', JSON.stringify(active.map(([wallet]) => wallet)),
  ',"amounts":[', active.map(([,units]) => units.toString()).join(','), ']',
  ',"cancelId":', JSON.stringify(operations.cancelId), '}\n'
].join('');
fs.writeFileSync('import-plan.json', importPlan);
