#!/usr/bin/env node
/**
 * Live verification for the SIC Task Board. No dependencies; Node 20+.
 *   node verify.mjs
 */
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const CONTRACT = "0x6a156bb17046cb941b79ac7691b242163f98a472";
const SEL = { nextTaskId: "0xfdc3d8d7", getTask: "0x1d65e77e", version: "0xffa1ad74" };
const TASK_POSTED = "0x07de8ee6900cae3cc430b65d983b76e725019e9352ace666ad09cfbafe5c0c96";
const STATUS = ["None", "Open", "Assigned", "Submitted", "Disputed", "Accepted", "Refunded", "Resolved", "Cancelled"];
const RPCS = ["https://mainnet.base.org", "https://base-rpc.publicnode.com"];

const snapshot = JSON.parse(fs.readFileSync(path.join(HERE, "posted-amounts.json"), "utf8"));
let failures = 0;
let checks = 0;
function check(name, condition, detail = "") {
  checks++;
  if (condition) console.log(`PASS  ${name}`);
  else { failures++; console.log(`FAIL  ${name}${detail ? ` — ${detail}` : ""}`); }
}
function decodeWords(hex) {
  const h = hex.startsWith("0x") ? hex.slice(2) : hex;
  return (i) => h.slice(i * 64, (i + 1) * 64);
}
function decodeString(hex) {
  const h = hex.startsWith("0x") ? hex.slice(2) : hex;
  const off = Number(BigInt("0x" + h.slice(0, 64))) * 2;
  const len = Number(BigInt("0x" + h.slice(off, off + 64))) * 2;
  const bytes = new Uint8Array(len / 2);
  for (let i = 0; i < bytes.length; i++) bytes[i] = parseInt(h.slice(off + 64 + i * 2, off + 66 + i * 2), 16);
  return new TextDecoder().decode(bytes);
}
function decodeTask(hex) {
  const w = decodeWords(hex);
  return {
    poster: "0x" + w(0).slice(24),
    worker: "0x" + w(1).slice(24),
    amount: BigInt("0x" + w(2)),
    deadline: Number(BigInt("0x" + w(3))),
    status: Number(BigInt("0x" + w(7))),
    specHash: "0x" + w(8),
  };
}
async function rpc(method, params, endpoint = RPCS[0]) {
  const res = await fetch(endpoint, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    signal: AbortSignal.timeout(30_000),
  });
  if (!res.ok) throw new Error(`HTTP ${res.status} from ${endpoint}`);
  const j = await res.json();
  if (j.error) throw new Error(j.error.message || JSON.stringify(j.error));
  return j.result;
}
async function rpcWithFallback(method, params) {
  let last;
  for (const endpoint of RPCS) {
    try { return await rpc(method, params, endpoint); } catch (e) { last = e; }
  }
  throw last;
}

const chain = await rpcWithFallback("eth_chainId", []);
check("chain id is Base mainnet (8453)", Number(BigInt(chain)) === 8453, String(chain));
const blockHex = await rpcWithFallback("eth_blockNumber", []);
const block = Number(BigInt(blockHex));

// Batch the three reads (no JSON-RPC per-field storm).
const batch = [
  { jsonrpc: "2.0", id: 1, method: "eth_call", params: [{ to: CONTRACT, data: SEL.version }, "latest"] },
  { jsonrpc: "2.0", id: 2, method: "eth_call", params: [{ to: CONTRACT, data: SEL.nextTaskId }, "latest"] },
  { jsonrpc: "2.0", id: 3, method: "eth_call", params: [{ to: CONTRACT, data: SEL.getTask + BigInt(1).toString(16).padStart(64, "0") }, "latest"] },
];
const bres = await (async () => {
  for (const endpoint of RPCS) {
    try {
      const r = await fetch(endpoint, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(batch), signal: AbortSignal.timeout(30_000) });
      if (!r.ok) continue;
      const data = await r.json();
      if (Array.isArray(data) && data.length === 3 && data.every((x) => !x.error)) return data.sort((a, b) => a.id - b.id).map((x) => x.result);
    } catch (_) { /* try next */ }
  }
  throw new Error("All RPC endpoints failed for the batch");
})();
const version = decodeString(bres[0]);
const nextTaskId = Number(BigInt(bres[1]));
const task1 = decodeTask(bres[2]);
check("VERSION() is SICEscrow-0.3.0", version === "SICEscrow-0.3.0", version);
check("nextTaskId() is at least 5 (tasks 1–4 exist)", nextTaskId >= 5, String(nextTaskId));

const expected = { 1: 1000000, 2: 5000000, 3: 5000000, 4: 5000000 };
for (let id = 1; id <= 4; id++) {
  const raw = await rpcWithFallback("eth_call", [{ to: CONTRACT, data: SEL.getTask + BigInt(id).toString(16).padStart(64, "0") }, "latest"]);
  const t = decodeTask(raw);
  const snap = snapshot[String(id)];
  check(`task ${id}: Accepted and amount reset to 0`, t.status === 5 && t.amount === 0n, `status=${STATUS[t.status]} amount=${t.amount}`);
  check(`task ${id}: posted snapshot = ${expected[id] / 1e6} USDC`, snap && snap.amountBaseUnits === String(expected[id]), snap ? snap.amountBaseUnits : "missing");
  check(`task ${id}: getTask.deadline equals TaskPosted snapshot`, t.deadline === snap.deadline && t.specHash === snap.specHash, `${t.deadline} vs ${snap.deadline}`);
  const logs = await rpc("eth_getLogs", [{ address: CONTRACT, fromBlock: "0x" + snap.blockNumber.toString(16), toBlock: "0x" + snap.blockNumber.toString(16), topics: [TASK_POSTED, "0x" + BigInt(id).toString(16).padStart(64, "0")] }], "https://base-rpc.publicnode.com");
  const log = logs[0];
  const lw = log ? decodeWords(log.data) : null;
  const logAmount = lw ? BigInt("0x" + lw(0)) : 0n;
  check(`task ${id}: TaskPosted log at block ${snap.blockNumber} still decodes to ${expected[id] / 1e6} USDC`, !!log && logAmount === BigInt(snap.amountBaseUnits), log ? String(logAmount) : "no log");
  check(`task ${id}: TaskPosted log deadline matches snapshot`, !!log && Number(BigInt("0x" + lw(1))) === snap.deadline);
  check(`task ${id}: TaskPosted log specHash matches snapshot`, !!log && "0x" + lw(2) === snap.specHash);
}
check("task 1 is Accepted and amount 0 in direct call", task1.status === 5 && task1.amount === 0n);
console.log(`\nChecked ${checks} conditions at Base block ${block}. ${failures === 0 ? "ALL PASS" : failures + " FAILURES"}`);
process.exit(failures ? 1 : 0);
