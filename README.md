# CSP — Coyote Swarm Protocol

CSP is the merged repository for the Coyote mesh OS and the S.Y.N.A.P.S.E
swarm core. It targets disconnected fleets: drones, underwater vehicles,
and field robots operating with no GPS, no satellite link, and no reliable
RF. The design has zero cloud, zero central ground station, and zero
Python.

It combines two layers in one binary, `bin/csp`:

- **Mesh OS** (from `coyote-nomad`): a standalone `csp node` daemon over
  any IP link, with fail-closed key and identity provisioning, AES-256-GCM
  encrypted frames, per-node Ed25519 signed consensus, persistent relay and
  replay state, and a persistent offline hash-chained ledger.
- **Swarm core** (from `synapse-protocol`): the 16-drone `.cy` organism in
  `examples/synapse_swarm.cy` and its zero-allocation Rust hot loop, with
  CRC/token/replay/bounds sanitization, a reversible potential-field step
  (`revcheck` max|Δ| = 0), instant `uncall` rollback, and ANE/Metal policy
  parity over real loopback UDP. The hot loop evaluates the same 64x64
  policy through a stack-only native CPU mirror, so the per-tick path has
  no Metal command-buffer wait.

The project is an out-of-tree plugin and `.cy` application built on
`coyote-apple` through `COYOTE_PLUGIN_SRC` and its sibling `../coyote`.
See **Deploy a node** and **Deployment limits**.

`make prove` (mesh OS) and `make prove-swarm` (swarm core) are the two
fail-closed verification entry points. `make prove-all` runs both.
`make prove` writes `witness/csp_certificate.json`.

On this host in the merged repository, `make prove` passed and printed
`ALL CSP PROOFS PASSED`. `make prove-swarm` passed three consecutive runs
at p50 0.010708–0.013959 ms and p99 0.024583–0.034333 ms. Earlier runs
hit p99 spikes above the 1.0 ms gate (1.08–2.47 ms) because every tick
waited on a synchronous Metal command buffer; GPU completion jitter lined
up with the 60 Hz display refresh. The timing gate is unchanged from
`synapse-protocol`; the hot loop now runs a zero-allocation native CPU
mirror of the policy, and the `.cy` ANE-vs-Metal parity check still passes
with `ane_vs_gpu_maxdiff 0.0`.

## Deploy a node

Create a mesh key once per fleet (32 random bytes, hex, mode 0600):

```sh
csp keygen --out /etc/csp/mesh.hex
```

Create one Ed25519 identity seed per node (mode 0600) and distribute a
public-key table listing `id pubkey-hex` for all 32 nodes:

```sh
for i in $(seq 0 31); do
  csp identity --id "$i" --out "/etc/csp/node$i.hex"
done
# /etc/csp/pubkeys.txt must contain 32 lines: <id> <64-hex-pubkey>
```

Each node gets only its own seed file and the shared public-key table.
The daemon refuses to start if the identity is missing, does not match its
id in the table, or the table is incomplete.

Start a node. Each node needs a unique id in 0..31, a UDP listen address,
its peers as `id@host:port`, its identity, and the pubkey table:

```sh
export CSP_MESH_KEY_FILE=/etc/csp/mesh.hex
csp node --id 0 --listen 0.0.0.0:9750 \
  --peers 1@10.0.0.11:9750,2@10.0.0.12:9750 \
  --identity /etc/csp/node0.hex --pubkeys /etc/csp/pubkeys.txt \
  --ledger /var/lib/csp/node0.jsonl \
  --value 0x1234abcd --round-timeout 120
```

Send a store-and-forward bundle to another node through that node:

```sh
csp send --id 0 --to 2 --via 127.0.0.1:9750 \
  --bundle 42 --data "hold until link returns" --ttl 200
```

**Consensus.** Honest nodes run signed rounds: rotating proposer → signed
propose → signed prevote (22 quorum) → signed precommit (22 quorum) → commit.
Round 0 proposes `--value`; later rounds use
`mix(start_value, round)`, so a node that missed a round can rejoin the
current round instead of desyncing. A node jumps to a higher round after
11 distinct validators sign messages for it (more than f = 10). Two
different signed votes or proposals from one signer in the same round is
equivocation: the peer is quarantined, its capabilities are revoked, and
its votes stop counting. A committed round is held for a grace window and
its signed messages are re-sent so late honest nodes can finish.

**Persistence.** Node relay and replay state is saved to
`<ledger>.state.json` (HMAC-SHA256 under the mesh key, atomic replace; a
bad MAC or corrupt state fails closed). It holds held bundles, delivered
bundle ids, all replay windows, quarantined peers, and committed consensus
rounds. Held bundles and delivery dedup survive restart; a restart keeps
the same ledger chain.

**Transport.** Nodes exchange encrypted SYNC, DATA, ACK, and consensus
frames every tick. Peer frames must come from the configured peer address
and match the frame's claimed source id; unlisted addresses may only inject
DATA frames for the local `csp send` tool. DATA frames are held in the
store and retried every tick until the destination acknowledges them, and
duplicates are ACKed without a second delivery or ledger entry. No key is
built in: `CSP_MESH_KEY` or `CSP_MESH_KEY_FILE` is required and
commands fail closed without it.

## Layout

| Path | Role |
|---|---|
| `src/csp.rs` | Merged Rust plugin (`COYOTE_PLUGIN_SRC`): fixed-memory frame codec, CRC32 + HMAC-SHA256, per-source replay window, UDP loopback transport, 32-node store-and-forward delay-tolerant mesh simulation, per-node Ed25519 signed consensus, router/replay/state persistence, reversible `.cy` VM rollback, hash-chained witness ledger, `csp` CLI, plus the 16-drone swarm UDP hot loop and `syn_*` `.cy` externs |
| `examples/synapse_swarm.cy` | 16-drone `.cy` swarm core: reversible integer potential-field step, ANE/Metal policy parity, loopback UDP telemetry and actuation |
| `tests/prove_synapse_cy.sh` | Fail-closed proof harness for the swarm core (`make prove-swarm`) |
| `src/mesh_os.cy` | Pure `.cy` 32-node ring gossip kernel with a partition/heal window and witness receipts |
| `src/consensus.cy` | Integer model of 32 nodes / 10 Byzantine quorum; emits the 8-tag witness protocol checked by `conform` |
| `src/fleet_state.cy` | `rev host fn` bijection over world map, occupancy grid, task allocation, and epoch; exact `uncall` rollback |
| `src/blind_route.cy` | Reversible ARX mission-routing circuit (`enc_rev`), secret weight noninterference (`flow`), and calibrated differential privacy (`dp`) |
| `src/offload.cy` | Local Apple Neural Engine `fn` perception kernel and Metal `gpu fn` path-planning kernel for silicon parity |
| `src/offload_sites.cy` | Scout offload to treaty'd mesh peer, attested PCC node, and ciphertext evaluation at that PCC node; explicit `cap mesh` / `cap pcc` declarations |
| `src/se_attest.swift` | macOS Secure Enclave P-256 helper (`csp-se`, plus a `nomad-se` copy for the engine patch): creates/loads the hardware key, signs PCC nonces, verifies signatures |
| `patches/coyote-apple-pcc-se.patch` | Idempotent patch applied by `make build`: Secure Enclave attestation in `pccnode` and client-side signature verification (fail closed) |
| `patches/coyote-apple-ring.patch` | Idempotent patch applied by `make build`: adds the already-cached `ring` crate for Ed25519 node identities |
| `specs/csp.mps` | Multiparty session type: discovery, relay, task auction, sensor fusion, quorum, commit, heal, with an awarded/denied choice that reconverges |
| `specs/csp_consensus.mps` | Session type for one consensus round (propose → prevote → precommit → commit), checked against the trace emitted by the real in-process consensus run |
| `specs/csp_trace.jsonl` | Conforming 11-message fleet trace |
| `specs/csp.cyproto` | Witness-chain protocol automaton for `conform` |
| `specs/csp_bad*` | Deliberate negative fixtures: unprojectable session type, off-protocol trace, wrong witness order |
| `tests/prove_csp.sh` | Fail-closed verification suite for the mesh OS (`make prove`) |
| `Makefile` | `make build`, `make prove`, `make prove-swarm`, `make prove-all`, `make clean` |
| `PROP_LICENSE.txt` | Source-available license (non-commercial evaluation; no warranty) |

## Build and run

Prerequisites:

- macOS on Apple silicon for the ANE and Metal checks.
- Rust/Cargo with the dependency cache available (`cargo build --offline`).
- `/Users/adamclark/coyote-apple` (or `COYOTE_APPLE=...`) and its sibling
  `/Users/adamclark/coyote`. The plugin compiles inside `coyote-apple`'s
  binary crate with `COYOTE_PLUGIN_SRC=$PWD/src/csp.rs` and a separate
  `CARGO_TARGET_DIR=$PWD/target`.
- `bash`, `awk`, and `perl` for the proof script. No Python is used anywhere.
- macOS Swift toolchain (`swiftc`) to build `bin/csp-se`. `make build`
  fails closed if `swiftc` is missing and always recompiles the helper.

```sh
make build       # builds coyote-apple with the merged plugin, installs bin/csp
make prove       # builds, runs all mesh OS positive and negative checks, writes certificate
make prove-swarm # builds, runs the 16-drone swarm core proof over loopback UDP
make prove-all   # runs both proof suites
```

`bin/csp` is a build artifact and is gitignored. Unknown plugin verbs fall
through to the underlying `coyote-apple` verbs, so `csp run ...`,
`csp sessions ...`, `csp revcheck ...`, and the rest work.

### CLI

```text
csp sim [--ledger path]             32-node dynamic partition/heal mesh simulation
csp partition-test [--ledger path]  asserts split state, held bundles, heal convergence
csp byzantine-test [--ledger path] [--trace path]
                                      32 nodes, 10 malicious, signed consensus, quarantine, rollback, re-converge
csp verify-chain [file]             verify an offline SHA-256 hash-chained witness ledger
csp certify [--out path]            run core checks, write witness/csp_certificate.json
csp transport-test [--emit-frame f] UDP loopback + tamper/CRC/HMAC/replay fail-closed checks
csp verify-frame <file>             verify one raw authenticated frame; non-zero on failure
csp keygen [--out path]             create a 32-byte mesh key (0600)
csp identity --id N --out seed.hex  create a per-node Ed25519 identity seed (0600), print pubkey
csp node --id N --listen h:p --peers id@h:p,... --ledger path
           --identity seed.hex --pubkeys pubkeys.txt
           [--value 0xHEX] [--round-timeout ticks] [--state path]
           [--ver N] [--digest 0xHEX] [--interval-ms N] [--malicious]
                                      real UDP mesh daemon: encrypted frames, signed consensus,
                                      persistent relay/replay state and ledger
csp send --id N --to M --via h:p [--data TEXT] [--ttl N] [--bundle ID]
                                      send one store-and-forward bundle
```

Default ledger paths are `witness/csp_sim.jsonl`,
`witness/csp_partition.jsonl`, and `witness/csp_byzantine.jsonl`.
`CSP_TRACE_NODE=<id>` or `CSP_TRACE_ALL=1` turns on consensus debug
lines for field diagnosis.

## Measured receipts

Measured on the Apple silicon host in release mode during the final
`make prove` runs. The certificate is regenerated on each run; timings vary
slightly by machine and load.

### Transport, mesh tick, and delay-tolerant routing

| Measurement | Value |
|---|---|
| Hot-loop heap allocations over 2400 ticks | **0** (`ALLOC_COUNT` delta with `COUNTING` around each tick) |
| p50 tick latency | **0.222917 ms** (proof run; certificate 0.222375 ms) |
| p99 / max / mean tick latency | 0.346542 ms / 0.455292 ms / 0.213842 ms |
| Multi-hop topology | 32 nodes, ring + chords; chords drop/return dynamically; ticks 420..919 split `{0..15}` and `{16..31}`; heal at tick 920 |
| Bundles originated / delivered | 86 / 86, 0 pending; 6583 simulated link-loss drops |
| Authentication failures / replay rejects | 0 / 0 in the honest run |
| Final mesh state | version 2, digest `0xa77e0002`; state and routes converged |
| Frame checks (`transport-test`) | valid 1, CRC reject 1, HMAC reject 1, wrong-key reject 1, replay reject 2, UDP round-trip 1, UDP replay reject 1, UDP tamper reject 1 |
| Partition receipts | pre-heal: left minimum version 2, right maximum version 1; 36 bundles held; 34/70 delivered before heal; after heal: 86/86 delivered, converged |

The simulation routes every sync and bundle frame through the same
`Frame::encode` / `Frame::decode` path (CRC32 + HMAC-SHA256 + replay window)
inside the measured tick. The real UDP socket path is exercised separately by
`transport-test` on `127.0.0.1`.

### Signed consensus, quarantine, rollback

| Measurement | Value |
|---|---|
| Identity | per-node Ed25519 keys; signatures verified on every propose/prevote/precommit |
| Nodes / malicious / honest / quorum | 32 / 10 / 22 / 22 (`f < n/3`: 10 < 10.67) |
| Commit signatures per round | 22 valid non-quarantined identity signatures |
| Committed rounds / distinct values | 5 / 5 (values vary per round; no hardcoded value constant) |
| Detected malicious peer IDs | 10, exact match to expected IDs (2, 5, ..., 29); detection uses only signed vote evidence |
| Capabilities revoked / malicious cap mask zero | 10 / true (honest masks intact) |
| Corrupted commits | **0** (honest nodes never disagree on a round value; no commit below quorum) |
| `uncall` rollback max absolute delta | **0** (exact state and attestation match via `.cy` VM inverse) |
| Re-convergence of honest views | true |
| Byzantine ledger | 33 entries: 1 attestation, 1 uncall_rollback, 10 byzantine_quarantine, 10 capability_revoke, 5 quorum_commit, 5 task_handoff, 1 partition_heal |

### Live 32-process UDP signed consensus

- 32 separate OS processes with 32 distinct Ed25519 identity files (mode
  0600) and one shared pubkey table.
- 22 honest nodes committed 3 distinct round values, each with 22 Ed25519
  signatures. Round 0 committed the configured value `0x1234abcd`; the
  malicious-proposer round timed out and honest nodes skipped to the next
  round. A node that missed a round rejoined via the 11-validator round
  catch-up rule.
- All 22 honest nodes agreed on the value for every committed round; 0
  corrupted commits; all commit lines had `signatures 22`.
- 10 malicious processes (`--malicious`) sent equivocating signed votes;
  every honest node quarantined exactly peers 2, 5, 8, ..., 29 with reason
  `equivocation`, and node 0's ledger verified with 10 quarantine, 10
  capability revoke, and at least 3 quorum_commit entries.
- Merged proof run: 32 live UDP node processes, 22 honest nodes committed
  3 distinct values with 22 Ed25519 signatures per round, 10 equivocating
  peers quarantined, 0 corrupted commits.

### Formal checks driven by runtime output

- `csp byzantine-test --trace` writes the real in-process consensus round
  trace; `sessions specs/csp_consensus.mps --trace <that trace>` passes
  (8 messages). A tampered trace with precommit before prevote fails.
- `sessions specs/csp.mps --trace specs/csp_trace.jsonl`: all four roles
  projected and consumed their local types; 11 messages, must complete; pass.
- `conform src/consensus.cy specs/csp.cyproto`: 8 witness events matched.
- `src/consensus.cy`: 32 nodes, 10 malicious, 22 honest, 22 canonical votes,
  canonical commit 1, 10 quarantined, 0 corrupted commits, rollback delta 0.
- `src/mesh_os.cy`: 32 nodes, 6 partition ticks, heal at tick 10, 32/32
  delivered, converged.

### Reversible fleet state (`src/fleet_state.cy`)

| Check | Receipt |
|---|---|
| `revcheck` | `fleet_step ↔ fleet_step_inv`, max \|Δ\| **0.000000** |
| `rev_emit` | **6494 gates** (2 NOT, 4212 CNOT, 2280 Toffoli), 1984 wires, `garbage_bits_max` **0** |
| `therm` | `gates 6494 garbage 0 bits Landauer 0.000e0 J`, pass |
| `prove` (all inputs) | pass, **443 ms** in the proof run (< 15000 ms budget) |
| `run` rollback | `rollback_max_abs_delta 0 exact 1` |

### Blind mission routing (`src/blind_route.cy`)

| Check | Receipt |
|---|---|
| `revcheck` | `route_blind ↔ route_blind_inv`, max \|Δ\| **0.000000** |
| `rev_emit` | **7827 gates** (0 NOT, 4977 CNOT, 2850 Toffoli), 2112 wires, `garbage_bits_max` **0** |
| `prove` (all inputs) | pass, **458 ms** (< 15000 ms budget) |
| `enc_rev` | faithful true, inverse_labels true, 128-bit labels, 85416 table entries, wrong-key label collisions **0**, verdict pass |
| `flow` | pass; only declassification is `infer_route`; `main` return public |
| `dp` | randomized response ε=0.5 × 3 composed sequentially to **ε=1.5** ≤ budget ε=2.0; pass |
| `run` | target 777, round trip 1 |

### Silicon and remote offload

- Local ANE + Metal `oracle src/offload.cy --json`: **verdict pass**,
  `ane_return 0`, `cpu_return 0`, `ane_witness 1`, `cpu_witness 1`; ANE
  argmax 54, GPU argmax 54. No CoreML is used by this repository;
  `coyote-apple` lowers `fn` to MIL/HWX and `gpu fn` to Metal.
- Remote sites (`src/offload_sites.cy`, loopback `meshnode` + `pccnode`,
  HMAC auth + AES-256-GCM wire): mesh argmax 2, PCC argmax 2, ciphertext PCC
  argmax 63; 7 witness entries including remote `mesh-exec` and `pcc-exec`
  entries on the local chain.
- Capability policy: `--allow=mesh,pcc` reports 2 capabilities and passes;
  `--deny=pcc` and `--pure` exit non-zero.
- PCC attestation is hardware-backed by the Mac's Secure Enclave:
  `csp-se` creates/loads a P-256 Secure Enclave key (blob at
  `~/.csp/se_pcc.key`, mode 0600), `pccnode` signs the nonce
  challenge, and the client verifies the signature before any secrets
  cross. Both `attested_plan` and `sealed_plan` runs printed
  `attestation=secure-enclave-p256 fingerprint=64273015bf1d28efb4cec3af5ea1e0d71cebe86f887bb657e0531798a4aeb7f8`.
  Tampered messages and software-loopback attestations are refused. Pin a
  fleet key with `COYOTE_PCC_SE_FINGERPRINT`.

### Deployed multi-process nodes (`csp node`, `csp send`)

- Two separate OS processes over UDP loopback with key-file provisioning,
  per-node identities, and AES-256-GCM encrypted frames: state converged
  to version 2, digest `0xa77e0002`; bundle 9 was held while the
  destination was down, then delivered and acknowledged after the
  destination node started; the destination ledger verified with
  `bundle_delivered`.
- Duplicate bundle 9 was ACKed but not delivered or ledgered twice.
- The destination node was stopped and restarted on the same ledger and
  state file: the chain stayed valid, entries grew 2 -> 4, bundle 10 was
  delivered once, and a duplicate send of bundle 10 was suppressed across
  the restart.
- Held bundle 11 survived a restart of the relay node 0: the node restored
  `held 1` from its MAC-checked state file, re-sent the held bundle after
  node 1 came back, delivered and ACKed it, and both node ledgers verified.
- Wrong-key traffic is rejected by the live node. Missing-key and missing
  or mismatched identity runs fail closed with a non-zero exit. Key and
  identity files are mode 0600.
- Fleet rollback in `byzantine-test` runs the compiler-derived inverse
  `fleet_step_inv` from `src/fleet_state.cy` inside the coyote VM. The
  Rust mirror is removed.

### Witness ledgers and certificate

| Ledger | Entries | Head (SHA-256) |
|---|---|---|
| Sim | 89 (1 partition_start, 1 partition_heal, 87 task_handoff) | `dbbfa81925219315cbd4051e79c0d7773da0553c9707a9d2836ad649f5c3004a` |
| Partition | 89 | `dbbfa81925219315cbd4051e79c0d7773da0553c9707a9d2836ad649f5c3004a` |
| Byzantine | 33 (counts above) | `d384fe519e8d0b91a848756f035ee582774102902b38be2e5456bdba062af668` |

`witness/csp_certificate.json` has `"schema": "csp-cert-v1"`,
`"ok": true`, the measured values above, and SHA-256 hashes of the source,
specs, patches, Makefile, and proof script. Certificate source hashes are
bound to the files as committed.

### Swarm core proof (`make prove-swarm`)

- `examples/synapse_swarm.cy` typecheck passes; `revcheck` at tolerance 0
  passes for `kick8 ↔ kick8_inv` and `swarm_step ↔ swarm_step_inv`, both
  with `max_diff 0.000000`.
- Live organism run over real loopback UDP: 1024 ticks, `hot_loop_allocs 0`,
  `rx_valid 559`, `rx_sanitized 93`, `rx_rejected 372`, `rollbacks 372`,
  `policy_calls 652`, `tx_sent 1024`, `tx_valid 1024`, `tx_bad 0`.
- Reversible core: `rev_roundtrip 1`, `quarantine_ok 1`, `rollback_ok 1`,
  `mirror_parity 1`; ANE vs Metal policy `maxdiff 0.0`.
- Oracle parity passes: `ane_return 0`, `cpu_return 0`, `witness 3`.
- Passed proof runs: p50 `0.010708–0.013959 ms`, p99
  `0.024583–0.034333 ms`, max `0.053209–0.094583 ms`. Earlier runs hit p99
  `1.08–2.47 ms` when the hot loop waited synchronously on a Metal command
  buffer each tick; the GPU completion tail matched the 60 Hz display
  refresh. The hot loop now runs a zero-allocation native CPU mirror of the
  same policy, while the `.cy` ANE-vs-Metal parity check still reports
  `ane_vs_gpu_maxdiff 0.0`. The latency gate is unchanged.

## Fail-closed negative tests

Each of these must exit non-zero; `tests/prove_csp.sh` aborts if any
unexpectedly succeeds.

1. Tampered frame payload (CRC mismatch) via `csp verify-frame`.
2. Tampered frame MAC (HMAC mismatch) via `csp verify-frame`.
3. Missing mesh key via `csp transport-test`.
4. Tampered witness-ledger tick via `csp verify-chain`.
5. Wrong witness-protocol order via `csp conform`.
6. Unprojectable session-type choice via `csp sessions`.
7. Fleet trace off the projected session type via `csp sessions`.
8. Runtime consensus trace off protocol (precommit before prevote) via
   `csp sessions`.
9. Noninterference leak (removed `@declassify`) via `csp flow`.
10. Differential-privacy budget overrun (`epsilon=1.0` with composed 1.5)
    via `csp dp`.
11. Unauthorized capability (`pcc` denied) via `csp caps --deny=pcc`.
12. Any declared capability under `--pure` via `csp caps --pure`.
13. Node start without a per-node identity.
14. Node start with an identity seed belonging to another node id.
15. Tampered Secure Enclave attestation message via `csp-se verify`.

## Deployment limits

- The wire daemon is real: separate processes, real UDP sockets, real
  AES-256-GCM encryption, per-node Ed25519 signed consensus, persistent
  state. The 32-node density simulation and its 0.2 ms p50 number are
  deterministic in-memory tests on this host. They are not a hard real-time
  guarantee and not a measurement on 32 radios.
- RF hardware, antennas, jamming waveforms, and GPS-denied navigation were
  not tested here. The daemon runs over any IP link that carries UDP,
  including radio IP bridges.
- The consensus protocol is a compact round-based signed protocol
  (propose/prevote/precommit/commit, quorum 22 of 32, rotating proposer,
  equivocation quarantine, round timeout, 11-signer higher-round rejoin,
  commit grace re-send). Tests cover f = 10 static Byzantine processes and
  show zero corrupted commits and honest agreement per round. It has not
  been mechanically proved or audited by a third party, and it does not
  claim view-change safety under arbitrary network partitions or adaptive
  adversaries. The old constant "canonical value" counter is removed.
- Identity bootstrap is out of band: the pubkey table must be distributed
  to each node before start. Compromise of a node's seed file lets that
  node sign as its own id only, not as other nodes; the shared mesh key
  still protects frame confidentiality/integrity and must be rotated if
  leaked. UDP source addresses are checked against configured peer
  addresses to stop cross-id frame spoofing on a normal LAN.
- State files are local to each node and MAC-protected under the mesh key.
  A node with state lost from disk reverts to an empty replay/dedup window
  (it will re-accept previously seen bundles/replays). Back up `<ledger>`
  and `<ledger>.state.json` together.
- ANE/Metal parity is verified locally by `oracle`. Remote PCC attestation
  is a P-256 signature from a Secure Enclave resident key on this Mac,
  verified by the client before secrets cross. It is hardware-backed key
  attestation, not a TPM-style measured-boot quote: macOS does not expose a
  third-party remote attestation certificate chain for Secure Enclave keys,
  so fleet identity needs a pinned `COYOTE_PCC_SE_FINGERPRINT`.
  `pcc enc fn` is witness-chained but not part of an oracle CPU-parity
  claim. Reversible garbled evaluation is covered separately by `enc_rev`.
- `src/blind_route.cy` uses synthetic coordinates and frozen default
  weights. It is not a trained perception model.
- `witness/*.jsonl` and `witness/*.json` are generated artifacts and are
  gitignored; run `make prove` or the CLI verbs to recreate them. `bin/`
  and `target/` are build outputs.
- No external security audit has been performed. The license in
  `PROP_LICENSE.txt` is source-available, not OSI-approved open source;
  review it before commercial use.
- Not certified for weapons, aviation, or safety-critical control.
