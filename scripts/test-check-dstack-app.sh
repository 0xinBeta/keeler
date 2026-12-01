#!/usr/bin/env bash
# Runs scripts/check-dstack-app.sh against a local stub JSON-RPC server that
# answers as a Base app contract and key manager would, one state at a time,
# in fast and full mode: the good state must pass, and each bad state must
# exit 1 with FAIL lines for its own check only. Also checks the topic and
# selector constants against keccak-256 of their signatures, missing pin
# files and the argument handling.
# Usage: scripts/test-check-dstack-app.sh
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
script=$root/scripts/check-dstack-app.sh
dir=$(mktemp -d)
mkdir "$dir/phala" "$dir/empty"

printf '{"docker_compose_file":"services: {}","name":"first"}' >"$dir/phala/keys-app-compose.json"
printf '{"docker_compose_file":"services: {}","name":"second"}' >"$dir/phala/app-compose.json"
printf '{"events": {"app-id": "A1A1A1A1A1A1A1A1A1A1A1A1A1A1A1A1A1A1A1A1"}}' >"$dir/phala/attestation.json"
c1=$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$dir/phala/keys-app-compose.json")
c2=$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$dir/phala/app-compose.json")

python3 - "$dir/port" "$c1" "$c2" <<'PY' &
import json, os, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

C1, C2 = sys.argv[2], sys.argv[3]
KMS, APP, OTHER_APP = "0x" + "2f" * 20, "0x" + "a1" * 20, "0x" + "a2" * 20
OWNER, IMPL, KMS_IMPL, DEPLOYER = "0x" + "0e" * 20, "0x" + "1e" * 20, "0x" + "3e" * 20, "0x" + "de" * 20
D1, D2 = "d1" * 32, "d2" * 32
IMG_A, IMG_B, IMG_R, IMG_X = "aa" * 32, "bb" * 32, "cc" * 32, "ee" * 32
HEAD = 100
T = {
    "upgraded": "0xbc7cd75a20ee27fd9adebab32041f755214dbc6bffa90cc0225b39da2e5c2d3b",
    "initialized": "0xc7f505b2f371ae2175ee4913f4499e1f2633a7b5936321eed1cdaeb6115181d2",
    "compose_added": "0xfecb34306dd9d8b785b54d65489d06afc8822a0893ddacedff40c50a4942d0af",
    "compose_removed": "0x755b79bd4b0eeab344d032284a99003b2ddc018b646752ac72d681593a6e8947",
    "device_added": "0x67fc71ab96fe3fa3c6f78e9a00e635d591b7333ce611c0380bc577aac702243b",
    "device_removed": "0xe0862975ac517b0478d308012afabc4bc37c23874a18144d7f2dfb852ff95c2c",
    "ownership": "0x8be0079c531659141344cd1fd0a4f28419497f9722a3daafe3b4186f6b6457e0",
    "image_added": "0x4911843506849c85a5ca6e6e2c01eed2d3ab86baba619517a2aad9d5ab2aeff2",
    "image_removed": "0x99b3cee95daf3138d0c982299cd0264f5b7a61aa629b42b92f3ec8966aa7f6fe",
    "epoch_policy": "0xe5c1e24f26b78aceb121d63b3eb756bb79ea689cf41b624758a1b3bddbbebe73",
    "deployed": "0xfd86d7f6962eba3b7a3bf9129c06c0b2f885e1c61ef2c9f0dbb856be0deefdee",
}
OS_IMAGE_POLICY = "0xbc0346dd2a1caffcfdf89515e8a3ad921515d32b39d8e28334b87bd5a1bdb6aa"
DEVICE_POLICY = "0x" + "77" * 32
SLOT = "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc"
padded = lambda a: "0x" + a[2:].rjust(64, "0")
word = lambda h: "0x" + h.rjust(64, "0")


def log(address, block, topic, data="0x", *rest):
    return {"address": address, "blockNumber": hex(block), "topics": [T.get(topic, topic), *rest], "data": data,
            "removed": False}


def anchor(block, app=APP):
    return log(KMS, block, "deployed", "0x", padded(app), padded(DEPLOYER))


def state(case):
    app = [
        log(APP, 40, "upgraded", "0x", padded(IMPL)),
        log(APP, 40, "device_added", word(D1)),
        log(APP, 40, "compose_added", word(C1)),
        log(APP, 40, "ownership", "0x", word(""), padded(OWNER)),
        log(APP, 40, "initialized", word("1")),
        log(APP, 70, "compose_added", word(C2)),
    ]
    kms = [
        log(KMS, 5, "initialized", word("1")),
        log(KMS, 10, "image_added", word(IMG_A)),
        log(KMS, 20, "image_added", word(IMG_R)),
        log(KMS, 25, "image_removed", word(IMG_R)),
        log(KMS, 50, "epoch_policy", word("1"), OS_IMAGE_POLICY, word(IMG_B), word("1")),
        log(KMS, 55, "epoch_policy", word("1"), DEVICE_POLICY, word(IMG_X), word("1")),
        log(KMS, 60, "image_removed", word(IMG_A)),
    ]
    kms += {
        "noanchor": [],
        "twoanchors": [anchor(40), anchor(45)],
        "otheranchor": [anchor(40, OTHER_APP)],
        "anchorblock": [anchor(41)],
    }.get(case, [anchor(40)])
    extra = {
        "extraupgraded": [log(APP, 80, "upgraded", "0x", padded("0x" + "2e" * 20))],
        "extradevice": [log(APP, 80, "device_added", word(D2))],
        "readded": [log(APP, 75, "device_removed", word(D1)), log(APP, 76, "device_added", word(D1)),
                    log(APP, 77, "compose_added", word(C1))],
        "extracompose": [log(APP, 80, "compose_added", word("c3" * 32))],
        "removedcompose": [log(APP, 80, "compose_added", word("c3" * 32)), log(APP, 81, "compose_removed", word("c3" * 32))],
        "extraimage": [log(KMS, 90, "image_added", word(IMG_X))],
        "extraepochimage": [log(KMS, 90, "epoch_policy", word("1"), OS_IMAGE_POLICY, word(IMG_X), word("2"))],
    }.get(case, [])
    logs = app + kms + extra
    for i, l in enumerate(logs):
        l["logIndex"] = hex(i)
    return {
        "owner": padded("0x" + "0f" * 20 if case == "otherowner" else OWNER),
        "impl": padded("0x" + "2e" * 20 if case == "otherimpl" else IMPL),
        "kms_impl": padded("0x" + "4e" * 20 if case == "otherkmsimpl" else KMS_IMPL),
        "any": word("1" if case == "anydevice" else "0"),
        "tcb": word("0"),
        "time": int(time.time()) - (3600 if case == "stale" else 5),
        "logs": logs,
    }


class Stub(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, raw):
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        case = self.path.strip("/")
        request = json.loads(self.rfile.read(int(self.headers["content-length"])))
        method, params = request["method"], request["params"]
        s = state(case)
        result = None
        if method == "eth_chainId":
            result = hex(8453)
        elif method == "eth_blockNumber":
            result = hex(HEAD)
        elif method == "eth_getBlockByNumber" and params == [hex(HEAD), False]:
            result = {"number": hex(HEAD), "timestamp": hex(s["time"])}
        elif method == "eth_call" and params[0]["to"] == APP and params[1] == hex(HEAD):
            result = {"0x8da5cb5b": s["owner"], "0x3440a16a": s["any"], "0x0aa58c83": s["tcb"]}.get(params[0]["data"])
        elif method == "eth_getStorageAt" and params[1] == SLOT and params[2] == hex(HEAD):
            result = {APP: s["impl"], KMS: s["kms_impl"]}.get(params[0])
        elif method == "eth_getLogs":
            f = params[0]
            low, high = int(f["fromBlock"], 16), int(f["toBlock"], 16)
            if high - low >= 10 or high > HEAD:
                result = None
            elif low <= 60 <= high and case in ("rpcerror", "truncated"):
                if case == "truncated":
                    return self.reply(b'{"jsonrpc":"2.0","id":1,"result":[{"address":')
                result = None
            else:
                result = [l for l in s["logs"] if l["address"] == f["address"] and low <= int(l["blockNumber"], 16) <= high]
        if result is None:
            return self.reply(json.dumps({"jsonrpc": "2.0", "id": 1, "error": {"code": -32000, "message": f"stub: no {method}"}}).encode())
        self.reply(json.dumps({"jsonrpc": "2.0", "id": 1, "result": result}).encode())


server = ThreadingHTTPServer(("127.0.0.1", 0), Stub)
with open(sys.argv[1] + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.rename(sys.argv[1] + ".tmp", sys.argv[1])
server.serve_forever()
PY
stub=$!
trap 'code=$?; kill "$stub" 2>/dev/null || true; wait "$stub" 2>/dev/null || true; rm -rf "$dir"; exit "$code"' EXIT

python3 - "$dir/phala/app.json" <<'PY'
import json, sys
json.dump({
    "chain_id": 8453, "kms": "0x" + "2F" * 20, "kms_implementation": "0x" + "3e" * 20,
    "kms_created_block": 5, "kms_from_block": 30, "app": "0x" + "a1" * 20, "from_block": 40,
    "owner": "0x" + "0e" * 20, "implementation": "0x" + "1e" * 20,
    "allow_any_device": False, "require_tcb_up_to_date": False,
    "devices": ["d1" * 32], "os_images": ["aa" * 32, "bb" * 32],
    "composes": ["keys-app-compose.json", "app-compose.json"],
}, open(sys.argv[1], "w"))
PY
variant() {
    mkdir "$dir/$1"
    cp "$dir/phala/"*.json "$dir/$1/"
    python3 -c 'import json, sys; p = json.load(open(sys.argv[1])); exec(sys.argv[2]); json.dump(p, open(sys.argv[1], "w"))' \
        "$dir/$1/app.json" "$2"
}
variant late 'p["from_block"] = 41'
variant nosnapshot 'p["os_images"] = ["bb" * 32]'
variant extrasnapshot 'p["os_images"] = ["aa" * 32, "bb" * 32, "cc" * 32]'
variant latecreated 'p["kms_created_block"] = 6; p["kms_from_block"] = 30'
variant otherattest 'p["app"] = "0x" + "a2" * 20'
mkdir "$dir/noattest"
cp "$dir/phala/"*compose.json "$dir/phala/app.json" "$dir/noattest/"

for _ in $(seq 50); do
    [[ -s $dir/port ]] && break
    sleep 0.1
done
port=$(<"$dir/port")

wrong=0
expect() {
    local case=$1 want=$2 pins=${3:-phala} full=${4:-} code=0 fails verdict=ok
    CHECK_DSTACK_FULL=$full CHECK_DSTACK_PAGE=10 CHECK_DSTACK_RETRIES=1 CHECK_DSTACK_RETRY_DELAY=0 \
        "$script" "$dir/$pins" "http://127.0.0.1:$port/$case" >"$dir/out" 2>&1 || code=$?
    fails=$(grep '^FAIL' "$dir/out" || true)
    if [[ $want == pass ]]; then
        if ((code != 0)) || [[ -n $fails ]]; then verdict=WRONG; fi
    elif ((code != 1)) || [[ -z $fails ]] || grep -v -E "^FAIL  ($want)" <<<"$fails" >/dev/null; then
        verdict=WRONG
    fi
    printf '%-5s %s %s%s (exit %s)\n' "$verdict" "$pins" "$case" "${full:+ full}" "$code"
    if [[ $verdict == WRONG ]]; then sed 's/^/      /' "$dir/out"; else sed -n 's/^FAIL/      FAIL/p' "$dir/out"; fi
    if [[ $verdict == WRONG ]]; then wrong=1; fi
}

expect good pass
expect good pass phala 1
expect readded pass
expect otherowner "owner: 0x(0f){20}, pinned 0x(0e){20}"
expect otherimpl "implementation: 0x(2e){20}, pinned 0x(1e){20}"
expect otherkmsimpl "key manager implementation: 0x(4e){20}, pinned 0x(3e){20}"
expect extraupgraded "Upgraded: 2 events"
expect anydevice "allowAnyDevice: true"
expect stale "head block: 100, 3[0-9]{3} s old, over 600 s"
expect extradevice "devices ever added: (d2){32} on chain, not pinned"
expect extracompose "compose hashes ever added: (c3){32} on chain, not pinned"
expect removedcompose "compose hashes ever added: (c3){32} on chain, not pinned"
expect noanchor "app creation: AppDeployedViaFactory for the app at blocks none, pinned exactly once at 40"
expect twoanchors "app creation: AppDeployedViaFactory for the app at blocks \[40, 45\], pinned exactly once at 40"
expect otheranchor "app creation: AppDeployedViaFactory for the app at blocks none, pinned exactly once at 40"
expect anchorblock "app creation: AppDeployedViaFactory for the app at blocks \[41\], pinned exactly once at 40"
expect extraimage "OS images: (ee){32} allowed since block 30, not pinned"
expect extraepochimage "OS images: (ee){32} allowed since block 30, not pinned"
expect extraimage "OS images allowed at kms_from_block or since: (ee){32} on chain, not pinned" phala 1
expect good pass nosnapshot
expect good "OS images allowed at kms_from_block or since: (aa){32} on chain, not pinned" nosnapshot 1
expect good pass extrasnapshot
expect good "OS images allowed at kms_from_block or since: (cc){32} pinned, not on chain" extrasnapshot 1
expect good "key manager: Initialized\(1\) not within the logs read from block 6" latecreated 1
expect good "app creation: .*\[40\], pinned exactly once at 41|Upgraded: 0 events|devices ever added: (d1){32} pinned, not on chain|compose hashes ever added: [0-9a-f]{64} pinned, not on chain" late
expect rpcerror "eth_getLogs: RPC error .*stub: no eth_getLogs.* after 2 tries"
expect truncated "eth_getLogs: unreadable reply .* after 2 tries"
expect good "attestation.json: app-id (A1){20} is not app.json's app 0x(a2){20}" otherattest
expect good "attestation.json: .*/noattest/attestation.json is missing" noattest
expect good "app.json: .*/empty/app.json is missing or not JSON" empty

args() {
    local code=0
    "$script" "$@" >/dev/null 2>&1 || code=$?
    if ((code == 2)); then printf 'ok    arguments: %s\n' "${*:-none}"; else printf 'WRONG arguments: %s (exit %s)\n' "${*:-none}" "$code"; wrong=1; fi
}
args
args "$dir/absent"
args "$dir/phala" "http://127.0.0.1:$port/good" extra

python3 - "$script" <<'PY' || wrong=1
import re, sys

def keccak256(data):
    rc = [0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000, 0x000000000000808B,
          0x0000000080000001, 0x8000000080008081, 0x8000000000008009, 0x000000000000008A, 0x0000000000000088,
          0x0000000080008009, 0x000000008000000A, 0x000000008000808B, 0x800000000000008B, 0x8000000000008089,
          0x8000000000008003, 0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
          0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008]
    rot = [[0, 36, 3, 41, 18], [1, 44, 10, 45, 2], [62, 6, 43, 15, 61], [28, 55, 25, 21, 56], [27, 20, 39, 8, 14]]
    mask = (1 << 64) - 1
    rotl = lambda v, n: ((v << n) | (v >> (64 - n))) & mask if n else v
    rate = 136
    pad = bytearray(rate - len(data) % rate)
    pad[0] |= 0x01
    pad[-1] |= 0x80
    data = bytes(data) + bytes(pad)
    a = [[0] * 5 for _ in range(5)]
    for block in range(0, len(data), rate):
        for i in range(rate // 8):
            a[i % 5][i // 5] ^= int.from_bytes(data[block + 8 * i:block + 8 * i + 8], "little")
        for r in rc:
            c = [a[x][0] ^ a[x][1] ^ a[x][2] ^ a[x][3] ^ a[x][4] for x in range(5)]
            d = [c[(x - 1) % 5] ^ rotl(c[(x + 1) % 5], 1) for x in range(5)]
            a = [[a[x][y] ^ d[x] for y in range(5)] for x in range(5)]
            b = [[0] * 5 for _ in range(5)]
            for x in range(5):
                for y in range(5):
                    b[y][(2 * x + 3 * y) % 5] = rotl(a[x][y], rot[x][y])
            a = [[b[x][y] ^ (~b[(x + 1) % 5][y] & b[(x + 2) % 5][y]) for y in range(5)] for x in range(5)]
            a[0][0] ^= r
    return b"".join(a[i % 5][i // 5].to_bytes(8, "little") for i in range(4)).hex()

signatures = {
    "TOPIC_UPGRADED_ADDRESS": "Upgraded(address)",
    "TOPIC_INITIALIZED_UINT64": "Initialized(uint64)",
    "TOPIC_COMPOSE_HASH_ADDED_BYTES32": "ComposeHashAdded(bytes32)",
    "TOPIC_COMPOSE_HASH_REMOVED_BYTES32": "ComposeHashRemoved(bytes32)",
    "TOPIC_DEVICE_ADDED_BYTES32": "DeviceAdded(bytes32)",
    "TOPIC_DEVICE_REMOVED_BYTES32": "DeviceRemoved(bytes32)",
    "TOPIC_OS_IMAGE_HASH_ADDED_BYTES32": "OsImageHashAdded(bytes32)",
    "TOPIC_OS_IMAGE_HASH_REMOVED_BYTES32": "OsImageHashRemoved(bytes32)",
    "TOPIC_APP_DEPLOYED_VIA_FACTORY_ADDRESS_ADDRESS": "AppDeployedViaFactory(address,address)",
    "TOPIC_EPOCH_POLICY_CHANGED_BYTES32_BYTES32_UINT256_BOOL": "EpochPolicyChanged(bytes32,bytes32,uint256,bool)",
    "POLICY_OS_IMAGE": "os-image",
    "SELECTOR_OWNER": "owner()",
    "SELECTOR_ALLOW_ANY_DEVICE": "allowAnyDevice()",
    "SELECTOR_REQUIRE_TCB_UP_TO_DATE": "requireTcbUpToDate()",
}
known = {"Transfer(address,address,uint256)": "ddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef",
         "": "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470",
         "a" * 135: "34367dc248bbd832f4e3e69dfaac2f92638bd0bbd18f2912ba4ef454919cf446",
         "a" * 136: "a6c4d403279fe3e0af03729caada8374b5ca54d8065329a3ebcaeb4b60aa386e"}
text = open(sys.argv[1]).read()
found = dict(re.findall(r'^(TOPIC_\w+|POLICY_\w+|SELECTOR_\w+) = "0x([0-9a-f]+)"$', text, re.M))
bad = [f"keccak-256 of {s!r} is {keccak256(s.encode())}, known {h}" for s, h in known.items() if keccak256(s.encode()) != h]
if set(found) != set(signatures):
    bad.append(f"the script names {sorted(found)}, the test {sorted(signatures)}")
bad += [f"{n} is {found.get(n)}, keccak-256 of {s} starts {keccak256(s.encode())[:8]}"
        for n, s in signatures.items() if not keccak256(s.encode()).startswith(found.get(n, "-"))]
for line in bad:
    print(f"WRONG constants: {line}")
if not bad:
    print(f"ok    constants: {len(signatures)} match keccak-256 of their signatures ({len(known)} known vectors first)")
sys.exit(1 if bad else 0)
PY
exit "$wrong"
