#!/usr/bin/env bash
# Runs scripts/check-live.sh against a local stub of the site, one case at a
# time: the healthy case must pass, without a test price account it must pass
# and say that check was skipped, and each broken case must exit non-zero
# with FAIL lines for its own check only.
# Usage: scripts/test-check-live.sh
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
dir=$(mktemp -d)

python3 - "$root/deploy/devnet/build-params.json" "$dir/port" <<'PY' &
import base64, json, os, struct, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

params = json.load(open(sys.argv[1]))
PYTH_RECEIVER = "rec5EKMGg6MxZYaMdyBfgwp4d5rB9T1VQH5pJv5LtFJ"


class Stub(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, status, value, ctype="application/json"):
        body = value.encode() if isinstance(value, str) else json.dumps(value).encode()
        try:
            self.send_response(status)
            self.send_header("content-type", ctype)
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        self.route(None)

    def do_POST(self):
        self.route(json.loads(self.rfile.read(int(self.headers["content-length"]))))

    def route(self, call):
        _, case, rest = self.path.split("/", 2)
        path = "/" + rest
        now = int(time.time())
        if path == "/":
            return self.send(200, "<!doctype html><title>Keeler</title>", "text/html; charset=utf-8")
        if path == "/api/config":
            return self.send(200, {
                "network": "devnet", "paused": case == "paused", "faucet": True,
                "dealers": [{"pubkey": params["keepers"][0]}],
                "lend": {"programId": params["program_id"], "keepers": params["keepers"]},
            })
        if path == "/api/lend/pools":
            if case == "pools503":
                return self.send(503, {"error": "Lending is starting up. Try again in a minute."})
            if case == "pools502":
                return self.send(502, {"error": "The lending keeper could not do this right now."})
            if case == "timeout":
                time.sleep(3)
            at = now - now % 600 - (1300 if case == "stale" else 0)
            return self.send(200, {"pools": [{
                "mint": params["debt_mint"], "at": at, "size": "5400000000", "utilisationBps": 270,
                "supplyRateBps": 10, "borrowRateBps": 400, "surplus": "0", "badDebt": "0",
            }]})
        if path == "/api/rpc" and call["method"] == "getBalance":
            if case == "rpc429":
                return self.send(429, {"error": "The RPC upstream answered with status 429."})
            if case == "rpcerror":
                return self.send(200, {"jsonrpc": "2.0", "id": call["id"], "error": {"code": -32603, "message": "Internal error"}})
            lamports = 1000 if case == "lowbalance" else 2_000_000_000
            return self.send(200, {"jsonrpc": "2.0", "id": call["id"], "result": {"context": {"slot": 1}, "value": lamports}})
        if path == "/api/rpc" and call["method"] == "getAccountInfo":
            published = now - (300 if case == "oldprice" else 20)
            data = base64.b64encode(struct.pack("<QQq", 150_000_000_000, 150_000_000, published)).decode()
            return self.send(200, {"jsonrpc": "2.0", "id": call["id"], "result": {"context": {"slot": 1}, "value": {
                "data": [data, "base64"], "owner": PYTH_RECEIVER if case == "wrongowner" else params["program_id"], "lamports": 1057920,
                "executable": False, "rentEpoch": 0, "space": 24,
            }}})
        self.send(404, {"error": "Not found."})


server = ThreadingHTTPServer(("127.0.0.1", 0), Stub)
with open(sys.argv[2] + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.rename(sys.argv[2] + ".tmp", sys.argv[2])
server.serve_forever()
PY
stub=$!
trap 'code=$?; kill "$stub" 2>/dev/null || true; wait "$stub" 2>/dev/null || true; rm -rf "$dir"; exit "$code"' EXIT

for _ in $(seq 50); do
    [[ -s $dir/port ]] && break
    sleep 0.1
done
port=$(<"$dir/port")

price_account=28xu2oik8hjhvTkRitXM2qQyEKZiM2YdJxc9oKfN4wsb
wrong=0
expect() {
    local case=$1 want=$2 network=${3:-devnet} price=${4-$price_account} code=0 fails verdict=ok
    CHECK_RETRY_DELAY=1 CHECK_MAX_TIME=2 "$root/scripts/check-live.sh" "http://127.0.0.1:$port/$case" "$network" ${price:+"$price"} >"$dir/out" || code=$?
    fails=$(grep '^FAIL' "$dir/out" || true)
    if [[ $want == pass || $want == skip ]]; then
        if ((code != 0)) || [[ -n $fails ]]; then verdict=WRONG; fi
        if [[ $want == pass ]] && grep -q '^skip' "$dir/out"; then verdict=WRONG; fi
        if [[ $want == skip ]] && ! grep -q '^skip  test price: not checked' "$dir/out"; then verdict=WRONG; fi
    elif ((code == 0)) || [[ -z $fails ]] || grep -v -E "^FAIL  ($want)" <<<"$fails" >/dev/null; then
        verdict=WRONG
    fi
    printf '%-5s %s (%s, exit %s)\n' "$verdict" "$case" "$network" "$code"
    sed 's/^/      /' "$dir/out"
    if [[ $verdict == WRONG ]]; then wrong=1; fi
}

expect good pass
expect good config: mainnet
expect paused config:
expect pools503 'pools: HTTP 503 Lending is starting up'
expect pools502 'pools: HTTP 502 The lending keeper could not do this right now'
expect stale 'pools: at'
expect timeout 'pools: HTTP no answer \(curl exit 28\)'
expect rpcerror 'balance [^:]+: HTTP 200, RPC error Internal error'
expect rpc429 'balance [^:]+: HTTP 429 The RPC upstream answered with status 429'
expect lowbalance 'balance [^:]+: 0.000001 SOL, under the 0.05 SOL floor'
expect oldprice 'test price: published'
expect wrongowner 'test price: account [^ ]+ owned by rec5EKMGg6MxZYaMdyBfgwp4d5rB9T1VQH5pJv5LtFJ'
expect good skip devnet ''
exit "$wrong"
