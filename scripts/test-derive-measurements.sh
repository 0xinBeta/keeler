#!/usr/bin/env bash
# Runs scripts/derive-measurements.sh against a local stub of the site and a
# stub verifier that checks the request it is given and prints a canned answer,
# one case at a time: the matching answer must pass, and each broken case must
# exit non-zero with FAIL lines for its own check only. Also checks the
# argument handling.
# Usage: scripts/test-derive-measurements.sh
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
dir=$(mktemp -d)

keeper=$(jq -r '.keepers[0]' "$root/deploy/devnet/build-params.json")
python3 - "$dir/port" "$keeper" <<'PY' &
import json, os, re, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

KEEPER = sys.argv[2]
IMAGE = "4771a29e03e93f0e2d5e37174cd8bb1112942c9689deb36b16c5df9e183d8623"


def quote(case):
    if case == "shortquote":
        return "0400"
    mr = lambda name, n: "%096d" % (n + 4 if case == name else n)
    return (("05000000" if case == "version" else "04000000") + "81000000" + "0" * 352 + mr("mrtd", 1)
            + "0" * 288 + mr("rtmr0", 2) + mr("rtmr1", 3) + mr("rtmr2", 4) + "0" * 224)


class Stub(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, status, value):
        body = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        url = urlsplit(self.path)
        _, case, rest = url.path.split("/", 2)
        if rest == "api/config" and case != "missing":
            return self.send(200, {"network": "devnet", "lend": {"keepers": [] if case == "nokeepers" else [KEEPER]}})
        query = parse_qs(url.query)
        if rest == "api/lend/attestation" and query.get("keeper") == [KEEPER] and re.fullmatch("[0-9a-f]{64}", query.get("nonce", [""])[0]):
            if case == "busy":
                return self.send(503, {"error": "busy; try again shortly"})
            return self.send(200, {
                "platform": "dstack-tdx", "keeper": "11111111111111111111111111111111" if case == "otherkeeper" else KEEPER,
                "quote": quote(case), "eventLog": "[{\"imr\":3}]",
                "vmConfig": json.dumps({"cpu_count": 2, "os_image_hash": "00" * 32 if case == "vmhash" else IMAGE}),
                "appCompose": "{}", "signature": "00" * 64,
            })
        self.send(404, {"error": "Not found."})


server = ThreadingHTTPServer(("127.0.0.1", 0), Stub)
with open(sys.argv[1] + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.rename(sys.argv[1] + ".tmp", sys.argv[1])
server.serve_forever()
PY
stub=$!
trap 'code=$?; kill "$stub" 2>/dev/null || true; wait "$stub" 2>/dev/null || true; rm -rf "$dir"; exit "$code"' EXIT

mr() { printf '%096d' "$1"; }
jq -n --arg mrtd "$(mr 1)" --arg r0 "$(mr 2)" --arg r1 "$(mr 3)" --arg r2 "$(mr 4)" '{
    mrtd: $mrtd, rtmr0: $r0, rtmr1: $r1, rtmr2: $r2,
    events: {"app-id": "e9682954e48a61d39c561952f52116c4bd6270c0",
        "os-image-hash": "4771a29e03e93f0e2d5e37174cd8bb1112942c9689deb36b16c5df9e183d8623",
        "storage-encrypted": "31"},
    tcb_status: ["UpToDate"]}' >"$dir/pins.json"
jq 'del(.rtmr1)' "$dir/pins.json" >"$dir/pins-partial.json"

cat >"$dir/verifier" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
jq -e '(.quote | test("^0[45]00")) and .event_log == "[{\"imr\":3}]" and (.vm_config | fromjson | .cpu_count) == 2 and (keys | length) == 3' "$1" >/dev/null ||
    { echo "stub verifier: unexpected request $(cat "$1")" >&2; exit 1; }
if [[ $VERDICT == garbage ]]; then echo "Error: could not download the image" >&2; exit 1; fi
jq -n --arg case "$VERDICT" '{
    is_valid: ($case != "invalid"),
    reason: (if $case == "invalid" then "Internal error: quote verification failed" else null end),
    details: {
        quote_verified: ($case != "invalid"), event_log_verified: ($case != "noeventlog"),
        os_image_hash_verified: ($case != "noimage"), acpi_tables_verified: ($case != "noacpi"),
        os_image_is_dev: (if $case == "dev" then true elif $case == "devnull" then null else false end),
        os_image_version: "0.6.5", tcb_status: "UpToDate", advisory_ids: ["INTEL-SA-00837"],
        app_info: {}
    }}'
if [[ $VERDICT == invalid ]]; then exit 1; fi
SH
chmod +x "$dir/verifier"

for _ in $(seq 50); do
    [[ -s $dir/port ]] && break
    sleep 0.1
done
port=$(<"$dir/port")

wrong=0
expect() {
    local case=$1 verdict_case=$2 want=$3 pins=${4:-pins.json} code=0 fails verdict=ok
    VERDICT=$verdict_case DERIVE_VERIFIER=$dir/verifier DERIVE_RETRY_DELAY=0 \
        "$root/scripts/derive-measurements.sh" "http://127.0.0.1:$port/$case" "$dir/$pins" >"$dir/out" 2>&1 || code=$?
    fails=$(grep '^FAIL' "$dir/out" || true)
    if [[ $want == pass ]]; then
        if ((code != 0)) || [[ -n $fails ]] || (($(grep -c '^ok' "$dir/out") != 13)); then verdict=WRONG; fi
    elif ((code != 1)) || [[ -z $fails ]] || grep -v -E "^FAIL  ($want)" <<<"$fails" >/dev/null; then
        verdict=WRONG
    fi
    printf '%-5s %s/%s (exit %s)\n' "$verdict" "$case" "$verdict_case" "$code"
    sed 's/^/      /' "$dir/out"
    if [[ $verdict == WRONG ]]; then wrong=1; fi
}

expect good good pass
expect good invalid 'verifier: not valid: Internal error: quote verification failed|quote_verified: false'
expect good noimage 'os_image_hash_verified: false'
expect good noacpi 'acpi_tables_verified: false'
expect good dev 'os image: os_image_is_dev is true'
expect good devnull pass
expect good noeventlog 'event_log_verified: false'
expect mrtd good 'mrtd: derived 0+5, pinned 0+1'
expect rtmr0 good 'rtmr0: derived 0+6, pinned 0+2'
expect rtmr1 good 'rtmr1: derived 0+7, pinned 0+3'
expect rtmr2 good 'rtmr2: derived 0+8, pinned 0+4'
expect shortquote good 'quote: not a version 4 TDX quote'
expect version good 'quote: not a version 4 TDX quote'
expect vmhash good 'vm config os_image_hash: derived 0+, pinned 4771a29e'
expect good garbage 'verifier: no answer \(Error: could not download the image\)'
expect good good 'rtmr1: no pinned value in .*pins-partial.json' pins-partial.json
expect nokeepers good 'config: no lending keeper listed'
expect busy good 'attestation: busy; try again shortly'
expect otherkeeper good 'attestation: the reply is not this keeper'"'"'s attestation'
expect missing good 'config: no answer'

args() {
    local code=0
    "$root/scripts/derive-measurements.sh" "$@" >/dev/null 2>&1 || code=$?
    if ((code == 2)); then printf 'ok    arguments: %s\n' "${*:-none}"; else printf 'WRONG arguments: %s (exit %s)\n' "${*:-none}" "$code"; wrong=1; fi
}
args
args "http://127.0.0.1:$port/good"
args "http://127.0.0.1:$port/good" "$dir/absent.json"
args "http://127.0.0.1:$port/good" "$dir/pins.json" extra
exit "$wrong"
