#!/usr/bin/env node
/**
 * Rebuild posted-amounts.json from TaskPosted(uint256,address,uint256,uint64,bytes32,uint16) logs.
 *
 * Public Base RPCs limit eth_getLogs block ranges (publicnode: 50k), so this scans in chunks.
 *   node build-amounts.mjs
 * Env: BASE_RPC_URL (optional dedicated RPC), START_BLOCK (default: first TaskPosted block for this deployment).
 * No dependencies; Node 20+.
 */
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const RPC = process.env.BASE_RPC_URL || "https://base-rpc.publicnode.com";
const START_BLOCK = Number(process.env.START_BLOCK || 65_900_690);
const CHUNK = 50_000;
const CONTRACT = "0x6a156bb17046cb941b79ac7691b242163f98a472";
const TASK_POSTED = "0x07de8ee6900cae3cc430b65d983b76e725019e9352ace666ad09cfbafe5c0c96";
const OUT = path.join(HERE, "posted-amounts.json");

async function rpc(method, params) {
  const res = await fetch(RPC, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    signal: AbortSignal.timeout(120_000),
  });
  if (!res.ok) throw new Error(`HTTP ${res.status} from ${new URL(RPC).host}`);
  const j = await res.json();
  if (j.error) throw new Error(j.error.message || JSON.stringify(j.error));
  return j.result;
}
function word(hex, i) { return hex.slice(2 + i * 64, 2 + (i + 1) * 64); }

async function main() {
  const latest = Number(BigInt(await rpc("eth_blockNumber", [])));
  console.log(`Scanning TaskPosted logs on ${new URL(RPC).host}: ${START_BLOCK} → ${latest}, ${CHUNK}-block chunks`);
  const found = new Map();
  for (let from = START_BLOCK; from <= latest; from += CHUNK) {
    const to = Math.min(latest, from + CHUNK - 1);
    let logs;
    let attempt = 0;
    while (true) {
      try {
        logs = await rpc("eth_getLogs", [{ address: CONTRACT, fromBlock: "0x" + from.toString(16), toBlock: "0x" + to.toString(16), topics: [TASK_POSTED] }]);
        break;
      } catch (e) {
        if (++attempt >= 4) throw e;
        console.log(`retry (${attempt}) ${from}-${to}: ${e.message}`);
        await new Promise((r) => setTimeout(r, 800 * attempt));
      }
    }
    for (const l of logs) {
      const d = l.data.slice(2);
      const id = Number(BigInt(l.topics[1]));
      found.set(id, {
        id,
        amountBaseUnits: BigInt("0x" + word(l.data, 0)).toString(),
        amountUSDC: (Number(BigInt("0x" + word(l.data, 0))) / 1e6).toString(),
        deadline: Number(BigInt("0x" + word(l.data, 1))),
        specHash: "0x" + word(l.data, 2),
        feeBps: Number(BigInt("0x" + word(l.data, 3))),
        poster: "0x" + l.topics[2].slice(-40),
        txHash: l.transactionHash,
        blockNumber: Number(BigInt(l.blockNumber)),
        logIndex: Number(BigInt(l.logIndex)),
      });
    }
    if ((from - START_BLOCK) % 500_000 === 0) console.log(`  scanned to ${to} (${found.size} logs)`);
  }
  const obj = {};
  for (const id of [...found.keys()].sort((a, b) => a - b)) obj[String(id)] = found.get(id);
  fs.writeFileSync(OUT, JSON.stringify(obj, null, 2) + "\n");
  console.log(`Wrote ${OUT} (${found.size} TaskPosted logs).`);
}
main().catch((e) => { console.error(e); process.exit(1); });
