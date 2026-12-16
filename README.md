# SIC Task Board

A **read-only** page that shows SIC tasks straight from Base mainnet.

- No wallet connect, no keys, no backend, no tracking, no build step.
- Plain HTML/CSS/ES modules; host it on GitHub Pages as-is.
- Reads the SICEscrow contract at `0x6a156bb17046cb941b79ac7691b242163f98a472` (chain 8453) through public JSON-RPC.
- It is intentionally a static snapshot of read calls — not a UI for claiming tasks.

**Live preview (GitHub Pages on the fork):** <https://723827783-stack.github.io/sic-escrow/>

## Run locally

From this folder:

```sh
python3 -m http.server 8000
# open http://localhost:8000/
```

Or serve the repo root and open `/examples/task-board/`.

An RPC can be overridden for testing with the query parameter `?rpc=https%3A%2F%2F...` (must be HTTPS).

## Deploy a preview on GitHub Pages

The folder is a complete static site: no build step, and all URLs are relative. GitHub's branch-source setting only accepts `/` or `/docs` as the folder, not an arbitrary subfolder like `examples/task-board/`, so the preview for this PR is served from a small `gh-pages` branch that contains **the same files at its root**:

```sh
# from the repo root after checking out this PR
git subtree split --prefix examples/task-board -b gh-pages-export
git push origin gh-pages-export:gh-pages
# GitHub → Settings → Pages → Source: Deploy from a branch → gh-pages / (root)
```

Then open `https://<user>.github.io/<repo>/` — for this PR:
<https://723827783-stack.github.io/sic-escrow/>.
Alternatively copy this folder into a separate repository, or serve it with any static host (Cloudflare Pages, Netlify, etc.).

The `gh-pages` branch is only a mirror of `examples/task-board/` for the live preview; the reviewed source is in this folder on the PR branch.

## What the page reads

| What | How |
|---|---|
| Task count | `nextTaskId()` (ids are `1 … nextTaskId-1`) |
| Task fields | `getTask(id)` for every id: poster, worker, amount, deadline, postedAt, submittedAt, feeBpsSnapshot, status, specHash, resultHash, disputeReasonHash |
| Contract version | `VERSION()` (`SICEscrow-0.3.0`) |
| Original posted amount | `TaskPosted` event logs (see below) |

Every refresh makes **two batched JSON-RPC requests** for 4 tasks: one batch for chain id / block number / `nextTaskId` / `VERSION`, and one batch for all `getTask` calls (chunks of 24 when there are more tasks). It then automatically refreshes once a minute while the tab is visible.

### Why there is a `Posted` amount snapshot

`getTask(id).amount` is the **remaining escrow**. `_close()` sets `task.amount = 0`, so every Accepted/Refunded/Resolved task returned amount 0 from `getTask`.

To still show an **amount in USDC** for historical tasks, the page uses the original amount from the on-chain `TaskPosted` event:

```solidity
event TaskPosted(uint256 indexed taskId, address indexed poster, uint256 amount, uint64 deadline, bytes32 specHash, uint16 feeBpsSnapshot);
```

`posted-amounts.json` is a checked-in snapshot derived only from those logs:

| task | amount | block | TaskPosted tx |
|---|---:|---:|---|
| 1 | 1 USDC | 65900690 | `0xa240af38…01481e` |
| 2 | 5 USDC | 66472371 | `0x8ea6660e…106bb5` |
| 3 | 5 USDC | 66472377 | `0xf2904ece…a3122` |
| 4 | 5 USDC | 66472498 | `0x661c1515…d868f` |

For an open task (non-zero live `amount`) the page always shows the live `getTask` amount. The snapshot only supplies the original amount for tasks whose live amount has been zeroed. New tasks appear without needing a snapshot change; to refresh the snapshot after more tasks are posted, run:

```sh
node build-amounts.mjs
```

The snapshot has no API-key dependency; `build-amounts.mjs` scans `TaskPosted` logs from the first post block (65,900,690) to the latest block in 50,000-block chunks against a public Base RPC and writes the JSON file. Use a dedicated RPC (and `BASE_RPC_URL=...`) if you want to regenerate it quickly without public limits.

### Status mapping

Status enum from the contract: 0 None · 1 Open · 2 Assigned · 3 Submitted · 4 Disputed · 5 Accepted · 6 Refunded · 7 Resolved · 8 Cancelled.
Open tasks get a green-accent card; assigned / submitted / disputed get blue; terminal statuses are muted.

## Verify against the live contract

You need Node 20+ (no npm install):

```sh
node verify.mjs
```

It checks:

- Base mainnet chain id is 8453, and the contract's `VERSION()` is `SICEscrow-0.3.0`;
- `nextTaskId()` is at least 5, so tasks 1–4 exist;
- tasks 1–4 are `Accepted`, their live `amount` is 0 (paid/closed), and their `deadline` / `specHash` match the `TaskPosted` snapshot;
- the four `TaskPosted` logs at their recorded blocks still decode to **1 / 5 / 5 / 5 USDC** and the same deadlines / specHash values;
- `posted-amounts.json` matches those decoded log values.

Manual check:

1. Open the page and compare the summary with `verify.mjs` output (4 tasks, 0 open, 4 closed, 16.00 USDC originally posted).
2. Open the contract on [BaseScan](https://basescan.org/address/0x6a156bb17046cb941b79ac7691b242163f98a472#readContract), call `nextTaskId` (5), `getTask(1)` (Accepted, amount 0) and `VERSION` (`SICEscrow-0.3.0`).
3. Open one `TaskPosted tx` from a card; the event data contains the original amount shown on the card.

## Failure handling

- RPC calls use a 12 s timeout, automatic failover between `mainnet.base.org` and `base-rpc.publicnode.com`, and bounded retry/backoff (4 attempts across both endpoints).
- All calls in a refresh are sent as JSON-RPC batches, not one HTTP request per field.
- On failure the page keeps the last successful read (if any) and shows the error plus a retry button. The copy button is local only.
- The page has no interval when the tab is hidden; it refreshes immediately when the tab becomes visible again.

## Files

| File | Purpose |
|---|---|
| `index.html` | Semantic page structure; accessible controls, noscript fallback |
| `styles.css` | Dark/teal visual system, responsive 1/2/3-column cards |
| `app.js` | Zero-dependency ABI decode + batched JSON-RPC client + rendering |
| `posted-amounts.json` | Checked-in `TaskPosted` log snapshot for historical posted amounts |
| `verify.mjs` | Live-contract verification (no dependencies) |
| `build-amounts.mjs` | Rebuild `posted-amounts.json` from `TaskPosted` logs |

## Notes and limits

- This is a plain read-only viewer; it does not write, claim, or submit anything.
- Public RPC return times vary; the "Last read" line is the browser's local time (`… UTC` shown).
- The snapshot is a build-time artifact; a task that closes after the snapshot is taken will still show its live amount (now zero) if it was not in the snapshot. Run `build-amounts.mjs` to refresh, or use the `TaskPosted` tx link where available.
- No cookies, no analytics, no images loaded from third parties.
- MIT licensed, same as the parent repository.
