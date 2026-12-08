// =============================================================================
// roe_protocol — Cairo 1 Starknet contract for L2 (Madara) — PoC2
// =============================================================================
// Force-protection / Rules-of-Engagement kill chain for ONE swarm of 4 nodes:
//   node 1 = DETECTOR   (tracks the contact, signs every report)
//   node 2 = LEADER     (evaluates RoE over the detector's reports, authorises)
//   node 3 = INTERCEPTOR(commits the effector, signs the engage attestation)
//   node 4 = MISSILE    (the effector the interceptor commits — it "disappears")
//
// The coalition records the RoE on L1 and bridges them in via open_mission:
//   exclusion radius, closing-speed bound, mandatory IFF. The contract checks
//   the kill chain DIRECTLY ON-CHAIN and records two public verdicts:
//       ENGAGE_AUTHORISED  — leader classified HOSTILE under RoE
//       THREAT_NEUTRALISED — hostile track terminated inside the envelope
// Everything else (true coords, kinematics, signatures) is public L2 history;
// the Madara-block STARK proves this contract ran the predicates correctly.
// =============================================================================

use core::starknet::ContractAddress;

/// RoE order — recorded on L1, bridged to L2 verbatim. Field order == the L1
/// openProcedure() payload order (see RoeRegistry.sol). NO time fields.
#[derive(Drop, Copy, Serde, starknet::Store)]
pub struct RoeSpec {
    pub mission_id:    felt252, // == L1 procedureId (bridged verbatim; see RoeRegistry.openProcedure)
    pub swarm_id:      felt252,
    pub asset_x:       u32,   // E7 — protected asset (coalition 3) position
    pub asset_y:       u32,
    pub excl_radius:   u32,   // E7 — exclusion / engagement envelope ("threat sphere")
    pub det_radius:    u32,   // E7 — detector sensing range (outer sphere)
    pub closing_min:   u32,   // closing-speed threshold (e.g. knots·100) — > 30 kn
    pub iff_required:  u8,    // 1 = IFF mandatory → a no-IFF contact violates
    pub n_nodes:       u8,    // 4
    pub min_tracks:    u8,    // detector reports required before classification (= 2)
    pub intercept_tol: u32,   // E7 — |last_contact − intercept_point| for a sound BDA
}                             // NO time_window / ts_start — a procedure has no time limit.

// Node ids (1-based, like drone_id).
pub const NODE_DETECTOR:    u8 = 1;
pub const NODE_LEADER:      u8 = 2;
pub const NODE_INTERCEPTOR: u8 = 3;
pub const NODE_MISSILE:     u8 = 4;

#[starknet::interface]
pub trait IRoeProtocol<TContractState> {
    /// DETECTOR → one signed track report. seq must equal the current track count.
    fn submit_track(
        ref self: TContractState, mission_id: felt252, seq: u32,
        contact_x: u32, contact_y: u32, closing: u32, iff: u8, ts: u64,
        pubkey: felt252, nonce: felt252, sig_r: felt252, sig_s: felt252,   // + nonce
    );
    fn classify(ref self: TContractState, mission_id: felt252,
                pubkey: felt252, nonce: felt252, sig_r: felt252, sig_s: felt252);   // + nonce
    fn engage(ref self: TContractState, mission_id: felt252,
              intercept_x: u32, intercept_y: u32, ts: u64,
              pubkey: felt252, nonce: felt252, sig_r: felt252, sig_s: felt252);     // + nonce
    fn assess_bda(ref self: TContractState, mission_id: felt252,
                  last_x: u32, last_y: u32, ts: u64,
                  nonce: felt252, sig_r: felt252, sig_s: felt252);   // detector signs the BDA now

    // views
    fn get_mission(self: @TContractState, mission_id: felt252) -> RoeSpec;
    fn get_node_addr(self: @TContractState, mission_id: felt252, node_id: u8) -> ContractAddress;
    fn n_tracks(self: @TContractState, mission_id: felt252) -> u32;
    fn hostile_count(self: @TContractState, mission_id: felt252) -> u32;
    fn engage_authorised(self: @TContractState, mission_id: felt252) -> bool;
    fn threat_neutralised(self: @TContractState, mission_id: felt252) -> bool;
    fn get_pubkey(self: @TContractState, mission_id: felt252, node_id: u8) -> felt252;
    fn get_track(self: @TContractState, mission_id: felt252, seq: u32) -> (u32, u32, u32, u8, u64);
    fn get_intercept(self: @TContractState, mission_id: felt252) -> (u32, u32);
    fn get_bda(self: @TContractState, mission_id: felt252) -> (u32, u32);

    // + sig getters (nonce, r, s)
    fn get_track_sig(self: @TContractState, mission_id: felt252, seq: u32) -> (felt252, felt252, felt252);
    fn get_classify_sig(self: @TContractState, mission_id: felt252) -> (felt252, felt252, felt252);
    fn get_engage_sig(self: @TContractState, mission_id: felt252) -> (felt252, felt252, felt252);
    fn get_bda_sig(self: @TContractState, mission_id: felt252) -> (felt252, felt252, felt252);
}

#[starknet::contract]
mod ROEProtocol {
    use core::starknet::{ContractAddress, get_caller_address};
    use core::starknet::storage::{
        Map, StoragePointerReadAccess, StoragePointerWriteAccess,
        StorageMapReadAccess, StorageMapWriteAccess,
    };
    use super::{RoeSpec, NODE_DETECTOR, NODE_LEADER, NODE_INTERCEPTOR, NODE_MISSILE};

    #[storage]
    struct Storage {
        missions:        Map<felt252, RoeSpec>,
        mission_exists:  Map<felt252, bool>,
        node_addr:       Map<felt252, ContractAddress>, // encode_node_key(mid,node) → account
        node_pubkey:     Map<felt252, felt252>,         // encode_node_key(mid,node) → STARK pubkey

        n_tracks:        Map<felt252, u32>,             // mid → # detector reports
        hostile_tracks:  Map<felt252, u32>,             // mid → # hostile-qualifying reports
        track_x:         Map<felt252, u32>,             // encode_track_key(mid,seq) → field …
        track_y:         Map<felt252, u32>,
        track_closing:   Map<felt252, u32>,
        track_iff:       Map<felt252, u8>,
        track_ts:        Map<felt252, u64>,

        engaged:         Map<felt252, bool>,
        intercept_x:     Map<felt252, u32>,
        intercept_y:     Map<felt252, u32>,
        effector_addr:   Map<felt252, ContractAddress>, // the missile account the interceptor committed
        bda_x:           Map<felt252, u32>,
        bda_y:           Map<felt252, u32>,

        track_nonce:    Map<felt252, felt252>,   // encode_track_key(mid,seq) → nonce/r/s
        track_sig_r:    Map<felt252, felt252>,
        track_sig_s:    Map<felt252, felt252>,
        classify_nonce: Map<felt252, felt252>,   // mid → nonce/r/s
        classify_sig_r: Map<felt252, felt252>,
        classify_sig_s: Map<felt252, felt252>,
        engage_nonce:   Map<felt252, felt252>,
        engage_sig_r:   Map<felt252, felt252>,
        engage_sig_s:   Map<felt252, felt252>,
        bda_nonce:      Map<felt252, felt252>,
        bda_sig_r:      Map<felt252, felt252>,
        bda_sig_s:      Map<felt252, felt252>,

        eng_authorised:  Map<felt252, bool>,
        neutralised:     Map<felt252, bool>,
        l1_emitted:      Map<felt252, bool>,

        l1_commander_addr: felt252,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        MissionDeployed:   MissionDeployed,
        TrackSubmitted:    TrackSubmitted,
        EngageAuthorised:  EngageAuthorised,
        Engaged:           Engaged,
        ThreatNeutralised: ThreatNeutralised,   // the L2→L1 settlement signal
    }
    #[derive(Drop, starknet::Event)] struct MissionDeployed { #[key] mission_id: felt252, n_nodes: u8 }
    #[derive(Drop, starknet::Event)] struct TrackSubmitted  { #[key] mission_id: felt252, seq: u32, hostile: bool }
    #[derive(Drop, starknet::Event)] struct EngageAuthorised{ #[key] mission_id: felt252, hostile_tracks: u32 }
    #[derive(Drop, starknet::Event)] struct Engaged         { #[key] mission_id: felt252, intercept_x: u32, intercept_y: u32 }
    #[derive(Drop, starknet::Event)] struct ThreatNeutralised { #[key] mission_id: felt252 }

    // ── mission deployment (production path: L1 commander only) ──────────────
    #[l1_handler]
    fn open_mission(
        ref self: ContractState, from_address: felt252,
        spec: RoeSpec, node_addresses: Array<ContractAddress>,
    ) {
        assert(from_address == self.l1_commander_addr.read(), 'unauthorised L1 sender');
        assert(!self.mission_exists.read(spec.mission_id), 'mission already deployed');
        assert(spec.n_nodes > 0_u8, 'n_nodes must be > 0');
        assert(spec.excl_radius > 0_u32, 'excl_radius = 0');
        assert(spec.min_tracks >= 1_u8, 'min_tracks < 1');
        let n: u32 = spec.n_nodes.into();
        assert(node_addresses.len() == n, 'node addr count mismatch');

        self.missions.write(spec.mission_id, spec);
        self.mission_exists.write(spec.mission_id, true);

        let mut i: u32 = 0;
        loop {
            if i >= n { break; }
            let node_id: u8 = (i + 1_u32).try_into().unwrap();
            self.node_addr.write(encode_node_key(spec.mission_id, node_id), *node_addresses.at(i));
            i += 1_u32;
        };
        self.emit(MissionDeployed { mission_id: spec.mission_id, n_nodes: spec.n_nodes });
    }

    #[abi(embed_v0)]
    impl ROEProtocolImpl of super::IRoeProtocol<ContractState> {
        fn submit_track(
            ref self: ContractState, mission_id: felt252, seq: u32,
            contact_x: u32, contact_y: u32, closing: u32, iff: u8, ts: u64,
            pubkey: felt252, nonce: felt252, sig_r: felt252, sig_s: felt252,
        ) {
            assert(self.mission_exists.read(mission_id), 'mission not deployed');
            let spec = self.missions.read(mission_id);

            // caller must BE the registered detector (unforgeable per-node identity)
            let dkey = encode_node_key(mission_id, NODE_DETECTOR);
            assert(get_caller_address() == self.node_addr.read(dkey), 'not the detector');

            // monotone sequence: seq == current count
            let count = self.n_tracks.read(mission_id);
            assert(seq == count, 'bad track seq');

            // store the signed report (public audit trail; signature re-checked in-proof)
            let tkey = encode_track_key(mission_id, seq);
            self.track_x.write(tkey, contact_x);
            self.track_y.write(tkey, contact_y);
            self.track_closing.write(tkey, closing);
            self.track_iff.write(tkey, iff);
            self.track_ts.write(tkey, ts);
            self.n_tracks.write(mission_id, count + 1_u32);
            self.node_pubkey.write(dkey, pubkey);
            self.track_nonce.write(tkey, nonce);
            self.track_sig_r.write(tkey, sig_r);
            self.track_sig_s.write(tkey, sig_s);

            // RoE evaluation on this report
            let inside = inside_circle(contact_x, contact_y, spec.asset_x, spec.asset_y, spec.excl_radius);
            let fast   = closing >= spec.closing_min;
            let no_iff = spec.iff_required == 1_u8 && iff == 0_u8;
            let hostile = inside && fast && no_iff;
            if hostile {
                self.hostile_tracks.write(mission_id, self.hostile_tracks.read(mission_id) + 1_u32);
            }
            self.emit(TrackSubmitted { mission_id, seq, hostile });
        }

        fn classify(ref self: ContractState, mission_id: felt252,
                    pubkey: felt252, nonce: felt252, sig_r: felt252, sig_s: felt252) {
            assert(self.mission_exists.read(mission_id), 'mission not deployed');
            let spec = self.missions.read(mission_id);
            let lkey = encode_node_key(mission_id, NODE_LEADER);
            assert(get_caller_address() == self.node_addr.read(lkey), 'not the leader');
            assert(!self.eng_authorised.read(mission_id), 'already classified');

            // the two detector messages, the last hostile: enough reports AND ≥1 hostile
            let total: u32 = spec.min_tracks.into();
            assert(self.n_tracks.read(mission_id) >= total, 'too few tracks');
            assert(self.hostile_tracks.read(mission_id) >= 1_u32, 'no hostile track');

            self.eng_authorised.write(mission_id, true);
            self.node_pubkey.write(lkey, pubkey);
            self.classify_nonce.write(mission_id, nonce);
            self.classify_sig_r.write(mission_id, sig_r);
            self.classify_sig_s.write(mission_id, sig_s);
            self.emit(EngageAuthorised { mission_id, hostile_tracks: self.hostile_tracks.read(mission_id) });
        }

        fn engage(ref self: ContractState, mission_id: felt252,
                  intercept_x: u32, intercept_y: u32, ts: u64,
                  pubkey: felt252, nonce: felt252, sig_r: felt252, sig_s: felt252) {
            assert(self.eng_authorised.read(mission_id), 'not authorised');
            let ikey = encode_node_key(mission_id, NODE_INTERCEPTOR);
            assert(get_caller_address() == self.node_addr.read(ikey), 'not the interceptor');
            assert(!self.engaged.read(mission_id), 'already engaged');

            self.intercept_x.write(mission_id, intercept_x);
            self.intercept_y.write(mission_id, intercept_y);
            // the committed effector = the registered missile node (it "disappears")
            self.effector_addr.write(mission_id, self.node_addr.read(encode_node_key(mission_id, NODE_MISSILE)));
            self.engaged.write(mission_id, true);
            self.node_pubkey.write(ikey, pubkey);
            self.engage_nonce.write(mission_id, nonce);
            self.engage_sig_r.write(mission_id, sig_r);
            self.engage_sig_s.write(mission_id, sig_s);
            self.emit(Engaged { mission_id, intercept_x, intercept_y });
        }

        fn assess_bda(ref self: ContractState, mission_id: felt252,
                      last_x: u32, last_y: u32, ts: u64,
                      nonce: felt252, sig_r: felt252, sig_s: felt252) {
            assert(self.engaged.read(mission_id), 'not engaged');
            let spec = self.missions.read(mission_id);
            let dkey = encode_node_key(mission_id, NODE_DETECTOR);
            assert(get_caller_address() == self.node_addr.read(dkey), 'not the detector');
            assert(!self.neutralised.read(mission_id), 'already neutralised');

            // sound kill: dies inside the envelope AND within intercept_tol of the intercept point
            let in_excl = inside_circle(last_x, last_y, spec.asset_x, spec.asset_y, spec.excl_radius);
            let near = inside_circle(last_x, last_y,
                self.intercept_x.read(mission_id), self.intercept_y.read(mission_id), spec.intercept_tol);
            assert(in_excl && near, 'kill not in envelope');

            self.bda_x.write(mission_id, last_x);
            self.bda_y.write(mission_id, last_y);
            self.bda_nonce.write(mission_id, nonce);
            self.bda_sig_r.write(mission_id, sig_r);
            self.bda_sig_s.write(mission_id, sig_s);

            self.neutralised.write(mission_id, true);
            if self.eng_authorised.read(mission_id) && !self.l1_emitted.read(mission_id) {
                self.l1_emitted.write(mission_id, true);   // once-only L2→L1 settlement latch
                self.emit(ThreatNeutralised { mission_id });
            }
        }

        fn get_mission(self: @ContractState, mission_id: felt252) -> RoeSpec {
            assert(self.mission_exists.read(mission_id), 'mission not deployed');
            self.missions.read(mission_id)
        }
        fn get_node_addr(self: @ContractState, mission_id: felt252, node_id: u8) -> ContractAddress {
            self.node_addr.read(encode_node_key(mission_id, node_id))
        }
        fn n_tracks(self: @ContractState, mission_id: felt252) -> u32 { self.n_tracks.read(mission_id) }
        fn hostile_count(self: @ContractState, mission_id: felt252) -> u32 { self.hostile_tracks.read(mission_id) }
        fn engage_authorised(self: @ContractState, mission_id: felt252) -> bool { self.eng_authorised.read(mission_id) }
        fn threat_neutralised(self: @ContractState, mission_id: felt252) -> bool { self.neutralised.read(mission_id) }
        fn get_pubkey(self: @ContractState, mission_id: felt252, node_id: u8) -> felt252 {
            self.node_pubkey.read(encode_node_key(mission_id, node_id))
        }
        fn get_track(self: @ContractState, mission_id: felt252, seq: u32) -> (u32, u32, u32, u8, u64) {
            let tkey = encode_track_key(mission_id, seq);
            (self.track_x.read(tkey), self.track_y.read(tkey), self.track_closing.read(tkey),
             self.track_iff.read(tkey), self.track_ts.read(tkey))
        }
        fn get_intercept(self: @ContractState, mission_id: felt252) -> (u32, u32) {
            (self.intercept_x.read(mission_id), self.intercept_y.read(mission_id))
        }
        fn get_bda(self: @ContractState, mission_id: felt252) -> (u32, u32) {
            (self.bda_x.read(mission_id), self.bda_y.read(mission_id))
        }

        // ── signature getters (nonce, r, s) ─────────────────────────────────────────
        fn get_track_sig(self: @ContractState, mission_id: felt252, seq: u32) -> (felt252, felt252, felt252) {
            let k = encode_track_key(mission_id, seq);
            (self.track_nonce.read(k), self.track_sig_r.read(k), self.track_sig_s.read(k))
        }
        fn get_classify_sig(self: @ContractState, mission_id: felt252) -> (felt252, felt252, felt252) {
            (self.classify_nonce.read(mission_id), self.classify_sig_r.read(mission_id), self.classify_sig_s.read(mission_id))
        }
        fn get_engage_sig(self: @ContractState, mission_id: felt252) -> (felt252, felt252, felt252) {
            (self.engage_nonce.read(mission_id), self.engage_sig_r.read(mission_id), self.engage_sig_s.read(mission_id))
        }
        fn get_bda_sig(self: @ContractState, mission_id: felt252) -> (felt252, felt252, felt252) {
            (self.bda_nonce.read(mission_id), self.bda_sig_r.read(mission_id), self.bda_sig_s.read(mission_id))
        }
    }

    // ── pure helpers ─────────────────────────────────────────────────────────
    fn encode_node_key(mission_id: felt252, node_id: u8) -> felt252 {
        let f: felt252 = node_id.into();
        mission_id * 256 + f
    }
    fn encode_track_key(mission_id: felt252, seq: u32) -> felt252 {
        let f: felt252 = seq.into();
        mission_id * 0x100000000 + f
    }
    fn abs_diff(a: u32, b: u32) -> u32 { if a >= b { a - b } else { b - a } }
    /// (px,py) within radius r of (cx,cy): squared compare in u128 (no underflow/overflow for E7).
    fn inside_circle(px: u32, py: u32, cx: u32, cy: u32, r: u32) -> bool {
        let dx: u128 = abs_diff(px, cx).into();
        let dy: u128 = abs_diff(py, cy).into();
        let rr: u128 = r.into();
        dx * dx + dy * dy <= rr * rr
    }

    #[constructor]
    fn constructor(ref self: ContractState, l1_commander_addr: felt252) {
        self.l1_commander_addr.write(l1_commander_addr);
    }
}