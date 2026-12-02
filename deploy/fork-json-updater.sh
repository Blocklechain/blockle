#!/usr/bin/env bash
# Refresh /opt/blockle/web/fork.json from the live BLOCK node so the site's
# fork countdowns show the real block height. Run once a minute from cron.
#
# Emits the original top-level fields unchanged (the 53,000 cross-algo rule)
# so an un-updated fork.html keeps working, plus one entry per UPCOMING
# consensus flag day under "upcoming".
#
# AND IT MEASURES THE BLOCK RATE. The page used to turn blocks-remaining into
# days at the 600s target spacing. The chain does not run at 600s — it has been
# averaging ~20s — so a countdown to an upgrade deadline was overstating the
# time left by about thirty times. An operator reading "~26 days" when they had
# under a day is worse than no estimate at all, so the rate is sampled between
# runs and the ETA comes from what the chain is actually doing.
set -euo pipefail

OUT="${FORK_JSON_OUT:-/opt/blockle/web/fork.json}"
STATE="${FORK_RATE_STATE:-/opt/blockle/.fork-rate}"
RPC="${BLOCKLE_RPC:-http://127.0.0.1:9790/}"
ACT_DEFAULT=53000
KASPA_FIX_HEIGHT=115000

RESP="$(curl -s --max-time 8 -H 'content-type: application/json' \
  -d '{"jsonrpc":"1.0","id":"fork","method":"getblockchaininfo","params":[]}' \
  "$RPC" 2>/dev/null || true)"

python3 - "$RESP" "$ACT_DEFAULT" "$KASPA_FIX_HEIGHT" "$STATE" > "$OUT.tmp" <<'PY' && mv "$OUT.tmp" "$OUT"
import sys, json, time, os

raw, act_default, kaspa_fix, state_path = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
try:
    d = json.loads(raw).get("result", {}) or {}
except Exception:
    d = {}

height = d.get("blocks")
# `getblockchaininfo` carries the sync view; absent means an older node, and
# then we assume synced so the countdown still works rather than going blank.
synced = d.get("synced")
if synced is None:
    ibd = d.get("initialblockdownload")
    synced = (not ibd) if ibd is not None else True
act = d.get("cross_algo_activation_height", act_default)
rem = d.get("cross_algo_blocks_remaining")
active = d.get("cross_algo_active")
now = int(time.time())

# ---- measured block rate, sampled between cron runs -----------------------
# Kept as an exponential moving average so one slow minute does not swing the
# estimate, and only updated when at least a minute and one block have passed.
rate = None  # blocks per second
prev = {}
try:
    with open(state_path) as f:
        prev = json.load(f)
except Exception:
    prev = {}

# ONLY SAMPLE AT THE TIP. This measures how fast the LOCAL height advances,
# which is the network block rate only when the node is already synced. After a
# restart the node downloads the backlog it missed, and one 60-second window
# then shows tens of blocks — which published 4.2 s/block and turned a ~30 hour
# countdown into "~3h" on the upgrade banner. Understating a consensus deadline
# is the one direction that actually hurts, so a sample is taken only when the
# node says it is at the tip, and anything implying faster than 2 s/block is
# discarded as a catch-up artefact rather than averaged in.
MIN_SPACING_S = 2.0
if height is not None:
    ph, pt, pr = prev.get("height"), prev.get("ts"), prev.get("rate")
    rate = pr
    if not synced:
        pass  # keep the last good rate; do not learn from catch-up
    elif ph is not None and pt is not None and now - pt >= 60 and height > ph:
        sample = (height - ph) / float(now - pt)
        if sample <= 1.0 / MIN_SPACING_S:
            rate = sample if pr is None else (0.7 * pr + 0.3 * sample)
    elif ph is not None and height < ph:
        rate = None  # reorg or a fresh datadir: start over rather than average
    try:
        with open(state_path, "w") as f:
            json.dump({"height": height, "ts": now, "rate": rate}, f)
    except Exception:
        pass

def eta_seconds(blocks):
    if not blocks or not rate or rate <= 0:
        return None
    return int(blocks / rate)

if height is not None:
    if rem is None:
        rem = max(0, act - height)
    if active is None:
        active = height >= act

out = {
    # Unchanged, so the existing page keeps rendering during a partial deploy.
    "height": height,
    "activation_height": act,
    "blocks_remaining": rem,
    "active": active,
    "updated": now,
    # Measured, not assumed. null until two samples exist.
    "blocks_per_second": round(rate, 5) if rate else None,
    "upcoming": [],
}

if height is not None:
    remaining = max(0, kaspa_fix - height)
    out["upcoming"].append({
        "id": "kaspa-commitment-fix",
        "title": "Kaspa coinbase commitment fix",
        "activation_height": kaspa_fix,
        "blocks_remaining": remaining,
        "active": height >= kaspa_fix,
        "eta_seconds": eta_seconds(remaining),
        "min_version": "1.1.6",
    })

print(json.dumps(out))
PY
