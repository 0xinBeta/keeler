#!/usr/bin/env bash
# Creates or updates a devnet CVM on Phala Cloud from a compose file, by
# default the CVM "keeler-devnet" from deploy/phala/docker-compose.yml: the
# dealer (with the primary keeper) and the standby keeper. Then prints the app
# id, the compose hash (a changed one means the pins in deploy/phala must be
# updated) and the public URL of each port the compose publishes, checks that
# each answers /health and that no service's container logs are public.
#
#   scripts/deploy-phala.sh [--name <cvm name>] [--compose <file>]
#                           [--kms phala|base] [--publish]
#                           [--registry-user <github user>]
#                           [--instance-type <type>]
#
#   --name           the CVM (default keeler-devnet).
#   --compose        the compose file (default deploy/phala/docker-compose.yml);
#                    any other needs --name. Variables only as ${NAME}.
#   --kms            the key manager (default phala). base: Phala's key
#                    manager on Base (DstackKms), with an app contract owned
#                    by the key in the Keychain item keeler-base-deployer. That
#                    key signs the app's creation and, on every later update,
#                    its addComposeHash transaction: both spend ETH on Base.
#                    Pass --kms base on every update of such a CVM. ETH_RPC_URL,
#                    if set, is the Base RPC the phala CLI sends them to.
#   --publish        also write the Worker secrets DEALERS and LEND_KEEPERS
#                    with the CVM's URLs (the cut-over; wrangler logged in):
#                    port 47500 for the dealer (deploy/devnet/dealer.json's
#                    pubkey) and the first keeper, 47501 for the second, the
#                    keepers in deploy/devnet/build-params.json's order.
#   --registry-user  pull a private ghcr.io image as this GitHub user, with
#                    the token in the Keychain item keeler-phala-ghcr-token
#                    (read:packages).
#   --instance-type  the CVM size, on create and on update (default tdx.medium).
#
# The cut-over, in order: pause the Worker, wait until the open tickets and
# quotes have run out, stop the local `keeler dealer` and `keeler keeper`
# (the script refuses to run while either does), deploy, check, then publish
# (--publish). The CVM starts from empty volumes: the local tickets, builds
# in flight and quote book do not carry over.
#
# Handed to the CVM: of the dealer key (also the primary keeper's), the
# standby keeper key, the pool key, the HTTP key, the faucet key and the
# Helius key keeler-helius-api-key (the same item the mainnet runbook names),
# exactly those whose ${NAME} the compose file names, in that order; a compose
# naming any other is refused, and one without KEELER_HTTP_KEY too (the
# /health checks need it). Never handed over: the admin and deploy key, the
# program and buffer keys, the Base owner key. Every secret is read from the
# Keychain here and reaches the phala CLI through a pipe (-e /dev/fd/3): never
# an argument, never a file. The Phala API key (Keychain item
# keeler-phala-api-key) goes into the environment of each phala call only, the
# Base owner key into that of the phala deploy call only. No Terraform: its
# state would hold the secrets in clear. Needs Node and
# `npm ci --ignore-scripts` in deploy/phala (the pinned CLI).
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
phala_dir=$root/deploy/phala
compose=$phala_dir/docker-compose.yml
phala=$phala_dir/node_modules/.bin/phala
name=keeler-devnet
name_given=false
kms=phala
instance_type=tdx.medium
disk_size=20G
os_image=dstack-0.6.5
publish=false
registry_user=""
while [[ $# -gt 0 ]]; do
    case $1 in
        --name) name=${2:?--name needs a CVM name}; name_given=true; shift 2 ;;
        --compose) compose=${2:?--compose needs a file}; shift 2 ;;
        --kms) kms=${2:?--kms needs phala or base}; shift 2 ;;
        --publish) publish=true; shift ;;
        --registry-user) registry_user=${2:?--registry-user needs a GitHub user}; shift 2 ;;
        --instance-type) instance_type=${2:?--instance-type needs a type}; shift 2 ;;
        *) echo "unknown argument $1" >&2; exit 1 ;;
    esac
done
[[ $name =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || { echo "CVM name '$name': lowercase letters, digits and -" >&2; exit 1; }
[[ $kms == phala || $kms == base ]] || { echo "--kms is phala or base, not $kms" >&2; exit 1; }
[[ -f $compose ]] || { echo "no compose file $compose" >&2; exit 1; }
compose=$(cd "$(dirname "$compose")" && pwd)/$(basename "$compose")
if [[ $compose != "$phala_dir/docker-compose.yml" ]] && ! $name_given; then
    echo "--compose $compose needs --name: without it the compose would replace keeler-devnet's services" >&2
    exit 1
fi

if pgrep -f '(^|/)keeler (dealer|keeper) ' >/dev/null; then
    echo "a keeler dealer or keeper runs on this machine: stop it first (two keepers on one key race)" >&2
    exit 1
fi
[[ -x $phala ]] || { echo "no $phala: run (cd deploy/phala && npm ci --ignore-scripts)" >&2; exit 1; }
image_lines=$(grep -E '^[[:space:]]+image:' "$compose")
if grep -vqE 'image: ghcr\.io/0xinbeta/keeler-keeper@sha256:[0-9a-f]{64}$' <<<"$image_lines" ||
    grep -q 'sha256:0\{64\}' <<<"$image_lines"; then
    echo "$compose: set every image to the digest image.yml printed" >&2
    exit 1
fi
if grep -qE '\$[A-Za-z_]' "$compose" ||
    (($(grep -oE '\$\{' "$compose" | wc -l) != $(grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*\}' "$compose" | wc -l))); then
    echo "$compose: write each variable as \${NAME}, with no default or other form" >&2
    exit 1
fi
compose_vars=$(grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*\}' "$compose" | sed 's/^\${//; s/}$//' | sort -u)
services=$(awk '/^[^ #]/ { in_services = ($0 == "services:") }
    in_services && /^  [A-Za-z0-9_.-]+:$/ { sub(/^  /, ""); sub(/:$/, ""); print }' "$compose")
ports=$(grep -E '^ +- "?[0-9]+:[0-9]+"?$' "$compose" | sed -E 's/^ +- "?([0-9]+):.*/\1/')
[[ -n $services && -n $ports ]] || { echo "$compose: no service or no published port" >&2; exit 1; }
if $publish && ! { grep -qx 47500 <<<"$ports" && grep -qx 47501 <<<"$ports"; }; then
    echo "--publish needs a compose that publishes 47500 (dealer and first keeper) and 47501 (second keeper)" >&2
    exit 1
fi

keychain() {
    security find-generic-password -s "$1" -w 2>/dev/null ||
        { echo "no Keychain item named $1" >&2; return 1; }
}

known_secrets=(
    KEELER_DEALER_KEY=keeler-devnet-dealer
    KEELER_STANDBY_KEY=keeler-devnet-lend2-standby
    KEELER_POOL_KEY=keeler-devnet-lend2-pool
    KEELER_HTTP_KEY=keeler-devnet-dealer-http-key
    KEELER_FAUCET_KEY=keeler-devnet-faucet
    KEELER_HELIUS_KEY=keeler-helius-api-key
)
for var in $compose_vars; do
    printf '%s\n' "${known_secrets[@]%%=*}" | grep -qxF "$var" ||
        { echo "$compose names \${$var}, which no Keychain item here holds" >&2; exit 1; }
done
grep -qxF KEELER_HTTP_KEY <<<"$compose_vars" ||
    { echo "$compose does not take KEELER_HTTP_KEY, which the /health checks need" >&2; exit 1; }
secrets=()
for entry in "${known_secrets[@]}"; do
    if grep -qxF "${entry%%=*}" <<<"$compose_vars"; then secrets+=("$entry"); fi
done
if [[ -n $registry_user ]]; then
    secrets+=(DSTACK_DOCKER_PASSWORD=keeler-phala-ghcr-token)
fi
echo "handed to the CVM: ${secrets[*]%%=*}"
echo "services: ${services//$'\n'/ }; published ports: ${ports//$'\n'/ }"
env_text="" http_key=""
for entry in "${secrets[@]}"; do
    var=${entry%%=*} item=${entry#*=}
    secret_value=$(keychain "$item")
    [[ -n $secret_value ]] || { echo "Keychain item $item is empty" >&2; exit 1; }
    case $secret_value in
        *$'\n'* | *$'\r'* | *"'"* | *'"'* | *'$'* | *\\*)
            echo "Keychain item $item holds a newline, a quote, \$ or a backslash, which the env file does not carry as is" >&2
            exit 1
            ;;
    esac
    env_text+=$(printf "%s='%s'" "$var" "$secret_value")$'\n'
    [[ $var != KEELER_HTTP_KEY ]] || http_key=$secret_value
done
unset secret_value
if [[ -n $registry_user ]]; then
    env_text+=$(printf "DSTACK_DOCKER_USERNAME='%s'\nDSTACK_DOCKER_REGISTRY='ghcr.io'" "$registry_user")$'\n'
fi
env_file() { printf '%s' "$env_text"; }

phala_api_key=$(keychain keeler-phala-api-key)
run_phala() { (cd "$phala_dir" && PHALA_CLOUD_API_KEY=$phala_api_key "$phala" "$@"); }
deploy() {
    if [[ $kms == phala ]]; then
        run_phala deploy "$@"
        return
    fi
    local owner_key
    owner_key=$(keychain keeler-base-deployer)
    [[ $owner_key =~ ^(0x)?[0-9a-fA-F]{64}$ ]] ||
        { echo "Keychain item keeler-base-deployer is not a 32-byte hex key" >&2; return 1; }
    PRIVATE_KEY=$owner_key run_phala deploy "$@"
}

phala_json() {
    local out
    out=$(run_phala "$@" --json) || { echo "phala $* failed: $out" >&2; return 1; }
    printf '%s' "$out"
}
json_field() { python3 -c 'import json, sys; d = json.load(sys.stdin); d = d.get("data", d) if isinstance(d, dict) else d; print(eval(sys.argv[1], {}, {"d": d}))' "$1"; }

images=$(phala_json os-images)
grep -q "\"$os_image\"" <<<"$images" ||
    { echo "Phala Cloud does not list the OS image $os_image (phala os-images)" >&2; exit 1; }

cvms=$(phala_json cvms list --page-size 100)
existing=$(json_field '[c["cvmName"] for c in d["items"]].count("'"$name"'") if isinstance(d, dict) and isinstance(d.get("items"), list) and d.get("totalPages", 1) <= 1 and all(isinstance(c, dict) and isinstance(c.get("cvmName"), str) for c in d["items"]) else "unreadable"' <<<"$cvms")
if [[ $existing == 0 ]]; then
    deploy -n "$name" -c "$compose" -t "$instance_type" --disk-size "$disk_size" \
        --image "$os_image" --kms "$kms" --no-public-logs --no-public-sysinfo --wait --json \
        -e /dev/fd/3 3< <(env_file)
elif [[ $existing == 1 ]]; then
    deploy --cvm-id "$name" -c "$compose" -t "$instance_type" \
        --no-public-logs --no-public-sysinfo --wait --json -e /dev/fd/3 3< <(env_file)
elif [[ $existing == unreadable ]]; then
    echo "phala cvms list did not give one page of items, each with a cvmName" >&2
    exit 1
else
    echo "$existing CVMs are named $name; resolve that in the dashboard first" >&2
    exit 1
fi

cvm=$(phala_json cvms get "$name")
app_id=$(json_field 'd["app_id"]' <<<"$cvm")
domain=$(json_field 'd["gateway"]["base_domain"]' <<<"$cvm")
[[ $app_id =~ ^[0-9a-f]+$ && $domain =~ ^[a-z0-9.-]+$ ]] ||
    { echo "unexpected app id or gateway domain in phala cvms get" >&2; exit 1; }
[[ $(json_field 'd.get("public_logs")' <<<"$cvm") == False ]] ||
    { echo "the CVM's public_logs is not off" >&2; exit 1; }
[[ $(json_field 'd.get("public_sysinfo")' <<<"$cvm") == False ]] ||
    { echo "the CVM's public_sysinfo is not off" >&2; exit 1; }
url_of() { printf 'https://%s-%s.%s' "$app_id" "$1" "$domain"; }
echo "app id: $app_id"
echo "compose hash: $(json_field 'd.get("compose_hash")' <<<"$cvm")"
echo "if the compose hash changed, update the app-compose text and the pins in deploy/phala from a verified run (docs/lend-deploy.md)"
for port in $ports; do
    echo "port $port: $(url_of "$port")"
done

for service in $services; do
    status=$(curl -s -o /dev/null -w '%{http_code}' "https://$app_id-8090.$domain/logs/$service" || true)
    [[ $status != 2* ]] || { echo "the $service logs answer $status without a key" >&2; exit 1; }
done
for port in $ports; do
    url=$(url_of "$port")
    for _ in $(seq 60); do
        if curl -sf -H @<(printf 'x-keeler-key: %s\n' "$http_key") "$url/health" >/dev/null; then
            echo "$url/health answers"
            continue 2
        fi
        sleep 10
    done
    echo "$url/health does not answer after 10 minutes" >&2
    exit 1
done

$publish || exit 0
dealer_pubkey=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["pubkey"])' "$root/deploy/devnet/dealer.json")
keepers=$(python3 -c 'import json, sys; k = json.load(open(sys.argv[1]))["keepers"]; print(*k) if len(k) == 2 else sys.exit("build-params.json: not two keepers")' "$root/deploy/devnet/build-params.json")
read -r primary_pubkey standby_pubkey <<<"$keepers"
for key in "$dealer_pubkey" "$primary_pubkey" "$standby_pubkey"; do
    [[ $key =~ ^[1-9A-HJ-NP-Za-km-z]{32,44}$ ]] || { echo "'$key' in deploy/devnet is not a base58 address" >&2; exit 1; }
done
secret() { (cd "$root/worker" && npx wrangler secret put "$1"); }
printf '[{"url":"%s","pubkey":"%s"}]' "$(url_of 47500)" "$dealer_pubkey" | secret DEALERS
printf '[{"url":"%s","pubkey":"%s"},{"url":"%s","pubkey":"%s"}]' \
    "$(url_of 47500)" "$primary_pubkey" "$(url_of 47501)" "$standby_pubkey" | secret LEND_KEEPERS
echo "published DEALERS and LEND_KEEPERS"
