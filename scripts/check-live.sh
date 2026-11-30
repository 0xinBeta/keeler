#!/usr/bin/env bash
# Checks the live site through its public API and prints one line per check:
# "ok" or "FAIL", the figures it read and, for a failed request, the Worker's
# own message. Exits 1 when any check fails.
# Usage: scripts/check-live.sh <site url> [expected network, default devnet]
#        [test price account]
# The test price account is the lend program's PDA ["price", vault id (u64 LE)];
# it must be owned by the lend program /api/config reports (lend.programId).
# Without it that check prints "not checked" (a network without a test price).
# CHECK_RETRY_DELAY and CHECK_MAX_TIME (seconds, default 30 each) exist for
# scripts/test-check-live.sh.
set -uo pipefail

site=${1:?usage: scripts/check-live.sh <site url> [expected network] [test price account]}
site=${site%/}
network=${2:-devnet}
price_account=${3:-}
program=

min_lamports=50000000
max_pool_age=1200
max_price_age=180
max_ahead=120

body=$(mktemp)
trap 'rm -f "$body"' EXIT
failed=0
status=
ctype=

ok() { printf 'ok    %s\n' "$*"; }
fail() {
    printf 'FAIL  %s\n' "$*"
    failed=1
}

request() {
    local out code
    local args=(--silent --retry 3 --retry-delay "${CHECK_RETRY_DELAY:-30}" --retry-all-errors
        --max-time "${CHECK_MAX_TIME:-30}" --output "$body" --write-out '%{http_code} %{content_type}')
    if (($# > 1)); then args+=(--header 'content-type: application/json' --data "$2"); fi
    : >"$body"
    out=$(curl "${args[@]}" "$site$1")
    code=$?
    status=${out%% *}
    ctype=${out#* }
    if ((code != 0)); then status="no answer (curl exit $code)"; fi
}

reason() {
    jq -r '.error | if type == "object" then .message else . end | strings | gsub("\\s+"; " ") | .[0:200]' "$body" 2>/dev/null
}

failed_request() {
    local why
    why=$(reason)
    fail "$1: HTTP $status${why:+ $why}"
}

rpc() {
    request /api/rpc "$(jq -nc --arg method "$1" --argjson params "$2" '{jsonrpc: "2.0", id: 1, method: $method, params: $params}')"
    if [[ $status != 200 ]]; then return 1; fi
    if jq -e 'has("error")' "$body" >/dev/null 2>&1; then
        status="200, RPC error"
        return 1
    fi
    jq -e '.result' "$body" >/dev/null 2>&1 || { status="200, no result"; return 1; }
}

age_within() {
    (($1 <= $2 && $1 >= -max_ahead))
}

request /
if [[ $status == 200 && $ctype == text/html* ]]; then ok "site: 200 $ctype"; else fail "site: HTTP $status ${ctype:-}"; fi

keepers=
request /api/config
if [[ $status != 200 ]] || ! jq -e 'type == "object"' "$body" >/dev/null 2>&1; then
    failed_request config
else
    keepers=$(jq -r '.lend.keepers[]? | strings' "$body")
    program=$(jq -r '.lend.programId? // empty | strings' "$body")
    read -r got paused < <(jq -r '"\(.network) \(.paused)"' "$body")
    if [[ $got != "$network" ]]; then
        fail "config: network $got, expected $network"
    elif [[ $paused != false ]]; then
        fail "config: paused $paused (the Worker's PAUSED is set)"
    elif [[ -z $keepers ]]; then
        fail "config: no lending keepers listed"
    else
        ok "config: network $got, paused false, $(grep -c . <<<"$keepers") keepers"
    fi
fi

request /api/lend/pools
if [[ $status != 200 ]]; then
    failed_request pools
else
    read -r count at size util < <(jq -r '(.pools // []) as $p | ($p | max_by(.at)) as $n | "\($p | length) \($n.at // "none") \($n.size // "none") \($n.utilisationBps // "none")"' "$body" 2>/dev/null)
    if [[ ${count:-0} == 0 || ! ${at:-} =~ ^[0-9]+$ ]]; then
        fail "pools: no pool in the reply"
    else
        age=$(($(date +%s) - at))
        if age_within "$age" "$max_pool_age"; then
            ok "pools: $count, size $size, utilisation $util bps, at $age s ago"
        else
            fail "pools: at $age s ago, outside -$max_ahead..$max_pool_age s (size $size)"
        fi
    fi
fi

if [[ -z $keepers ]]; then fail "keeper balances: no keeper list from /api/config"; fi
while read -r keeper; do
    [[ -n $keeper ]] || continue
    if ! rpc getBalance "$(jq -nc --arg k "$keeper" '[$k]')"; then
        failed_request "balance $keeper"
        continue
    fi
    lamports=$(jq -r '.result.value' "$body")
    if [[ ! $lamports =~ ^[0-9]+$ ]]; then
        fail "balance $keeper: no balance in the reply"
        continue
    fi
    sol=$(printf '%d.%09d' $((lamports / 1000000000)) $((lamports % 1000000000)))
    while [[ $sol == *0 ]]; do sol=${sol%0}; done
    sol=${sol%.}
    if ((lamports < min_lamports)); then
        fail "balance $keeper: $sol SOL, under the 0.05 SOL floor"
    else
        ok "balance $keeper: $sol SOL"
    fi
done <<<"$keepers"

if [[ -z $price_account ]]; then
    printf 'skip  %s\n' "test price: not checked, no account given"
elif [[ -z $program ]]; then
    fail "test price: no lend program id from /api/config"
elif ! rpc getAccountInfo "$(jq -nc --arg a "$price_account" '[$a, {encoding: "base64"}]')"; then
    failed_request "test price"
else
    read -r owner data < <(jq -r '.result.value | if . == null then "none none" else "\(.owner) \(.data[0])" end' "$body")
    published=$(python3 -c 'import base64, struct, sys; d = base64.b64decode(sys.argv[1]); print(struct.unpack("<QQq", d)[2] if len(d) == 24 else "")' "$data" 2>/dev/null)
    if [[ $owner != "$program" ]]; then
        fail "test price: account $price_account owned by $owner, not $program"
    elif [[ ! $published =~ ^-?[0-9]+$ ]]; then
        fail "test price: account $price_account is not 24 bytes"
    else
        age=$(($(date +%s) - published))
        if age_within "$age" "$max_price_age"; then
            ok "test price: published $age s ago"
        else
            fail "test price: published $age s ago, outside -$max_ahead..$max_price_age s"
        fi
    fi
fi

exit "$failed"
