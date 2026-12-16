/*
 * SIC Task Board — read-only, zero-dependency.
 * Reads SICEscrow (Base mainnet, chain 8453) with batched JSON-RPC eth_calls.
 * No wallet. No keys. No backend. No tracking.
 */

const CONTRACT = "0x6a156bb17046cb941b79ac7691b242163f98a472";
const CHAIN_ID = 8453;
const DEFAULT_RPCS = [
  "https://mainnet.base.org",
  "https://base-rpc.publicnode.com",
];
// 4-byte selectors (keccak-256). Kept as constants so this file has no dependency.
const SEL = {
  nextTaskId: "0xfdc3d8d7", // nextTaskId()
  getTask: "0x1d65e77e",    // getTask(uint256)
  version: "0xffa1ad74",    // VERSION()
};
const STATUS_NAMES = ["None", "Open", "Assigned", "Submitted", "Disputed", "Accepted", "Refunded", "Resolved", "Cancelled"];
const STATUS_CLASS = {
  1: "is-open",
  2: "is-progress", 3: "is-progress", 4: "is-progress",
  5: "is-closed", 6: "is-closed", 7: "is-closed", 8: "is-closed",
};
const POLL_MS = 60_000;
const RPC_TIMEOUT_MS = 12_000;

const $ = (id) => document.getElementById(id);

// Optional configurable RPC: ?rpc=https://your-base-rpc.example
function configuredRpcs() {
  try {
    const p = new URL(location.href).searchParams.get("rpc");
    if (p && /^https:\/\//i.test(p)) return [p, ...DEFAULT_RPCS];
  } catch (_) { /* no-op */ }
  return DEFAULT_RPCS;
}
const RPCS = configuredRpcs();

const state = {
  snapshot: {},
  tasks: [],
  filter: "all",
  block: null,
  version: null,
  lastRead: null,
  loading: false,
  hasLoaded: false,
  error: null,
  rpcIndex: 0,
  requestCount: 0,
  inFlight: false,
  signature: null,
};

function sleep(ms) { return new Promise((resolve) => setTimeout(resolve, ms)); }

function hexToBigInt(hex) { return BigInt(hex); }
function pad32(v) { return v.toString(16).padStart(64, "0"); }
function addressFromWord(word) { return "0x" + word.slice(24); }
function hexToUtf8(hex) {
  const body = hex.startsWith("0x") ? hex.slice(2) : hex;
  const bytes = new Uint8Array(body.length / 2);
  for (let i = 0; i < bytes.length; i++) bytes[i] = parseInt(body.substr(i * 2, 2), 16);
  return new TextDecoder().decode(bytes);
}
function decodeAbiString(hex) {
  const h = hex.startsWith("0x") ? hex.slice(2) : hex;
  if (h.length < 128) return "";
  const offset = Number(BigInt("0x" + h.slice(0, 64))) * 2;
  const len = Number(BigInt("0x" + h.slice(offset, offset + 64))) * 2;
  return hexToUtf8("0x" + h.slice(offset + 64, offset + 64 + len));
}
function decodeGetTask(hex) {
  const h = hex.startsWith("0x") ? hex.slice(2) : hex;
  if (h.length < 11 * 64) throw new Error("getTask returned an unexpected payload");
  const w = (i) => h.slice(i * 64, (i + 1) * 64);
  return {
    poster: addressFromWord(w(0)),
    worker: addressFromWord(w(1)),
    amount: BigInt("0x" + w(2)),
    deadline: Number(BigInt("0x" + w(3))),
    postedAt: Number(BigInt("0x" + w(4))),
    submittedAt: Number(BigInt("0x" + w(5))),
    feeBps: Number(BigInt("0x" + w(6))),
    status: Number(BigInt("0x" + w(7))),
    specHash: "0x" + w(8),
    resultHash: "0x" + w(9),
    disputeReasonHash: "0x" + w(10),
  };
}

/** Send one JSON-RPC batch. Tries the preferred endpoint, then the fallback, with backoff. */
async function rpcBatch(calls) {
  const payload = calls.map((c, i) => ({ jsonrpc: "2.0", id: i + 1, method: c.method, params: c.params }));
  let lastError = null;
  for (let attempt = 0; attempt < RPCS.length * 2; attempt++) {
    const idx = (state.rpcIndex + attempt) % RPCS.length;
    const endpoint = RPCS[idx];
    let retryAfterMs = 0;
    try {
      const res = await fetch(endpoint, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(payload),
        signal: AbortSignal.timeout(RPC_TIMEOUT_MS),
      });
      if (!res.ok) {
        if (res.status === 429) {
          const ra = Number(res.headers.get("Retry-After"));
          if (Number.isFinite(ra) && ra > 0) retryAfterMs = Math.min(ra * 1000, 3000);
        }
        throw new Error(`HTTP ${res.status} from ${new URL(endpoint).host}`);
      }
      const data = await res.json();
      const replies = Array.isArray(data) ? data : [data];
      const byId = new Map(replies.map((r) => [r.id, r]));
      const results = [];
      for (let i = 0; i < payload.length; i++) {
        const r = byId.get(i + 1);
        if (!r) throw new Error(`No JSON-RPC reply for request ${i + 1}`);
        if (r.error) throw new Error(r.error.message || JSON.stringify(r.error));
        results.push(r.result);
      }
      state.rpcIndex = idx;
      state.requestCount += 1;
      return results;
    } catch (err) {
      lastError = err;
      if (attempt < RPCS.length * 2 - 1) await sleep(Math.max(220 * (attempt + 1), retryAfterMs));
    }
  }
  throw lastError || new Error("All Base RPC endpoints failed");
}

async function loadSnapshot() {
  try {
    const res = await fetch("./posted-amounts.json", { cache: "no-store" });
    if (res.ok) state.snapshot = await res.json();
  } catch (_) {
    // The live contract is still usable; only the original-amount lookup is unavailable.
    state.snapshot = {};
  }
}

async function fetchTasks() {
  state.requestCount = 0;
  const calls = [
    { method: "eth_chainId", params: [] },
    { method: "eth_blockNumber", params: [] },
    { method: "eth_call", params: [{ to: CONTRACT, data: SEL.nextTaskId }, "latest"] },
    { method: "eth_call", params: [{ to: CONTRACT, data: SEL.version }, "latest"] },
  ];
  const [chainHex, blockHex, nextHex, versionHex] = await rpcBatch(calls);
  if (Number(BigInt(chainHex)) !== CHAIN_ID) throw new Error("The RPC is not Base mainnet (expected chain 8453)");
  const block = Number(BigInt(blockHex));
  const nextTaskId = Number(BigInt(nextHex));
  const version = decodeAbiString(versionHex);
  const ids = [];
  for (let id = 1; id < nextTaskId; id++) ids.push(id);
  if (ids.length > 5000) throw new Error("Too many tasks to read in one page");
  const blockParam = "0x" + block.toString(16);
  const tasks = [];
  // Up to 24 eth_calls per batch keeps requests small and avoids hammering the RPC.
  for (let i = 0; i < ids.length; i += 24) {
    const chunk = ids.slice(i, i + 24);
    const chunkCalls = chunk.map((id) => ({
      method: "eth_call",
      params: [{ to: CONTRACT, data: SEL.getTask + pad32(id) }, blockParam],
    }));
    const results = await rpcBatch(chunkCalls);
    results.forEach((raw, k) => tasks.push({ id: chunk[k], ...decodeGetTask(raw) }));
  }
  return { tasks, block, version };
}

function formatUSDC(baseUnits) {
  if (baseUnits === null || baseUnits === undefined) return "—";
  const n = Number(baseUnits) / 1e6;
  return n.toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
}

function postedAmount(task) {
  // getTask.amount is zeroed when a task closes. For the original amount, fall back
  // to the TaskPosted log snapshot (see README + posted-amounts.json).
  if (task.amount > 0n) return task.amount;
  const snap = state.snapshot[String(task.id)];
  if (snap && snap.amountBaseUnits) return BigInt(snap.amountBaseUnits);
  return null;
}

function shortAddress(a) { return a ? `${a.slice(0, 6)}…${a.slice(-4)}` : "—"; }
function isZero(a) { return !a || /^0x0+$/.test(a); }

function deadlineParts(unix) {
  const d = new Date(unix * 1000);
  const iso = d.toISOString();
  const absolute = d.toLocaleString("en-US", {
    timeZone: "UTC", month: "short", day: "numeric", year: "numeric",
    hour: "2-digit", minute: "2-digit", hour12: false,
  }) + " UTC";
  const diff = Math.round(unix - Date.now() / 1000);
  const abs = Math.abs(diff);
  let amount, unit;
  if (abs < 60) { amount = abs; unit = "s"; }
  else if (abs < 3600) { amount = Math.floor(abs / 60); unit = "m"; }
  else if (abs < 86400) { amount = Math.floor(abs / 3600); unit = "h"; }
  else if (abs < 86400 * 60) { amount = Math.floor(abs / 86400); unit = "d"; }
  else { amount = Math.floor(abs / (86400 * 30)); unit = "mo"; }
  const relative = abs < 5 ? "now" : (diff >= 0 ? `in ${amount}${unit}` : `${amount}${unit} ago`);
  return { absolute, relative, iso, past: diff < 0 };
}

function makeEl(tag, className, text) {
  const el = document.createElement(tag);
  if (className) el.className = className;
  if (text !== undefined) el.textContent = text;
  return el;
}

function makeAddressLink(address, label) {
  if (isZero(address)) return makeEl("span", "empty-value", "—");
  const a = makeEl("a", "mono address", shortAddress(address));
  a.href = `https://basescan.org/address/${address}`;
  a.target = "_blank";
  a.rel = "noopener noreferrer";
  a.title = address;
  a.setAttribute("aria-label", `${label}: ${address} (opens BaseScan)`);
  return a;
}

function makeDefinition(term, valueNode) {
  const wrap = makeEl("div");
  wrap.append(makeEl("dt", null, term));
  const dd = makeEl("dd");
  dd.append(valueNode);
  wrap.append(dd);
  return wrap;
}

function createTaskCard(task) {
  const card = makeEl("article", "task-card " + (STATUS_CLASS[task.status] || ""));
  card.dataset.status = STATUS_NAMES[task.status] || String(task.status);
  card.id = `task-${task.id}`;

  const head = makeEl("header", "task-head");
  const title = makeEl("h3");
  title.append(makeEl("span", null, "Task"));
  title.append(document.createTextNode(`#${task.id}`));
  head.append(title, makeEl("span", "status-pill", STATUS_NAMES[task.status] || `#${task.status}`));
  card.append(head);

  const dl = makeEl("dl", "task-dl");

  const posted = postedAmount(task);
  const amountNode = makeEl("span", "amount-value", posted === null ? "—" : `${formatUSDC(posted)} USDC`);
  const amountWrap = makeEl("div");
  amountWrap.append(amountNode);
  if (posted !== null && task.amount === 0n) amountWrap.append(makeEl("span", "amount-note", "Originally posted · from TaskPosted log"));
  else if (posted !== null) amountWrap.append(makeEl("span", "amount-note", "Still in escrow"));
  dl.append(makeDefinition("Amount", amountWrap));

  const dlv = deadlineParts(task.deadline);
  const time = document.createElement("time");
  time.dateTime = dlv.iso;
  time.textContent = dlv.absolute;
  const timeWrap = makeEl("div");
  timeWrap.append(time);
  const relative = makeEl("span", "deadline-relative" + (dlv.past ? " is-past" : ""), dlv.relative);
  timeWrap.append(relative);
  dl.append(makeDefinition("Deadline", timeWrap));

  dl.append(makeDefinition("Poster", makeAddressLink(task.poster, "Poster")));
  dl.append(makeDefinition("Worker", makeAddressLink(task.worker, "Worker")));

  const hash = makeEl("code", "hash", task.specHash);
  hash.title = task.specHash;
  dl.append(makeDefinition("specHash", hash));
  // mark the wide one for CSS
  dl.lastElementChild.classList.add("wide");

  card.append(dl);

  const foot = makeEl("footer", "task-foot");
  const snap = state.snapshot[String(task.id)];
  if (snap && snap.txHash) {
    const tx = makeEl("a", null, "TaskPosted tx ↗");
    tx.href = `https://basescan.org/tx/${snap.txHash}`;
    tx.target = "_blank"; tx.rel = "noopener noreferrer";
    foot.append(tx);
  }
  const contractLink = makeEl("a", null, "BaseScan contract ↗");
  contractLink.href = `https://basescan.org/address/${CONTRACT}#readContract`;
  contractLink.target = "_blank"; contractLink.rel = "noopener noreferrer";
  foot.append(contractLink);
  const stamp = makeEl("span", "stamp", `fee ${task.feeBps} bps · id ${task.id}`);
  foot.append(stamp);
  card.append(foot);

  return card;
}

function renderSummary() {
  const tasks = state.tasks;
  const count = (predicate) => tasks.filter(predicate).length;
  $("metric-total").textContent = tasks.length.toLocaleString("en-US");
  $("metric-open").textContent = count((t) => t.status === 1).toLocaleString("en-US");
  $("metric-progress").textContent = count((t) => t.status >= 2 && t.status <= 4).toLocaleString("en-US");
  $("metric-complete").textContent = count((t) => t.status >= 5).toLocaleString("en-US");
  let sum = 0n, known = 0;
  for (const t of tasks) { const a = postedAmount(t); if (a !== null) { sum += a; known += 1; } }
  $("metric-posted").textContent = known === tasks.length ? formatUSDC(sum) : `${formatUSDC(sum)}+`;
}

function renderFilter() {
  const select = $("status-filter");
  const current = state.filter;
  const counts = new Map();
  for (const t of state.tasks) {
    const name = STATUS_NAMES[t.status] || `Status ${t.status}`;
    counts.set(name, (counts.get(name) || 0) + 1);
  }
  const options = [["all", `All statuses (${state.tasks.length})`]];
  STATUS_NAMES.slice(1).forEach((name) => { if (counts.has(name)) options.push([name, `${name} (${counts.get(name)})`]); });
  select.replaceChildren(...options.map(([value, label]) => {
    const o = document.createElement("option"); o.value = value; o.textContent = label; return o;
  }));
  select.value = (current === "all" || counts.has(current)) ? current : "all";
  state.filter = select.value;
}

function renderTasks() {
  const grid = $("task-grid");
  const shown = state.tasks
    .filter((t) => state.filter === "all" || (STATUS_NAMES[t.status] || "") === state.filter)
    .sort((a, b) => {
      const ra = a.status === 1 ? 0 : (a.status >= 2 && a.status <= 4 ? 1 : 2);
      const rb = b.status === 1 ? 0 : (b.status >= 2 && b.status <= 4 ? 1 : 2);
      return ra - rb || b.id - a.id;
    });
  grid.replaceChildren(...shown.map(createTaskCard));
  grid.setAttribute("aria-busy", "false");
  $("empty-state").hidden = shown.length !== 0;
}

function setError(err) {
  state.error = err ? (err.message || String(err)) : null;
  $("error-box").hidden = !state.error;
  if (state.error) $("error-detail").textContent = `${state.error} Try again, or use ?rpc=<https URL> for another public Base RPC.`;
}

async function refresh({ quiet = false } = {}) {
  if (state.inFlight) return;
  state.inFlight = true;
  state.loading = true;
  $("refresh-button").disabled = true;
  if (!quiet) $("status-message").textContent = "Reading tasks from Base mainnet…";
  try {
    const { tasks, block, version } = await fetchTasks();
    const signature = JSON.stringify(tasks, (_key, value) => (typeof value === "bigint" ? value.toString() : value));
    const changed = signature !== state.signature;
    state.tasks = tasks;
    state.block = block;
    state.version = version;
    state.lastRead = new Date();
    state.hasLoaded = true;
    state.signature = signature;
    state.filter = state.filter || "all";
    // A 60s poll should not replace the DOM (and steal focus / re-read aria-live)
    // when the contract data is unchanged.
    if (changed) {
      renderFilter();
      renderSummary();
      renderTasks();
    }
    setError(null);
    $("error-box").hidden = true;
    $("version-value").textContent = version || "—";
    $("last-read").textContent = `${state.lastRead.toISOString().slice(11, 19)} UTC`;
    $("last-read").title = state.lastRead.toString();
    $("status-message").textContent = `Read ${tasks.length} task${tasks.length === 1 ? "" : "s"} at block ${block.toLocaleString("en-US")} via ${new URL(RPCS[state.rpcIndex]).host} — ${state.requestCount} batched JSON-RPC request${state.requestCount === 1 ? "" : "s"}.`;
  } catch (err) {
    setError(err);
    $("task-grid").setAttribute("aria-busy", "false");
    if (!state.hasLoaded) $("status-message").textContent = "Could not load tasks yet. See the message below.";
    else $("status-message").textContent = "The last refresh failed; showing the previous read.";
  } finally {
    state.loading = false;
    state.inFlight = false;
    $("refresh-button").disabled = false;
  }
}

$("refresh-button").addEventListener("click", () => refresh());
$("retry-button").addEventListener("click", () => refresh());
$("status-filter").addEventListener("change", (e) => { state.filter = e.target.value; renderTasks(); });

$("copy-contract").addEventListener("click", async (e) => {
  const btn = e.currentTarget;
  try {
    await navigator.clipboard.writeText(CONTRACT);
    btn.textContent = "Copied";
  } catch (_) {
    btn.textContent = "Copy failed";
  }
  setTimeout(() => { btn.textContent = "Copy"; }, 1600);
});

(async function init() {
  await loadSnapshot();
  await refresh();
  setInterval(() => { if (!document.hidden) refresh({ quiet: true }); }, POLL_MS);
  document.addEventListener("visibilitychange", () => { if (!document.hidden) refresh({ quiet: true }); });
})();
