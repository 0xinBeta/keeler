# Deploying Keeler Lend to devnet

`scripts/deploy-lend-devnet.sh [--estimate] [--enclave-keys <file>] [name]` deploys the lend
program as deployment `name` (default `lend`). It spends SOL from the deploy key: run `--estimate`
first, which sends nothing. With `--enclave-keys` the keepers, the pool viewing key and the admin
come from keys made inside the CVM ("Keys made inside the enclave", below) instead of the
Keychain.

## Before

- The swap is on devnet: `target/devnet/deploy-summary.json` from `scripts/deploy-devnet.sh`. Its
  dealer is the lend keeper, and its tSOL and tUSD are vault 1's collateral and debt.
- Keychain: `keeler-devnet-deploy` (funded; it pays, is the upgrade authority and is the program's
  admin), `keeler-devnet-dealer` (the first keeper; the script refuses if it is not the summary's
  dealer), `keeler-helius-api-key`. Optional: `keeler-devnet-<name>-standby`, a second keeper
  compiled in after the dealer (it must not be the dealer's key).
- `.tools/env` in the main checkout (`scripts/setup.sh`).

## What it does

1. Creates `keeler-devnet-<name>-pool`, `keeler-devnet-<name>-program` and
   `keeler-devnet-<name>-buffer` in the Keychain if absent. The pool key is its own key (not a
   keeper's, not the deploy key): its viewing key is compiled in as the pool viewing key, and
   whoever holds it reads every pool amount, so a keeper can be removed without holding it.
   `--estimate` creates none of them: with one missing it builds with stand-in addresses under
   `target/devnet-<name>/estimate/`, prints the cost and records nothing.
2. Builds the program once (`scripts/setup-lend.sh` with `KEELER_LEND_OUT`) with the program ID,
   admin, keeper list (dealer first, then the standby if any), pool viewing key and mints compiled in, and keeps `target/devnet-<name>/keeler_lend.so`. Reruns
   deploy those bytes; `program-id` records what they were built for. It refuses if the build
   changes a tracked file. The circuits and verifying keys do not depend on these parameters: the
   build checks them against `lend/lend-keys.CHECKSUM`, so the browser package is the local one.
   `build-params.json` records `program_id`, `admin`, `keepers` (a list), `pool_viewing` and the
   mints; a rerun refuses if they
   have changed since (another Keychain item or swap deploy), and `scripts/run-dealer.sh` builds
   the keeper from this file, not from the Keychain.
3. Copies the proving keys from `lend/target/zk/keeler-lend` to `target/devnet-<name>/keys/`
   once, checked against `lend/lend-keys.CHECKSUM` (and checked again on every rerun). The keeper
   reads these (`KEELER_LEND_KEYS_DIR`), so a later `scripts/setup-lend.sh` cannot change them
   under it.
4. `deploy estimate` (with `--estimate`, then stops) or `deploy program`: checks devnet's genesis
   hash, prints the rent, fees and peak, and sends nothing if the deploy wallet holds less than the
   deploy still needs. The deploy goes through a buffer and resumes after any failure; a finished one
   sends nothing. `summary.json` gets the program ID and upgrade authority.

Everything it writes is under `target/devnet-<name>/`. The tool builds in its own cargo target
there, so the live dealer's `target/release` is not touched. `build/` and `cargo/` can be deleted
after a deploy; `keeler_lend.so`, `program-id`, `build-params.json` and `keys/` must stay, for
reruns and the dealer. A deployment made before `build-params.json` and `keys/` existed gets both
from a rerun with `--estimate` (which sends nothing). A buffer left from a deploy of other bytes
cannot be resumed: the tool refuses and names it, and the way on is another deployment name (a
fresh buffer key); its rent stays locked until it is closed by hand.

## Cost

Rent scales with the size of the `.so`, so the cost changes with every build: `--estimate` prints
the peak for the build at hand. That peak is the buffer rent, which comes back when the deploy
closes the buffer, plus the program data rent, the program account's rent and the fees; the
program data rent stays spent, about half the peak. Run `--estimate` again after every rebuild.

## The price on devnet

The devnet build has the `test-price` feature (not a default: `scripts/setup-lend.sh` passes it,
and it cannot build with `mainnet`). The vault's Pyth account and feed stay at their defaults and are not used: `draw`
and `liquidate` are given the vault's test price account, the PDA `["price", vault id (u64 LE)]`.

The keeper sets the devnet price with the `set_test_price` command (instruction tag 12,
`keeler_lend_sdk::vault::set_test_price`): price in debt base units per collateral base unit x
1e12 (tSOL at 150 tUSD is `150_000_000_000`), a confidence in the same units, and the publish time.
The first call creates the account, with the keeper paying its rent. `draw` and `liquidate` refuse a
price older than 90 seconds; the running keeper re-posts it every `price_refresh_secs` (default 45,
`docs/lend-keeper.md`), each post a transaction fee. `keeler lend-set-price` sets the value the
keeper keeps posting; moving it down is how a liquidation is triggered by hand.

## After: the checklist

In order. **SOL** marks a step that spends SOL from a Keychain key; **public** one that changes what
others see or use. Nothing here is done by the deploy script.

1. **Keeper config.** Add a `lend` section to the dealer config (`docs/lend-keeper.md`):
   `program_id` from `target/devnet-<name>/summary.json`, `network` equal to the Worker's
   `NETWORK` (`devnet`), `pool_key` `{"keychain": "keeler-devnet-<name>-pool"}` (required:
   `scripts/run-dealer.sh` refuses any other), `origins` (required: the site's origin, for example
   `["https://<your site>"]`), `admin_key` the `keeler-devnet-deploy` item, `state_file`,
   `pause_file`, `price: "test"`, `price_refresh_secs` (45), `limits`. Leave `lend.key` out: the devnet
   keeper is then the dealer key (the config's `key`); `scripts/run-dealer.sh` accepts a `lend.key`
   only when its address is one of the program's keepers. Check that `limits.min_*` are not below the
   vault's minimums in `LEND_VAULTS`. A standby needs no config of its own:
   `scripts/run-dealer.sh --standby` writes it (`target/devnet/standby-keeper.json`: this `lend`
   section with `role: "standby"`, the key `keeler-devnet-<name>-standby`, its own default state
   file and the same `pause_file`, so one `touch` pauses both).
2. **Reserve** (**SOL**, once): `keeler lend-init-reserve <keeper config>`. This command and
   `lend-set-price` take a keeper config, not the dealer config (which they refuse): a file with
   only the dealer config's `network`, `key`, `http` and `lend`, and the same `state_file`, run with
   the binary and `KEELER_LEND_KEYS_DIR` that `scripts/run-dealer.sh` uses
   (`target/devnet-<name>/dealer-cargo/release/keeler`, `target/devnet-<name>/keys`; run
   `scripts/run-dealer.sh` once to build it). The keeper pays the fee and the admin co-signs. A
   second run is refused by the program (the reserve's address is taken), so it costs only a fee.
3. **First test price** (**SOL**: the account's rent and a fee): `keeler lend-set-price <keeper config> 1
   <price> <confidence>`, for example `150000000000 150000000` for 150 tUSD per tSOL with 0.1 %
   confidence. It also writes the control file the keeper keeps posting.
4. **Start the keeper** (**SOL**: a fee per price refresh, about one every 45 s, and the fees of
   its fills and liquidations): `scripts/run-dealer.sh <config>`. Check its log shows the price
   being posted and `GET /health` answers.
5. **Fund every keeper's debt token** (moves tokens): each keeper liquidates from notes at its own
   lend address, so the dealer's keeper and the standby each need enough tUSD for liquidations (at
   least the largest position's debt): `keeler lend-fund <keeper config> <amount>` shields it,
   `keeler lend-balance <keeper config>` shows it, and `keeler lend-sweep <keeper config>`
   unshields the tSOL liquidations paid. Keep each keeper's SOL topped up too.
6. **Seed the pool** (**SOL**, moves tokens, **public**: the pool's figures change): a first
   supply from a lender wallet through the page or the SDK, at least `minSupply`, so there is
   something to borrow.
7. **Worker variables** (**public**): set `LEND_PROGRAM_ID`, `LEND_POOLS` and `LEND_VAULTS`
   (`worker/README.md`; the pool's curve, fee, max utilisation and minimum, and the vault's
   factors and minimums exactly as compiled into the program), `LEND_KEEPERS` (a JSON list of
   `{"url","pubkey"}`, in the compiled order, each `https://`; the script prints its shape, and
   `scripts/run-dealer.sh` keeps it current), keep the keeper as the
   first `DEALERS` entry, and `REFERENCE` or `PYTH_ACCOUNTS` for the page's fallback price. Optionally
   the `LEND_*_LIMIT` rate limits. Deploy the Worker.
8. **Site build** (**public**): `VITE_NETWORK=devnet`, `VITE_DEALERS`, `VITE_LEND_PROGRAM_ID` (the
   program ID), `VITE_LEND_KEEPERS` (the JSON list of keeper pubkeys from `build-params.json`) and
   `VITE_LEND_POOL_VIEWING` (its `pool_viewing`), and `VITE_ASSETS` (tUSD and tSOL with their mints
   and decimals, from the swap deploy's summary; the symbols must equal the Worker's `ASSETS`); the
   script prints all four at the end. Then `pnpm build` in `web/` and
   deploy. The page reads the pools and vaults from `/api/config`.
9. **Check**: open the Earn tab (the pool shows its figures and the price), make a small deposit,
   borrow, repay all and close from a second wallet.

## On Phala Cloud

Since 2026-11-26 the devnet dealer (with the primary keeper) and the standby keeper run as two
containers in one Phala Cloud CVM, `keeler-devnet`: `tdx.medium` (4 GB), OS image `dstack-0.6.5`, a
20 GB disk, Phala's key manager (`--kms phala`), container logs and system information not public.
The files:

- `Dockerfile` and `.github/workflows/image.yml`: the keeper image. The workflow builds the binary
  with `scripts/build-keeper.sh deploy/devnet/build-params.json`, stages the proving keys checked
  against their checksums and the configs in `deploy/devnet/` (`dealer.json`, `standby.json`), and
  makes one lend proof and one swap proof inside the image with only its keys. A run started by hand
  on `main` pushes the image and prints its digest. Run 45853108001 ran the lend supply proof test
  in 5.2 s with 1,048 MiB peak memory and the swap take proof test in 5.1 s with 1,153 MiB (each
  time is the whole test, not the proof alone), which is why the CVM has 4 GB.
- `deploy/phala/docker-compose.yml`: the two services, the image pinned by digest, a volume each for
  `/data`, the guest agent's socket `/var/run/dstack.sock` (for the attestation route), and the
  secrets as environment values.
- `deploy/phala/app-compose.json` and `deploy/phala/attestation.json`: what `keeler attest-check`
  compares an attestation with. The first is Phala's wrapper of the compose file, byte for byte as
  the guest agent gives it; its SHA-256 is the compose hash. The second holds MRTD, RTMR0 to RTMR2,
  the pinned RTMR3 event payloads (`app-id`, `os-image-hash`, `key-provider`, `storage-encrypted`)
  and the accepted TCB statuses.
- `scripts/deploy-phala.sh`: creates or updates the CVM, passes the secrets from the Keychain as
  encrypted environment values, checks that both `/health` routes answer and that the logs are not
  public, and with `--publish` points the Worker at the CVM. Its opening block lists what it hands
  over and what it never does.

The cut-over of 2026-11-26 went in the order the script's opening block gives: the Worker's `PAUSED`
and `LEND_PAUSED` set at 17:10 UTC; the open tickets and quotes left to expire; the dealer and
keepers on the operator's machine stopped; the CVM deployed (17:21 UTC); the Worker secrets
`DEALERS` and `LEND_KEEPERS` set to the CVM's two gateway URLs,
`https://<app id>-47500.<gateway domain>` and `-47501`; the pause lifted at 17:27 UTC. Both keepers
then served `/lend/pools` with the pool rebuilt from the chain (180 tUSD, 26% utilisation, the
figures the keepers on the operator's machine served before), and the live `/api/lend/pools`
answered from outside with the same figures. A request without the shared key gets 401.

The state files live in the volumes (`/data`). A new CVM, or a lost volume, starts empty: the
tickets, builds in flight and the dealer's quote book are gone, and each keeper rebuilds its book
from the chain on start (`docs/lend-keeper.md`, "Recovery"). A read-only dry run of that replay
(`strict_history`) took 462 s on the operator's machine on 2026-11-26.

With the keepers remote:

- The kill switches are the Worker's `PAUSED` and `LEND_PAUSED` (`worker/README.md`) and stopping
  the CVM, which halts the pool. The configs in the image set no `pause_file`, and nothing outside
  the CVM writes its volumes.
- `keeler lend-set-price`, `lend-fund`, `lend-balance` and `lend-sweep` run on another machine with
  a keeper config that names the same key and pool; they act on chain. `lend-balance` reads the
  largest position's debt from that machine's state file, not the CVM's.
- `scripts/run-dealer.sh` must not run for this deployment while the CVM runs: it starts a second
  process on each keeper key and writes `DEALERS` and `LEND_KEEPERS` away from the CVM; nothing
  stops it.
- A test price set from another machine stays: the CVM keepers have no control file and keep
  re-posting the price on chain until it is set back (`docs/lend-keeper.md`, "The test price").

### A deploy that changes the compose

A new image digest or any other change to `deploy/phala/docker-compose.yml` changes the compose
hash, so the live check's attestation step fails until the pins follow. On a branch, in order:

1. `gh workflow disable live.yml`.
2. `scripts/deploy-phala.sh` (it prints the compose hash).
3. The new app-compose text is public as soon as the CVM restarts (the Worker already routes to
   it), so read the compose file for values that should not be public before step 2. This step
   confirms it afterwards: from the operator's machine, with the HTTP key, read one keeper's
   `/lend/attestation?nonce=<64 hex>` from its gateway URL, check that neither `appCompose` nor
   `vmConfig` contains any Keychain value the script passes in, then read both texts.
4. Deploy the Worker.
5. Write `appCompose` to `deploy/phala/app-compose.json` exactly (no added newline), and fill
   `deploy/phala/attestation.json` from the values `keeler attest-check` prints on a GitHub runner
   (`gh workflow run live.yml --ref <branch> -f issue=false`) and those the derivation prints.
6. The derivation (`attest-derive.yml`) must pass on the pull request, which runs it because it
   changes `deploy/phala`; `gh workflow run attest-derive.yml --ref <branch>` runs it again.
7. `gh workflow run live.yml --ref <branch> -f issue=false` passes (enable the workflow for that
   one dispatch if `gh` refuses a disabled one, then disable it again); merge; then
   `gh workflow enable live.yml`. Enabled before the merge, a scheduled run checks the new CVM
   against the old pins on `main` and opens the issue.

The pins are only as good as the derivation run that backs them: a value copied from a quote that
`attest-derive.yml` did not derive says only that the CVM has not changed since.

## Keys made inside the enclave

For a deployment whose two keeper keys, pool key and admin key are made by the image inside the
CVM and never leave it in clear. The CVM uses Phala's key manager on Base (`DstackKms`,
`0x2f83172A49584C017F2B256F0FB2Dca14126Ba9C`) instead of Phala's own: the key that seals the keys is
released only to a compose hash, on a device, that the app's contract on Base allows, on an OS image
the key manager allows. The swap dealer's key is not one of them: it stays a Keychain key.

**ETH** marks a step that spends ETH on Base from the owner key, the Keychain item
`keeler-base-deployer` (a hex private key holding a little ETH, used for nothing else; it owns the
app contract and is the only authority over it); **SOL** as above. Only
`scripts/deploy-phala.sh --kms base` reads that item, into the `PRIVATE_KEY` environment value of
its `phala deploy` call; `ETH_RPC_URL`, if set, is the Base RPC the CLI uses.

The files:

- `deploy/devnet/enclave-keys.json`, baked into the image as `/config/enclave-keys.json`: the HTTP
  server (port 47500, key from `KEELER_HTTP_KEY`), the guest agent's socket and the four sealed files
  under `/keys` (`primary.sealed`, `standby.sealed`, `pool.sealed`, `admin.sealed`).
- `deploy/phala/keys-compose.yml`, the first boot: one service, `keys`, running
  `keeler enclave-keys /config/enclave-keys.json`, the volume `keys` at `/keys`, the guest agent's
  socket and only `KEELER_HTTP_KEY`. Its image digest is a placeholder of zeros that
  `scripts/deploy-phala.sh` refuses until it is set. In the image, `/keys` belongs to the image's
  user, so the new volume is writable.
- `deploy/phala/app.json`: the pins `scripts/check-dstack-app.sh` checks the chain against (below).

In order:

1. Build the image (`gh workflow run image.yml` on `main`) and set its digest in
   `deploy/phala/keys-compose.yml`.
2. **ETH** (the app's creation, about 253,000 gas), **public**: the first boot.

   ```sh
   scripts/deploy-phala.sh --name keeler-devnet-2 --compose deploy/phala/keys-compose.yml --kms base
   ```

   The CLI creates the app contract on Base from the owner key (`deployAndRegisterApp`: owner the
   key's address, upgrades not disabled, any device not allowed, this host's device and this
   compose's hash allowed); the app id is the contract's address. Same OS image and instance type
   as `keeler-devnet`, so the derived MRTD and RTMR0 to RTMR2 pins still apply. The script hands
   over only `KEELER_HTTP_KEY` (it hands over exactly the Keychain items whose `${NAME}` the compose
   names), checks that the `keys` logs are not public and that port 47500 answers `/health`. On its
   first start `keeler enclave-keys` makes the four keys and writes them sealed to the volume on the
   CVM's encrypted disk.
3. Read the public keys, with the HTTP key:

   ```sh
   curl -sS -H @<(printf 'x-keeler-key: %s\n' "$(security find-generic-password -s keeler-devnet-dealer-http-key -w)") \
     https://<app id>-47500.<gateway domain>/lend/enclave-keys >target/enclave-keys-<name>.json
   ```

   The reply holds `keepers` (primary first), `poolViewing`, `admin` and `appCompose`. Write
   `appCompose` exactly (no added newline) to `deploy/phala/keys-app-compose.json`: its SHA-256 is
   the first-boot compose hash. The reply is not attested, and a reply changed on the way is not
   always caught by the keepers refusing to start: if only the standby's address was swapped, the
   primary still starts while someone else holds a key compiled in as a keeper. Only
   `keeler attest-check` over every compiled keeper catches that (step 8). The cure for a changed
   reply is another program deployment.
4. **SOL**: the program, built for those keys.

   ```sh
   scripts/deploy-lend-devnet.sh --estimate --enclave-keys target/enclave-keys-<name>.json <name>
   scripts/deploy-lend-devnet.sh --enclave-keys target/enclave-keys-<name>.json <name>
   ```

   The script checks the three values' shapes before it builds anything, reads no keeper, standby
   or pool Keychain item and does not require the first keeper to be the swap dealer.
   `keeler-devnet-deploy` pays and is the upgrade authority, nothing more; the admin compiled in is
   the enclave's.
5. `deploy/devnet/*` for the new deployment (configs with sealed key sources, `build-params.json`),
   a new image from them, its digest in `deploy/phala/docker-compose.yml`, whose services mount the
   same volume `keys`.
6. **SOL**: send devnet SOL to each new keeper address before the keeper compose first starts:
   the primary creates the reserve when it starts, and without SOL it needs a restart to try
   again. Send each keeper its debt token in one transfer: the keeper shields what its public token
   account holds.
7. **ETH** (`addComposeHash`, about 53,000 gas), **public**: the keepers, as an update of the same
   CVM.

   ```sh
   scripts/deploy-phala.sh --name keeler-devnet-2 --kms base
   ```

   Every compose change of this CVM is such an update: the CLI first sends `addComposeHash` for the
   new hash from the owner key, then updates the CVM. Earlier hashes stay allowed until removed. The
   volume survives the update, a restart and a stop and start, so the keepers open the sealed files.
8. Before the cut-over, `keeler attest-check` against every keeper compiled into the program (both
   `keepers` in `build-params.json`), and fill `deploy/phala/app.json` and run the app check
   (below); both must pass. Then `scripts/deploy-phala.sh --name keeler-devnet-2 --kms base
   --publish` points the Worker at the CVM: the dealer's address from `deploy/devnet/dealer.json`,
   the keepers' from `deploy/devnet/build-params.json`. That run repeats step 7's update with the
   same compose first; whether the CLI then sends another `addComposeHash` (**ETH**) for a hash
   already allowed has not been tried.
9. **ETH**, **public**: remove the first-boot compose hash, one owner transaction
   `removeComposeHash(<first-boot hash>)` on the app contract (no script here sends it). Until then
   a CVM booted from the first-boot compose still gets the sealing key. The check counts hashes ever
   added, removed ones included, so `keys-app-compose.json` stays in `composes`.

What follows from this:

- A compose change needs the owner key and changes the pins: `addComposeHash` (step 7), the new
  app-compose text in `deploy/phala/` and its file name in `app.json`'s `composes`, as well as the
  attestation pins ("A deploy that changes the compose").
- A host migration: `allowAnyDevice` is false, so the CVM on another host gets no keys until the
  owner adds that host's device id, one **ETH** transaction `addDevice(<device id>)`, and the id is
  added to `app.json`'s `devices`. No script sends it.
- The CVM's disk is the only copy of the four keys. Deleting the CVM or losing its disk loses them,
  and the devnet pool with them; a new CVM under the same app id starts with an empty disk.

### The app check

`scripts/check-dstack-app.sh <deploy/phala dir> [rpc url]` reads the chain at one head block, which
must be at most 10 minutes behind the runner's clock, and compares it with `<dir>/app.json`:

```json
{"chain_id": 8453, "kms": "0x2f83…", "kms_implementation": "0x…",
 "kms_created_block": 33267739, "kms_from_block": <at or before from_block>, "app": "0x…",
 "from_block": <the app's creation block>, "owner": "0x…", "implementation": "0x…",
 "allow_any_device": false, "require_tcb_up_to_date": false,
 "devices": ["<64 hex>"], "os_images": ["<64 hex>", ...],
 "composes": ["keys-app-compose.json", "app-compose.json"]}
```

`app` must equal the `app-id` event pinned in `<dir>/attestation.json`, so the pins are those of
the CVM the attestation check checks. It requires the chain id; the key manager's ERC-1967
implementation slot; exactly one `AppDeployedViaFactory` event of the key manager naming the app,
at block `from_block` (the app's owner cannot forge a key manager event, so the app has no history
before `from_block`); the app's `owner()`, its implementation slot and exactly one `Upgraded` event
(the proxy's creation) naming the same implementation; `allowAnyDevice()` false and
`requireTcbUpToDate()` as pinned; and the devices ever added equal to `devices` and the compose
hashes ever added equal to the SHA-256 of each file in `composes` (removed ones count in both;
adding one again is no change).

`os_images` is every OS image the key manager allowed at block `kms_from_block` or allowed since
(`OsImageHashAdded`, and `EpochPolicyChanged` for the `os-image` policy at any root epoch); a
removal never takes an image out, since one allowed while the keys existed could have opened
them. The default, fast mode reads the key manager's logs from `kms_from_block` and fails on any
image allowed since that is not pinned: the images pinned as allowed at `kms_from_block` are taken
on trust. Full mode, `CHECK_DSTACK_FULL=1`, reads them from `kms_created_block` (which must hold the
key manager's `Initialized(1)` event), replays every addition and removal before `kms_from_block`
and requires the images allowed then plus those allowed since to equal `os_images` exactly: it
proves the snapshot fast mode trusts. Run full mode once when the pins are made, and after any
change to them.

Any difference is one `FAIL` line and exit 1; so is a missing `app.json` or `attestation.json`. It
prints the addresses, counts and hashes it read and nothing secret. It cannot detect an RPC that
leaves a log out of a page it answers, and it reads logs up to the head, which is not final, so a
reorganisation can change what it saw.

The pins are first observed: after step 7, run the check with the values known (the app id from
`deploy-phala.sh`, the owner key's address, the key manager's `appImplementation()` and its own
implementation slot, the creation block) and each value on chain that is not pinned is printed in
its `FAIL` line. Read each before pinning it: an owner, implementation, device, compose hash or OS
image this repository cannot account for is what the check exists to catch.

The RPC: the default, Tenderly's public Base gateway, serves logs of any age at 1,000 blocks per
call. Full mode from the key manager's creation (block 33,267,739) was 31,513 calls on 2026-12-01
(1,823 logs, 23 OS images ever added, 15 allowed then), which at the four calls a second it answered
one client is over two hours. `CHECK_DSTACK_PAGE` sets the blocks per call for an RPC that allows
more; each call is tried 6 times (`CHECK_DSTACK_RETRIES`, default 5 retries) with a doubling delay
(`CHECK_DSTACK_RETRY_DELAY`, default 3 s). On 2026-12-01 Base's own public RPC answered every
`eth_getLogs` with "request limit reached", and PublicNode's served 50,000 blocks per call but only
about the last 13.7 million blocks. `scripts/test-check-dstack-app.sh` runs the check against a stub
RPC in CI.

## When the live check fails

`.github/workflows/live.yml` runs `scripts/check-live.sh` against the live site at 7, 22, 37 and 52
minutes past each hour, and on `gh workflow run live.yml`, then `keeler attest-check` from the image
`deploy/phala/docker-compose.yml` names, against `deploy/phala`. A failed run (either step) opens one
issue labelled `live-check`, assigned to and mentioning the repository owner, with both steps' lines,
and locks its conversation so only people with write access can comment. Later failed runs leave it
open, and the first passing run comments and closes it. A manual run with `-f issue=false` leaves
the issue alone. Only issues the workflow opened count: closing the
issue by hand during an outage makes the next failing run open a new one.

The job itself fails too, so GitHub also sends its failed-workflow notification, on every failing
run, to whoever last edited the `schedule` line, by that person's notification settings. That is
GitHub's documented behaviour and is not tested here. The issue mention and that notification both
depend on Settings, Notifications: check that they reach an address that is read.

After a merge that changes the workflow, run the drill once:

1. `gh workflow run live.yml -f network=mainnet`: the config check fails on purpose (the run reads
   the site and changes nothing there).
2. Confirm the issue opened, assigned to the owner, and that the mention and the failed-run mail
   arrived.
3. `gh workflow run live.yml`: a normal run passes and closes the issue.

### What each line means

A request that times out (30 s), cannot connect or gets a 408, 429, 500, 502, 503 or 504 is tried
up to four times, 30 s apart, before its `FAIL` line, which ends with the Worker's own message:

- `pools: HTTP 502 The lending keeper could not do this right now.`: the Worker sends this both
  when a keeper answers with an error and when the reply on the keepers' side is not a keeper's
  JSON, such as a gateway error page. So it is either the keepers' RPC key (refused by Helius: a
  keeper's `/health` then answers 503 `{"error":"no chain time"}`) or the CVM or Phala's gateway
  (Phala dashboard, the CVM's state). Ask `/health` directly to tell which (below).
- `pools: HTTP 503 Lending is starting up. Try again in a minute.`: the keepers are starting or
  replaying history, or cannot finish starting, for example because their RPC key is refused.
- `pools: HTTP 502 The lending keeper did not answer.`: no keeper answered the Worker within 10 s:
  the CVM is stopped or unreachable, or Phala's gateway is down.
- `pools: at <n> s ago`: the keepers answer, but their figures are more than 20 minutes old (they
  are computed for 10-minute buckets of chain time). This and the `test price` line compare chain
  time with the runner's clock, so both also fail with healthy keepers when devnet stalls or its
  clock falls about two minutes behind: compare `solana -ud block-time --output json`
  (`unix_timestamp` of the latest block) with `date -u +%s`.
- An HTTP or RPC error on a `balance` or `test price` line: the Worker's own RPC, so its
  `HELIUS_API_KEY` or the Helius plan. `The RPC upstream answered with status 401.` is a refused
  key; `The RPC upstream answered with status 429.` is an exhausted plan or Helius's rate limit. A
  429 can also be the Worker's own limiter: `Too many requests. Wait a minute and try again.` is
  the per-client `RPC_LIMIT`, `The service is busy. Wait a minute and try again.` the global
  `RPC_GLOBAL_LIMIT` (`worker/wrangler.jsonc`).
- `balance <key>: <n> SOL, under the 0.05 SOL floor`: top up that keeper. The primary pays a
  5,000-lamport fee for each test price post, about 0.01 SOL a day, besides its fills and
  liquidations.
- `test price: published <n> s ago`: no keeper is re-posting the test price (the primary every
  45 s, the standby when the primary is 15 s late); `draw` and `liquidate` refuse a price older
  than 90 s, so borrowing and liquidations stop.
  The account checked is `PRICE_ACCOUNT` in the workflow,
  `28xu2oik8hjhvTkRitXM2qQyEKZiM2YdJxc9oKfN4wsb`: the PDA `["price", vault 1 (u64 LE)]` of the
  deployed program, which must own it (the `lend.programId` that `/api/config` reports). It is not
  `price_account` in `build-params.json`, the Pyth account a mainnet build reads. A new deployment
  of the program changes the address: `solana find-program-derived-address <program id>
  string:price hex:0100000000000000` gives the new one.
- `config: paused true`: the Worker's `PAUSED` is set. `config: network`: the Worker's `NETWORK`,
  or a manual run that asked for another network.
- `site:`, or `HTTP no answer (curl exit <n>)` on any line: the Worker or the page's static files,
  or the Worker did not answer the runner within 30 s (it gives up on each keeper after 10 s, so
  dead keepers give the 502 line above instead).

### When the attestation step fails

The attestation step's lines come from `keeler attest-check`, one per check per keeper. What a
failure means, by cause:

- The compose hash changed after a deploy: the `compose-hash` check fails against
  `deploy/phala/app-compose.json`. Expected after any deploy that changes the compose; follow "A
  deploy that changes the compose". If no deploy happened, the CVM runs something this repository
  does not describe: find out why before changing any pin.
- `key-provider` changed: Phala rotated its key manager's root (it did on 2026-11-20). Confirm the
  rotation with Phala, then update the pin from a run whose other checks pass. The pin records
  which key manager it is; it protects nothing.
- A TCB status not listed in `attestation.json`: Intel's assessment of the host's platform changed.
  The checker prints the status and the advisory ids; add the status only after reading them.
- MRTD or RTMR0 to RTMR2 changed with no deploy: the OS image or the VM's configuration changed on
  Phala's side. Run `attest-derive.yml`; pin only what it derives.
- Intel's service unreachable: the quote cannot be checked without collateral from
  `api.trustedservices.intel.com`, so the quote check fails and nothing is known about the CVM
  either way. Rerun later.
- The keeper answers 503: `busy; try again shortly` is another attestation in flight (the checker
  retries three times, 5 s apart); `the attestation service did not answer` is the guest agent's
  socket, which is missing from the compose or not answering; `Lending is starting up` is a keeper
  still starting.

The pins are only as good as the derivation run that backs them.

### What to do

- Before replacing the Helius key, look at the Helius dashboard: a new key does not fix an
  exhausted plan. A new key goes into the Keychain item `keeler-helius-api-key`, then to the
  keepers with `scripts/deploy-phala.sh` and to the Worker with `wrangler secret put
  HELIUS_API_KEY`.
- Ask each keeper's `/health` directly. It needs the shared key header and answers 401 without it:

  ```sh
  curl -sS -H @<(printf 'x-keeler-key: %s\n' "$(security find-generic-password -s keeler-devnet-dealer-http-key -w)") \
    https://<app id>-47500.<gateway domain>/health
  ```

  `-47501` is the standby. The app id is under "Where it runs" in the README; the gateway domain is
  in `phala cvms get` and in the Worker's `LEND_KEEPERS`.
- The containers' logs are not public. With the pinned CLI in `deploy/phala` (`npm ci
  --ignore-scripts`) and `PHALA_CLOUD_API_KEY` from the Keychain item `keeler-phala-api-key`:
  `phala ps --cvm-id keeler-devnet` lists the containers and `phala logs --cvm-id keeler-devnet
  --tail 200 <container>` prints one's log (the CLI marks `logs` unstable).
- A deploy to the CVM restarts both keepers, so the check fails for some minutes around it:
  `gh workflow disable live.yml` before, `gh workflow enable live.yml` after. A deploy that changes
  the compose also changes the pins: "A deploy that changes the compose".
- After a fix, `gh workflow run live.yml` checks at once and closes the issue; otherwise it closes
  at the next scheduled run.

The check cannot see one keeper down while the other answers (the Worker fails over to it), the
dealer's quotes, or `LEND_PAUSED`, which `/api/config` does not report. GitHub may start scheduled
runs late or skip them, and disables the schedule after 60 days without activity in the
repository (`gh workflow enable live.yml` turns it back on).
