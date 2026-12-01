# Keeler Lend: running the keeper

A keeper is one of the program's `KEEPERS` keys (up to 4). It holds the openings of the pool's
notes (the reserve, every receipt and position), signs tickets, fills ticketed intents, builds the
owner-signed `redeem` and `draw`, and liquidates. Every keeper of the set works under the one pool
key: its lend keypair is its own signing key under the viewing key the pool key derives, which
must be the program's `POOL_VIEWING`, so all of them read and write the same notes. The page and Worker side is in `docs/lend-api.md`; the design
is in `docs/plan-lend.md`. The code is `cli/src/keeper.rs` (logic, HTTP, records),
`cli/src/lend_chain.rs` (the chain) and `cli/src/lend_auth.rs` (request and ticket signatures).

## Configure and run

The keeper runs inside the dealer, on the dealer's HTTP server, when the dealer config has a
`lend` section (it needs `http`):

```json
"lend": {
  "program_id": "A7qaBKJ1gJRcKwMWyyRdr9YhmbBmnMaemM9Sijah3EbC",
  "network": "devnet",
  "key": { "keychain": "keeler-lend-keeper" },
  "pool_key": { "keychain": "keeler-lend-pool" },
  "role": "primary",
  "origins": ["https://keeler.example"],
  "state_file": "~/.local/state/keeler/keeper.json",
  "pause_file": "~/.local/state/keeler/lend.pause",
  "price": "test",
  "price_refresh_secs": 45,
  "limits": {
    "max_pool_size": 0,
    "max_supply_per_wallet": 0,
    "max_total_collateral": 0,
    "max_position_collateral": 0,
    "max_position_debt": 0,
    "min_position_debt": 0,
    "min_supply": 1000000,
    "min_collateral": 10000000,
    "min_deposit_add": 1,
    "min_repay": 10000,
    "min_redeem": 10000,
    "min_borrow": 10000,
    "min_withdraw": 10000000,
    "tickets_per_wallet_hour": 30,
    "open_per_wallet": 4,
    "max_open_intents": 64,
    "builds_per_wallet_hour": 60,
    "reservation_secs": 20,
    "ticket_secs": 600,
    "bucket_secs": 600,
    "bound_margin_bps": 50
  },
  "poll_secs": 2
}
```

On devnet the keepers run either in the Phala Cloud CVM (`docs/lend-deploy.md`, "On Phala Cloud"),
which is how they run today, or through `scripts/run-dealer.sh <config>`, never both at once. For a
config with `lend`, `scripts/run-dealer.sh` finds the deployment whose
`target/devnet-<name>/program-id` is `lend.program_id`, builds the binary in
`target/devnet-<name>/dealer-cargo` with the build parameters `scripts/deploy-lend-devnet.sh`
recorded in `build-params.json` (`keepers`, `pool_viewing` and the rest; it refuses to run if the
dealer is not one of `keepers`, or if `lend.pool_key` is not the Keychain item
`keeler-devnet-<name>-pool`), and points the keeper at the deployment's own copy of the proving keys
(`KEELER_LEND_KEYS_DIR=target/devnet-<name>/keys`), so a rebuild of `lend/target` cannot change them
under a running keeper. The keeper key is `lend.key` when set (the script checks its address is one
of `keepers`), else the dealer key. The script writes `DEALERS` as soon as the dealer's tunnel has a
URL, and `LEND_KEEPERS` (the dealer's keeper) whenever its URL changes. With `--standby` it also
runs the other keeper of `keepers` as a standby (`keeler keeper`, key in
`keeler-devnet-<name>-standby`, the same lend section with `role: standby` and no `key`, on the next
port behind its own tunnel) and adds it to `LEND_KEEPERS`, after the dealer's keeper, once its
tunnel has a URL.

Inside the dealer the keeper starts on its own thread: the swap routes serve at once, and the lend
routes answer 503 with `{"starting": "..."}` (no `error` field, so the Worker tries the next keeper)
until the keeper has connected and settled its records. A start that fails (network, indexer) is
logged and retried, from 5 s doubling to 5 minutes; swaps go on meanwhile.

Or alone, with no swap program: `keeler keeper <config>`, where the config is

```json
{
  "network": { "rpc_url": "...", "indexer_url": "...", "prover": "local" },
  "key": { "keychain": "keeler-lend-keeper" },
  "http": { "listen": "127.0.0.1:8789", "key": { "keychain": "keeler-lend-http" } },
  "lend": { ... as above ... }
}
```

| Field | Meaning |
| --- | --- |
| `program_id` | Must be the program this binary was built for (`KEELER_LEND_PROGRAM_ID` at build time) |
| `network` | The name in the session text the wallet signs (`Network: <network>`); must match the page's. Lowercase letters, digits and `-`; any name containing `mainnet` is treated as mainnet. The keeper (and the dealer) refuse to start when the RPC's genesis hash is not that network's (`mainnet`, `devnet`, anything else local) |
| `origins` | Required: the page origins a session may name (`Origin:` in its text), each `https://host` or `http://host[:port]`; on mainnet `https://` only |
| `poll_secs` | Seconds between passes (1 to 60) |
| `key` | The keeper key; default the config's `key`. It must be one of the program's `KEEPERS`. A `sealed` source makes the keeper look after itself (below, "Sealed keys") |
| `pool_key` | The pool key; default the keeper key. The viewing key it derives must be the program's `POOL_VIEWING`. On mainnet it must not be a keeper key |

Both are checked against what the binary was compiled with: the keeper is built with the deployed
program's build parameters (`KEELER_LEND_PROGRAM_ID`, `KEELER_LEND_KEEPERS`,
`KEELER_LEND_POOL_VIEWING` and the vault's, from `build-params.json`) in its environment, and a key
that does not match is refused with the values the binary holds. The keeper binary is always built
without the `mainnet` feature (its verifying keys exist only after the ceremony), so these values,
not that feature, are what make it a mainnet keeper.

| Field | Meaning |
| --- | --- |
| `role` | `primary` (default) or `standby`. A standby liquidates a position only once it has been past the threshold for `standby_grace_secs` (default 45, at most 600; the clock restarts when it recovers), and re-posts the test price only `price_refresh_secs` + 15 s after the last post, never over a fresh one (its `price_refresh_secs` is at most 60) |
| `liquidation_priority_fee` | Micro-lamports per compute unit on liquidations and their funding self-transfer; default `network.priority_fee` (which every other keeper and dealer transaction pays, default 0). Both are at most 5,000,000 |
| `admin_key` | For `keeler lend-init-reserve`, and for a keeper whose key is sealed, which creates the reserve itself |
| `state_file` | Default `~/.local/state/keeler/keeper-<keeper pubkey>.json`. A leading `~/` here and in `pause_file` is the home directory |
| `pause_file` | While this file exists: no new supply tickets or fills, no deposit tickets or fills that open a position, no borrowing |
| `price` | `test`: the vault's test price account (local networks, devnet). `pyth`: the vault's Pyth `PriceUpdateV2` account compiled into the program |
| `attestation` | Optional, `{"dstack": "<socket path>"}`: the dstack guest agent's unix socket (`/var/run/dstack.sock` in a dstack CVM), from which `/lend/attestation` gets a TDX quote (`docs/lend-api.md`, "Attestation"). Without it the route answers 404. Nothing reads the socket until a request comes, so a missing or unreadable socket only makes the route answer 503. The 20 s bound covers the exchange once connected; connecting has no timeout, so a guest agent that stops accepting connections holds the one attestation slot (later requests answer 503 `busy`) until the keeper restarts |
| `price_refresh_secs` | `price: "test"` only: how often the keeper re-posts the test price (5 to 80, default 45; the program refuses a price older than 90 s, the keeper's own draws one older than 65 s) |
| `test_price` | Optional, `{"vault", "price", "confidence"}`: the test price the keeper posts while no control file names one (below, "The test price"). Refused on mainnet, with `price` other than `test`, and on a standby |
| `limits.max_pool_size` | Most the pool may hold: supply plus open supply tickets, checked at the ticket and again at the fill (a supply that no longer fits waits out its expiry and is refunded) |
| `limits.max_supply_per_wallet` | Most one wallet may have supplied: its receipts' value plus its open supply tickets |
| `limits.max_total_collateral`, `max_position_collateral` | Most collateral in all positions, and in one, open deposit tickets counted; both checked at the ticket and again at the fill. A deposit into an existing position (a top-up, which may save it) is never held to `max_total_collateral` |
| `limits.max_position_debt` | Most debt one position may take on by borrowing |
| `limits.min_position_debt` | A borrow leaves at least this debt (and the vault's minimum), and a repay ticket that does not repay everything must leave at least this. A withdrawal from a position already under it (a part liquidation, a raised limit) is allowed. On mainnet it must be set |
| `limits.min_supply`, `min_collateral`, `min_deposit_add`, `min_repay` | Ticket minimums; the program's own minimums are the floor |
| `limits.min_redeem` | Smallest redeem build, unless it empties the receipt |
| `limits.min_borrow`, `min_withdraw` | Smallest borrow and collateral withdrawal in a draw build (a withdrawal that empties the position is always allowed) |
| `limits.tickets_per_wallet_hour` | Tickets one wallet may take in an hour |
| `limits.open_per_wallet` | Open tickets one wallet may hold at once |
| `limits.max_open_intents` | Open tickets across all wallets whose intent the keeper has seen on chain; repays and deposits into an existing position are not counted or refused, so a position can always be saved |
| `limits.builds_per_wallet_hour` | Owner builds (`/lend/build`) one wallet may ask for in an hour |
| `limits.reservation_secs` | How long an owner build holds the pool for its wallet (5 to 120) |
| `limits.ticket_secs` | Ticket and intent lifetime (120 to 900; the page refuses outside 60 to 900) |
| `limits.bucket_secs` | `/lend/pools` refresh period (at least 60) |
| `limits.bound_margin_bps` | The draw bound sits this far below `price − confidence`, the liquidation bound this far above `price + confidence` |

The `max_*` caps are off at 0. Open tickets of other wallets count toward the pool-wide caps
(`max_pool_size`, `max_total_collateral`) only once their intent has been seen on chain, so
unfunded tickets cannot fill a cap for everyone; a wallet's own open tickets always count against
it. On mainnet the keeper refuses to start with any cap at 0, `min_position_debt` at 0, an
`http://` origin, the keeper, pool, admin, Helius or (standalone) HTTP key read from a file, the
environment or a sealed file, `http.allow_remote`, `price: "test"` or `test_price`; the dealer refuses a `faucet` section, a key
read from a file or the environment, or `http.allow_remote`.

Each connection is read on a thread of its own, up to 16 at once; the 17th gets a 503. A client
has 3 s to send its request line and headers (1 s when `http.allow_remote` is set), so one slow
client holds up no other, but 16 of them, opened again as each times out, keep every other request
out: the limit bounds the server's threads, not who may use them. Lend requests (up to 8 at once)
have a 30 s deadline and a 16 KiB body cap; the swap routes keep their 4 KiB cap, are answered one
at a time, and each gets 3 s for its body and reply once its turn comes. Every route, `/health`
included, needs the `x-keeler-key` header and is loopback only unless `http.allow_remote` is set
(refused on mainnet; for a host whose gateway is the only way in, such as the Phala Cloud CVM of
`deploy/phala`); the dealer's quote port (`listen`) stays loopback only. Behind that gateway the
port is public: anyone can open connections, and only the key turns them away. The gateway ends
TLS, so it sees the key in clear.

On the CVM (`scripts/deploy-phala.sh`), the cut-over goes in this order: pause the Worker, wait
until the open tickets and quotes have run out, stop the local `keeler dealer` and `keeler keeper`
(the script refuses to run while either runs on the host it runs on), deploy, check, publish
(`--publish`). The CVM starts from empty volumes: the local tickets, builds in flight and quote
book do not carry over. Wallets must be in
the user registry: an unregistered wallet gets a 400 saying so.

`/lend/pools` gives coarse figures: the reserve accrued to the start of the current bucket
(`bucket_secs`, default 10 minutes), with size, utilisation and both rates rounded to two
significant figures, recomputed at most once per bucket. Each pass also works out the pool's
surplus (idle plus debt less what suppliers are owed) and bad debt (the debt of positions whose
collateral at `price − confidence` is worth less than it), logs them when they change, and gives
them coarse in `/lend/pools`; while the bad debt exceeds the surplus, borrowing is refused (403).

## CLI commands

| Command | What |
| --- | --- |
| `keeler keeper <keeper config>` | The keeper and its HTTP routes without a dealer |
| `keeler lend-init-reserve <keeper config>` | Creates the pool's reserve once; the keeper pays, `lend.admin_key` co-signs (local and devnet; on mainnet the reserve is created by `keeler deploy reserve check` / `create` inside `scripts/deploy-mainnet.sh`, and `lend.network` must be exactly `mainnet` there) |
| `keeler lend-set-price <keeper config> <vault> <price> <confidence>` | Writes the vault's test price (debt base units per collateral base unit x 1e12, so $10 per tSOL in tUSD is `10000000000`) and saves it as the value a running keeper keeps posting. Refused when `network` is `mainnet` or `price` is not `test`; the program refuses it in a build without `test-price` |
| `keeler lend-fund <keeper config> <amount>` | Shields `amount` (base units) of the debt token from the keeper key's own token account to the keeper's lend address, where its liquidations pay from. The keeper key pays the fee |
| `keeler lend-balance <keeper config>` | The debt token and the collateral held privately at the keeper's lend address, and the largest position's debt in its state file (with a note when the funds are short) |
| `keeler enclave-keys <config>` | Opens or makes the sealed keeper, pool and admin keys in a dstack CVM and serves their public keys (below, "Sealed keys") |
| `keeler attest-check <site url> <dir>` | Checks the attestation of every keeper the binary was compiled with, through the site's `/api/lend/attestation`; below |
| `keeler lend-sweep <keeper config>` | Unshields the collateral liquidations paid to the keeper's lend address to the keeper key's public account, four notes per transaction. Refused when there is no separate `pool_key` (the lend address is then the dealer's own wallet and its SOL is swap inventory) |

Each keeper liquidates from its own lend address (its key under the pool viewing key), so fund
every keeper of the set, the standby too, with at least the largest position's debt, and sweep
what liquidations pay in. A running keeper checks once a minute and logs a warning while its
balance is under the largest position's debt.

### `keeler attest-check`

`keeler attest-check <site url> <dir>` reads `attestation.json`, `app-compose.json` and
`docker-compose.yml` from `<dir>` (`deploy/phala` for the devnet CVM; `attestation.json` and
`app-compose.json` are not committed yet and come with the Phala deployment change, and the checker
refuses a directory without them), prints the program id, keeper
set and pool viewing key the binary was compiled with, then for each keeper of that set draws a
32-byte nonce, asks `<site>/api/lend/attestation?keeper=<address>&nonce=<hex>` (a 429, as from the
Worker's limit of 30 a minute shared by everyone, is retried after 20 s and a 503 after 5 s, three
retries in all) and prints one line per check, `<keeper> <check>: ok|FAIL <value read>`. It
exits non-zero when any check fails. A plain `cargo build` compiles fixture values, so build it with
`scripts/build-keeper.sh deploy/devnet/build-params.json <target dir>`, or run the published image.

- `quote`: verified with `dcap-qvl` against Intel's root, with collateral fetched from Intel's PCS
  (`https://api.trustedservices.intel.com`, which must be reachable) at the local clock. It refuses
  a debug TD and a revoked TCB.
- `platform` is `dstack-tdx`; `keeper` is the address asked; `tcb status` is one listed in
  `attestation.json` (`tcb_status`, dcap-qvl's names such as `UpToDate`), advisory ids printed;
  `not debug`: the TD attributes' debug bit is clear.
- `report_data` is the binding (`docs/lend-api.md`, "Attestation") recomputed from the nonce and the
  compiled values; `signature` verifies under the keeper's address.
- `mrtd`, `rtmr0`, `rtmr1`, `rtmr2` equal `attestation.json`.
- `rtmr3`: the event log's register-3 entries replayed, `digest = SHA-384(le32(0x08000001) ‖ ":" ‖
  name ‖ ":" ‖ payload)` and `rtmr3 = SHA-384(rtmr3 ‖ digest)` from 48 zero bytes, equal the quote's.
  The replay refuses another event type, a name with ":", a stated digest that is not the payload's,
  an entry with `"version"` other than 1, any entry after `system-ready`, and a log without one.
- Each event `attestation.json` pins in `events` (name to payload hex; `app-id`, `os-image-hash`,
  `key-provider` and `storage-encrypted` are required) appears exactly once with that payload. `instance-id` is printed.
- `app-compose`: the reply's `appCompose` is byte for byte `app-compose.json`; `compose-hash`: the
  `compose-hash` event appears once and is its SHA-256; `docker-compose`: its `docker_compose_file`
  is byte for byte `docker-compose.yml`.

`attestation.json` is `{"mrtd", "rtmr0", "rtmr1", "rtmr2": 96 lowercase hex, "events": {name: hex},
"tcb_status": [...]}`; a missing or malformed value, or any other field, is refused.

## The test price

With `price: "test"` (never on mainnet: the keeper refuses `test` there, and refuses to post a price
with `pyth`) the keeper keeps the vault's test price fresh: before each pass, when the account is
older than `price_refresh_secs` or does not hold the wanted value, it posts it again with chain time
as the publish time. The wanted value is the control file `<state_file without extension>.price.json`
(`{"vault", "price", "confidence"}`, mode 0600) that `keeler lend-set-price` writes, else the price
already on chain. With no control file, `lend.test_price` (primary only) comes before the price
on chain, so a keeper whose key no one outside the CVM holds still has a price to post; moving it
then takes a new config, and so a new image. So `lend-set-price` moves the price a running keeper keeps (how a liquidation is
triggered by hand), and the keeper never invents a price: with no control file and no account it
posts nothing. Each post costs a transaction fee.

A standby posts only once the price is `price_refresh_secs` + 15 s old, never over a fresh one, so
the primary's value stands. Each keeper's control file is next to its own state file: run
`lend-set-price` with the primary's config only (a standby with no control file re-posts the price
on chain), or both keepers keep writing their own value over each other's.

On the CVM of `deploy/phala` the control files would sit in the keepers' volumes, which nothing
outside the CVM writes, so neither CVM keeper has one. `lend-set-price` run on another machine, with
a config for the same pool and one of its keeper keys, still posts the price on chain (and writes its control
file on that machine, next to that config's state file); the CVM keepers then keep re-posting the
price on chain, so the new price stays. A control file left on that machine is read only by a
keeper started there with that config.

## Sealed keys

A key source `{"sealed": {"dstack": "/var/run/dstack.sock", "file": "/keys/primary.sealed"}}` is a
Solana keypair sealed in a dstack CVM. The file holds a header (`KEELSEAL`, version 1, the key
manager's root epoch and app epoch as little-endian 32-bit numbers, a 24-byte random nonce) and the
keypair's JSON array encrypted with XChaCha20-Poly1305 under the key the guest agent gives for
`POST /v1/GetKey` `{"domain": "keeler/seal/v1", "algorithm": "ed25519"}` with the header's two
epochs; the associated data is `keeler-sealed-v1`, the two epochs and the file's name (not its
directory), so a file renamed to another role does not open. That key depends on the key manager's
root key, the app id and the epochs; the key manager releases it only to a CVM whose compose hash
and device the app's contract allows.

The source only opens. A missing file, one that does not open, or a guest agent that does not
answer is an error; nothing makes a key there. Nothing reads such a key from the environment, an
argument or a clear file, and nothing exports it. On mainnet it is refused like `file` and `env`.
It gives only a keypair: as the Helius key or an HTTP key it is refused when the key is read, so a
keypair never ends up in a URL or a header.

`keeler enclave-keys <config>` makes them, on the CVM's first boot. The config is

```json
{
  "http": { "listen": "0.0.0.0:47500", "key": { "env": "KEELER_HTTP_KEY" }, "allow_remote": true },
  "dstack": "/var/run/dstack.sock",
  "keepers": ["/keys/primary.sealed", "/keys/standby.sealed"],
  "pool": "/keys/pool.sealed",
  "admin": "/keys/admin.sealed"
}
```

It opens each file, or when it is absent makes a keypair from the system's randomness, seals it under
the epochs the CVM booted with, writes it to a temporary file in the same directory (mode 0600,
synced), links it to the final name (an existing file is never replaced), syncs the directory and
reads it back; a file that does not read back is removed, so the next start makes it again. A
temporary file a crash left behind (`.<name>.sealing`) is removed first. It logs, per file name,
whether it opened or made it. Then it serves, behind `x-keeler-key` (at least 16 characters), `GET /health` and
`GET /lend/enclave-keys`:

```json
{ "keepers": ["<base58>", "..."], "poolViewing": "<66 hex>", "admin": "<base58>", "appCompose": "<the guest agent's app-compose text>" }
```

`poolViewing` is the viewing key the pool key derives (`keeler deploy viewing-key` gives the same
for a Keychain item). The program and the keeper image are built for these values; the Worker does
not forward this path.

A keeper whose keeper key is `sealed`, in the dealer or alone, also:

- at start, when `admin_key` is set and the chain shows no reserve after the keeper's recovery,
  creates it as `keeler lend-init-reserve` does (the keeper pays, the admin co-signs; the program
  refuses a second one). Send the keeper key SOL before its first start with the admin key; a
  failure (no SOL, say) is logged and the keeper serves on, and only a restart tries again.
- once a minute, after the pass's own work (a liquidation never waits on it), shields the debt
  token the keeper key's own token account holds to its lend address, as `keeler lend-fund` does,
  once it is at least the smallest supply (`limits.min_supply`, at least the program's minimum):
  a smaller balance waits, so dust sent to the key costs the keeper nothing. So a sealed keeper is
  funded by sending the debt token to its address. Send it in one transfer of at least the largest
  position's debt: each transfer becomes its own note, and a liquidation merges at most 4 notes.

A keeper whose key comes from `file`, `keychain` or `env` does neither.

Limits:

- The pool key's only copy is the sealed file on the CVM's disk. A new CVM, or a lost disk, freezes
  the pool for good.
- A file opens only under the epochs it records. After a key manager root or app epoch change, new
  files would seal under the new epochs; moving an old file to them (re-sealing) is not built.
- Nothing pays out collateral that liquidations earn: it stays at the keeper's lend address, and
  `keeler lend-sweep` needs the keeper key, which only the CVM holds.

## The queue

One lane for the pool: one keeper transaction at a time, and none while an earlier keeper
transaction may still land. Each pass settles the records first, then runs the most urgent job:

1. Liquidations: every position with debt is checked at `price + confidence` (plus the margin)
   on every pass, with a price no older than 80 s (the program allows 90 s; with none, the pass
   skips liquidations and says so at most once a minute); one past the threshold is sized with
   `core::lend::liquidate` (the SDK builder does the same) and repaid from a keeper note of exactly
   the repay, made first when there is none by one self-transfer of exactly that amount (split from
   the smallest larger note, else merged from the four largest) and waited for up to 30 s (an
   empty change slot: see `lend/AGENTS.md`). The funds are the debt-token notes at the keeper's
   lend address (its key under the pool viewing key). Above the max limit it repays the largest
   amount up to the whole debt whose payout fits the collateral. A position the last liquidation
   left a hair past the threshold (repay under `min_repay`, or under one debt share) is left. A
   liquidation that fails is logged and that position waits 60 s, its funds note given back at
   once; the fills go on meanwhile. A liquidation that failed because another transaction (an owner build, a peer's
   fill) spent its reserve or position first is tried again next pass on the new notes, without
   the 60 s wait; owner builds get 409 until it has run, and no fill runs in the pass that lost
   the reserve, since its notes are stale. Liquidations run even while a wallet holds the
   reservation, and while a peer's history cannot be read (that is logged and read again next
   pass).
2. Repay fills, then deposit fills (into an existing position, then new positions).
3. Supply fills, oldest ticket first within each kind. Owner builds (`/lend/build`) take the lane
   between passes.

Only intents that match an issued, open ticket exactly (wallet, purpose, target, amount, expiry and
mint) are filled; intents are found by scanning the wallet's user PDA, which the ticket names,
from where the last scan stopped (at most 4 pages a pass), and decrypted with the keeper's viewing
key. Anything else (dust, unticketed, mismatched, or within 15 s of its expiry) is ignored and left
for the maker to cancel. A fill that fails is retried after 10 s, doubling each time; a supply or a
new position's deposit is given up after 5 failures, a repay or a deposit into an existing
position never is (until its ticket expires). A send the network refuses outright (preflight, a
transaction error, an expired blockhash) is dropped from the records at once and retried the same
way. `now` is always chain time.

Each process holds the in-flight notes of every build it makes (the keeper's and the dealer's
share one key) for 3 minutes, so a swap settlement and a liquidation never pick the same note.

An owner build reserves the pool for its wallet for `reservation_secs`: other wallets get 409, the
keeper's fills wait, liquidations do not. A later build by the same wallet does not extend it. It
ends when the build lands or the time runs out. A wallet that lets it run out unused gets 409 for
`reservation_secs`, doubled for each earlier reservation it let lapse unused in the last hour (20,
40, 80 s ... at most an hour). A build that lands after its reservation ran out (an honest user a
second late) is not counted, nor is a reservation cut short because another transaction (a
liquidation, a peer's fill) spent the notes its build needed. After any unused lapse, every
waiting fill, supply included, runs before the next owner build. What remains: N wallets whose
builds are never sent hold the pool about N x 160 s an hour with the default 20 s; a wallet that
sends every build just late is forgiven each time, so it can hold one reservation per build, up
to `builds_per_wallet_hour`. An owner build checks, in order: the wallet owns the receipt or
position (404), `builds_per_wallet_hour` (429), the lane and reservation (409), then counts
toward `builds_per_wallet_hour` (the refusals before this point do not; every later one does),
the minimums (422), the price age (412, draws),
a borrow against the pool's bad debt at that fresh price (403), the vault minimums (422) and
health (423), and last the pool's
liquidity (410) at the amount rounded up to two significant figures, so a refusal tells little
about the pool's exact size. A build that takes longer than 25 s is answered 503 and not kept.

## The state file

JSON, mode 0600, written atomically (a temp file then a rename) on every change:

- `reserve`, `receipts`, `positions`: note openings (amount, blinding, data, data hash, hash,
  nullifier, leaf).
- `tickets`: every ticket issued in the last week with its status (`open`, `filled`, `failed`),
  its failed attempts and when it may be tried again (`retry_at`), and whether its intent has been
  seen on chain (`seen`). Tickets signed by any keeper of the set are kept; others are dropped on
  load.
- `pending`: every built transaction not yet settled: the op, the wallet, the reserve nullifier it
  spends, all its input nullifiers and output hashes, and the new reserve, receipt and position
  openings. A build is saved here before it is sent or handed to a wallet; if the save fails, it is
  neither.
- `reservation`: the wallet holding the pool, and until when.
- `tickets` also holds the tickets taken on from another keeper (`keeper` names it); only a
  keeper's own tickets count toward its `tickets_per_wallet_hour`.
- `scanned`: per keeper address, the newest finalized transaction it paid for already read back
  from the chain. A file from before the keeper set holds one mark, read as this keeper's.

The keeper takes an exclusive lock on `<state_file without extension>.lock` for as long as it runs,
and refuses to start when another process holds it.

## Recovery

Several pending builds may spend one reserve (an owner build that was never sent, then another);
at most one lands. Each pass reads, for each pending build, whether its inputs are spent (from the
nullifier accounts, not the indexer). Spent: the indexer's spending transaction is read, and the
build whose note hashes it appended is the one that landed; its notes replace its inputs, and
every other build on those inputs is dropped. A build whose reserve is unspent but another of
whose inputs was spent elsewhere can never land and is dropped, as is one unspent after
`now + 125 s` (the program accepts a `now` up to 120 s behind the clock). A dropped fill is retried
as above.

On start, and whenever the keeper holds no reserve, it settles the pending builds, then reads back
from the chain every transaction a keeper of the set signed and paid for since its mark in `scanned`
(`getSignaturesForAddress`), its lend instruction (which wallet), and each output opened with the
keeper's writer key, checked against the hash on chain (it waits up to 60 s for the indexer to have
each one, and refuses to start rather than rebuild without one). A transaction another key paid
for is never read, so notes made with the public local test keys are never taken up. It keeps the
unspent reserve, receipts and positions, merged with the file, and moves `scanned` to the newest
finalized transaction it read. The scan stops with an error, its mark where it was, when a keeper
transaction does not show every note its op always makes (a reserve for `init_reserve`; a reserve
and a receipt for `supply` and `redeem`, a full redeem's empty receipt too; a position for a
deposit; a reserve and a position for `draw`, `repay` and `liquidate`), when one has no nullifier
or salt, or when the RPC's signature list stops before the mark (the signature before the oldest
one read must be the mark, or none on a first read). Outputs the keeper cannot open by design (the
user's payout and change, its own liquidation proceeds) are skipped as before. Such an error is
read again next pass; on start it keeps the keeper from starting until the RPC and indexer give
the whole history (a dry run over a deployment's history:
`KEELER_KEEPER_CONFIG=<config> cargo test -p keeler --lib -- --ignored strict_history`, with the
deployment's build parameters in the environment; it reads only, from no mark, and writes nothing). It refuses to start with two unspent reserves. A first start (no scan mark for a keeper) makes one request per transaction that keeper key ever paid for, of any program: on devnet, a dealer key with about 1,600 earlier transactions took 3.5 minutes. Give a keeper a key with no other history where a fast first start matters; later starts read only what is new. Every pass also
reads the other keepers' new transactions, so their fills, deposits and liquidations reach its
book. Tickets are not on chain: after a restart with an empty file the keeper fills no intent
made before it (their makers refund after expiry) and the account view shows no old intents.

After every rebuild the keeper checks that its receipts' shares sum to the reserve's supply shares
and its positions' debt shares to its debt shares. When they do not, the book may be missing a
note (a history that came back short, an output it could not open): it logs a warning and refuses
new supply, new positions and borrowing, as the pause file does, until they add up; repays,
top-ups, redeems and withdrawals go on. When the reserve is spent by a transaction it cannot find
past its marks, it reads every keeper's history again from the start. When a position leaves its
book with no successor (a peer spent it and the new note is not read yet), a deposit ticket for
that position id does not open a new position for 2 minutes.

## Never

- Run two processes with one keeper key. The state file's lock stops two processes on one file,
  not two state files (or two machines). Two keepers of the set may run on one pool, one
  `primary` and the others `standby`: they race only when the primary is slow. A loser's build
  that spends the reserve is dropped (it cannot land on a spent reserve). Deposits spend no
  reserve, so two keepers filling deposits at once can both land and together pass
  `max_total_collateral`: each merges its peers' fills every pass and checks the cap again at the
  fill, so the overrun is at most one `max_position_collateral` per extra keeper. The caps are a
  canary's soft limit per keeper, not the program's.
- Delete or edit the state file while the keeper runs, or restore an old copy. It is the only
  record of tickets and of builds in flight. (An empty file is recoverable from the chain; a wrong
  one is not.)
- Put the keeper, pool or admin key in a file or the config. Use the Keychain (`{"keychain": "..."}`);
  `{"env": "NAME"}` (the trimmed value of that environment variable) is for a devnet container that
  has no Keychain, `{"sealed": {...}}` for a devnet CVM whose keys are made inside it.
- Run with `price: "test"` on mainnet (the keeper refuses to), or set `http.allow_remote` on a host
  where anything but its own gateway reaches the port; the Worker is the only client.
- Let the keeper's debt-token balance run out: liquidations need it. Keep at least the largest
  position's debt at each keeper's lend address (its key under the pool viewing key, not the
  dealer's swap wallet): `keeler lend-fund`, checked with `keeler lend-balance`.
- Change `program_id`, the vault mints or the keeper key without rebuilding the binary and the
  program together.
