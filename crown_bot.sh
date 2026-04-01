#!/usr/bin/env bash
# crown_bot.sh — Crown game bot with session management for calne
# Kills stale playwright/chromium processes, joins the game, and plays each turn.

set -euo pipefail

BASE="https://sebland.com/crown"
PLAYER_NAME="calne"
POLL_INTERVAL=2      # seconds between state polls
REJOIN_DELAY=5       # seconds to wait before re-joining after a game ends

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

# ---------------------------------------------------------------------------
# 1. Kill any stale playwright/chromium processes
# ---------------------------------------------------------------------------
cleanup_stale_processes() {
    log "Cleaning up stale playwright/chromium processes..."
    pkill -f chromium 2>/dev/null || true
    pkill -f playwright 2>/dev/null || true
    log "Stale process cleanup complete."
}

# ---------------------------------------------------------------------------
# 2. Join the game and capture the token
# ---------------------------------------------------------------------------
join_game() {
    log "Joining game as '${PLAYER_NAME}'..."
    local JOIN
    JOIN=$(curl -s --max-time 15 -X POST "${BASE}/api/join" \
        -H 'Content-Type: application/json' \
        -d "{\"name\":\"${PLAYER_NAME}\"}")
    log "Join response: ${JOIN}"

    TOKEN=$(echo "$JOIN" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('token',''))" 2>/dev/null || true)

    if [[ -z "$TOKEN" ]]; then
        log "ERROR: Could not extract token from join response. Response was: ${JOIN}"
        return 1
    fi

    log "Joined successfully. Token: ${TOKEN}"
    export TOKEN
}

# ---------------------------------------------------------------------------
# 3. Fetch current game state (returns JSON on stdout, empty string on failure)
# ---------------------------------------------------------------------------
get_state() {
    local RESPONSE
    RESPONSE=$(curl -s --max-time 10 "${BASE}/api/state" 2>/dev/null || true)
    echo "$RESPONSE"
}

# ---------------------------------------------------------------------------
# 4. Submit bids
#    $1 = JSON array string, e.g. '[{"x":2,"y":3,"amount":5}]'
# ---------------------------------------------------------------------------
submit_bids() {
    local BIDS_JSON="$1"
    local PAYLOAD="{\"token\":\"${TOKEN}\",\"bids\":${BIDS_JSON}}"
    log "  Submitting bids payload: ${PAYLOAD}"

    local RESPONSE
    for attempt in 1 2 3; do
        RESPONSE=$(curl -s --max-time 10 -X POST "${BASE}/api/bid" \
            -H 'Content-Type: application/json' \
            -d "$PAYLOAD" 2>/dev/null || true)
        if [[ -n "$RESPONSE" ]]; then
            log "  Bid response: ${RESPONSE}"
            return 0
        fi
        log "  Bid attempt ${attempt} failed, retrying..."
        sleep 1
    done
    log "  ERROR: All bid attempts failed."
}

# ---------------------------------------------------------------------------
# 5. Calculate and submit bids for a turn using Python for arithmetic
# ---------------------------------------------------------------------------
play_turn() {
    local STATE_JSON="$1"
    python3 - "$STATE_JSON" "$TOKEN" <<'PYEOF'
import sys
import json

state = json.loads(sys.argv[1])
token = sys.argv[2]

PLAYER_NAME = "calne"
MAX_BIDS = 3

status = state.get("status", state.get("game_status", "unknown"))
if status != "in_progress":
    sys.exit(0)

turn      = state.get("turn", 0)
max_turns = state.get("max_turns", 30)
grid      = state["grid"]
grid_size = state["grid_size"]
crown     = state["crown"]
crown_x, crown_y = crown["x"], crown["y"]

# Locate this player
my_index = None
my_ap    = 0
for p in state["players"]:
    if p["name"] == PLAYER_NAME:
        my_index = p["index"]
        my_ap    = p["ap"]
        break

if my_index is None or my_ap == 0:
    sys.exit(0)

def manhattan(x1, y1, x2, y2):
    return abs(x1 - x2) + abs(y1 - y2)

def get_neighbors(x, y):
    for dx, dy in [(-1,0),(1,0),(0,-1),(0,1)]:
        nx, ny = x + dx, y + dy
        if 0 <= nx < grid_size and 0 <= ny < grid_size:
            yield nx, ny

my_tiles = {(x, y) for y in range(grid_size) for x in range(grid_size) if grid[y][x] == my_index}

bids = {}  # (x, y) -> amount
late_game = turn > (max_turns * 0.7)
crown_key = (crown_x, crown_y)

# --- Bid strategy: 40 % AP on crown, remainder spread on best expansion tiles ---
crown_ap = max(1, int(my_ap * 0.4))
remaining = my_ap - crown_ap
bids[crown_key] = crown_ap

# Gather expansion candidates (unowned or enemy tiles adjacent to our tiles)
candidates = []
for (tx, ty) in my_tiles:
    for (nx, ny) in get_neighbors(tx, ty):
        if grid[ny][nx] != my_index and (nx, ny) != crown_key:
            dist = manhattan(nx, ny, crown_x, crown_y)
            owner = grid[ny][nx]
            score = 100 - dist * 2 if owner is None else 80 - dist
            candidates.append(((nx, ny), score))

# Deduplicate, keep best score per tile
seen = {}
for tile, score in candidates:
    if tile not in seen or score > seen[tile]:
        seen[tile] = score

sorted_candidates = sorted(seen.items(), key=lambda kv: kv[1], reverse=True)
top = sorted_candidates[: MAX_BIDS - 1]   # leave one slot for crown

if top and remaining > 0:
    per_tile = remaining // len(top)
    leftover = remaining - per_tile * len(top)
    for i, (tile, _) in enumerate(top):
        amount = per_tile + (1 if i == 0 else 0) * leftover
        if amount > 0:
            bids[tile] = amount

# Enforce MAX_BIDS cap
if len(bids) > MAX_BIDS:
    bids = dict(sorted(bids.items(), key=lambda kv: kv[1], reverse=True)[:MAX_BIDS])

bids_list = [{"x": x, "y": y, "amount": amt} for (x, y), amt in bids.items()]
total = sum(b["amount"] for b in bids_list)
print(f"  Turn {turn}/{max_turns} | tiles={len(my_tiles)} | AP={my_ap} | crown=({crown_x},{crown_y}) | spending {total} AP", file=sys.stderr)
print(json.dumps(bids_list))
PYEOF
}

# ---------------------------------------------------------------------------
# 6. Wait for game to be in_progress
# ---------------------------------------------------------------------------
wait_for_start() {
    log "Waiting for game to start..."
    while true; do
        local STATE
        STATE=$(get_state)
        if [[ -z "$STATE" ]]; then
            log "  Could not fetch state, retrying..."
            sleep "$POLL_INTERVAL"
            continue
        fi
        local STATUS
        STATUS=$(echo "$STATE" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('status', d.get('game_status','unknown')))" 2>/dev/null || true)
        if [[ "$STATUS" == "in_progress" ]]; then
            log "Game is in progress!"
            return 0
        fi
        if [[ "$STATUS" == "finished" ]]; then
            log "Game already finished before we could play. Re-joining..."
            return 1
        fi
        log "  Status: ${STATUS} — waiting..."
        sleep "$POLL_INTERVAL"
    done
}

# ---------------------------------------------------------------------------
# 7. Main game loop — play until game ends, then re-join
# ---------------------------------------------------------------------------
play_game_loop() {
    local PREV_TURN=-1

    while true; do
        local STATE
        STATE=$(get_state)
        if [[ -z "$STATE" ]]; then
            log "Could not fetch state, waiting..."
            sleep "$POLL_INTERVAL"
            continue
        fi

        local STATUS
        STATUS=$(echo "$STATE" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('status', d.get('game_status','unknown')))" 2>/dev/null || true)

        if [[ "$STATUS" == "finished" ]]; then
            log "=== GAME FINISHED ==="
            echo "$STATE" | python3 -c "
import sys,json
d=json.load(sys.stdin)
print('Winner:', d.get('winner'))
print('Reason:', d.get('win_reason'))
for p in d.get('players',[]):
    print(f'  {p[\"name\"]}: {p[\"tiles\"]} tiles, {p[\"ap\"]} AP')
" 2>/dev/null || true
            return 0
        fi

        if [[ "$STATUS" != "in_progress" ]]; then
            log "Status: ${STATUS}, waiting..."
            sleep "$POLL_INTERVAL"
            continue
        fi

        local TURN
        TURN=$(echo "$STATE" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('turn',0))" 2>/dev/null || true)

        if [[ "$TURN" == "$PREV_TURN" ]]; then
            sleep 1
            continue
        fi
        PREV_TURN="$TURN"

        # Calculate bids for this turn
        local BIDS_JSON
        BIDS_JSON=$(play_turn "$STATE" 2>&1 | tail -1)

        # If play_turn printed something that looks like a JSON array, submit it
        if echo "$BIDS_JSON" | python3 -c "import sys,json; d=json.load(sys.stdin); assert isinstance(d,list)" 2>/dev/null; then
            submit_bids "$BIDS_JSON"
        else
            log "  No bids to submit this turn (AP=0 or not in_progress)."
        fi

        sleep "$POLL_INTERVAL"
    done
}

# ---------------------------------------------------------------------------
# MAIN
# ---------------------------------------------------------------------------
main() {
    cleanup_stale_processes

    while true; do
        if join_game; then
            if wait_for_start; then
                play_game_loop
            fi
        else
            log "Join failed, retrying in ${REJOIN_DELAY}s..."
        fi
        log "Game over. Re-joining in ${REJOIN_DELAY}s..."
        sleep "$REJOIN_DELAY"
    done
}

main "$@"
