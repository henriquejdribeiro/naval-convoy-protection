// =============================================================================
// roe_verify.cairo — force-protection / RoE kill-chain proof (PoC2, 1 swarm)
// =============================================================================
// Re-derives the kill chain from the swarm's L2-signed records and proves the
// Rules-of-Engagement predicate held: a contact was tracked HOSTILE under RoE,
// the engagement was authorised, and the threat was neutralised inside the
// envelope. The swarm leader runs this; the coalition-3 relay submits the proof.
//
// A PROCEDURE has no time limit — there is no freshness window. Timestamps are
// still part of each signed track record (folded into the Pedersen chain) but
// are not gated.
//
// Three in-circuit ECDSA identities (detector, leader, interceptor); the missile
// is the interceptor's effector (no key). A verified fact ⟹ lawful: both
// verdicts are asserted == 1, so a valid proof is unforgeable.
//
// Public outputs (exact order, serialize_word) — 13 felts:
//   [procedure_id, swarm_id, asset_x, asset_y, excl_radius, closing_min, iff_required,
//    engage_authorised, threat_neutralised,
//    detector_pk, leader_pk, interceptor_pk,
//    swarm_hash]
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
        keymap = {0: 'cx', 1: 'cy', 2: 'closing', 3: 'iff', 4: 'ts',
                  5: 't_nonce', 6: 't_sig_r', 7: 't_sig_s'}
        memory[ids.dst + ids.idx] = program_input['tracks'][keymap[ids.key_id]][ids.idx]
    %}
    return read_track(dst, n, idx + 1, key_id);
}

// Per-track RoE evaluation + Pedersen chain over the tracks. No freshness gate.
// Returns (hostile_count, tracks_hash). Note: (c - asset)^2 in the field equals
// the true integer square (since (p-k)^2 ≡ k^2 and k^2 < p), so no sign handling.
func process_tracks{pedersen_ptr: HashBuiltin*, range_check_ptr, ecdsa_ptr: SignatureBuiltin*}(
    cx: felt*, cy: felt*, cl: felt*, iff: felt*, ts: felt*,
    tn: felt*, tr: felt*, tsg: felt*,
    n: felt, idx: felt,
    asset_x: felt, asset_y: felt, excl2: felt, closing_min: felt, iff_required: felt,
    det_pubkey: felt,
    hostile_acc: felt, sh_acc: felt,
) -> (hostile: felt, sh: felt) {
    if (idx == n) {
        return (hostile=hostile_acc, sh=sh_acc);
    }
    let dx = cx[idx] - asset_x;
    let dy = cy[idx] - asset_y;
    let d2 = dx * dx + dy * dy;
    let area = is_le(d2, excl2);
    let velocity = is_le(closing_min, cl[idx]);
    assert iff[idx] * (iff[idx] - 1) = 0;
    let iff_absent = 1 - iff[idx];
    let identification = iff_required * iff_absent;
    let hostile = area * velocity * identification;

    // per-track signed message = chain(cx,cy,closing,iff,ts, nonce) — verify with detector key
    let (a1) = hash2{hash_ptr=pedersen_ptr}(0, cx[idx]);
    let (a2) = hash2{hash_ptr=pedersen_ptr}(a1, cy[idx]);
    let (a3) = hash2{hash_ptr=pedersen_ptr}(a2, cl[idx]);
    let (a4) = hash2{hash_ptr=pedersen_ptr}(a3, iff[idx]);
    let (a5) = hash2{hash_ptr=pedersen_ptr}(a4, ts[idx]);
    let (m)  = hash2{hash_ptr=pedersen_ptr}(a5, tn[idx]);
    verify_ecdsa_signature{ecdsa_ptr=ecdsa_ptr}(
        message=m, public_key=det_pubkey, signature_r=tr[idx], signature_s=tsg[idx]);
    let (sh) = hash2{hash_ptr=pedersen_ptr}(sh_acc, m);

    return process_tracks(
        cx, cy, cl, iff, ts, tn, tr, tsg, n, idx + 1,
        asset_x, asset_y, excl2, closing_min, iff_required, det_pubkey,
        hostile_acc + hostile, sh,
    );
}

func main{output_ptr: felt*, pedersen_ptr: HashBuiltin*, range_check_ptr, ecdsa_ptr: SignatureBuiltin*}() {
    alloc_locals;

    // ── RoE public params (echoed as outputs) + witnesses ──
    local procedure_id;
    local asset_x;
    local asset_y;
    local excl_radius;
    local closing_min;
    local iff_required;
    local min_tracks;
    local intercept_tol;
    local n_tracks;
    %{
        ids.procedure_id  = program_input['procedure_id']
        ids.asset_x       = program_input['asset_x']
        ids.asset_y       = program_input['asset_y']
        ids.excl_radius   = program_input['excl_radius']
        ids.closing_min   = program_input['closing_min']
        ids.iff_required  = program_input['iff_required']
        ids.min_tracks    = program_input['min_tracks']
        ids.intercept_tol = program_input['intercept_tol']
        ids.n_tracks      = program_input['n_tracks']
    %}
    assert iff_required * (iff_required - 1) = 0;     // boolean

    // ── read the track arrays (fields + per-track detector sig) ──
    let (cx: felt*)  = alloc();
    let (cy: felt*)  = alloc();
    let (cl: felt*)  = alloc();
    let (iff: felt*) = alloc();
    let (ts: felt*)  = alloc();
    let (tn: felt*)  = alloc();
    let (tr: felt*)  = alloc();
    let (tsg: felt*) = alloc();
    read_track(cx,  n_tracks, 0, 0);
    read_track(cy,  n_tracks, 0, 1);
    read_track(cl,  n_tracks, 0, 2);
    read_track(iff, n_tracks, 0, 3);
    read_track(ts,  n_tracks, 0, 4);
    read_track(tn,  n_tracks, 0, 5);
    read_track(tr,  n_tracks, 0, 6);
    read_track(tsg, n_tracks, 0, 7);

    let excl2 = excl_radius * excl_radius;

    // ── node identities + their L2-stored signatures ──
    local bda_x;
    local bda_y;
    local intercept_x;
    local intercept_y;
    local det_pubkey;
    local leader_pubkey;
    local int_pubkey;
    local leader_nonce;
    local leader_sig_r;
    local leader_sig_s;
    local int_nonce;
    local int_sig_r;
    local int_sig_s;
    local bda_nonce;
    local bda_sig_r;
    local bda_sig_s;
    %{
        ids.bda_x = program_input['bda_x']; ids.bda_y = program_input['bda_y']
        ids.intercept_x = program_input['intercept_x']; ids.intercept_y = program_input['intercept_y']
        ids.det_pubkey = program_input['det_pubkey']
        ids.leader_pubkey = program_input['leader_pubkey']
        ids.int_pubkey = program_input['int_pubkey']
        ids.leader_nonce = program_input['leader_nonce']
        ids.leader_sig_r = program_input['leader_sig_r']; ids.leader_sig_s = program_input['leader_sig_s']
        ids.int_nonce = program_input['int_nonce']
        ids.int_sig_r = program_input['int_sig_r']; ids.int_sig_s = program_input['int_sig_s']
        ids.bda_nonce = program_input['bda_nonce']
        ids.bda_sig_r = program_input['bda_sig_r']; ids.bda_sig_s = program_input['bda_sig_s']
    %}

    // per-track detector sigs verified here; sh_tracks folds the track messages
    let (hostile_count, sh_tracks) = process_tracks(
        cx, cy, cl, iff, ts, tn, tr, tsg, n_tracks, 0,
        asset_x, asset_y, excl2, closing_min, iff_required, det_pubkey,
        0, 0,
    );

    // leader: m_leader = chain(procedure_id, leader_nonce)
    let (lm1) = hash2{hash_ptr=pedersen_ptr}(0, procedure_id);
    let (m_leader) = hash2{hash_ptr=pedersen_ptr}(lm1, leader_nonce);
    verify_ecdsa_signature{ecdsa_ptr=ecdsa_ptr}(
        message=m_leader, public_key=leader_pubkey, signature_r=leader_sig_r, signature_s=leader_sig_s);

    // interceptor: m_int = chain(intercept_x, intercept_y, int_nonce)
    let (im1) = hash2{hash_ptr=pedersen_ptr}(0, intercept_x);
    let (im2) = hash2{hash_ptr=pedersen_ptr}(im1, intercept_y);
    let (m_int) = hash2{hash_ptr=pedersen_ptr}(im2, int_nonce);
    verify_ecdsa_signature{ecdsa_ptr=ecdsa_ptr}(
        message=m_int, public_key=int_pubkey, signature_r=int_sig_r, signature_s=int_sig_s);

    // detector BDA: m_bda = chain(bda_x, bda_y, bda_nonce) — detector key
    let (bm1) = hash2{hash_ptr=pedersen_ptr}(0, bda_x);
    let (bm2) = hash2{hash_ptr=pedersen_ptr}(bm1, bda_y);
    let (m_bda) = hash2{hash_ptr=pedersen_ptr}(bm2, bda_nonce);
    verify_ecdsa_signature{ecdsa_ptr=ecdsa_ptr}(
        message=m_bda, public_key=det_pubkey, signature_r=bda_sig_r, signature_s=bda_sig_s);

    // swarm_hash = fold(track messages) then leader, interceptor, bda
    let (s1) = hash2{hash_ptr=pedersen_ptr}(sh_tracks, m_leader);
    let (s2) = hash2{hash_ptr=pedersen_ptr}(s1, m_int);
    let (swarm_hash) = hash2{hash_ptr=pedersen_ptr}(s2, m_bda);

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

    // ── public outputs (exact order RoeVerifier's 6b recompute expects) — 13 felts ──
    serialize_word(procedure_id);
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
    serialize_word(swarm_hash);

    return ();
}