#!/usr/bin/env bash
# Checks the dstack app contract on Base that decides which composes may open
# the devnet keepers' sealed keys, against the pins in <deploy/phala dir>/app.json:
#
#   {"chain_id": 8453, "kms": "0x…", "kms_implementation": "0x…",
#    "kms_created_block": n, "kms_from_block": n, "app": "0x…",
#    "from_block": n, "owner": "0x…", "implementation": "0x…",
#    "allow_any_device": false, "require_tcb_up_to_date": <bool>,
#    "devices": ["<64 hex>", ...], "os_images": ["<64 hex>", ...],
#    "composes": ["app-compose.json", ...]}
#
# and ties it to the CVM: `app` must equal the app-id event pinned in
# <dir>/attestation.json.
#
# With eth_getBlockByNumber, eth_call, eth_getStorageAt and eth_getLogs, all
# at one head block, which must be at most 10 minutes behind this machine's
# clock: the chain id; the key manager's ERC-1967 implementation slot; the
# app's creation, as exactly one AppDeployedViaFactory event of the key
# manager naming the app, at block `from_block` (the app's owner cannot forge
# a key manager event, so no app history before `from_block` exists); the
# app's owner(), its implementation slot and exactly one Upgraded event (the
# proxy's creation) naming that implementation; allowAnyDevice() false and
# requireTcbUpToDate() as pinned; the devices ever added (DeviceAdded;
# removed ones count) equal to `devices`; and the compose hashes ever added
# (ComposeHashAdded; removed ones count) equal to the SHA-256 of each file in
# `composes`, each file in the same directory.
#
# The OS images: `os_images` is every image the key manager (DstackKms)
# allowed at block `kms_from_block` (at or before `from_block`, at or after
# `kms_created_block`) or allowed since, through OsImageHashAdded and
# EpochPolicyChanged for the "os-image" policy at any root epoch; a removal
# never takes an image out. The default, fast mode reads the key manager's
# logs from `kms_from_block` and fails on any image allowed since that is not
# pinned: what was allowed at `kms_from_block` is taken on trust from the
# pins. Full mode (CHECK_DSTACK_FULL=1) reads them from `kms_created_block`,
# which must hold the key manager's Initialized(1) event, replays every
# addition and removal before `kms_from_block`, and requires the images
# allowed then plus those allowed since to equal `os_images` exactly: it
# proves the snapshot fast mode trusts.
#
# Not detected: an RPC that leaves a log out of a page it answers, and
# anything a reorganisation changes, since logs are read up to the head,
# which is not final.
#
# Event and getter names are those of dstack's DstackAppV059.sol (the
# generation the Base factory deploys) and DstackKms.sol at commit
# 350a0a73ffdb6041bda69118f13d81591870b565,
# https://github.com/Dstack-TEE/dstack/tree/350a0a73ffdb6041bda69118f13d81591870b565/dstack/kms/auth-eth/contracts
#
# Prints one line per check, "ok" or "FAIL", and exits 1 when any fails, 2 on
# bad arguments. A missing or unreadable app.json or attestation.json fails.
#
# Usage: scripts/check-dstack-app.sh <deploy/phala dir> [rpc url]
#
# The default RPC, Tenderly's public Base gateway, serves logs of any age but
# at most 1,000 blocks per eth_getLogs call; full mode from the key manager's
# creation is over 31,000 calls. With an archive RPC that allows wider
# ranges, pass it and set CHECK_DSTACK_PAGE. CHECK_DSTACK_PAGE (blocks per
# eth_getLogs call, default 1000), CHECK_DSTACK_RETRIES (default 5) and
# CHECK_DSTACK_RETRY_DELAY (seconds, default 3, doubled per retry) can be
# overridden.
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
TOPIC_OS_IMAGE_HASH_REMOVED_BYTES32 = "0x99b3cee95daf3138d0c982299cd0264f5b7a61aa629b42b92f3ec8966aa7f6fe"
TOPIC_EPOCH_POLICY_CHANGED_BYTES32_BYTES32_UINT256_BOOL = "0xe5c1e24f26b78aceb121d63b3eb756bb79ea689cf41b624758a1b3bddbbebe73"
TOPIC_APP_DEPLOYED_VIA_FACTORY_ADDRESS_ADDRESS = "0xfd86d7f6962eba3b7a3bf9129c06c0b2f885e1c61ef2c9f0dbb856be0deefdee"
POLICY_OS_IMAGE = "0xbc0346dd2a1caffcfdf89515e8a3ad921515d32b39d8e28334b87bd5a1bdb6aa"
SELECTOR_OWNER = "0x8da5cb5b"
SELECTOR_ALLOW_ANY_DEVICE = "0x3440a16a"
SELECTOR_REQUIRE_TCB_UP_TO_DATE = "0x0aa58c83"
ERC1967_IMPLEMENTATION_SLOT = "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc"
MAX_HEAD_AGE_SECS = 600

directory, rpc_url = sys.argv[1], sys.argv[2]
page = int(os.environ.get("CHECK_DSTACK_PAGE", "1000"))
retries = int(os.environ.get("CHECK_DSTACK_RETRIES", "5"))
retry_delay = float(os.environ.get("CHECK_DSTACK_RETRY_DELAY", "3"))
full = os.environ.get("CHECK_DSTACK_FULL", "") == "1"
failed = False


class Stop(Exception):
    pass


def ok(text):
    print(f"ok    {text}", flush=True)


def fail(text):
    global failed
    failed = True
    print(f"FAIL  {text}", flush=True)


def check(good, text):
    (ok if good else fail)(text)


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


def quantity(value, what):
    if not isinstance(value, str) or not re.fullmatch("0x[0-9a-fA-F]+", value):
        raise Stop(f"{what}: not a hex quantity: {str(value)[:80]}")
    return int(value, 16)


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
                    or not low <= quantity(entry.get("blockNumber"), "log blockNumber") <= high
                    or entry.get("removed")):
                raise Stop(f"logs {address} {low}-{high}: a log outside the request: {json.dumps(entry)[:160]}")
            entry["_order"] = (quantity(entry["blockNumber"], "log blockNumber"), quantity(entry.get("logIndex"), "log logIndex"))
            found.append(entry)
        pages += 1
    return sorted(found, key=lambda e: e["_order"]), pages


def topics(entries, topic0):
    return [e for e in entries if e["topics"][0].lower() == topic0]


def data_words(entries, topic0, what):
    return [word(e.get("data"), what) for e in topics(entries, topic0)]


def compare_set(what, got, pinned):
    if got == pinned:
        ok(f"{what}: {len(got)}: {', '.join(sorted(got)) or 'none'}")
        return
    for extra in sorted(got - pinned):
        fail(f"{what}: {extra} on chain, not pinned")
    for missing in sorted(pinned - got):
        fail(f"{what}: {missing} pinned, not on chain")


def os_image_changes(entries):
    for e in entries:
        t = e["topics"][0].lower()
        if t == TOPIC_OS_IMAGE_HASH_ADDED_BYTES32:
            yield e, 0, word(e.get("data"), "OsImageHashAdded"), True
        elif t == TOPIC_OS_IMAGE_HASH_REMOVED_BYTES32:
            yield e, 0, word(e.get("data"), "OsImageHashRemoved"), False
        elif t == TOPIC_EPOCH_POLICY_CHANGED_BYTES32_BYTES32_UINT256_BOOL:
            if len(e["topics"]) != 4:
                raise Stop("EpochPolicyChanged: not four topics")
            if e["topics"][1].lower() == POLICY_OS_IMAGE:
                yield (e, int(word(e["topics"][3], "EpochPolicyChanged epoch"), 16),
                       word(e["topics"][2], "EpochPolicyChanged value"), flag(e.get("data"), "EpochPolicyChanged enabled"))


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
        "chain_id": block, "kms": address, "kms_implementation": address, "kms_created_block": block,
        "kms_from_block": block, "app": address, "from_block": block,
        "owner": address, "implementation": address,
        "allow_any_device": lambda v: v is False, "require_tcb_up_to_date": lambda v: isinstance(v, bool),
        "devices": hashes, "os_images": hashes,
        "composes": lambda v: isinstance(v, list) and v and all(isinstance(n, str) and re.fullmatch(r"[A-Za-z0-9._-]+", n) for n in v),
    }
    if not isinstance(pins, dict) or set(pins) != set(shape):
        raise Stop(f"app.json: keys must be exactly {', '.join(sorted(shape))}")
    for key, test in shape.items():
        if not test(pins[key]):
            raise Stop(f"app.json: {key} is not as the script's header describes")
    if not pins["kms_created_block"] <= pins["kms_from_block"] <= pins["from_block"]:
        raise Stop("app.json: kms_created_block <= kms_from_block <= from_block does not hold")
    for key in ("kms", "kms_implementation", "app", "owner", "implementation"):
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
    path = os.path.join(directory, "attestation.json")
    try:
        with open(path) as f:
            app_id = json.load(f)["events"]["app-id"]
    except (OSError, ValueError, KeyError, TypeError) as e:
        raise Stop(f"attestation.json: {path} is missing or has no events.app-id ({e.__class__.__name__})")
    if not isinstance(app_id, str) or app_id.lower() != pins["app"][2:]:
        raise Stop(f"attestation.json: app-id {str(app_id)[:42]} is not app.json's app {pins['app']}")
    return pins, composes


def main():
    pins, composes = load_pins()
    app, kms = pins["app"], pins["kms"]
    ok(f"app.json: app {app} (the app-id in attestation.json), key manager {kms}, rpc {rpc_url}, "
       f"{page} blocks per log page, {'full' if full else 'fast'} mode")
    chain = quantity(rpc("eth_chainId", []), "eth_chainId")
    if chain != pins["chain_id"]:
        raise Stop(f"chain id: {chain}, pinned {pins['chain_id']}")
    ok(f"chain id: {chain}")
    head = quantity(rpc("eth_blockNumber", []), "eth_blockNumber")
    at = hex(head)
    block = rpc("eth_getBlockByNumber", [at, False])
    if not isinstance(block, dict):
        raise Stop(f"head block {head}: not a block")
    age = int(time.time()) - quantity(block.get("timestamp"), "head block timestamp")
    check(age <= MAX_HEAD_AGE_SECS, f"head block: {head}, {age} s old" + ("" if age <= MAX_HEAD_AGE_SECS else f", over {MAX_HEAD_AGE_SECS} s"))

    got = address_of(rpc("eth_getStorageAt", [kms, ERC1967_IMPLEMENTATION_SLOT, at]), "key manager implementation slot")
    check(got == pins["kms_implementation"], f"key manager implementation: {got}" + ("" if got == pins["kms_implementation"] else f", pinned {pins['kms_implementation']}"))
    got = address_of(rpc("eth_call", [{"to": app, "data": SELECTOR_OWNER}, at]), "owner()")
    check(got == pins["owner"], f"owner: {got}" + ("" if got == pins["owner"] else f", pinned {pins['owner']}"))
    got = address_of(rpc("eth_getStorageAt", [app, ERC1967_IMPLEMENTATION_SLOT, at]), "implementation slot")
    check(got == pins["implementation"], f"implementation: {got}" + ("" if got == pins["implementation"] else f", pinned {pins['implementation']}"))
    any_device = flag(rpc("eth_call", [{"to": app, "data": SELECTOR_ALLOW_ANY_DEVICE}, at]), "allowAnyDevice()")
    check(not any_device, f"allowAnyDevice: {str(any_device).lower()}")
    tcb = flag(rpc("eth_call", [{"to": app, "data": SELECTOR_REQUIRE_TCB_UP_TO_DATE}, at]), "requireTcbUpToDate()")
    good = tcb == pins["require_tcb_up_to_date"]
    check(good, f"requireTcbUpToDate: {str(tcb).lower()}" + ("" if good else f", pinned {str(pins['require_tcb_up_to_date']).lower()}"))

    if pins["from_block"] > head:
        raise Stop(f"from_block {pins['from_block']} is after the head block {head}")
    kms_start = pins["kms_created_block"] if full else pins["kms_from_block"]
    kms_entries, pages = logs(kms, kms_start, head)
    ok(f"key manager logs: {len(kms_entries)} in blocks {kms_start}-{head} ({pages} pages)")
    anchors = [e["_order"][0] for e in topics(kms_entries, TOPIC_APP_DEPLOYED_VIA_FACTORY_ADDRESS_ADDRESS)
               if len(e["topics"]) == 3 and address_of(e["topics"][1], "AppDeployedViaFactory appId") == app]
    check(anchors == [pins["from_block"]],
          f"app creation: AppDeployedViaFactory for the app at blocks {anchors or 'none'}" +
          ("" if anchors == [pins["from_block"]] else f", pinned exactly once at {pins['from_block']}"))

    images = set(pins["os_images"])
    allowed = {}
    since = set()
    for e, epoch, image, enabled in os_image_changes(kms_entries):
        if e["_order"][0] < pins["kms_from_block"]:
            allowed[(epoch, image)] = enabled
        elif enabled:
            since.add(image)
    at_start = {image for (_, image), on in allowed.items() if on}
    ok(f"OS images allowed since block {pins['kms_from_block']}: {len(since)}: {', '.join(sorted(since)) or 'none'}")
    if full:
        initialized = [int(word(e.get("data"), "Initialized"), 16) for e in topics(kms_entries, TOPIC_INITIALIZED_UINT64)]
        check(1 in initialized, f"key manager: Initialized(1) {'within' if 1 in initialized else 'not within'} the logs read from block {kms_start}")
        ok(f"OS images allowed at block {pins['kms_from_block']}: {len(at_start)}")
        compare_set("OS images allowed at kms_from_block or since", at_start | since, images)
    else:
        for extra in sorted(since - images):
            fail(f"OS images: {extra} allowed since block {pins['kms_from_block']}, not pinned")
        if since <= images:
            ok(f"OS images: every one allowed since block {pins['kms_from_block']} is pinned; the "
               f"{len(images - since)} others pinned are taken on trust as those allowed then (CHECK_DSTACK_FULL=1 proves it)")

    entries, pages = logs(app, pins["from_block"], head)
    ok(f"app logs: {len(entries)} in blocks {pins['from_block']}-{head} ({pages} pages)")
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

    added = data_words(entries, TOPIC_COMPOSE_HASH_ADDED_BYTES32, "ComposeHashAdded")
    removed = data_words(entries, TOPIC_COMPOSE_HASH_REMOVED_BYTES32, "ComposeHashRemoved")
    ok(f"compose hashes: {len(added)} added, {len(removed)} removed; pinned {', '.join(f'{n} {h}' for h, n in composes.items())}")
    compare_set("compose hashes ever added", set(added), set(composes))


try:
    main()
except Stop as e:
    fail(str(e))
except Exception as e:
    fail(f"unexpected reply: {e.__class__.__name__}: {str(e)[:200]}")
sys.exit(1 if failed else 0)
PY
