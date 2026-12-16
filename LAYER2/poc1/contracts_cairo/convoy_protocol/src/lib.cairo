// =============================================================================
// convoy_protocol — Cairo 1 starknet contract for L2 (Madara)
// =============================================================================
// 5-drone-per-swarm architecture (rev 2026-06, raw-telemetry-on-L2).
//
// Each mission = a swarm of N drones (typically 5). Each drone covers a
// vertical strip of the swarm's frontal area. The contract:
//
//   1. Receives mission spec from L1 via #[l1_handler] open_mission
//   2. Records the N drone account addresses (one per drone_id 1..N)
//   3. Accepts a drone's RAW telemetry (per-cell measurements) via
//      submit_telemetry and checks the four SAFE_AREA predicates DIRECTLY
//      ON-CHAIN
//   4. Aggregates verdicts; emits L1 message when all N drones SAFE
//
// SAFE_AREA predicates (evaluated in submit_telemetry):
//
//   ① Strip bounds: every cell in [strip.x_start, strip.x_end)
//                                 × [strip.y_start, strip.y_end)
//   ② Detection:    every cell.p_contact < spec.p_min      (basis points)
//   ③ Time:         max(cell.ts) − ts_start ≤ spec.time_window
//   ④ Coverage:     n_cells * 1000 / strip_total_cells ≥ spec.coverage_min
//                                                       (permille)
//
// If all four predicates hold → verdict = SAFE. Otherwise → UNSAFE,
// with the failing predicate logged in the CommitmentSubmitted event.
//
// Strip derivation (deterministic, computed in-contract):
//
//   strip_width      = spec.zone_w / spec.n_drones        (enforced exact)
//   strip[i].x_start = spec.zone_x + (i-1) * strip_width  (drone_id i ∈ 1..N)
//   strip[i].x_end   = strip[i].x_start + strip_width
//   strip[i].y_start = spec.zone_y
//   strip[i].y_end   = spec.zone_y + spec.zone_h
//
// ── Design note  ─────────────────
//
// Cells are submitted as L2 invoke calldata
// and the contract evaluates the four predicates directly.
//
// Implications:
//   - Telemetry is PUBLIC on L2 — anyone reading Madara history sees
//     each cell's (x, y, p_contact, ts). The Pedersen-hiding commitment H
//     is no longer required (kept only as an audit trail).
//   - The cryptographic proof L1 verifies is
//     the Madara-block STARK proof produced by SNOS + Stone (which
//     attests that THIS contract correctly evaluated the predicates on
//     the public telemetry — i.e. zk-rollup execution proof, not a
//     drone-side privacy proof).
// =============================================================================

// Starknet's native address type (a felt252-backed contract/account address).
// Imported at module top so the public types + the IConvoyProtocol trait below
// can refer to it — e.g. the drone account addresses in open_mission's
// `Array<ContractAddress>` and the `get_drone_addr` view's return type.
use core::starknet::ContractAddress;

// ── Public types (visible to dispatchers, ABI, off-chain callers) ──────────

/// All parameters defining one mission. Stored verbatim on chain.
/// Field order matters — it's how the L1 bridge serialises the payload.
#[derive(Drop, Copy, Serde, starknet::Store)]
pub struct MissionSpec {
    pub mission_id:   felt252,
    pub swarm_id:     felt252,    // 1 = Alpha, 2 = Bravo
    pub zone_x:       u32,        // E7 SW-corner |lon|·1e7 (deg west, +ve)
    pub zone_y:       u32,        // E7 SW-corner  lat·1e7  (deg north, +ve)
    pub zone_w:       u32,        // E7 width  (Alpha 10_000_000=1°; Bravo 20_000_000=2°)
    pub zone_h:       u32,        // E7 height (both 10_000_000=1°)
    pub n_drones:     u8,         // 5
    pub strip_width:  u32,        // E7 = zone_w / n_drones (Alpha 2_000_000; Bravo 4_000_000)
    pub coverage_min: u16,        // permille; e.g. 950 = 95%
    pub p_min:        u16,        // basis points; e.g. 7000 = 70%
    pub time_window:  u64,        // seconds
    pub ts_start:     u64,        // mission-start timestamp
}

/// One drone's assigned sub-area: the rectangle [x_start, x_end) × [y_start, y_end).
/// Bounds are HALF-OPEN (x_end / y_end exclusive) so adjacent strips tile the
/// zone without overlap — drone i's x_end == drone i+1's x_start.
///
/// NOT #[starknet::Store] on purpose: a strip is never persisted. It's derived
/// on demand from the stored MissionSpec via derive_strip(spec, drone_id), so
/// storing it would be redundant. We keep:
///   Drop  — discardable
///   Copy  — passed by value into the predicate checks
///   Serde — get_strip() RETURNS this across the ABI (output must serialize to
///           felts). Note: needed for crossing the ABI, NOT for storage.
#[derive(Drop, Copy, Serde)]
pub struct StripBounds {
    pub x_start: u32,
    pub x_end:   u32,
    pub y_start: u32,
    pub y_end:   u32,
}

// Verdict codes used by the verdicts storage map and emitted in events.
pub const VERDICT_PENDING: u8 = 0;
pub const VERDICT_SAFE:    u8 = 1;
pub const VERDICT_UNSAFE:  u8 = 2;

// Failure codes — which predicate rejected the telemetry.
pub const FAIL_NONE:       u8 = 0;
pub const FAIL_STRIP:      u8 = 1;   // ① cell outside assigned strip
pub const FAIL_DETECTION:  u8 = 2;   // ② p_contact ≥ p_min
pub const FAIL_TIME:       u8 = 3;   // ③ ts beyond time_window
pub const FAIL_COVERAGE:   u8 = 4;   // ④ coverage permille below threshold

// ── Interface ──────────────────────────────────────────────────────────────

#[starknet::interface]
pub trait IConvoyProtocol<TContractState> {

    /// Drone → L2 submission of raw per-cell telemetry. The contract
    /// runs the four SAFE_AREA predicates on the cells against the
    /// drone's assigned strip and records SAFE or UNSAFE.
    ///
    /// All four parallel arrays must have the same length = n_cells.
    /// Reverts if:
    ///   - mission_id not deployed
    ///   - drone_id out of range or already submitted
    ///   - caller is not the registered drone account
    ///   - array lengths disagree or n_cells == 0
    /// Append ONE scan-tick of cells for (mission, drone). The drone calls this
    /// repeatedly as it sweeps — cells ACCUMULATE on-chain across ticks. Each
    /// tick is identity-checked (caller must be the registered drone account),
    /// so every tick is attributable without an explicit signature. No verdict,
    /// no Route-B signature, no track here — those are carried once by
    /// finalize_telemetry. Reverts if:
    ///   - mission_id not deployed
    ///   - drone_id out of range
    ///   - caller is not the registered drone account
    ///   - the drone has already finalized (verdict no longer PENDING)
    ///   - the batch arrays disagree in length or the batch is empty
    fn append_scan(
        ref self: TContractState,
        mission_id:       felt252,
        drone_id:         u8,
        cells_x:          Array<u32>,
        cells_y:          Array<u32>,
        cells_p_contact:  Array<u16>,
        cells_ts:         Array<u64>,
    );

    /// Close the drone's telemetry — once only. Reads back ALL cells the drone
    /// appended, runs the four SAFE_AREA predicates over the accumulated set,
    /// records the verdict, stores the ONE Route-B signature over the full set
    /// (for the prover), stores the flight track, and on SAFE bumps safe_count /
    /// fires the MissionSafe signal. Reverts if:
    ///   - mission_id not deployed
    ///   - drone_id out of range
    ///   - caller is not the registered drone account
    ///   - already finalized (verdict no longer PENDING)
    ///   - no cells were appended
    ///   - the track arrays disagree in length
    fn finalize_telemetry(
        ref self: TContractState,
        mission_id:       felt252,
        drone_id:         u8,
        // ── Route-B identity binding (drone-computed, over the FULL set) ──────
        cells_nonce:      felt252,   // hiding nonce the drone picked
        commitment_h:     felt252,   // H = Pedersen(all cells, nonce), drone-computed
        drone_pubkey:     felt252,   // drone's STARK-curve public key
        sig_r:            felt252,   // signature (r) over H
        sig_s:            felt252,   // signature (s) over H
        // ── Full flight track (home→sweep→home): the honest on-chain record.
        //    Stored, NOT evaluated and NOT proven — the verdict + STARK cover only
        //    the in-zone cells. Out-of-zone transit points live only here.
        track_x:          Array<u32>,  // E7 |lon|·1e7 along the whole flight
        track_y:          Array<u32>,  // E7  lat·1e7  along the whole flight
        track_ts:         Array<u64>,  // unix seconds along the whole flight
    );

    // ── Read-only views ─────────────────────────────────────────────

    /// Full mission spec. Reverts if not deployed.
    fn get_mission(self: @TContractState, mission_id: felt252) -> MissionSpec;

    /// Account address authorised to submit for (mission_id, drone_id).
    fn get_drone_addr(self: @TContractState, mission_id: felt252, drone_id: u8)
        -> ContractAddress;

    /// Sub-area assigned to (mission_id, drone_id), derived in-contract.
    fn get_strip(self: @TContractState, mission_id: felt252, drone_id: u8)
        -> StripBounds;

    /// Verdict code (0=PENDING, 1=SAFE, 2=UNSAFE) for one drone.
    fn verdict(self: @TContractState, mission_id: felt252, drone_id: u8) -> u8;

    /// If verdict is UNSAFE, which predicate failed (FAIL_* constant).
    fn fail_reason(self: @TContractState, mission_id: felt252, drone_id: u8) -> u8;

    /// True iff every drone in the mission has submitted SAFE.
    fn mission_safe(self: @TContractState, mission_id: felt252) -> bool;

    /// Number of drones currently in SAFE state for the mission.
    fn safe_count(self: @TContractState, mission_id: felt252) -> u8;

    /// Number of cells the drone reported (0 if no submission yet).
    fn get_n_cells(self: @TContractState, mission_id: felt252, drone_id: u8) -> u32;

    /// One stored telemetry cell: (x, y, p_contact, ts). A never-written
    /// index returns zeros — callers bound with get_n_cells.
    fn get_cell(self: @TContractState, mission_id: felt252, drone_id: u8, index: u32)
        -> (u32, u32, u16, u64);

    /// Number of full-flight track points the drone recorded (0 if none).
    fn get_n_track(self: @TContractState, mission_id: felt252, drone_id: u8) -> u32;

    /// One stored flight-track point: (x, y, ts) — the honest full-flight log
    /// (home→sweep→home), NOT proven. Bound with get_n_track.
    fn get_track_point(self: @TContractState, mission_id: felt252, drone_id: u8, index: u32)
        -> (u32, u32, u64);

    /// The drone's published commitment H for (mission, drone) (0 if none).
    fn get_commitment(self: @TContractState, mission_id: felt252, drone_id: u8) -> felt252;

    /// The hiding nonce the drone used (0 if none).
    fn get_nonce(self: @TContractState, mission_id: felt252, drone_id: u8) -> felt252;

    /// The drone's STARK-curve public key (0 if none).
    fn get_pubkey(self: @TContractState, mission_id: felt252, drone_id: u8) -> felt252;

    /// The drone's signature (r, s) over H ((0,0) if none).
    fn get_signature(self: @TContractState, mission_id: felt252, drone_id: u8)
        -> (felt252, felt252);
}

// ── Contract module ────────────────────────────────────────────────────────


// #[starknet::contract] = the deployable contract (gets a class hash + address).
// (Compare: #[starknet::interface] above = the ABI trait; #[..contract(account)]
//  in drone_account = an account contract.) Storage, events, constructor, and
// the external impl all live inside this module.
//
// NOTE: a Cairo module is its OWN scope — it does NOT inherit the file's
// top-level imports, so we re-`use` everything the contract body needs below
// (that's why ContractAddress appears here again).
#[starknet::contract]
mod ConvoyProtocol {

    // Caller identity + address type.
    //   get_caller_address() → who invoked this fn. submit_telemetry uses it to
    //   assert the caller IS the registered drone account (account-abstraction
    //   enforcement — the whole "telemetry is unforgeable per drone" guarantee).
    use core::starknet::{
        ContractAddress, get_caller_address,
    };

    // Storage access.
    //   Map                     the key→value storage type used in `struct Storage`.
    //   StoragePointer*Access   enable .read()/.write() on PLAIN storage vars.
    //   StorageMap*Access       enable .read(key)/.write(key,val) on Maps.
    //   ⚠ In Cairo, .read()/.write() are TRAIT methods — the trait must be in
    //     scope or the call won't compile. Importing `Map` alone is not enough;
    //     you also need these *Access traits. (Common first-time gotcha.)
    use core::starknet::storage::{
        Map, StoragePointerReadAccess, StoragePointerWriteAccess,
        StorageMapReadAccess, StorageMapWriteAccess,
    };

    // Shared types + codes defined at FILE scope (outside this module) so BOTH
    // the interface trait and this contract can use them. `super::` = the parent
    // (file) module; we reach up to pull them into the contract's scope.
    use super::{
        MissionSpec, StripBounds,
        VERDICT_PENDING, VERDICT_SAFE, VERDICT_UNSAFE,
        FAIL_NONE, FAIL_STRIP, FAIL_DETECTION, FAIL_TIME, FAIL_COVERAGE,
    };

    // ── Storage ────────────────────────────────────────────────────────────
    //
    // THE contract's permanent, PUBLIC, on-chain state — the only data that
    // survives between transactions. Exactly one #[storage] struct per contract.
    //
    // Most fields are Map<K,V>: a family of storage slots addressed by a key
    // (slot ≈ hash(field, key)), i.e. a key→value mapping — NOT a single value.
    //
    // IMPORTANT — what is NOT here: the raw cells (x/y/p_contact/ts). Those
    // arrive as calldata, get checked, and are thrown away — only the DECISION
    // is stored. The raw telemetry lives in the L2 block history (the tx
    // calldata), which IS the audit trail. Contract stores the verdict; the
    // chain stores the evidence.
    //
    // The per-drone maps below are "parallel maps": four separate maps that all
    // use the SAME key = encode_drone_key(mid, did) (= mid*256 + did). Compute
    // the key once, read/write all four at it. The packing guarantees distinct
    // (mission, drone) pairs never collide within a map.
    #[storage]
    struct Storage {
        // ── Per-mission spec (the mission's "constitution") ─────────────────
        missions:       Map<felt252, MissionSpec>, // mission_id → full spec, stored verbatim
        mission_exists: Map<felt252, bool>,        // mission_id → "was this deployed?"
        // ↑ needed because reading a never-set mission returns a ZEROED spec,
        //   indistinguishable from a real all-zero one. You can't tell "unset"
        //   from "zero" without a flag — so every entry point checks this bool.

        // Per-drone state — keyed by encode_drone_key(mid, did)
        drone_addr:    Map<felt252, ContractAddress>,   // → the L2 account allowed to submit
        verdicts:      Map<felt252, u8>,                // → PENDING(0)/SAFE(1)/UNSAFE(2)  (0 = default = not yet submitted)
        fail_reasons:  Map<felt252, u8>,                // → which predicate rejected it (FAIL_* code)
        n_cells_map:   Map<felt252, u32>,               // → how many cells the drone reported

        // ── Route-B identity binding: signed telemetry carried for the prover ──
        //   Scalars keyed by encode_drone_key(mid,did); cell_* keyed by
        //   encode_cell_key(mid,did,index). fetch_l2_cells.py reads these back
        //   to build program_input; the STARK re-derives H from cells+nonce and
        //   verifies (sig_r,sig_s) under drone_pubkey in-proof. We only STORE
        //   here — the tx is already drone-signed (guard 3); on-chain ECDSA /
        //   Pedersen re-check is deferred hardening.
        commitment:    Map<felt252, felt252>,           // → H = Pedersen(cells, nonce)
        cells_nonce:   Map<felt252, felt252>,           // → hiding nonce (drone-picked)
        drone_pubkey:  Map<felt252, felt252>,           // → drone STARK-curve pubkey
        sig_r:         Map<felt252, felt252>,           // → signature r over H
        sig_s:         Map<felt252, felt252>,           // → signature s over H
        cell_x:        Map<felt252, u32>,               // cell_key → x
        cell_y:        Map<felt252, u32>,               // cell_key → y
        cell_p:        Map<felt252, u16>,               // cell_key → p_contact
        cell_ts:       Map<felt252, u64>,               // cell_key → ts

        // ── Honest full-flight track (home→sweep→home) — stored, NOT proven ──
        //   Keyed like the cells (encode_cell_key). The verdict + STARK use only
        //   the in-zone cells above; this is the complete flight log for the record.
        n_track_map:   Map<felt252, u32>,               // drone_key → # track points
        track_x_map:   Map<felt252, u32>,               // track cell_key → x (E7 |lon|)
        track_y_map:   Map<felt252, u32>,               // track cell_key → y (E7 lat)
        track_ts_map:  Map<felt252, u64>,               // track cell_key → ts

        // Per-mission aggregates
        safe_count: Map<felt252, u8>,                   // mission_id → # of SAFE drones so far (L2-side tally; deploy smoke-tests it). NOT read on L1.

        // ── Configuration — written once in constructor, immutable after ────
        // Note: felt252, NOT ContractAddress. These are L1 (Ethereum) addresses;
        // ContractAddress is an L2 type. An L1 address (160 bits) crosses the
        // bridge as a plain felt252. Type = which chain the address belongs to.
        l1_commander_addr: felt252,    // L1 address authorised to call open_mission (#[l1_handler] sender check)
    }

    // ── Events ─────────────────────────────────────────────────────────────
    //
    // Events are the contract's BROADCAST LOG — written into the block, NOT
    // into storage. The contract can't read them back; they exist for off-chain
    // consumers (the webapp, the relay, indexers) to WATCH what happened.
    // Cheap (no storage slot). Storage = "what's true now" (pull); events =
    // "tell me the moment it happens" (push). submit_telemetry does BOTH.
    //
    // Every contract has ONE #[event] enum listing all emittable events. Each
    // variant maps a NAME → a data struct. The VARIANT name is the on-chain
    // event name: its selector = starknet_keccak(variant) — e.g. "MissionSafe"
    // hashes to 0x027a07… which is exactly relay-l2-messages' MISSION_SAFE_SELECTOR.
    // (starknet::Event = the derive that makes a type emittable.)
    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        MissionDeployed:    MissionDeployed,        // fired when a mission is opened
        ScanAppended:       ScanAppended,           // fired on EACH scan tick (append_scan)
        TelemetrySubmitted: TelemetrySubmitted,     // fired once per drone at finalize (safe or unsafe)
        MissionSafe:        MissionSafeEvent,       // fired when the last drone finalizes SAFE (L2 signal only, not an L1 msg)
        MissionUnsafe:      MissionUnsafeEvent,     // fired when a drone finalizes UNSAFE

        // ^ variant name = MissionSafe (clean on-chain name); struct is
        //   MissionSafeEvent only to avoid a type-name clash — logs say "MissionSafe".
    }

    // #[key] = an INDEXED field (like Solidity's `indexed`). Keys go into the
    // event's `keys` array (filterable/searchable off-chain); the rest go into
    // `data`. So #[key] mission_id lets a consumer fetch "all events for mission 1".

    // Emitted by _do_open_mission after a mission is registered on L2.
    #[derive(Drop, starknet::Event)]
    struct MissionDeployed {
        #[key] mission_id: felt252,    // filter by mission
        swarm_id: felt252,             // 1 = Alpha, 2 = Bravo
        n_drones: u8,
    }

    // Emitted by append_scan on EACH tick — lets the game/observers watch the
    // telemetry accumulate cell-by-cell. Two keys → filter by mission AND drone.
    #[derive(Drop, starknet::Event)]
    struct ScanAppended {
        #[key] mission_id: felt252,
        #[key] drone_id:   u8,
        added: u32,                     // cells added by this tick
        total: u32,                     // running total for this drone
    }

    // Emitted by finalize_telemetry — the per-drone outcome (once per drone).
    // Two keys → consumers can filter by mission AND by individual drone.
    #[derive(Drop, starknet::Event)]
    struct TelemetrySubmitted {
        #[key] mission_id: felt252,
        #[key] drone_id:   u8,
        verdict:     u8,                // VERDICT_SAFE / VERDICT_UNSAFE
        fail_reason: u8,                // FAIL_* code (FAIL_NONE if SAFE)
        n_cells:     u32,               // how many cells the drone reported
    }

    // Emitted by finalize_telemetry when safe_count reaches n_drones — the whole
    // swarm cleared on L2. A soft L2-side readiness signal for off-chain watchers;
    // it is NOT consumed on L1 (L1 trusts only the STARK proof via the Registry).
    #[derive(Drop, starknet::Event)]
    struct MissionSafeEvent {
        #[key] mission_id: felt252,
        n_drones: u8,
    }

    // Emitted by submit_telemetry when a drone fails a predicate — names the
    // culprit drone and which of the four checks rejected it (for diagnostics).
    #[derive(Drop, starknet::Event)]
    struct MissionUnsafeEvent {
        #[key] mission_id: felt252,
        failing_drone: u8,
        fail_reason:   u8,              // FAIL_STRIP / FAIL_DETECTION / FAIL_TIME / FAIL_COVERAGE
    }

    // ── Mission deployment — two entry points share one implementation ─────
    //
    // PRODUCTION PATH: #[l1_handler] open_mission
    //   Triggered when the L1 Commander bridge calls L1's
    //   StarknetCore.sendMessageToL2(this_contract, selector, payload).
    //   Madara's block builder routes the message to this handler with
    //   `from_address` auto-filled to the L1 sender (unforgeable), which the
    //   handler checks against l1_commander_addr for authorisation.
    //
    //
    // Shared helper _do_open_mission contains the spec-sanity checks
    // and storage writes for the l1_handler.
    #[l1_handler]
    // #[l1_handler] = this fn is callable ONLY via an L1→L2 message, never as a
    // normal L2 invoke. When the L1 StarknetCore emits sendMessageToL2 targeting
    // this contract + the open_mission selector, Madara's sequencer injects a
    // transaction that calls this handler. (Active on the convoy stack: each
    // swarm's Madara runs --sequencer with L1 sync against its real Starknet core.)
    fn open_mission(
        ref self: ContractState,
        // ⚠ SPECIAL: an l1_handler's FIRST arg is always the L1 sender address,
        //   AUTO-FILLED by the protocol — the caller cannot supply or spoof it.
        //   This is the trust anchor that makes the check below meaningful.
        from_address: felt252,
        spec:            MissionSpec,
        drone_addresses: Array<ContractAddress>,
    ) {
        // AUTHORISATION: only the registered L1 commander may open a mission.
        // Because from_address is protocol-injected (not forgeable), this is a
        // real authority check: only the registered L1 commander can open a
        // mission, via the unforgeable protocol-injected sender.
        // ('unauthorised L1 sender' is a Cairo short-string error: a felt252-
        //  encoded literal, max 31 chars.)
        assert(
            from_address == self.l1_commander_addr.read(),
            'unauthorised L1 sender',
        );

        // Hand off to the shared body — same storage writes + validation as the
        // dev path, so the two entry points can never drift apart.
        _do_open_mission(ref self, spec, drone_addresses);
    }

    // job (open_mission asserts the unforgeable L1 sender). Kept separate so the
    // handler stays focused on auth.
    fn _do_open_mission(
        ref self: ContractState,

        // The full mission definition (geometry + thresholds). Passed by value —
        // MissionSpec is Copy, so `spec` is a cheap local copy we read fields off.
        spec:            MissionSpec,

        // The N drone account addresses, IN ORDER: index i ↔ drone_id (i+1).
        // Array is passed by value (consumed here); it's read positionally in
        // step 4 to register each drone under encode_drone_key(mission_id, i+1).
        drone_addresses: Array<ContractAddress>,
    ) {
        // 1. Idempotency — a mission_id can be opened ONCE. Re-deploy attempts
        //    revert here.
        assert(
            !self.mission_exists.read(spec.mission_id),
            'mission already deployed',
        );

        // 2. Spec sanity — reject a malformed mission before persisting anything.
        assert(spec.n_drones > 0_u8, 'n_drones must be > 0');
        // u8 → u32 widening (.into() is infallible) so we can compare against
        // the u32 geometry fields below.
        let n_drones_u32: u32 = spec.n_drones.into();
        // THE tiling invariant: strips must cover the zone EXACTLY — no gaps,
        // no overlap. strip_width * n_drones must equal zone_w.
        assert(spec.zone_w == spec.strip_width * n_drones_u32, 'zone_w not divisible');
        assert(spec.zone_h > 0_u32, 'zone_h must be > 0');
        assert(spec.strip_width > 0_u32, 'strip_width must be > 0');
        // Exactly one account address per drone.
        assert(drone_addresses.len() == n_drones_u32, 'drone addr count mismatch');

        // 3. Persist the spec. Writing mission_exists=true is what makes step 1's
        //    idempotency guard trip on any future call for this mission_id.
        self.missions.write(spec.mission_id, spec);
        self.mission_exists.write(spec.mission_id, true);

        // 4. Register each drone's account address under encode_drone_key(mid,did).
        //    Cairo has no C-style `for` — the idiom is `loop { if done break; }`.
        //    Note the index dance: i is 0-based, but drone_id is 1-based
        //    (drone_id = i + 1), matching the [1, n_drones] convention everywhere.
        let mut i: u32 = 0;
        loop {
            if i >= n_drones_u32 { break; }
            // u32 → u8 narrowing: try_into() can fail (value > 255), unwrap()
            // panics if so — safe here since n_drones is a u8 (≤ 255).
            let drone_id_u8: u8 = (i + 1_u32).try_into().unwrap();
            let key = encode_drone_key(spec.mission_id, drone_id_u8);
            // *drone_addresses.at(i): .at(i) returns a snapshot (read-only ref)
            // into the array; the * dereferences it to copy the ContractAddress out.
            self.drone_addr.write(key, *drone_addresses.at(i));
            i += 1_u32;
        };

        // Broadcast that the mission is live (off-chain consumers pick this up).
        self.emit(MissionDeployed {
            mission_id: spec.mission_id,
            swarm_id:   spec.swarm_id,
            n_drones:   spec.n_drones,
        });
    }

    // ── External entry points ──────────────────────────────────────────────
    //
    // #[abi(embed_v0)] on this impl is what MAKES these functions external —
    // it binds the IConvoyProtocol trait to real code and exposes each fn in
    // the ABI. (This embed is why there's no per-fn #[external_v0] attribute.)
    #[abi(embed_v0)]
    impl ConvoyProtocolImpl of super::IConvoyProtocol<ContractState> {

        // THE core function. A drone submits its raw sweep; the contract checks
        // it, records SAFE/UNSAFE, and — on the final SAFE drone — messages L1.
        // Structure: 5 guard checks → derive+evaluate → record → aggregate.
        // ── append_scan: one telemetry TICK. Cells accumulate on-chain across
        //    many calls; the per-tick identity check (guard 3) is what makes each
        //    tick attributable to the drone — no explicit signature per tick. No
        //    verdict / signature / track here; finalize_telemetry closes it out.
        fn append_scan(
            ref self: ContractState,
            mission_id:       felt252,
            drone_id:         u8,
            cells_x:          Array<u32>,
            cells_y:          Array<u32>,
            cells_p_contact:  Array<u16>,
            cells_ts:         Array<u64>,
        ) {
            // GUARDS: deployed · drone in range · caller is the registered drone ·
            // not yet finalized.
            assert(self.mission_exists.read(mission_id), 'mission not deployed');
            let spec = self.missions.read(mission_id);
            assert(drone_id >= 1_u8,          'drone_id < 1');
            assert(drone_id <= spec.n_drones, 'drone_id > n_drones');
            let dkey = encode_drone_key(mission_id, drone_id);
            assert(get_caller_address() == self.drone_addr.read(dkey), 'wrong drone caller');
            assert(self.verdicts.read(dkey) == VERDICT_PENDING, 'already finalized');

            // This batch must be equal-length and non-empty.
            let add = cells_x.len();
            assert(add > 0_u32,                      'n_cells must be > 0');
            assert(cells_y.len() == add,             'cells_y length mismatch');
            assert(cells_p_contact.len() == add,     'p_contact length mismatch');
            assert(cells_ts.len() == add,            'cells_ts length mismatch');

            // APPEND at the running offset, then bump the accumulated count.
            let base = self.n_cells_map.read(dkey);
            let mut j: u32 = 0;
            loop {
                if j >= add { break; }
                let ckey = encode_cell_key(mission_id, drone_id, base + j);
                self.cell_x.write(ckey, *cells_x.at(j));
                self.cell_y.write(ckey, *cells_y.at(j));
                self.cell_p.write(ckey, *cells_p_contact.at(j));
                self.cell_ts.write(ckey, *cells_ts.at(j));
                j += 1_u32;
            };
            let total = base + add;
            self.n_cells_map.write(dkey, total);

            self.emit(ScanAppended { mission_id, drone_id, added: add, total: total });
        }

        // ── finalize_telemetry: close the drone out (once). Read back the whole
        //    accumulated set, judge it, store the ONE signature over it (for the
        //    prover), store the track, and aggregate. The verdict/signature/L1
        //    logic below is the same as the old one-shot submit — it just reads
        //    the cells from storage instead of from the call args.
        fn finalize_telemetry(
            ref self: ContractState,
            mission_id:       felt252,
            drone_id:         u8,
            cells_nonce:      felt252,
            commitment_h:     felt252,
            drone_pubkey:     felt252,
            sig_r:            felt252,
            sig_s:            felt252,
            track_x:          Array<u32>,
            track_y:          Array<u32>,
            track_ts:         Array<u64>,
        ) {
            // GUARDS: deployed · drone in range · caller is the registered drone ·
            // not yet finalized · at least one scan appended.
            assert(self.mission_exists.read(mission_id), 'mission not deployed');
            let spec = self.missions.read(mission_id);
            assert(drone_id >= 1_u8,          'drone_id < 1');
            assert(drone_id <= spec.n_drones, 'drone_id > n_drones');
            let dkey = encode_drone_key(mission_id, drone_id);
            assert(get_caller_address() == self.drone_addr.read(dkey), 'wrong drone caller');
            assert(self.verdicts.read(dkey) == VERDICT_PENDING, 'already finalized');

            let n_cells = self.n_cells_map.read(dkey);
            assert(n_cells > 0_u32, 'no cells to finalize');

            // READ BACK the accumulated cells from storage into arrays, so the
            // predicates (which take @snapshots) see the whole swept set.
            let mut cells_x: Array<u32> = ArrayTrait::new();
            let mut cells_y: Array<u32> = ArrayTrait::new();
            let mut cells_p_contact: Array<u16> = ArrayTrait::new();
            let mut cells_ts: Array<u64> = ArrayTrait::new();
            let mut ci: u32 = 0;
            loop {
                if ci >= n_cells { break; }
                let ckey = encode_cell_key(mission_id, drone_id, ci);
                cells_x.append(self.cell_x.read(ckey));
                cells_y.append(self.cell_y.read(ckey));
                cells_p_contact.append(self.cell_p.read(ckey));
                cells_ts.append(self.cell_ts.read(ckey));
                ci += 1_u32;
            };

            // VERDICT: the four SAFE_AREA predicates over the accumulated set.
            let strip = derive_strip(spec, drone_id);
            // sensor footprint half-edge is a sensor-class constant: Alpha
            // (swarm 1) = 0.05°, Bravo (swarm 2) = 0.1° (E7).
            let sensor_half: u32 = if spec.swarm_id == 1 { 500000_u32 } else { 1000000_u32 };
            let fail = evaluate_predicates(
                strip,
                spec.p_min,
                spec.time_window,
                spec.ts_start,
                spec.coverage_min,
                spec.strip_width,
                spec.zone_h,
                sensor_half,
                @cells_x,
                @cells_y,
                @cells_p_contact,
                @cells_ts,
            );
            let new_verdict = if fail == FAIL_NONE { VERDICT_SAFE }
                              else                 { VERDICT_UNSAFE };
            self.verdicts.write(dkey, new_verdict);
            self.fail_reasons.write(dkey, fail);

            // ── Route-B: store the ONE signature over the full accumulated set,
            //    so the prover can fetch it and the STARK re-derives H + verifies
            //    (sig_r,sig_s) under drone_pubkey in-proof.
            self.commitment.write(dkey, commitment_h);
            self.cells_nonce.write(dkey, cells_nonce);
            self.drone_pubkey.write(dkey, drone_pubkey);
            self.sig_r.write(dkey, sig_r);
            self.sig_s.write(dkey, sig_s);

            // ── Store the full flight track (home→sweep→home): honest on-chain
            //    record, length-checked but NOT evaluated or proven.
            let n_track = track_x.len();
            assert(track_y.len() == n_track,  'track_y length mismatch');
            assert(track_ts.len() == n_track, 'track_ts length mismatch');
            self.n_track_map.write(dkey, n_track);
            let mut ti: u32 = 0;
            loop {
                if ti >= n_track { break; }
                let tkey = encode_cell_key(mission_id, drone_id, ti);
                self.track_x_map.write(tkey, *track_x.at(ti));
                self.track_y_map.write(tkey, *track_y.at(ti));
                self.track_ts_map.write(tkey, *track_ts.at(ti));
                ti += 1_u32;
            };

            self.emit(TelemetrySubmitted {
                mission_id, drone_id,
                verdict:     new_verdict,
                fail_reason: fail,
                n_cells:     n_cells,
            });

            // ── AGGREGATE + L2 COMPLETION SIGNAL (step 9) ───────────────────
            //
            // IMPORTANT: none of this crosses to L1. L1 trusts ONLY the STARK
            // proof — the prover proves the swarm's telemetry, the relay submits
            // it, and Registry.registerSwarmProof sets isMissionSafe on L1. The
            // safe_count tally and the MissionSafe event below are purely L2-side
            // signals (off-chain readiness cues / the deploy smoke test); nothing
            // on L1 reads them. (Historical note: an earlier trusted design sent
            // an L2→L1 "all SAFE" message here via send_message_to_l1_syscall —
            // that path was removed when the trustless STARK gate was restored.)

            if new_verdict == VERDICT_SAFE {
                // Bump the SAFE tally for this mission (L2-side; smoke-tested by deploy).
                let new_count = self.safe_count.read(mission_id) + 1_u8;
                self.safe_count.write(mission_id, new_count);

                // When the last drone clears, emit the swarm-complete EVENT.
                // L2 event only — does NOT reach L1. No once-latch needed: the
                // 'already finalized' guard makes safe_count monotonic, so it
                // hits n_drones exactly once.
                if new_count == spec.n_drones {
                    self.emit(MissionSafeEvent {
                        mission_id,
                        n_drones: spec.n_drones,
                    });
                }
            } else {
                // UNSAFE → no tally bump; emit a diagnostic naming the culprit
                // drone and which predicate rejected it.
                self.emit(MissionUnsafeEvent {
                    mission_id,
                    failing_drone: drone_id,
                    fail_reason:   fail,
                });
            }
        }

        // ── Views: read-only (self: @ContractState), no state change, no gas ──
        // Each is a thin storage read (or a derive). They exist for tooling /
        // the webapp / debugging — only safe_count is used by the core flow (relay).

        // Full spec; reverts if the mission was never deployed.
        fn get_mission(self: @ContractState, mission_id: felt252) -> MissionSpec {
            assert(self.mission_exists.read(mission_id), 'mission not deployed');
            self.missions.read(mission_id)
        }

        // The account authorised to submit for (mission, drone).
        fn get_drone_addr(
            self: @ContractState, mission_id: felt252, drone_id: u8,
        ) -> ContractAddress {
            self.drone_addr.read(encode_drone_key(mission_id, drone_id))
        }

        // Recompute the drone's strip from the mission geometry.
        fn get_strip(
            self: @ContractState, mission_id: felt252, drone_id: u8,
        ) -> StripBounds {
            let spec = self.missions.read(mission_id);
            derive_strip(spec, drone_id)
        }

        // Per-drone verdict code (0=PENDING / 1=SAFE / 2=UNSAFE).
        fn verdict(self: @ContractState, mission_id: felt252, drone_id: u8) -> u8 {
            self.verdicts.read(encode_drone_key(mission_id, drone_id))
        }

        // If UNSAFE, which predicate failed (FAIL_* code).
        fn fail_reason(self: @ContractState, mission_id: felt252, drone_id: u8) -> u8 {
            self.fail_reasons.read(encode_drone_key(mission_id, drone_id))
        }

        // True iff every drone in the mission is SAFE. Convenience over safe_count;
        // returns false for an undeployed mission instead of reverting.
        fn mission_safe(self: @ContractState, mission_id: felt252) -> bool {
            if !self.mission_exists.read(mission_id) { return false; }
            let spec = self.missions.read(mission_id);
            self.safe_count.read(mission_id) == spec.n_drones
        }

        // # of SAFE drones so far — THE value relay-l2-messages.sh polls.
        fn safe_count(self: @ContractState, mission_id: felt252) -> u8 {
            self.safe_count.read(mission_id)
        }

        // How many cells the drone reported (0 if no submission yet).
        fn get_n_cells(
            self: @ContractState, mission_id: felt252, drone_id: u8,
        ) -> u32 {
            self.n_cells_map.read(encode_drone_key(mission_id, drone_id))
        }

        fn get_cell(
            self: @ContractState, mission_id: felt252, drone_id: u8, index: u32,
        ) -> (u32, u32, u16, u64) {
            let ckey = encode_cell_key(mission_id, drone_id, index);
            (
                self.cell_x.read(ckey),
                self.cell_y.read(ckey),
                self.cell_p.read(ckey),
                self.cell_ts.read(ckey),
            )
        }

        fn get_n_track(
            self: @ContractState, mission_id: felt252, drone_id: u8,
        ) -> u32 {
            self.n_track_map.read(encode_drone_key(mission_id, drone_id))
        }

        fn get_track_point(
            self: @ContractState, mission_id: felt252, drone_id: u8, index: u32,
        ) -> (u32, u32, u64) {
            let tkey = encode_cell_key(mission_id, drone_id, index);
            (
                self.track_x_map.read(tkey),
                self.track_y_map.read(tkey),
                self.track_ts_map.read(tkey),
            )
        }

        fn get_commitment(self: @ContractState, mission_id: felt252, drone_id: u8) -> felt252 {
            self.commitment.read(encode_drone_key(mission_id, drone_id))
        }

        fn get_nonce(self: @ContractState, mission_id: felt252, drone_id: u8) -> felt252 {
            self.cells_nonce.read(encode_drone_key(mission_id, drone_id))
        }

        fn get_pubkey(self: @ContractState, mission_id: felt252, drone_id: u8) -> felt252 {
            self.drone_pubkey.read(encode_drone_key(mission_id, drone_id))
        }

        fn get_signature(
            self: @ContractState, mission_id: felt252, drone_id: u8,
        ) -> (felt252, felt252) {
            let dkey = encode_drone_key(mission_id, drone_id);
            (self.sig_r.read(dkey), self.sig_s.read(dkey))
        }
    }

    // ── Pure helpers ───────────────────────────────────────────────────────
    // Module-level (outside the impl) = PRIVATE. Internal utilities, not in the
    // ABI. Both are pure/stateless: they compute from inputs, never touch storage.

    /// Pack (mission_id, drone_id) into one felt252 so the per-drone Maps can be
    /// keyed by the pair. `mission_id * 256 + drone_id` is a bit-shift: mission_id
    /// occupies the high bits, drone_id the low 8. Since drone_id is u8 (<256) it
    /// can't collide into the mission portion → distinct pairs give distinct keys.
    fn encode_drone_key(mission_id: felt252, drone_id: u8) -> felt252 {
        let drone_felt: felt252 = drone_id.into();     // u8 → felt252 (infallible widening)
        mission_id * 256 + drone_felt
    }

    /// Extend a drone key with a cell index so each (mission, drone, cell) gets
    /// its own storage slot. drone_key = mission*256 + drone (drone in low 8
    /// bits); shift left by 2^32 and add index (a u32 < 2^32) → every
    /// (mission, drone, index) triple stays distinct in the 252-bit field.
    fn encode_cell_key(mission_id: felt252, drone_id: u8, index: u32) -> felt252 {
        let base = encode_drone_key(mission_id, drone_id);
        let index_felt: felt252 = index.into();
        base * 0x100000000 + index_felt
    }

    /// Turn the stored geometry into drone_id's actual rectangle. Pure (no storage)
    /// — that's why StripBounds isn't #[Store]; it's recomputed on demand here and
    /// in the get_strip view. Assumes 1-based drone_id (caller guards drone_id>=1;
    /// drone_id==0 would underflow at `drone_id - 1`).
    fn derive_strip(spec: MissionSpec, drone_id: u8) -> StripBounds {
        let i_u32: u32 = (drone_id - 1_u8).into();                   // 1-based id → 0-based index 
        let x_start = spec.zone_x + i_u32 * spec.strip_width;        // walk i strips right of origin
        StripBounds {
            x_start: x_start,
            x_end:   x_start + spec.strip_width,                     // one strip wide (exclusive)
            y_start: spec.zone_y,
            y_end:   spec.zone_y + spec.zone_h,                      // full zone height for every drone
        }
    }

    /// Run the four SAFE_AREA predicates against the cell arrays.
    /// Returns FAIL_NONE iff all four pass, otherwise the first failure code.
    ///
    /// Note on duplicates: this version counts cells_x.len() as the coverage
    /// numerator. Drones must not duplicate cell entries (caller-side
    /// invariant); duplicates would inflate coverage. A more defensive rev
    /// could sort-and-dedupe in-contract, but at 5×~120 cells the gas cost
    /// of an O(n log n) sort is non-trivial for what is supposed to be a
    /// cheap L2 invocation.
        fn evaluate_predicates(
        strip:        StripBounds,
        p_min:        u16,
        time_window:  u64,
        ts_start:     u64,
        coverage_min: u16,
        strip_width:  u32,
        zone_h:       u32,
        sensor_half:  u32,        // E7 half-edge of the square footprint (derived from swarm_id)
        cells_x:          @Array<u32>,
        cells_y:          @Array<u32>,
        cells_p_contact:  @Array<u16>,
        cells_ts:         @Array<u64>,
    ) -> u8 {
        let n = cells_x.len();
        let block_size = 1000000_u32;   // E7 per 0.1° coverage block (const, not stored)
        let mut i: u32 = 0;

        // Cairo 1 disallows early `return` inside `loop`. We use `break expr`
        // to emit the per-cell verdict, then short-circuit if any failed.
        let per_cell_fail: u8 = loop {
            if i >= n { break FAIL_NONE; }

            let x = *cells_x.at(i);
            let y = *cells_y.at(i);
            let p = *cells_p_contact.at(i);
            let ts = *cells_ts.at(i);

            // ① Strip bounds: the reading's SQUARE SENSOR FOOTPRINT (side
            //    2·sensor_half, centred on the reading) must lie fully inside this
            //    drone's strip — footprint ⊆ [x_start,x_end)×[y_start,y_end).
            //    Written as x ≥ x_start+half / x+half ≤ x_end to avoid u32 underflow.
            if x < strip.x_start + sensor_half || x + sensor_half > strip.x_end {
                break FAIL_STRIP;
            }
            if y < strip.y_start + sensor_half || y + sensor_half > strip.y_end {
                break FAIL_STRIP;
            }

            // ② Detection: every cell must show contact probability below threshold
            if p >= p_min {
                break FAIL_DETECTION;
            }

            // ③ Time window: ts - ts_start ≤ time_window
            //    (and ts must be ≥ ts_start, otherwise drone clock-skewed)
            if ts < ts_start {
                break FAIL_TIME;
            }
            let elapsed = ts - ts_start;
            if elapsed > time_window {
                break FAIL_TIME; // too late
            }

            i += 1_u32;
        };

        if per_cell_fail != FAIL_NONE {
            return per_cell_fail;
        }

        // ④ Coverage (in 0.1° blocks): each reading clears a square footprint of
        //    (2·sensor_half/block_size)² blocks (Alpha 1, Bravo 4); a strip is
        //    (strip_width/block_size)×(zone_h/block_size) blocks (Alpha 20, Bravo 40).
        //    Divisions are exact (open_mission asserts block-alignment).
        //    coverage permille = covered·1000/total; rearranged: covered·1000 ≥ min·total.
        //    NB duplicate/overlapping readings would inflate `covered` — same
        //    caller-side no-dup invariant as before; the swarm proof (file #2)
        //    binds the reading lattice more tightly.
        let edge_blocks:  u32 = (2_u32 * sensor_half) / block_size;   // Alpha 1, Bravo 2
        let footprint:    u32 = edge_blocks * edge_blocks;            // Alpha 1, Bravo 4
        let total_blocks: u32 = (strip_width / block_size) * (zone_h / block_size);
        let covered:      u64 = (n.into()) * (footprint.into());
        let coverage_min_u64: u64 = coverage_min.into();
        let lhs: u64 = covered * 1000_u64;
        let rhs: u64 = coverage_min_u64 * (total_blocks.into());
        if lhs < rhs {
            return FAIL_COVERAGE;
        }

        FAIL_NONE
    }

    // ── Constructor ────────────────────────────────────────────────────────
    //
    // Information known at deployment time (L1 commander/verifier addresses) is written once and never changed.
    #[constructor]
    fn constructor(
        ref self: ContractState,
        l1_commander_addr: felt252,
    ) {
        self.l1_commander_addr.write(l1_commander_addr);
    }
}
