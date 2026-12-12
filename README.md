# Pixagram witness

Minimal docker-compose stack for a Pixagram witness node. It joins the network
over P2P at `api.pixagram.com:2001`, validates blocks and produces blocks in
your scheduled slot, and publishes a price feed. No HAF, no PostgreSQL, no
Hivemind, no public API.

Four plugins are loaded: `witness` to produce blocks, plus `database_api`,
`condenser_api` and `network_broadcast_api` so the price feed can broadcast
**through this node** rather than through somebody else's. hived's HTTP endpoint listens only inside
the compose network — it is not published to the host or the internet.

For general chain queries use `https://api.pixagram.com`; this node is not an
API node.

If you want the social API (`bridge.*`, follow, tags), you want an API node
instead — that is a different, much heavier stack.

---

## ⚠️ Required edits before first start

**1. `pixagram/config.ini`** — uncomment these two lines and fill them in:

```ini
witness     = "your_witness_account"        # ← your registered witness account
private-key = 5xxxxxxxxxxxxxxxxxxxxxx...    # ← your witness SIGNING key (WIF)
```

They ship commented out deliberately. hived parses `private-key` while the
witness plugin initialises and aborts outright if the option is present but
empty — `unable to parse private key` — so leaving a bare `private-key =` in
the file gives you a crash loop rather than a node that simply does not
produce.

| What | What to put there |
|---|---|
| `witness` | Your witness account name, as registered on chain with `witness_update_operation`. It must be set on-chain **before** this node can be scheduled. |
| `private-key` | The signing key (WIF, starts with `5`) matching the `block_signing_key` on your witness object. **Not** your owner key and **not** your active key. |

**2. `.env`** — for the price feed:

```bash
cat > .env <<'EOF'
WITNESS_ACCOUNT=your-account
WITNESS_WIF=your-ACTIVE-key
EOF
chmod 600 .env
```

The two keys are different, and mixing them up is a common mistake.
`config.ini` takes your **signing** key, which signs blocks. `.env` takes your
account's **active** key, which signs the `feed_publish` operation.

**Treat `config.ini` as secret.** That WIF lets anyone produce blocks as your
witness — or miss them, which gets your witness disabled. `.gitignore` covers
`.env` and the datadir but **not** `config.ini`, because the file is tracked as
a template. Once you fill in your key, `chmod 600` it and never commit it.

**Then protect it from `git pull`.** Because the file is tracked, a later
`git pull` — or any `git reset --hard` — replaces your filled-in copy with the
placeholder version. This failure is quiet and delayed: hived reads `config.ini`
once at startup and never again, so the running node keeps producing normally
and nothing looks wrong. It stops producing the next time the container
restarts, which may be days later. Tell git to leave your copy alone:

```bash
chmod 600 pixagram/config.ini
git update-index --skip-worktree pixagram/config.ini
```

`git ls-files -v pixagram/config.ini` should then print a leading `S`. To pick
up a genuine upstream change to the template later:

```bash
git update-index --no-skip-worktree pixagram/config.ini
cp pixagram/config.ini pixagram/config.ini.mine    # your identity, kept aside
git stash && git pull && git stash pop             # resolve any conflict
git update-index --skip-worktree pixagram/config.ini
```

---

## ⚠️ Required: a synchronised clock

Your machine must run an NTP daemon. This is not a nicety: a witness with a
drifting clock silently costs **other** witnesses their blocks.

Block slots are 3 seconds, and hived decides when to produce from the local
system clock. If your clock is a second or two slow, your block goes out that
late in real time and reaches your peers at the boundary of the *next* witness's
slot. That witness has not seen your block, so it builds on the previous head,
produces a competing block at the same height, and loses the fork race. It is
recorded as a missed block **for them**.

That is the part worth understanding: **the penalty lands on the next witness in
the schedule, not on you.** Your own `total_missed` stays clean while you cost
the network blocks, so you will never notice it from your own numbers.

This is not hypothetical. One Pixagram witness ran 2.672 s slow and was
responsible for 121 of the 123 same-height block collisions on the network; a
single witness on the far side of the world absorbed 109 missed blocks because
of it. Installing an NTP daemon brought the offset to 3 ms and the misses
stopped immediately — the next 3.5 hours produced 4163 blocks from 4163 slots,
with not one empty.

**Check what you have:**

```bash
timedatectl | grep -E 'synchronized|NTP service'
```

You want `System clock synchronized: yes` and an active NTP service. Ubuntu
ships `systemd-timesyncd` enabled and most cloud images do the right thing, but
**Debian cloud images frequently ship with no time daemon at all** — which is
exactly how the incident above happened.

**If it is missing:**

```bash
sudo apt-get update && sudo apt-get install -y chrony
sudo systemctl enable --now chrony
```

Make sure it is `enabled`, not merely started, or it will not survive a reboot.

**Verify the real offset.** Do not trust `timedatectl` alone, and do not compare
`date` over SSH from your laptop — connection latency swamps the number you are
trying to measure. Ask an NTP server from the machine itself:

```bash
python3 - <<'PY'
import socket, struct, time, statistics
def probe(host):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(4)
    try:
        t1 = time.time(); s.sendto(b'\x1b' + 47 * b'\0', (host, 123))
        d, _ = s.recvfrom(1024); t4 = time.time()
    finally:
        s.close()
    u = struct.unpack('!12I', d[:48])
    t2 = u[8] + u[9] / 2**32 - 2208988800
    t3 = u[10] + u[11] / 2**32 - 2208988800
    return ((t2 - t1) + (t3 - t4)) / 2
offsets = []
for host in ('pool.ntp.org', 'time.google.com', 'time.cloudflare.com'):
    for _ in range(3):
        try: offsets.append(probe(host))
        except Exception: pass
print(f'clock offset: {statistics.median(offsets):+.4f}s  ({len(offsets)} samples)'
      if offsets else 'could not reach any NTP server')
PY
```

Under ~50 ms is fine. Past roughly half a second you are costing your neighbours
in the schedule real blocks.

---

## Sizing

Measured on a production Pixagram node, except where marked.

| | Full API node (measured) | Witness only |
|---|---:|---:|
| RAM | 5.4 GB | ~1.0–1.5 GB *(estimate)* |
| CPU, steady state | 0.21 vCPU | below that |
| Disk, chain data | 5.1 GB | ~0.4 GB |
| Containers | 9 | 2 |

**Recommended: 2 vCPU / 4 GB / 50 GB SSD.** 4 vCPU / 8 GB / 100 GB gives
comfortable headroom for chain growth and costs little more.

The witness RAM figure is derived rather than measured: a full consensus node
measured 2 224 MB with `account_history_rocksdb` enabled, and that plugin's
rocksdb cache is the bulk of what disappears when it is off. Treat ~1.5 GB as
the working assumption.

Nearly all of the saving comes from one plugin. `account_history_rocksdb`
accounted for **1.2 GB of a 1.57 GB datadir** — 76% of the disk — plus a large
in-memory cache. A witness answers no history queries.

---

## Start

```bash
docker compose up -d
docker compose logs -f pixacore
```

The node syncs from the seed over P2P, then follows live blocks. Once it is
caught up and your witness is in the active schedule you will see:

```
witness_plugin.cpp:423   Generated block #N with timestamp ...
```

If instead you see:

```
witness_plugin.cpp:338   Won't produce block because I don't have the private key for PIX...
```

your `private-key` does not match your witness's on-chain `block_signing_key`.
Fix it and restart.

---

## Ports

| Port | Exposure | Required |
|---|---|---|
| `2001/tcp` | **open to `0.0.0.0/0`** | **yes** — no P2P, no sync, no blocks |
| `7777/tcp` | compose network only | internal; **not** published to the host |

2001 is the only published port. 7777 carries the price feed's traffic to hived
over the internal docker network and has no host binding at all, so it is
unreachable from outside the machine. Do not add one: a witness serving a
public API attracts load that makes it miss blocks.

---

## Two settings you must NOT copy from the bootstrap node

```ini
enable-stale-production = true
required-participation  = 0
```

The node that starts the chain carries both, because it has to produce blocks
alone with no peers. On a node joining an existing network they remove exactly
the protections you want: the first makes you build on a chain you already know
is stale, the second drops the check that stops you producing during a network
split. Leave both unset, as they are in the shipped config.

---

## Verify it is actually working

This node exposes no API, so check it from the outside and from its logs.

```bash
# your witness object - signing key and, more importantly, missed count
curl -s -X POST https://api.pixagram.com -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"condenser_api.get_witness_by_account","params":["your-account"],"id":1}'

# is your node keeping up?
docker compose logs --tail=50 pixacore | grep -E "Generated block|Syncing|entering live mode"

# would it still produce after a restart? both lines must be present and uncommented
grep -E '^(witness|private-key) =' pixagram/config.ini
```

`total_missed` is the number that matters. If it climbs, your node is not
producing when scheduled.

---

## Files

| Path | Purpose |
|---|---|
| `docker-compose.yml` | `pixacore` (hived, `pixarex/pixacore:1.31.1`) |
| `pixagram/config.ini` | hived config — witness plus the two APIs the feed needs |
| `.env` | `WITNESS_ACCOUNT` and `WITNESS_WIF` for the feed (git-ignored) |
| `pixagram/` | mounted as the datadir; holds `blockchain/`, `p2p/` after first run |

## Operating

```bash
docker compose ps                    # status
docker compose logs -f pixacore      # follow logs
docker compose restart pixacore      # after a config edit
docker compose down                  # stop
```

## Resetting / resyncing from genesis

```bash
docker compose down
sudo rm -rf pixagram/blockchain pixagram/p2p pixagram/logs pixagram/*.log
docker compose up -d
```

`config.ini` and `.env` are preserved.

`block_log*` is the chain itself — never delete it on a node you intend to keep.
Everything else under `blockchain/` is derived state and is rebuilt by a replay:

```bash
docker compose down
rm -f pixagram/blockchain/shared_memory.bin
HIVED_EXTRA_ARGS=--replay-blockchain docker compose up -d pixacore
# once it logs "entering live mode":
docker compose up -d
```

## Upgrading to 1.31.1 (hardfork 31)

Hardfork 31 is set for **2026-12-21 12:00:00 UTC**. It brings the native NFTs, the new voting
bar and the new author reward curve. It applies at the first block after that time at which
17 of the 21 scheduled witnesses run 1.31: if fewer have upgraded by then, the chain keeps the
old rules until the seventeenth does.

Upgrade before that time. Once the hardfork applies, a node still on 1.30.1 does not know it
and stops following the chain, and the network rejects blocks signed by a witness on an older
version.

1.31.1 is 1.31.0 with a build fix: 1.31.0 has no Docker image, because its image did not
build. Both vote for the same hardfork.

From this release the node is named after its repository,
[pixagram-blockchain/pixacore](https://github.com/pixagram-blockchain/pixacore): its image is
`pixarex/pixacore` (under `pixarex` on Docker Hub, as the price feed's image already is; the
images up to 1.30.1 were `pixadock/pixagram`), its service in `docker-compose.yml` is `pixacore`
and its container is `witness_pixacore_container`.

Two things change for you:

- the commands say `pixacore` where they said `pixagram`
  (`docker compose logs -f pixacore`, `docker compose restart pixacore`);
- this upgrade stops the node with `docker compose down --remove-orphans`, because the old
  service is no longer in the file and `docker compose stop pixagram` would not find it.

The data directory is still `pixagram/`: your `config.ini` with the signing key, `.env` and the
block log stay where they are and are not touched.

```bash
git pull                                   # pixarex/pixacore:1.31.1, and the service's new name
docker compose pull pixacore               # the old node keeps producing while the image downloads
docker compose down --remove-orphans       # stops the node under its old name, and the price feed
HIVED_EXTRA_ARGS="--force-replay --exit-before-sync" docker compose run --rm --no-deps pixacore
docker compose up -d                       # the node and the price feed
```

The replay takes about a minute on two cores (2.8 million blocks in December 2026), so the
witness is away for about two minutes. If the pull fails, stop there: the old node is still
running, and nothing has changed.

If `docker compose up -d` says that port 2001 is already allocated, the old container is still
running: `docker compose down --remove-orphans` was skipped. The old node goes on producing
until you run it.

After your next block, check what your witness reports:

```bash
curl -s -X POST https://api.pixagram.com -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"condenser_api.get_witness_by_account","params":["your-account"],"id":1}' \
  | grep -oE '"(running_version|hardfork_version_vote|hardfork_time_vote)":"[^"]*"'
```

It has to say `"running_version":"1.31.1"`, `"hardfork_version_vote":"1.31.0"` and
`"hardfork_time_vote":"2026-12-21T12:00:00"`.

## Upgrading to 1.30.1

1.30.1 is a maintenance release without a hardfork, so 1.30.0 and 1.30.1 nodes run side by side.
The upgrade is the usual pull and one-off replay:

```bash
git pull                                   # picks up the 1.30.1 tag in docker-compose.yml
docker compose pull pixacore
docker compose stop pixacore
HIVED_EXTRA_ARGS="--force-replay --exit-before-sync" docker compose run --rm --no-deps pixacore
docker compose up -d pixacore
```

## Upgrading to 1.30.0 (hardfork 30)

Hardfork 30 activated on **2026-10-07 12:00:00 UTC** at block 949330. A witness still on
1.29.0 keeps applying the old rules after that block and drifts from the network, so it has
to move to 1.30.0. The upgrade is the same pull and one-off replay as for 1.29.0:

```bash
git pull                                   # picks up the 1.30.0 tag in docker-compose.yml
docker compose pull pixacore
docker compose stop pixacore
HIVED_EXTRA_ARGS="--force-replay --exit-before-sync" docker compose run --rm --no-deps pixacore
docker compose up -d pixacore
```

Two HF30 rules matter when you register a new witness. It is scheduled only once it holds
approval from at least 1% of all outstanding VESTS, so registering alone is not enough to
produce blocks. And registration with the null signing key is rejected; register with the
public half of the key in `config.ini`.

## Upgrading to 1.29.0 (hardfork 29)

Hardfork 29 activated on **2026-09-18 12:00:00 UTC** at block 402205. Every witness had to run 1.29.0
before then: after activation the network rejects blocks signed by older versions, so a
witness left on 1.28.7 simply goes dark.

hived stamps its build configuration into `shared_memory.bin` and refuses a state file
written by another version ("Blockchain config from shared memory file mismatch current
version of app"), so a plain `restart` is not enough. The upgrade is a pull plus one replay
of the local `block_log`:

```bash
git pull                                   # picks up the 1.29.0 tag in docker-compose.yml
docker compose pull pixacore
docker compose stop pixacore
HIVED_EXTRA_ARGS="--force-replay --exit-before-sync" docker compose run --rm --no-deps pixacore
docker compose up -d pixacore
```

The one-off container rebuilds the state from `block_log` (about 20 seconds for the
current chain) and exits; the last line starts the witness normally. It is offline for
roughly a minute - at most one missed slot. `config.ini`, `.env` and `block_log` are
untouched.

## Price feed

The `bigmac-feed` container publishes a feed where 1 PXS tracks the price of a
Big Mac. Witnesses are expected to publish one, and a stale feed counts against
you.

It broadcasts through your own node over the compose network
(`--rpc=http://pixacore:7777`), which is the reason `database_api` and
`network_broadcast_api` are loaded. Your signed transaction never passes
through a third party.

```bash
docker compose logs -f bigmac-feed
```

Adjust `--token-price` in `docker-compose.yml` if the PIXA/USD reference moves.
Remove the service if you publish your feed by other means.
