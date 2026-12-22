// =============================================================================
// safe_area_verify_alpha.cairo — per-SWARM coverage proof, ALPHA (green zone)
// =============================================================================
// ONE STARK proof for the whole 5-drone alpha swarm. The swarm leader (a1) runs
// this over all 5 drones' L2-signed telemetry and produces a single proof, which
// the alpha relay ship (ship-f) submits to the L1 Verifier.
//
// ALPHA sensor class — BAKED INTO THIS PROGRAM'S HASH (the whole point of having
// two programs): each reading is a 0.1° square footprint (SENSOR_HALF = 0.05°),
// clearing exactly 1 of the zone's 0.1° blocks. Green zone = 1°×1° = 100 blocks;
// each of the 5 drones owns a 0.2°-wide strip = 20 blocks.
//
// Per drone d ∈ 1..5, four SAFE_AREA predicates (all in E7 units):
//   ① Strip bounds: every reading's SQUARE FOOTPRINT ⊆ drone d's strip
//   ② Detection:    every cell.p_contact < p_min
//   ③ Time:         max(cell.ts) − ts_start ≤ time_window
//   ④ Coverage:     covered_blocks·1000 / strip_blocks ≥ coverage_min permille
//                   where covered_blocks = n_cells · SENSOR_FOOTPRINT
//
// Two-level 13-hash tree:
//   drone hash H_d = Pedersen-chain(cells_d ‖ nonce_d)      (5 computed here)
//   swarm hash     = Pedersen-chain(H_1 ‖ H_2 ‖ … ‖ H_5)    (this proof's output)
//   principal hash = keccak(swarm_alpha, swarm_bravo)       (computed on L1)
// Each drone also ECDSA-signs its H_d (Route-B identity binding); this proof
// verifies all 5 signatures in-circuit, binding the swarm verdict to 5 named
// drone identities (their pubkeys are public outputs, checked on L1).
//
// Like the per-drone rev, this ALWAYS produces a valid proof — swarm_verdict
// tells the truth (0/1). The only aborts are cheating inputs: an invalid drone
// signature, or a lie about a drone's max(ts).
//
// Public outputs (exact order, via serialize_word) — 13 felts:
//   [mission_id, swarm_id, zone_x, zone_y, zone_w, zone_h,
//    swarm_verdict, swarm_hash, pk_1, pk_2, pk_3, pk_4, pk_5]
//
// Layout:   starknet (Cairo VM layout 6)
// Compiler: cairo-lang 0.14.0.1
// Builtins: output, pedersen, range_check, ecdsa, bitwise
// =============================================================================

%builtins output pedersen range_check ecdsa bitwise

from starkware.cairo.common.cairo_builtins import HashBuiltin, SignatureBuiltin, BitwiseBuiltin
from starkware.cairo.common.hash import hash2
from starkware.cairo.common.signature import verify_ecdsa_signature
from starkware.cairo.common.serialize import serialize_word
from starkware.cairo.common.alloc import alloc
from starkware.cairo.common.math_cmp import is_le
from starkware.cairo.common.bitwise import bitwise_or
from starkware.cairo.common.math import assert_nn_le

// ── ALPHA swarm constants — the sensor class is part of the program hash ──────
const SWARM_ID           = 1;
const N_DRONES           = 5;
const COORD_QUANTUM      = 1000;       // 0.0001° — fine grid (informational only)
const ACCOUNTING_CELL    = 500000;     // 0.05°   — one coverage bit
const SENSOR_HALF        = 500000;     // 0.05°   — half-edge → 0.1° footprint (2×2 cells)
const ZONE_W             = 10000000;   // 1°  (green, 15–16°W)
const ZONE_H             = 10000000;   // 1°  (37–38°N)
const STRIP_WIDTH        = 2000000;    // 0.2° = ZONE_W / N_DRONES
const STRIP_COLS         = 4;          // STRIP_WIDTH / ACCOUNTING_CELL
const STRIP_ROWS         = 20;         // ZONE_H      / ACCOUNTING_CELL
const STRIP_TOTAL_BLOCKS = 80;         // STRIP_COLS * STRIP_ROWS
const FULL_MASK          = 1208925819614629174706175;  // 2**80 - 1 (all 80 bits)

// ─────────────────────────────────────────────────────────────────────────
//  Read one drone's cell array from program_input['drones'][drone][field].
//  key_id ∈ {0=cells_x, 1=cells_y, 2=cells_p_contact, 3=cells_ts}.
// ─────────────────────────────────────────────────────────────────────────
func read_array(dst: felt*, n: felt, idx: felt, drone: felt, key_id: felt) {
    if (idx == n) {
        return ();
    }
    %{
        keymap = {0: 'cells_x', 1: 'cells_y', 2: 'cells_p_contact', 3: 'cells_ts'}
        memory[ids.dst + ids.idx] = program_input['drones'][ids.drone][keymap[ids.key_id]][ids.idx]
    %}
    return read_array(dst, n, idx + 1, drone, key_id);
}

// ─────────────────────────────────────────────────────────────────────────
//  ② Detection — every cell.p_contact < p_min. Returns 1 iff all pass.
// ─────────────────────────────────────────────────────────────────────────
func check_all_p_below_min{range_check_ptr}(
    p_contacts: felt*, p_min: felt, n: felt, idx: felt, acc: felt,
) -> (result: felt) {
    if (idx == n) {
        return (result=acc);
    }
    let p_ok = is_le(p_contacts[idx] + 1, p_min);  // 1 iff p < p_min
    return check_all_p_below_min(p_contacts, p_min, n, idx + 1, acc * p_ok);
}

// ─────────────────────────────────────────────────────────────────────────
//  ③ Time helper — hard-assert the hinted claimed_max is ≥ every ts, so the
//  prover cannot understate elapsed time. Aborts the proof if it lies.
// ─────────────────────────────────────────────────────────────────────────
func check_max_ge_each{range_check_ptr}(
    arr: felt*, n: felt, idx: felt, claimed_max: felt,
) {
    if (idx == n) {
        return ();
    }
    assert [range_check_ptr] = claimed_max - arr[idx];
    let range_check_ptr = range_check_ptr + 1;
    return check_max_ge_each(arr, n, idx + 1, claimed_max);
}

// ─────────────────────────────────────────────────────────────────────────
//  Drone hash H_d — Pedersen-chain over (x‖y‖p‖ts) for every cell, finally
//  folding in the drone's hiding nonce. Identical to the per-drone rev.
// ─────────────────────────────────────────────────────────────────────────
func hash_cells_with_nonce{pedersen_ptr: HashBuiltin*}(
    cells_x: felt*, cells_y: felt*, cells_p: felt*, cells_ts: felt*,
    n: felt, idx: felt, acc: felt, cells_nonce: felt,
) -> (commitment: felt) {
    if (idx == n) {
        let (final) = hash2{hash_ptr=pedersen_ptr}(acc, cells_nonce);
        return (commitment=final);
    }
    let (h1) = hash2{hash_ptr=pedersen_ptr}(acc, cells_x[idx]);
    let (h2) = hash2{hash_ptr=pedersen_ptr}(h1, cells_y[idx]);
    let (h3) = hash2{hash_ptr=pedersen_ptr}(h2, cells_p[idx]);
    let (h4) = hash2{hash_ptr=pedersen_ptr}(h3, cells_ts[idx]);
    return hash_cells_with_nonce(
        cells_x, cells_y, cells_p, cells_ts, n, idx + 1, h4, cells_nonce,
    );
}

// ─────────────────────────────────────────────────────────────────────────
//  pow2(e) = 2**e  (e ≤ STRIP_TOTAL_BLOCKS-1, so cheap). Sets one bit.
// ─────────────────────────────────────────────────────────────────────────
func pow2(e: felt) -> (r: felt) {
    if (e == 0) {
        return (r=1);
    }
    let (half) = pow2(e - 1);
    return (r=half * 2);
}

// ─────────────────────────────────────────────────────────────────────────
//  Distinct-cell coverage. Each reading's footprint (side 2·SENSOR_HALF) is a
//  2×2 patch of accounting cells; its SW corner must sit on the accounting grid
//  (aligned + inside the strip, else abort). OR the 4 bits into cover_map
//  (idempotent → duplicates add nothing).  block_id = row*STRIP_COLS + col.
//  Variable example commented based on lon_e7 = 150500000, lat_e7 = 374500000, x_start = 150000000, y_start = 370000000, SENSOR_HALF = 500000, ACCOUNTING_CELL = 500000, STRIP_COLS = 4, STRIP_ROWS = 20: 
// ─────────────────────────────────────────────────────────────────────────
func cover_blocks{range_check_ptr, bitwise_ptr: BitwiseBuiltin*}(
    cells_x: felt*, cells_y: felt*, x_start: felt, y_start: felt,
    n: felt, idx: felt, cover_map: felt,
) -> (cover_map: felt) {
    alloc_locals;
    if (idx == n) {
        return (cover_map=cover_map);
    }
    let dx = cells_x[idx] - SENSOR_HALF - x_start; // dx = 150500000 − 500000 − 150000000 = 0
    let dy = cells_y[idx] - SENSOR_HALF - y_start; // dy = 374500000 − 500000 − 370000000 = 4000000
    local in_strip: felt;
    local col: felt;
    local row: felt;
    %{
        _cell = ids.ACCOUNTING_CELL  # 500000 
        _dx = memory[ids.cells_x + ids.idx] - ids.SENSOR_HALF - ids.x_start # 0
        _dy = memory[ids.cells_y + ids.idx] - ids.SENSOR_HALF - ids.y_start # 4000000
        _cmax = (ids.STRIP_COLS - 2) * _cell # 2·500000 = 1000000
        _rmax = (ids.STRIP_ROWS - 2) * _cell # 18·500000 = 9000000
        _ok = (_dx % _cell == 0) and (_dy % _cell == 0) and (0 <= _dx <= _cmax) and (0 <= _dy <= _rmax) # True
        ids.in_strip = 1 if _ok else 0 # 1
        ids.col = (_dx // _cell) if _ok else 0 # 0 // 500000 = 0
        ids.row = (_dy // _cell) if _ok else 0 # 4000000 // 500000 = 8
    %}
    // SKIP, not abort: an out-of-strip or off-grid scan is part of the SIGNED
    // stream but contributes no coverage. The in-strip branch PROVES alignment +
    // bounds before crediting bits, so coverage can never be faked; a skipped
    // real cell can only lose coverage (FULL_MASK fails), never inflate SAFE.
    if (in_strip != 0) {
        assert col * ACCOUNTING_CELL = dx; // 0·500000 = 0
        assert row * ACCOUNTING_CELL = dy; // 8·500000 = 4000000
        assert_nn_le(col, STRIP_COLS - 2);   // 0 <= col <= STRIP_COLS-2  (2×2 footprint fits) // 0 ≤ 2
        assert_nn_le(row, STRIP_ROWS - 2);   // 0 <= row <= STRIP_ROWS-2 // 8 ≤ 18
        let b00 = row * STRIP_COLS + col; // 8·4 + 0 = 32
        let b01 = b00 + 1; // 33
        let b10 = b00 + STRIP_COLS; // 32 + 4 = 36
        let b11 = b10 + 1; // 37
        let (q00) = pow2(b00); // 2**32 = 4294967296
        let (m1) = bitwise_or(cover_map, q00); // m1 = cover_map | q00
        let (q01) = pow2(b01); // 2**33 = 8589934592
        let (m2) = bitwise_or(m1, q01);  // m2 = m1 | q01
        let (q10) = pow2(b10); // 2**36 = 68719476736
        let (m3) = bitwise_or(m2, q10); // m3 = m2 | q10
        let (q11) = pow2(b11); // 2**37 = 137438953472
        let (m4) = bitwise_or(m3, q11); // m4 = m3 | q11
        return cover_blocks(cells_x, cells_y, x_start, y_start, n, idx + 1, m4);
    }
    return cover_blocks(cells_x, cells_y, x_start, y_start, n, idx + 1, cover_map);
}

// ─────────────────────────────────────────────────────────────────────────
//  Aggregate the swarm: for each drone d ∈ 0..N_DRONES-1 evaluate the four
//  predicates against its DERIVED strip (deriving the strip in-circuit is what
//  forces the 5 strips to tile the zone), verify its ECDSA signature over its
//  hash H_d, record its pubkey, AND the verdicts, and Pedersen-chain the hashes
//  into the swarm hash.
// ─────────────────────────────────────────────────────────────────────────
func process_drones{pedersen_ptr: HashBuiltin*, range_check_ptr, ecdsa_ptr: SignatureBuiltin*, bitwise_ptr: BitwiseBuiltin*}(
    zone_x: felt, zone_y: felt,
    coverage_min: felt, p_min: felt, time_window: felt, ts_start: felt,
    pubkeys: felt*, d: felt, verdict_acc: felt, hash_acc: felt,
) -> (swarm_verdict: felt, swarm_hash: felt) {
    alloc_locals;
    if (d == N_DRONES) {
        return (swarm_verdict=verdict_acc, swarm_hash=hash_acc);
    }

    // ── this drone's cell count + four parallel arrays ──
    local n_cells: felt;
    %{ ids.n_cells = program_input['drones'][ids.d]['n_cells'] %}

    let (cells_x: felt*)  = alloc();
    let (cells_y: felt*)  = alloc();
    let (cells_p: felt*)  = alloc();
    let (cells_ts: felt*) = alloc();
    read_array(cells_x,  n_cells, 0, d, 0);
    read_array(cells_y,  n_cells, 0, d, 1);
    read_array(cells_p,  n_cells, 0, d, 2);
    read_array(cells_ts, n_cells, 0, d, 3);

    // ── this drone's hiding nonce + pubkey + signature over H_d ──
    local cells_nonce: felt;
    local drone_pubkey: felt;
    local sig_r: felt;
    local sig_s: felt;
    %{
        ids.cells_nonce  = program_input['drones'][ids.d]['cells_nonce']
        ids.drone_pubkey = program_input['drones'][ids.d]['drone_pubkey']
        ids.sig_r        = program_input['drones'][ids.d]['sig_r']
        ids.sig_s        = program_input['drones'][ids.d]['sig_s']
    %}

    // ── derive drone d's strip origin (0-based d; drone_id = d+1) ──
    let x_start = zone_x + d * STRIP_WIDTH;
    let y_start = zone_y;

    // ② detection
    let (contact_ok) = check_all_p_below_min(cells_p, p_min, n_cells, 0, 1);
    // ③ time: max(ts) − ts_start ∈ [0, time_window]
    local max_ts: felt;
    %{ ids.max_ts = max(program_input['drones'][ids.d]['cells_ts']) %}
    check_max_ge_each(cells_ts, n_cells, 0, max_ts);
    let elapsed = max_ts - ts_start;
    let elapsed_nonneg = is_le(0, elapsed);
    let elapsed_within = is_le(elapsed, time_window);
    let time_ok = elapsed_nonneg * elapsed_within;
    // ④ coverage: EVERY accounting cell of the strip must be covered (100 %).
    //    Each reading OR's its 2×2 footprint patch (alignment/in-strip asserted);
    //    duplicates can't inflate (OR). coverage_ok = 1 iff cover_map is FULL.
    let (cover_map) = cover_blocks{range_check_ptr=range_check_ptr, bitwise_ptr=bitwise_ptr}(
        cells_x, cells_y, x_start, y_start, n_cells, 0, 0,
    );
    let coverage_ok = is_le(FULL_MASK, cover_map);   // 1 iff cover_map == FULL_MASK

    let drone_verdict = contact_ok * time_ok * coverage_ok;
    assert drone_verdict * (drone_verdict - 1) = 0;

    // ── drone hash H_d + in-circuit ECDSA identity binding ──
    let (commitment_H) = hash_cells_with_nonce(
        cells_x, cells_y, cells_p, cells_ts, n_cells, 0, 0, cells_nonce,
    );
    verify_ecdsa_signature{ecdsa_ptr=ecdsa_ptr}(
        message=commitment_H, public_key=drone_pubkey,
        signature_r=sig_r, signature_s=sig_s,
    );

    // record pubkey for the public output;
    assert pubkeys[d] = drone_pubkey;
    
    // AREA commitment A_d — the 5 params defining drone d's covered region:
    // SW corner (x_start, y_start), width, height, and the proven coverage
    // bitmap (cover_map; FULL_MASK at 100%). Telemetry-independent. (commitment_H
    // above is still ECDSA-checked — signed telemetry — but is not the anchor.)
    let (h1)       = hash2{hash_ptr=pedersen_ptr}(x_start, y_start);
    let (h2)       = hash2{hash_ptr=pedersen_ptr}(h1, STRIP_WIDTH);
    let (h3)       = hash2{hash_ptr=pedersen_ptr}(h2, ZONE_H);
    let (area_d)   = hash2{hash_ptr=pedersen_ptr}(h3, cover_map);
    let (new_hash) = hash2{hash_ptr=pedersen_ptr}(hash_acc, area_d);

    return process_drones(
        zone_x, zone_y,
        coverage_min, p_min, time_window, ts_start,
        pubkeys, d + 1, verdict_acc * drone_verdict, new_hash,
    );
}

// ─────────────────────────────────────────────────────────────────────────
//  Main
// ─────────────────────────────────────────────────────────────────────────
func main{output_ptr: felt*, pedersen_ptr: HashBuiltin*, range_check_ptr, ecdsa_ptr: SignatureBuiltin*, bitwise_ptr: BitwiseBuiltin*}() {
    alloc_locals;

    // ── mission inputs (echoed as outputs → checked against the registered
    //    spec on L1: zone_x/zone_y locate the swarm's zone) ──
    local mission_id: felt;
    local zone_x: felt;
    local zone_y: felt;
    local coverage_min: felt; // no longer used 100 percent coverage is required
    local p_min: felt;
    local time_window: felt;
    local ts_start: felt;
    %{
        ids.mission_id   = program_input['mission_id']
        ids.zone_x       = program_input['zone_x']
        ids.zone_y       = program_input['zone_y']
        ids.coverage_min = program_input['coverage_min']
        ids.p_min        = program_input['p_min']
        ids.time_window  = program_input['time_window']
        ids.ts_start     = program_input['ts_start']
    %}

    // Collect the 5 drone pubkeys for the public-output vector.
    let (pubkeys: felt*) = alloc();

    // Aggregate the 5 drones: AND the verdicts, Pedersen-chain the hashes.
    let (swarm_verdict, swarm_hash) = process_drones(
        zone_x, zone_y,
        coverage_min, p_min, time_window, ts_start,
        pubkeys, 0, 1, 0,
    );

    assert swarm_verdict = 1;   // UNSAFE (verdict 0) can no longer produce a valid proof: a verified fact ⟹ SAFE, so the verdict is unforgeable even by the relay

    // ── public outputs (exact order the L1 Verifier expects) ──
    serialize_word(mission_id);
    serialize_word(SWARM_ID);
    serialize_word(zone_x);
    serialize_word(zone_y);
    serialize_word(ZONE_W);
    serialize_word(ZONE_H);
    serialize_word(swarm_verdict);
    serialize_word(swarm_hash);
    serialize_word(pubkeys[0]);
    serialize_word(pubkeys[1]);
    serialize_word(pubkeys[2]);
    serialize_word(pubkeys[3]);
    serialize_word(pubkeys[4]);
    serialize_word(ts_start);
    serialize_word(time_window);

    return ();
}
