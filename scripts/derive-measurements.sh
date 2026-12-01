#!/usr/bin/env bash
# Fetches one keeper's attestation from the live site, hands its quote, event
# log and VM config to dstack's own verifier (ghcr.io/dstack-tee/dstack-verifier
# 0.6.5, pinned by digest below; source and README at
# https://github.com/Dstack-TEE/dstack/tree/350a0a73ffdb6041bda69118f13d81591870b565/dstack/verifier),
# which checks the quote with collateral from Intel's PCS, downloads the OS
# image named by the os-image-hash event and recomputes MRTD and RTMR0 to RTMR2
# from it and from the VM config. Then requires the verifier to accept the quote,
# the event log, the OS image hash and the ACPI tables, the image not to be a
# development image, and the MRTD, RTMR0 to RTMR2 and os-image-hash it reports
# to equal the values pinned in the attestation file.
# Prints one line per check, "ok" or "FAIL", and exits 1 when any fails.
# Usage: scripts/derive-measurements.sh <site url> <attestation.json>
# DERIVE_VERIFIER (an executable given the request file that prints the
# verifier's JSON answer, in place of the docker run) and DERIVE_RETRY_DELAY
# (seconds, default 5) exist for scripts/test-derive-measurements.sh.
set -uo pipefail

usage="usage: scripts/derive-measurements.sh <site url> <attestation.json>"
(($# == 2)) || { echo "$usage" >&2; exit 2; }
site=${1%/}
pins=$2
if ! jq -e 'type == "object"' "$pins" >/dev/null 2>&1; then
    echo "$pins: not a readable JSON object" >&2
    exit 2
fi

verifier_image=ghcr.io/dstack-tee/dstack-verifier@sha256:a8f4d606ec53bbbf05bb128d618de1de8fbe2f0b8679d326b34710260a290ca4
intel_pcs=https://api.trustedservices.intel.com

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
failed=0

ok() { printf 'ok    %s\n' "$*"; }
fail() {
    printf 'FAIL  %s\n' "$*"
    failed=1
}

get() {
    curl --silent --show-error --fail-with-body --retry 3 --retry-delay "${DERIVE_RETRY_DELAY:-5}" \
        --retry-all-errors --max-time 60 --output "$dir/$2" "$site$1"
}

verify() {
    if [[ -n ${DERIVE_VERIFIER:-} ]]; then
        "$DERIVE_VERIFIER" "$dir/request.json"
    else
        docker run --rm -v "$dir:/work" -e "DSTACK_VERIFIER_ATTESTATION__URLS__PCCS=$intel_pcs" \
            "$verifier_image" --config /etc/dstack/dstack-verifier.toml --verify /work/request.json
    fi
}

if ! get /api/config config.json; then
    fail "config: no answer from $site/api/config"
    exit 1
fi
keeper=$(jq -r '.lend.keepers[0]? // empty | strings' "$dir/config.json" 2>/dev/null)
if [[ ! $keeper =~ ^[1-9A-HJ-NP-Za-km-z]{32,44}$ ]]; then
    fail "config: no lending keeper listed"
    exit 1
fi
ok "config: keeper $keeper"

nonce=$(openssl rand -hex 32)
if ! get "/api/lend/attestation?keeper=$keeper&nonce=$nonce" reply.json; then
    why=$(jq -r '.error? // empty | strings' "$dir/reply.json" 2>/dev/null)
    fail "attestation: ${why:-no answer}"
    exit 1
fi
if ! jq -e --arg k "$keeper" '.keeper == $k and (.quote | type) == "string" and (.eventLog | type) == "string" and (.vmConfig | type) == "string"' "$dir/reply.json" >/dev/null 2>&1; then
    fail "attestation: the reply is not this keeper's attestation"
    exit 1
fi
ok "attestation: reply from $keeper"

jq '{quote, event_log: .eventLog, vm_config: .vmConfig}' "$dir/reply.json" >"$dir/request.json"
verify >"$dir/verdict.json" 2>"$dir/verifier.log"
if ! jq -e '(.details | type) == "object"' "$dir/verdict.json" >/dev/null 2>&1; then
    fail "verifier: no answer ($(tail -n 1 "$dir/verifier.log" | cut -c 1-200))"
    exit 1
fi

d=$dir/verdict.json
if jq -e '.is_valid == true' "$d" >/dev/null; then
    ok "verifier: valid, TCB $(jq -r '.details.tcb_status' "$d"), advisories $(jq -r '.details.advisory_ids | join(",")' "$d")"
else
    fail "verifier: not valid: $(jq -r '.reason // "no reason" | tostring | .[0:200]' "$d")"
fi
for flag in quote_verified event_log_verified os_image_hash_verified acpi_tables_verified; do
    if jq -e --arg f "$flag" '.details[$f] == true' "$d" >/dev/null; then ok "$flag"; else fail "$flag: $(jq -r --arg f "$flag" '.details[$f]' "$d")"; fi
done
if jq -e '.details.os_image_is_dev == false' "$d" >/dev/null; then
    ok "os image: production, version $(jq -r '.details.os_image_version' "$d")"
else
    fail "os image: os_image_is_dev is $(jq -r '.details.os_image_is_dev' "$d")"
fi

compare() {
    local name=$1 got want
    got=$(jq -r --arg f "$2" '.details.app_info[$f] // empty | strings | ascii_downcase' "$d")
    want=$(jq -r "$3 // empty | strings" "$pins")
    if [[ -z $want ]]; then
        fail "$name: no pinned value in $pins (derived $got)"
    elif [[ $got != "$want" ]]; then
        fail "$name: derived $got, pinned $want"
    else
        ok "$name: $got"
    fi
}
compare mrtd mrtd .mrtd
compare rtmr0 rtmr0 .rtmr0
compare rtmr1 rtmr1 .rtmr1
compare rtmr2 rtmr2 .rtmr2
compare os-image-hash os_image_hash '.events["os-image-hash"]'
exit "$failed"
