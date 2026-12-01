// =============================================================================
// roe_verify.cairo — force-protection / RoE kill-chain proof (PoC2, 1 swarm)
// =============================================================================
// Re-derives the kill chain from the swarm's L2-signed records and proves the
// Rules-of-Engagement predicate held: a contact was tracked HOSTILE under RoE,
// the engagement was authorised, and the threat was neutralised inside the
// envelope. The swarm leader runs this; the coalition-3 relay submits the proof.
//
// Three in-circuit ECDSA identities (detector, leader, interceptor); the missile
// is the interceptor's effector (no key). Like safe_area_verify, a verified fact
// ⟹ lawful: both verdicts are asserted == 1, so a valid proof is unforgeable.
//
// Public outputs (exact order, serialize_word) — 15 felts:
//   [mission_id, swarm_id, asset_x, asset_y, excl_radius, closing_min, iff_required,
//    engage_authorised, threat_neutralised,
//    detector_pk, leader_pk, interceptor_pk,
//    chain_hash, ts_start, time_window]
//
// Layout:   starknet (Cairo VM layout 6)   ·   Builtins: output pedersen range_check ecdsa
// =============================================================================

%builtins output pedersen range_check ecdsa

from starkware.cairo.common.cairo_builtins import HashBuiltin, SignatureBuiltin
from starkware.cairo.common.hash import hash2
from starkware.cairo.common.signature import verify_ecdsa_signature
from starkware.cairo.common.serialize import serialize_word
from starkware.cairo.common.alloc import alloc
from starkware.cairo.common.math_cmp import is_le

const SWARM_ID = 1;

// Read one track-field array from program_input['tracks'][key][idx].
func read_track(dst: felt*, n: felt, idx: felt, key_id: felt) {
    if (idx == n) {
        return ();
    }
    %{
        keymap = {0: 'cx', 1: 'cy', 2: 'closing', 3: 'iff', 4: 'ts'}
        memory[ids.dst + ids.idx] = program_input['tracks'][keymap[ids.key_id]][ids.idx]
    %}
    return read_track(dst, n, idx + 1, key_id);
}

// Per-track RoE evaluation + freshness + Pedersen chain over the tracks.
// Returns (hostile_count, tracks_hash). Note: (c - asset)^2 in the field equals
// the true integer square (since (p-k)^2 ≡ k^2 and k^2 < p), so no sign handling.
func process_tracks{pedersen_ptr: HashBuiltin*, range_check_ptr}(
    cx: felt*, cy: felt*, cl: felt*, iff: felt*, ts: felt*,
    n: felt, idx: felt,
    asset_x: felt, asset_y: felt, excl2: felt, closing_min: felt,
    iff_required: felt, ts_start: felt, ts_end: felt,
    hostile_acc: felt, hash_acc: felt,
) -> (hostile: felt, tracks_hash: felt) {
    if (idx == n) {
        return (hostile=hostile_acc, tracks_hash=hash_acc);
    }

    // freshness: ts_start <= ts <= ts_end (abort if any track out of window)
    let fresh_lo = is_le(ts_start, ts[idx]);
    let fresh_hi = is_le(ts[idx], ts_end);
    assert fresh_lo * fresh_hi = 1;

    // inside exclusion: (contact - asset)^2 <= excl^2
    let dx = cx[idx] - asset_x;
    let dy = cy[idx] - asset_y;
    let d2 = dx * dx + dy * dy;
    let inside = is_le(d2, excl2);

    // closing >= closing_min
    let fast = is_le(closing_min, cl[idx]);

    // no-IFF violation = iff_required AND (iff == 0)
    assert iff[idx] * (iff[idx] - 1) = 0;             // iff is boolean
    let iff_absent = 1 - iff[idx];
    let violation = iff_required * iff_absent;

    let hostile = inside * fast * violation;          // 0/1

    // Pedersen-chain (cx, cy, closing, iff, ts)
    let (h1) = hash2{hash_ptr=pedersen_ptr}(hash_acc, cx[idx]);
    let (h2) = hash2{hash_ptr=pedersen_ptr}(h1, cy[idx]);
    let (h3) = hash2{hash_ptr=pedersen_ptr}(h2, cl[idx]);
    let (h4) = hash2{hash_ptr=pedersen_ptr}(h3, iff[idx]);
    let (h5) = hash2{hash_ptr=pedersen_ptr}(h4, ts[idx]);

    return process_tracks(
        cx, cy, cl, iff, ts, n, idx + 1,
        asset_x, asset_y, excl2, closing_min, iff_required, ts_start, ts_end,
        hostile_acc + hostile, h5,
    );
}

func main{output_ptr: felt*, pedersen_ptr: HashBuiltin*, range_check_ptr, ecdsa_ptr: SignatureBuiltin*}() {
    alloc_locals;

    // ── RoE public params (echoed as outputs) + witnesses ──
    local mission_id;
    local asset_x;
    local asset_y;
    local excl_radius;
    local closing_min;
    local iff_required;
    local min_tracks;
    local intercept_tol;
    local time_window;
    local ts_start;
    local n_tracks;
    %{
        ids.mission_id    = program_input['mission_id']
        ids.asset_x       = program_input['asset_x']
        ids.asset_y       = program_input['asset_y']
        ids.excl_radius   = program_input['excl_radius']
        ids.closing_min   = program_input['closing_min']
        ids.iff_required  = program_input['iff_required']
        ids.min_tracks    = program_input['min_tracks']
        ids.intercept_tol = program_input['intercept_tol']
        ids.time_window   = program_input['time_window']
        ids.ts_start      = program_input['ts_start']
        ids.n_tracks      = program_input['n_tracks']
    %}
    assert iff_required * (iff_required - 1) = 0;     // boolean

    // ── read the track arrays ──
    let (cx: felt*)  = alloc();
    let (cy: felt*)  = alloc();
    let (cl: felt*)  = alloc();
    let (iff: felt*) = alloc();
    let (ts: felt*)  = alloc();
    read_track(cx,  n_tracks, 0, 0);
    read_track(cy,  n_tracks, 0, 1);
    read_track(cl,  n_tracks, 0, 2);
    read_track(iff, n_tracks, 0, 3);
    read_track(ts,  n_tracks, 0, 4);

    let excl2 = excl_radius * excl_radius;
    let ts_end = ts_start + time_window;

    let (hostile_count, tracks_hash) = process_tracks(
        cx, cy, cl, iff, ts, n_tracks, 0,
        asset_x, asset_y, excl2, closing_min, iff_required, ts_start, ts_end,
        0, 0,
    );

    // ── node commitments + in-circuit ECDSA identity binding ──
    local bda_x;
    local bda_y;
    local bda_ts;
    local det_nonce;
    local det_pubkey;
    local det_sig_r;
    local det_sig_s;
    local leader_nonce;
    local leader_pubkey;
    local leader_sig_r;
    local leader_sig_s;
    local intercept_x;
    local intercept_y;
    local int_nonce;
    local int_pubkey;
    local int_sig_r;
    local int_sig_s;
    %{
        ids.bda_x = program_input['bda_x']; ids.bda_y = program_input['bda_y']; ids.bda_ts = program_input['bda_ts']
        ids.det_nonce = program_input['det_nonce']; ids.det_pubkey = program_input['det_pubkey']
        ids.det_sig_r = program_input['det_sig_r']; ids.det_sig_s = program_input['det_sig_s']
        ids.leader_nonce = program_input['leader_nonce']; ids.leader_pubkey = program_input['leader_pubkey']
        ids.leader_sig_r = program_input['leader_sig_r']; ids.leader_sig_s = program_input['leader_sig_s']
        ids.intercept_x = program_input['intercept_x']; ids.intercept_y = program_input['intercept_y']
        ids.int_nonce = program_input['int_nonce']; ids.int_pubkey = program_input['int_pubkey']
        ids.int_sig_r = program_input['int_sig_r']; ids.int_sig_s = program_input['int_sig_s']
    %}

    // BDA freshness
    let bda_lo = is_le(ts_start, bda_ts);
    let bda_hi = is_le(bda_ts, ts_end);
    assert bda_lo * bda_hi = 1;

    // detector: H_det = Pedersen(tracks_hash, bda_x, bda_y, det_nonce)
    let (hd1) = hash2{hash_ptr=pedersen_ptr}(tracks_hash, bda_x);
    let (hd2) = hash2{hash_ptr=pedersen_ptr}(hd1, bda_y);
    let (H_det) = hash2{hash_ptr=pedersen_ptr}(hd2, det_nonce);
    verify_ecdsa_signature{ecdsa_ptr=ecdsa_ptr}(
        message=H_det, public_key=det_pubkey, signature_r=det_sig_r, signature_s=det_sig_s);

    // leader: H_led = Pedersen(H_det, leader_nonce) — attests it classified on these tracks
    let (H_led) = hash2{hash_ptr=pedersen_ptr}(H_det, leader_nonce);
    verify_ecdsa_signature{ecdsa_ptr=ecdsa_ptr}(
        message=H_led, public_key=leader_pubkey, signature_r=leader_sig_r, signature_s=leader_sig_s);

    // interceptor: H_int = Pedersen(H_det, intercept_x, intercept_y, int_nonce)
    let (hi1) = hash2{hash_ptr=pedersen_ptr}(H_det, intercept_x);
    let (hi2) = hash2{hash_ptr=pedersen_ptr}(hi1, intercept_y);
    let (H_int) = hash2{hash_ptr=pedersen_ptr}(hi2, int_nonce);
    verify_ecdsa_signature{ecdsa_ptr=ecdsa_ptr}(
        message=H_int, public_key=int_pubkey, signature_r=int_sig_r, signature_s=int_sig_s);

    // chain_hash = Pedersen(H_det, H_led, H_int)
    let (ch1) = hash2{hash_ptr=pedersen_ptr}(H_det, H_led);
    let (chain_hash) = hash2{hash_ptr=pedersen_ptr}(ch1, H_int);

    // ── RoE verdicts ──
    // engage_authorised: n_tracks >= min_tracks AND at least one hostile track
    let enough = is_le(min_tracks, n_tracks);
    let has_hostile = is_le(1, hostile_count);
    let engage_authorised = enough * has_hostile;
    assert engage_authorised = 1;

    // threat_neutralised: BDA inside exclusion AND within intercept_tol of intercept point
    let bx = bda_x - asset_x; 
    let by = bda_y - asset_y;
    let bda_d2 = bx * bx + by * by;
    let in_excl = is_le(bda_d2, excl2);
    let nx = bda_x - intercept_x;
    let ny = bda_y - intercept_y;
    let near_d2 = nx * nx + ny * ny;
    let tol2 = intercept_tol * intercept_tol;
    let near = is_le(near_d2, tol2);
    let threat_neutralised = in_excl * near;
    assert threat_neutralised = 1;

    // ── public outputs (exact order RoeVerifier's 6b recompute expects) ──
    serialize_word(mission_id);
    serialize_word(SWARM_ID);
    serialize_word(asset_x);
    serialize_word(asset_y);
    serialize_word(excl_radius);
    serialize_word(closing_min);
    serialize_word(iff_required);
    serialize_word(engage_authorised);
    serialize_word(threat_neutralised);
    serialize_word(det_pubkey);
    serialize_word(leader_pubkey);
    serialize_word(int_pubkey);
    serialize_word(chain_hash);
    serialize_word(ts_start);
    serialize_word(time_window);

    return ();
}