# Naval Convoy Protection

A verifiable naval drone mission-compliance system on a modular blockchain stack.
Two five-drone swarms sweep an assigned zone; the swarm's leader compresses all
five drones' signed telemetry into **one aggregate STARK proof** that the assigned
area was covered, no contact exceeded the detection threshold, and every reading
was signed by a registered drone. Both proofs are verified natively on a
permissioned settlement L1; only when **both** flanks are certified does the
commander's `advance` command succeed and the convoy transit.

## Provenance

This project's architecture derives from the author's Master's thesis at Instituto
Superior Técnico (2026):

> **Modular blockchain architectures applied to drone swarms with low computational resources**
> *Execution of smart contracts and analysis of consensus time*

The repository is a standalone mission archetype, with its own contracts, container
topology, and visualisation.

## What this is

Rather than every node re-executing the mission logic, each swarm's reconnaissance
is reduced to a single ~1 MB proof that the six ships verify in well under a second.
Consensus over what a swarm did is thereby shifted from a cost repeatedly borne by
every constrained participant to a **one-time cost borne only by the prover**.

- **L1 — Hyperledger Besu QBFT.** 6 validators (ships A–F), Byzantine-fault-tolerant
  finality (quorum 4, tolerates 1 Byzantine ship). The settlement layer.
- **Real StarkWare Starknet cores.** One genuine `Starknet.sol` messaging core **per
  swarm**, deployed on L1 at bring-up by the
  [madara-bootstrapper](https://github.com/madara-alliance/madara) (`bootstrapper-v2`).
  Not a stub — the real proxied core, initialised with a per-chain config hash.
- **L2 — two Madara Starknet appchains** (`convoy_alpha`, `convoy_bravo`), v0.9.1.
  Each is a `--sequencer` with L1 sync enabled, watching **its own** core, plus 4
  `--full` follower nodes (one per drone) that re-execute its blocks.
- **`convoy_protocol` (Cairo).** Per-drone `submit_telemetry` + the `safe_area`
  compliance predicate. The raw per-cell telemetry stays in L2 storage; only the
  Pedersen commitment and the verdict are meant to leave L2.
- **Aggregate coverage proof (`safe_area_verify_{alpha,bravo}.cairo`).** One STARK
  proof per swarm over all 5 drones, compiled in proof mode against four builtins:
  `output` (public interface), `range_check` (coverage / detection / time / strip
  predicates), `pedersen` (folds the sweep into one collision-resistant commitment),
  and `ecdsa` (verifies each drone's signature **in-circuit**). A valid proof attests
  not that *some* readings pass, but that the *specific registered drones* produced them.
- **The L1→L2 bridge (trustless).** A commander opens a mission on L1 via
  `Registry.deploy`, which sends a real `LogMessageToL2` through that swarm's core.
  Each Madara **auto-consumes** it and runs `#[l1_handler] open_mission` on L2 — the
  mission only opens if the message really crossed the bridge, authorised by the L1
  commander. Because Besu under QBFT finalises blocks but does not serve the
  `finalized`/`safe` block tags, the sequencer reaches L1 through a thin RPC shim
  (`l1-shim`) that rewrites those tags to `latest`.
- **The L2→L1 verdict (trustless).** Each swarm's proof is verified on L1 by the
  **genuine StarkWare GPS verifier** (2023_9 suite, byte-identical to Ethereum
  mainnet); the convoy `Verifier.registerSwarmProof` then records the flank only if
  the fact is registered, the wrapped program hash matches the pinned safe-area
  program, and the 5 drone pubkeys match the mission. When both flanks are SAFE, the
  two swarm hashes fold into a single **principal hash** and the `advance` gate opens.

`Registry` holds both cores and dispatches each mission to the right one
(`_coreFor(mission_id)`), so alpha's sequencer only ever sees alpha's messages and
bravo's only bravo's — clean, no cross-chain handlers.

## Trust model at a glance

| Zone | Trust | Anchored in |
|---|---|---|
| Off-chain prover | none required | STARK soundness (configurable error) |
| L2 (per swarm) | operational | integrity of the navy-operated sequencer; followers re-execute |
| L1 (six ships) | cryptographic | Besu QBFT BFT consensus + native STARK verification |

## Project status

In-progress thesis project. The full pipeline runs end-to-end on a single
workstation: both swarm proofs are verified on L1 and recorded via
`registerSwarmProof`, the principal hash is certified, `isDualSafe(1,2)` reads true,
and the commander's `advance` succeeds. The negative scenarios (`both-unsafe`,
`mixed`, drop-out) correctly leave at least one flank uncertified and cause `advance`
to revert.

| Component | Status |
|---|---|
| L1 — Hyperledger Besu QBFT, 6 validators | ✅ Working |
| Real StarkWare Starknet cores (1 per swarm, via madara-bootstrapper) | ✅ Deployed on L1 at bring-up |
| L1 convoy contracts (`Registry`, `Verifier`, `CommandLog`) | ✅ Deploy + wired |
| L2 — Madara α + β (v0.9.1), 1 sequencer + 4 followers each | ✅ Both healthy |
| `convoy_protocol` on each L2 | ✅ Declared + deployed |
| 5 drone accounts + per-drone signer machines per swarm | ✅ All 10, keys born in-container |
| **L1→L2 `open_mission` auto-consume (both swarms)** | ✅ **Trustless via the real cores + `l1-shim`** |
| Per-drone `submit_telemetry` | ✅ Signed by each drone's own STARK-curve key |
| Real StarkWare STARK verifier on L1 (`GpsStatementVerifier` 2023_9) | ✅ **Deployed on Besu, byte-identical to mainnet** |
| Off-chain prover pipeline (Cairo → Stone → EVM proof) | ✅ Working |
| **Per-swarm aggregate proof — verified trustlessly on L1** | ✅ **`Verifier.registerSwarmProof`, gated on `isValid(factHash)` + program + drone pubkeys** |
| Dual-safe principal hash + gated `advance` | ✅ `CommandLog.advance`, reverts unless both flanks SAFE |
| Interactive 3D simulator + offline performance view | ✅ three.js walkthrough (Steps 0–7) + captured-run replay |

## Getting started

Everything runs from **one launcher**. `SIMULATOR/cli/convoy.py` is the headless
counterpart to the 3D world: pick a PoC and a scenario with the arrow keys and it
drives the whole mission end-to-end inside the `convoy-devops` operator container —
bring-up, L1/L2 deploy, drone accounts, telemetry, both STARK proofs, L1 verify and
the gated `advance` — streaming the data and logs to your terminal. No visual scene,
just results.

**Prerequisites** — Docker + Docker Compose v2, git, Python 3.10+ with
[`questionary`](https://pypi.org/project/questionary/) (`pip install questionary`),
and **≈24 GB free RAM** (the two Stone provers run concurrently, each peaking
≈5.6 GiB). The first run pulls the bootstrapper and Madara images from ghcr.

### 1. Clone + build the Cairo toolchain image (first time only)

```bash
git clone --recurse-submodules https://github.com/henriquejdribeiro/naval-convoy-protection.git
cd naval-convoy-protection
docker build -t convoy-cairo-builder:latest LAYER2/vendor/cairo-builder/
```

`convoy-cairo-builder` bundles scarb + starkli; all Cairo/Starknet tooling runs inside
it, so nothing Cairo-related is installed on the host. It's the only image you build —
everything else is pulled or built on first launch.

### 2. Run a mission — the CLI

```bash
python3 SIMULATOR/cli/convoy.py        # Windows + Git Bash: winpty python3 SIMULATOR/cli/convoy.py
```

![The convoy CLI — arrow-key PoC launcher](SIMULATOR/cli/img/cli.png)

Arrow keys and Enter, nothing to type:

1. **Pick a PoC** — PoC1 (corridor clearance) or PoC2 (force protection · RoE).
2. **Pick a scenario** (PoC1) — `both-safe` certifies both flanks and advances; the
   others (`both-unsafe`, `mixed`, drop-outs) demonstrate the L1 gate *holding*.
3. **Pick a run mode** (PoC1) — *Run only*, or *Run + capture performance metrics*
   (records a `metrics-<timestamp>/` the 3D world replays — see below).

The launcher tears the stack down for you before each run and whenever you return to
the menu, so reruns always start from clean, deterministic state. A green PoC1 run
ends with `isDualSafe(1,2) = true` and `advanceCount 0 → 1`.

### What one run does

The launcher executes the exact mission sequence from the thesis, all inside
`convoy-devops`:

1. **Bring-up** — 6-validator Besu QBFT L1; the **madara-bootstrapper** deploys one
   real Starknet core per swarm; the L1 convoy contracts + the StarkWare 2023_9
   verifier suite deploy; each Madara sequencer seeds its genesis and comes up with L1
   sync; the 4 follower drones per swarm + leader pathfinders start.
2. **Open missions** — `Registry.deploy` sends a real `LogMessageToL2` through each
   core; each sequencer **auto-consumes** it and runs `open_mission` on L2 (trustless —
   the mission opens only because the message crossed the bridge).
3. **Submit** — each drone signs `H = Pedersen(cells, nonce)` **inside its own signer
   machine** and invokes `submit_telemetry`; the key never touches the host.
4. **Prove** — each swarm leader folds its 5 drones into **one** STARK proof; the relay
   ship submits it through the genuine `GpsStatementVerifier` → `registerSwarmProof`.
5. **Advance** — when both flanks are SAFE, the two hashes fold into one principal hash
   and the commander's `advance` succeeds.

The three L1 contract addresses are deterministic on a fresh chain:

| Contract | Address | Role |
|---|---|---|
| `Registry` | `0x5FbDB2315678afecb367f032d93F642f64180aa3` | mission specs + verdicts, `isDualSafe` |
| `Verifier` | `0xe7f1725E7734CE288F8367e1Bb143E90bb3F0512` | `registerSwarmProof`, `principalHash` |
| `CommandLog` | `0x9fE46736679d2D9a65F0992F2272dE9f3c7fa6e0` | gated `advance` |

Verifying each proof on L1 is a fixed **three-phase protocol** (Merkle → FRI → memory
pages) that settles in an **area-independent 14 transactions per swarm** — a flank
cleared with 50 readings and one with 50 000 settle through the same 14. **Prove takes
minutes; on-chain verification is sub-second** — the defining asymmetry of the
validity-proof model.

## Interactive 3D simulator

The 3D world is the visual counterpart to the CLI — a three.js ocean with the convoy,
the six ships and the two swarms, served locally:

```bash
python3 SIMULATOR/world/serve.py       # then open http://localhost:8000
```

![The world menu — PoC1 live, PoC2 preview](SIMULATOR/world/img/world.webp)

Pick a mode from the landing page. Each PoC has a **Demo** (a guided walkthrough of the
certified mission) and a **Game** (fly it yourself):

| | PoC1 — corridor clearance | PoC2 — force protection · RoE |
|---|---|---|
| **Demo** | ![PoC1 sweep](SIMULATOR/poc1/demo/img/poc1.webp) | ![PoC2 RoE](SIMULATOR/poc2/demo/img/poc2.webp) |
| | The 10 drones sweep their zones, signing every reading (ECDSA); the green + purple zones fill in covered-safe, two STARK proofs verify on L1 and the convoy advances. | Detect → track → identify → decide (RoE) → engage → assess: a threat enters the escort envelope, the swarm authorises and neutralises it, two verdicts settle on L1. |

- **Click any ship or drone** → the containers that make it up, with image sizes.
- **Click a ship / madara node** → a draggable window of that node's captured chain
  logs (transactions + L1↔L2 messages).
- **Live-performance window** → replays each container's RAM over the mission,
  phase-banded (Setup · Deploy · Submit · Prove · Advance).

The performance view is **offline**: it reads the newest
`SIMULATOR/poc1/demo/runs/metrics-*/` folder in the repo, so it works on a fresh clone
without re-running the stack.

### Capturing a new performance run

Pick **Run + capture performance metrics** in the CLI (PoC1). It wraps the run in a
`docker stats` sampler and collects everything the 3D world replays into a fresh
`SIMULATOR/poc1/demo/runs/metrics-<timestamp>/`:

- `stats.log` — per-container CPU/RAM across the whole run
- `phases.txt` — phase bands (`setup` · `deploy` · `submit` · `prove` · `advance` · `end`)
- `prove_splits.txt` — isolated per-swarm prove times (`alpha_start/end`, `bravo_start/end`)
- `prover-{alpha,bravo}.t.log` — timestamped prover logs (true Stone-prove split)
- `pipeline.log` — the full run output
- `docker-images.txt` — image sizes for the container inspector
- `logs/<node>.log` — every ship's + madara node's chain logs

`serve.py` auto-selects the newest run, so the moment it finishes you can open the 3D
world and the performance window shows it.

## Contract surface

| Suite | Layer | Origin | Purpose |
|---|---|---|---|
| Verifier Stack (`GpsStatementVerifier` + Merkle/FRI/MemoryPage + `CpuFrilessVerifier`) | L1 | Inherited (StarkWare 2023_9) | native STARK verification, `starknet` 7-builtin layout |
| `StarknetCore` (per swarm) | L1 | Inherited (Starknet) | L1↔L2 message bridge, L2 state custody |
| `Registry`, `Verifier`, `CommandLog` | L1 | Custom | mission specs, per-swarm proof gate + principal, gated advance |
| `convoy_protocol` | L2 | Custom | `open_mission` (l1_handler), `submit_telemetry`, `safe_area` predicate |

The two inherited suites are deployed **unmodified**, isolating the convoy
contribution to the application boundary.

## Repository layout

```
DEVOPS/    per-PoC operator container + orchestrate_poc{1,2}.sh + pipeline scripts
LAYER1/    Besu QBFT L1, Solidity (convoy + StarkWare verifier), bootstrapper
LAYER2/    Madara L2 config, convoy_protocol / roe_protocol Cairo, cairo-builder, l1-shim, TLS
PROOF/     safe_area / roe_verify Cairo, Stone prover-api, convoy-submitter
SIMULATOR/
  cli/          convoy.py — headless arrow-key launcher (this quickstart)
  world/        three.js simulator + serve.py (the 3D world)
  poc1/ poc2/   per-PoC demo scenes, scenarios, runs/, pipeline entry (script0_devops.sh)

Each of DEVOPS / LAYER1 / LAYER2 / PROOF splits into { poc1, poc2, vendor }.
```

## Ports

| URL | What |
|---|---|
| <http://localhost:8000> | Interactive 3D simulator (`SIMULATOR/world/serve.py`) |
| <http://localhost:8888> | Dozzle log viewer (grouped by drone) |

## License

Apache-2.0 — see `LICENSE`.
