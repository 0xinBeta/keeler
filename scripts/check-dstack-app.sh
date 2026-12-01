#!/usr/bin/env bash
# Checks the dstack app contract on Base that decides which composes may open
# the devnet keepers' sealed keys, against the pins in <deploy/phala dir>/app.json:
#
#   {"chain_id": 8453, "kms": "0x…", "kms_from_block": n, "app": "0x…",
#    "from_block": n, "owner": "0x…", "implementation": "0x…",
#    "allow_any_device": false, "require_tcb_up_to_date": <bool>,
#    "devices": ["<64 hex>", ...], "os_images": ["<64 hex>", ...],
#    "composes": ["app-compose.json", ...]}
#
# With eth_call, eth_getStorageAt and eth_getLogs, all at one head block:
# the chain id; the app's owner(), its ERC-1967 implementation slot, and
# exactly one Upgraded event (the proxy's creation), naming that
# implementation; allowAnyDevice() and requireTcbUpToDate(); the devices
# ever added (DeviceAdded; removed ones count) equal to `devices`; the
# compose hashes ever added (ComposeHashAdded; removed ones count) equal to
# the SHA-256 of each file in `composes`, each file in the same directory;
# no device or compose hash added twice; and the OS images the key manager
# (DstackKms) ever allowed (OsImageHashAdded, and EpochPolicyChanged for
# the "os-image" policy) equal to `os_images`. The app's logs are read from
# `from_block` and the key manager's from `kms_from_block`; each range must
# hold the contract's Initialized(1) event, so neither starts after the
# contract's creation. Event and getter names are those of dstack's
# DstackAppV059.sol (the generation the Base factory deploys) and
# DstackKms.sol at commit 350a0a73ffdb6041bda69118f13d81591870b565,
# https://github.com/Dstack-TEE/dstack/tree/350a0a73ffdb6041bda69118f13d81591870b565/dstack/kms/auth-eth/contracts
#
# Prints one line per check, "ok" or "FAIL", and exits 1 when any fails, 2 on
# bad arguments. A missing or unreadable app.json fails.
#
# Usage: scripts/check-dstack-app.sh <deploy/phala dir> [rpc url]
#
# The default RPC, Tenderly's public Base gateway, serves logs of any age but
# at most 1,000 blocks per eth_getLogs call, so reading the key manager's
# history from its creation takes tens of thousands of calls. With an
# archive RPC that allows wider ranges, pass it and set CHECK_DSTACK_PAGE.
# CHECK_DSTACK_PAGE (blocks per eth_getLogs call, default 1000),
# CHECK_DSTACK_RETRIES (default 5) and CHECK_DSTACK_RETRY_DELAY (seconds,
# default 3, doubled per retry) can be overridden.
set -euo pipefail

usage="usage: scripts/check-dstack-app.sh <deploy/phala dir> [rpc url]"
(($# == 1 || $# == 2)) || { echo "$usage" >&2; exit 2; }
[[ -d $1 ]] || { echo "$1: not a directory" >&2; exit 2; }

exec python3 - "$1" "${2:-https://gateway.tenderly.co/public/base}" <<'PY'
import hashlib, json, os, re, subprocess, sys, time

TOPIC_UPGRADED_ADDRESS = "0xbc7cd75a20ee27fd9adebab32041f755214dbc6bffa90cc0225b39da2e5c2d3b"
TOPIC_INITIALIZED_UINT64 = "0xc7f505b2f371ae2175ee4913f4499e1f2633a7b5936321eed1cdaeb6115181d2"
TOPIC_COMPOSE_HASH_ADDED_BYTES32 = "0xfecb34306dd9d8b785b54d65489d06afc8822a0893ddacedff40c50a4942d0af"
TOPIC_COMPOSE_HASH_REMOVED_BYTES32 = "0x755b79bd4b0eeab344d032284a99003b2ddc018b646752ac72d681593a6e8947"
TOPIC_DEVICE_ADDED_BYTES32 = "0x67fc71ab96fe3fa3c6f78e9a00e635d591b7333ce611c0380bc577aac702243b"
TOPIC_DEVICE_REMOVED_BYTES32 = "0xe0862975ac517b0478d308012afabc4bc37c23874a18144d7f2dfb852ff95c2c"
TOPIC_OS_IMAGE_HASH_ADDED_BYTES32 = "0x4911843506849c85a5ca6e6e2c01eed2d3ab86baba619517a2aad9d5ab2aeff2"
TOPIC_EPOCH_POLICY_CHANGED_BYTES32_BYTES32_UINT256_BOOL = "0xe5c1e24f26b78aceb121d63b3eb756bb79ea689cf41b624758a1b3bddbbebe73"
POLICY_OS_IMAGE = "0xbc0346dd2a1caffcfdf89515e8a3ad921515d32b39d8e28334b87bd5a1bdb6aa"
SELECTOR_OWNER = "0x8da5cb5b"
SELECTOR_ALLOW_ANY_DEVICE = "0x3440a16a"
SELECTOR_REQUIRE_TCB_UP_TO_DATE = "0x0aa58c83"
ERC1967_IMPLEMENTATION_SLOT = "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc"

directory, rpc_url = sys.argv[1], sys.argv[2]
page = int(os.environ.get("CHECK_DSTACK_PAGE", "1000"))
retries = int(os.environ.get("CHECK_DSTACK_RETRIES", "5"))
retry_delay = float(os.environ.get("CHECK_DSTACK_RETRY_DELAY", "3"))
failed = False


class Stop(Exception):
    pass


def ok(text):
    print(f"ok    {text}", flush=True)


def fail(text):
    global failed
    failed = True
    print(f"FAIL  {text}", flush=True)


def rpc(method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
    why = ""
    for attempt in range(retries + 1):
        if attempt:
            time.sleep(retry_delay * 2 ** (attempt - 1))
        run = subprocess.run(["curl", "--silent", "--show-error", "--max-time", "60", "-H", "content-type: application/json",
                              "--data-binary", "@-", rpc_url], input=body, capture_output=True, text=True)
        if run.returncode != 0:
            why = f"curl exit {run.returncode}"
            continue
        try:
            reply = json.loads(run.stdout)
        except ValueError:
            why = f"unreadable reply ({run.stdout[:120]!r})"
            continue
        if not isinstance(reply, dict) or "result" not in reply:
            error = reply.get("error") if isinstance(reply, dict) else reply
            why = f"RPC error {json.dumps(error)[:200]}"
            continue
        return reply["result"]
    raise Stop(f"{method}: {why} after {retries + 1} tries")


def word(value, what):
    if not isinstance(value, str) or not re.fullmatch("0x[0-9a-f]{64}", value.lower()):
        raise Stop(f"{what}: not one 32-byte word: {str(value)[:80]}")
    return value.lower()[2:]


def address_of(value, what):
    w = word(value, what)
    if w[:24] != "0" * 24:
        raise Stop(f"{what}: not an address: {w}")
    return "0x" + w[24:]


def flag(value, what):
    w = word(value, what)
    if w not in ("0" * 64, "0" * 63 + "1"):
        raise Stop(f"{what}: not a bool: {w}")
    return w.endswith("1")


def logs(address, start, head):
    found, pages = [], 0
    for low in range(start, head + 1, page):
        high = min(low + page - 1, head)
        got = rpc("eth_getLogs", [{"address": address, "fromBlock": hex(low), "toBlock": hex(high)}])
        if not isinstance(got, list):
            raise Stop(f"logs {address} {low}-{high}: not a list")
        for entry in got:
            if (not isinstance(entry, dict) or str(entry.get("address", "")).lower() != address
                    or not isinstance(entry.get("topics"), list) or not entry["topics"]
                    or not all(isinstance(t, str) for t in entry["topics"])
                    or not re.fullmatch("0x[0-9a-fA-F]+", str(entry.get("blockNumber", "")))
                    or not low <= int(entry["blockNumber"], 16) <= high or entry.get("removed")):
                raise Stop(f"logs {address} {low}-{high}: a log outside the request: {json.dumps(entry)[:160]}")
            found.append(entry)
        pages += 1
    return found, pages


def topics(entries, topic0):
    return [e for e in entries if e["topics"][0].lower() == topic0]


def data_words(entries, topic0, what):
    return [word(e.get("data"), what) for e in topics(entries, topic0)]


def initialized_once(entries, what, start):
    versions = [int(word(e.get("data"), f"{what} Initialized"), 16) for e in topics(entries, TOPIC_INITIALIZED_UINT64)]
    if 1 in versions:
        ok(f"{what}: Initialized(1) within the logs read from block {start}")
    else:
        fail(f"{what}: no Initialized(1) from block {start} on: the pinned start block is after the contract's creation")


def compare_set(what, got, pinned):
    if got == pinned:
        ok(f"{what}: {len(got)}: {', '.join(sorted(got)) or 'none'}")
        return
    for extra in sorted(got - pinned):
        fail(f"{what}: {extra} on chain, not pinned")
    for missing in sorted(pinned - got):
        fail(f"{what}: {missing} pinned, not on chain")


def added_once(what, added):
    for value in sorted(set(added)):
        if added.count(value) > 1:
            fail(f"{what}: {value} added {added.count(value)} times")


def load_pins():
    path = os.path.join(directory, "app.json")
    try:
        with open(path) as f:
            pins = json.load(f)
    except (OSError, ValueError) as e:
        raise Stop(f"app.json: {path} is missing or not JSON ({e.__class__.__name__})")
    address = lambda v: isinstance(v, str) and re.fullmatch("0x[0-9a-fA-F]{40}", v)
    hashes = lambda v: isinstance(v, list) and all(isinstance(h, str) and re.fullmatch("[0-9a-f]{64}", h) for h in v) and len(set(v)) == len(v)
    block = lambda v: isinstance(v, int) and not isinstance(v, bool) and v >= 0
    shape = {
        "chain_id": block, "kms": address, "kms_from_block": block, "app": address, "from_block": block,
        "owner": address, "implementation": address,
        "allow_any_device": lambda v: v is False, "require_tcb_up_to_date": lambda v: isinstance(v, bool),
        "devices": hashes, "os_images": hashes,
        "composes": lambda v: isinstance(v, list) and v and all(isinstance(n, str) and re.fullmatch(r"[A-Za-z0-9._-]+", n) for n in v),
    }
    if not isinstance(pins, dict) or set(pins) != set(shape):
        raise Stop(f"app.json: keys must be exactly {', '.join(sorted(shape))}")
    for key, check in shape.items():
        if not check(pins[key]):
            raise Stop(f"app.json: {key} is not as the script's header describes")
    for key in ("kms", "app", "owner", "implementation"):
        pins[key] = pins[key].lower()
    composes = {}
    for name in pins["composes"]:
        try:
            with open(os.path.join(directory, name), "rb") as f:
                composes[hashlib.sha256(f.read()).hexdigest()] = name
        except OSError:
            raise Stop(f"app.json: compose file {name} is not in {directory}")
    if len(composes) != len(pins["composes"]):
        raise Stop("app.json: two compose files have the same hash")
    return pins, composes


def main():
    pins, composes = load_pins()
    ok(f"app.json: app {pins['app']}, key manager {pins['kms']}, rpc {rpc_url}, {page} blocks per log page")
    chain = int(rpc("eth_chainId", []), 16)
    if chain != pins["chain_id"]:
        raise Stop(f"chain id: {chain}, pinned {pins['chain_id']}")
    ok(f"chain id: {chain}")
    head = int(rpc("eth_blockNumber", []), 16)
    ok(f"head block: {head}")
    at = hex(head)
    app = pins["app"]

    owner = address_of(rpc("eth_call", [{"to": app, "data": SELECTOR_OWNER}, at]), "owner()")
    (ok if owner == pins["owner"] else fail)(f"owner: {owner}" + ("" if owner == pins["owner"] else f", pinned {pins['owner']}"))
    implementation = address_of(rpc("eth_getStorageAt", [app, ERC1967_IMPLEMENTATION_SLOT, at]), "implementation slot")
    good = implementation == pins["implementation"]
    (ok if good else fail)(f"implementation: {implementation}" + ("" if good else f", pinned {pins['implementation']}"))
    any_device = flag(rpc("eth_call", [{"to": app, "data": SELECTOR_ALLOW_ANY_DEVICE}, at]), "allowAnyDevice()")
    (fail if any_device else ok)(f"allowAnyDevice: {str(any_device).lower()}")
    tcb = flag(rpc("eth_call", [{"to": app, "data": SELECTOR_REQUIRE_TCB_UP_TO_DATE}, at]), "requireTcbUpToDate()")
    good = tcb == pins["require_tcb_up_to_date"]
    (ok if good else fail)(f"requireTcbUpToDate: {str(tcb).lower()}" + ("" if good else f", pinned {str(pins['require_tcb_up_to_date']).lower()}"))

    if pins["from_block"] > head or pins["kms_from_block"] > head:
        raise Stop(f"a pinned start block is after the head block {head}")
    entries, pages = logs(app, pins["from_block"], head)
    ok(f"app logs: {len(entries)} in blocks {pins['from_block']}-{head} ({pages} pages)")
    initialized_once(entries, "app", pins["from_block"])
    upgraded = [address_of(e["topics"][1] if len(e["topics"]) > 1 else None, "Upgraded")
                for e in topics(entries, TOPIC_UPGRADED_ADDRESS)]
    if upgraded == [pins["implementation"]]:
        ok(f"Upgraded: once, to {upgraded[0]}")
    else:
        fail(f"Upgraded: {len(upgraded)} events ({', '.join(upgraded) or 'none'}), pinned once to {pins['implementation']}")

    devices = data_words(entries, TOPIC_DEVICE_ADDED_BYTES32, "DeviceAdded")
    removed = data_words(entries, TOPIC_DEVICE_REMOVED_BYTES32, "DeviceRemoved")
    ok(f"devices: {len(devices)} added, {len(removed)} removed")
    compare_set("devices ever added", set(devices), set(pins["devices"]))
    added_once("device", devices)

    added = data_words(entries, TOPIC_COMPOSE_HASH_ADDED_BYTES32, "ComposeHashAdded")
    removed = data_words(entries, TOPIC_COMPOSE_HASH_REMOVED_BYTES32, "ComposeHashRemoved")
    ok(f"compose hashes: {len(added)} added, {len(removed)} removed; pinned {', '.join(f'{n} {h}' for h, n in composes.items())}")
    compare_set("compose hashes ever added", set(added), set(composes))
    added_once("compose hash", added)

    kms_entries, pages = logs(pins["kms"], pins["kms_from_block"], head)
    ok(f"key manager logs: {len(kms_entries)} in blocks {pins['kms_from_block']}-{head} ({pages} pages)")
    initialized_once(kms_entries, "key manager", pins["kms_from_block"])
    images = set(data_words(kms_entries, TOPIC_OS_IMAGE_HASH_ADDED_BYTES32, "OsImageHashAdded"))
    for e in topics(kms_entries, TOPIC_EPOCH_POLICY_CHANGED_BYTES32_BYTES32_UINT256_BOOL):
        if len(e["topics"]) != 4:
            raise Stop("EpochPolicyChanged: not four topics")
        if e["topics"][1].lower() == POLICY_OS_IMAGE and flag(e.get("data"), "EpochPolicyChanged enabled"):
            images.add(word(e["topics"][2], "EpochPolicyChanged value"))
    compare_set("OS images ever allowed by the key manager", images, set(pins["os_images"]))


try:
    main()
except Stop as e:
    fail(str(e))
except Exception as e:
    fail(f"unexpected reply: {e.__class__.__name__}: {str(e)[:200]}")
sys.exit(1 if failed else 0)
PY
