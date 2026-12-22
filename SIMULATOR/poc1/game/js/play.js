/* play.js — PoC1 game (initial part).
   The convoy begins stacked on the DEVOPS factory (the operator node every
   other node derives from). Mission start, in gold buttons:
     ① Set up at the factory  — dockside provisioning (keys/contracts/missions)
     ② Launch to sea          — disperse every node to its start position
     ③ Open mission           — a gold button beside commander D; broadcasts the
                                open-mission order as blue beams D → A/B/C/E/F
                                (the demo's L1 broadcast, simplified consensus)
   One short line of narration per button. Runs ONLY when the landing menu picks
   the GAME card (window.CONVOY_MODE === 'play'). Reuses the public convoyWorld
   API — gather/disperse/beams mirror demo.js. */
(function () {
  var W, homes = null, raf = 0, started = false;

  window.addEventListener('convoy:mode', function (e) {
    if (e.detail !== 'play' || started) return;
    W = window.convoyWorld;
    if (!W || !W.allUnits || !W.setUnit || !W.factoryPos) return;
    started = true;
    begin();
    startPad();
  });

  // ── movement helpers (same math as demo.js tweenUnits/gatherAtFactory) ──────
  function gatherAtFactory() {
    var f = W.factoryPos;
    W.allUnits().forEach(function (u) { W.setUnit(u.key, f.lon, f.lat); });
  }
  function disperse(ms, onDone) {
    var f = W.factoryPos, t0 = performance.now();
    cancelAnimationFrame(raf);
    (function step(now) {
      var k = Math.min(1, (now - t0) / ms);
      var e = k < 0.5 ? 2 * k * k : 1 - Math.pow(-2 * k + 2, 2) / 2;      // easeInOutQuad
      homes.forEach(function (u) {
        if (u.id === 'DEVOPS') return;                                    // factory stays put
        W.setUnit(u.key, f.lon + (u.lon - f.lon) * e, f.lat + (u.lat - f.lat) * e);
      });
      if (k < 1) raf = requestAnimationFrame(step); else if (onDone) onDone();
    })(t0);
  }
  function camTween(to, ms) {
    if (!W.view || !W.getView) { if (W.focus) W.focus(to.lon, to.lat, to.rad); return; }
    var from = W.getView(), t0 = performance.now(), r2 = 0;
    (function step(now) {
      var k = Math.min(1, (now - t0) / ms);
      var e = k < 0.5 ? 2 * k * k : 1 - Math.pow(-2 * k + 2, 2) / 2;
      W.view({
        lon: from.lon + (to.lon - from.lon) * e,
        lat: from.lat + (to.lat - from.lat) * e,
        rad: from.rad + (to.rad - from.rad) * e,
        phi: from.phi + ((to.phi != null ? to.phi : from.phi) - from.phi) * e,
        theta: from.theta + ((to.theta != null ? to.theta : from.theta) - from.theta) * e
      });
      if (k < 1) r2 = requestAnimationFrame(step);
    })(t0);
  }
  function center() {   // average of the sea start positions (excl. factory)
    var s = homes.filter(function (u) { return u.id !== 'DEVOPS'; });
    var lo = 0, la = 0;
    s.forEach(function (u) { lo += u.lon; la += u.lat; });
    return { lon: lo / s.length, lat: la / s.length };
  }

  // ── open-mission broadcast: blue beams D → A/B/C/E/F (demo's openL1) ─────────
  function openMissionBeams(ms, onDone) {
    var d = W.posOf('D'); if (!d) { if (onDone) onDone(); return; }
    var targets = ['A', 'B', 'C', 'E', 'F'], t0 = performance.now();
    (function step(now) {
      var k = Math.min(1, (now - t0) / ms);
      W.clearTracks();
      targets.forEach(function (id) {
        var b = W.posOf(id); if (!b) return;
        W.drawTrack('beam', [{ lon: d.lon, lat: d.lat },
          { lon: d.lon + (b.lon - d.lon) * k, lat: d.lat + (b.lat - d.lat) * k }], 0x38bdf8);
      });
      if (k < 1) requestAnimationFrame(step); else if (onDone) onDone();
    })(t0);
  }

  // ── L1→L2 delivery cinematic (automatic). The open_mission message is carried
  //    to each swarm's Layer-2 LEADER (sequencer). Per the demo: relay F → a1
  //    (alpha, green), relay B → b1 (bravo, purple), then each leader → its
  //    followers. No human step — the sequencers consume the L1 message. ────────
  var GREEN = 0x22c55e, PURPLE = 0xa855f7;
  function drawBeam(from, to, color, k) {
    var a = W.posOf(from), b = W.posOf(to); if (!a || !b) return;
    W.drawTrack('beam', [{ lon: a.lon, lat: a.lat },
      { lon: a.lon + (b.lon - a.lon) * k, lat: a.lat + (b.lat - a.lat) * k }], color);
  }
  function growBeams(done, cur, ms, cb) {
    var t0 = performance.now();
    (function step(now) {
      var k = Math.min(1, (now - t0) / ms);
      W.clearTracks();
      done.forEach(function (p) { drawBeam(p.from, p.to, p.color, 1); });   // hold finished beams
      cur.forEach(function (p) { drawBeam(p.from, p.to, p.color, k); });    // grow current
      if (k < 1) requestAnimationFrame(step);
      else { cur.forEach(function (p) { done.push(p); }); if (cb) cb(); }
    })(t0);
  }
  function framePair(a, b, rad, ms, cb) {   // frame the midpoint of two units, look slightly across
    var pa = W.posOf(a), pb = W.posOf(b);
    if (!pa || !pb) { if (cb) cb(); return; }
    camTween({ lon: (pa.lon + pb.lon) / 2, lat: (pa.lat + pb.lat) / 2, rad: rad, phi: 0.82, theta: -0.12 }, ms);
    setTimeout(cb, ms);
  }
  function deliverToL2(onDone) {
    var done = [];
    framePair('F', 'a1', 26, 1500, function () {                      // close on alpha relay F → leader a1
      growBeams(done, [{ from: 'F', to: 'a1', color: GREEN }], 1200, function () {
        framePair('B', 'b1', 26, 1500, function () {                  // then bravo relay B → leader b1
          growBeams(done, [{ from: 'B', to: 'b1', color: PURPLE }], 1200, function () {
            var c = center();                                          // stay mid, SAME height as the F/B sends — see all the convoy, no big zoom-out
            camTween({ lon: c.lon, lat: c.lat, rad: 30, phi: 0.82, theta: -0.12 }, 1400);
            setTimeout(function () {
              var spread = ['a2', 'a3', 'a4', 'a5'].map(function (id) { return { from: 'a1', to: id, color: GREEN }; })
                .concat(['b2', 'b3', 'b4', 'b5'].map(function (id) { return { from: 'b1', to: id, color: PURPLE }; }));
              growBeams(done, spread, 1400, function () { if (onDone) onDone(); });
            }, 1400);
          });
        });
      });
    });
  }

  // ══ PATROL WINDOW — coverage game (visual-first, decoupled) ═══════════════════
  //  Each of the 10 drones owns a lon-strip of its swarm zone, split into a grid
  //  of cells (alpha 4×5 = 20, bravo 2×5 = 10 — the real n_cells quotas). Fly a
  //  drone into its strip and press S to SCAN the cell under it = one telemetry
  //  cell (x, y, p_contact, ts). Cover enough before the 7-min window closes.
  //  Water: faint = unseen · bright = seeing-now (cell under the drone) · filled =
  //  already seen. Client-side only — these scanned cells ARE the cells_x/y/p/ts
  //  arrays a later step will hand to the real submit. ───────────────────────────
  // The game grid IS the circuit's accounting grid (safe_area_verify_*.cairo):
  //   drone d (0-based; id a{d+1}/b{d+1}) owns strip x_start = zoneX + d·stripW,
  //   y_start = zoneY. Each S scan snaps to the cell grid and covers a 2×2
  //   footprint; a strip is covered only when ALL cols×rows cells are lit =
  //   cover_map == FULL_MASK. So HUD 100% ⇔ the proof will verify. E7 coords are
  //   the circuit's (positive magnitude); game lon = −(E7/1e7) (west).
  var CIRCUIT = {
    alpha: { zoneX: 150000000, zoneY: 370000000, cell: 500000,  half: 500000,  stripW: 2000000, cols: 4, rows: 20, color: GREEN,  pmin: 7000, drones: ['a1','a2','a3','a4','a5'] },
    bravo: { zoneX: 130000000, zoneY: 370000000, cell: 1000000, half: 1000000, stripW: 4000000, cols: 4, rows: 10, color: PURPLE, pmin: 7000, drones: ['b1','b2','b3','b4','b5'] }
  };
  var cov = { active: false, started: false, grid: {}, total: 0, scanned: 0, timeLeft: 420, timer: 0, keyBound: false, submitted: {}, proved: {}, reported: {} };
  var BLUE = 0x38bdf8;
  // piloting: click, or A/D cycle the selection through the whole convoy; the
  // camera drops into a chase view behind the picked unit and follows it.
  var CYCLE = ['a1','a2','a3','a4','a5','b1','b2','b3','b4','b5','A','B','C','D','E','F'];
  var pilot = { id: null, idx: -1, gf: 0 };

  function buildGrid() {
    cov.grid = {}; cov.total = 0; cov.scanned = 0; cov.submitted = {}; cov.proved = {}; cov.reported = {};
    Object.keys(CIRCUIT).forEach(function (sw) {
      var z = CIRCUIT[sw], hCell = (z.cell / 1e7) / 2;                 // half accounting-cell, in degrees
      z.drones.forEach(function (id, d) {
        var xStart = z.zoneX + d * z.stripW, yStart = z.zoneY;         // circuit strip origin (E7)
        var cells = [], byId = {};
        for (var r = 0; r < z.rows; r++) for (var c = 0; c < z.cols; c++) {
          var ci = r * z.cols + c;                                     // == circuit block_id = row*COLS+col
          var cl = { ci: ci, c: c, r: r,
            lon: -((xStart + (c + 0.5) * z.cell) / 1e7),               // game lon = −(E7/1e7) (west)
            lat:  (yStart + (r + 0.5) * z.cell) / 1e7,
            hLon: hCell, hLat: hCell, covered: false };
          cells.push(cl); byId[ci] = cl;
          W.coverCell('base:' + id + ':' + ci, cl.lon, cl.lat, hCell * 0.94, hCell * 0.94, z.color, 0.08, 0.54);
        }
        cov.grid[id] = { sw: sw, d: d, color: z.color, cell: z.cell, half: z.half,
          xStart: xStart, yStart: yStart, cols: z.cols, rows: z.rows, pmin: z.pmin,
          cells: cells, byId: byId, need: cells.length, got: 0 };
        cov.total += cells.length;
      });
    });
  }

  var scanBusy = {};                                                   // one in-flight append per drone (nonce safety)
  function footprint(g, p) {                                           // circuit snap + cover_blocks: which 2×2 does a scan here cover?
    var cell = g.cell, half = g.half;
    var XR = Math.round(Math.abs(p.lon) * 1e7), YR = Math.round(p.lat * 1e7);   // E7 (positive magnitude)
    var X = Math.floor((XR + cell / 2) / cell) * cell;                 // == append_scan_one.sh snap
    var Y = Math.floor((YR + cell / 2) / cell) * cell;
    var dx = X - half - g.xStart, dy = Y - half - g.yStart;           // circuit cover_blocks
    var ok = dx >= 0 && dy >= 0 && dx <= (g.cols - 2) * cell && dy <= (g.rows - 2) * cell
             && dx % cell === 0 && dy % cell === 0;
    if (!ok) return { lonE7: XR, latE7: YR, valid: false };            // out-of-strip scan → signed but covers nothing (circuit SKIPs)
    var col = dx / cell, row = dy / cell;
    return { lonE7: XR, latE7: YR, valid: true,
      cis: [row * g.cols + col, row * g.cols + col + 1, (row + 1) * g.cols + col, (row + 1) * g.cols + col + 1],
      sLon: -(X / 1e7), sLat: Y / 1e7, hFoot: cell / 1e7 };            // 2×2 footprint = one cell half-extent in degrees
  }
  function scanAt() {                                                   // S → scan here + a REAL append_scan tick on L2
    if (!cov.active) return;
    var id = W.selectedId && W.selectedId(); if (!id || !cov.grid[id]) return;  // drones only
    if (scanBusy[id]) return;
    var p = W.posOf(id); if (!p) return;
    var g = cov.grid[id], fp = footprint(g, p);
    if (fp.valid) {                                                    // light the (up to 4) cells this scan's footprint covers
      fp.cis.forEach(function (ci) {
        var cl = g.byId[ci]; if (cl && !cl.covered) {
          cl.covered = true; g.got++; cov.scanned++;
          W.coverCell('scan:' + id + ':' + ci, cl.lon, cl.lat, cl.hLon * 0.92, cl.hLat * 0.92, g.color, 0.44, 0.57);
        }
      });
      updateHUD();
    }
    var sw = g.sw, nn = id.slice(1), node = 'convoy-machine-' + sw + '-' + nn;
    scanBusy[id] = true;                                               // block re-entry until this append confirms (nonce)
    fetch('/api/scan?drone=' + id + '&lon_e7=' + fp.lonE7 + '&lat_e7=' + fp.latE7)
      .then(function (r) { return r.ok ? r.json() : null; })
      .then(function (d) {
        var pc = d ? d.p_contact : 0;
        if (W.scan) W.scan(id, { p_contact: pc });                     // local honest telemetry = this scan
        if (fp.valid && d && pc >= (d.p_min || g.pmin)) {              // detection → repaint the footprint red
          fp.cis.forEach(function (ci) { var cl = g.byId[ci]; if (cl) W.coverCell('scan:' + id + ':' + ci, cl.lon, cl.lat, cl.hLon * 0.92, cl.hLat * 0.92, 0xff3b3b, 0.55, 0.60); });
        }
        return execNode(node, 'scan', [sw, nn, String(fp.lonE7), String(fp.latE7), String(pc)]);  // ONE real append_scan on L2
      })
      .then(function (rr) { gameLog('[S/' + id + '] ', rr); })
      .catch(function () {})
      .then(function () { scanBusy[id] = false; });                    // release (finally)
  }

  function submitTelemetry() {                                        // T → selected drone FINALIZES (signs) its telemetry on L2; gated on real success
    if (!cov.started) return;
    var id = W.selectedId && W.selectedId(); if (!id || !cov.grid[id]) return;  // drones only
    if (cov.submitted[id]) return;                                    // in-flight or done
    cov.submitted[id] = 'pending';                                    // lock (reset on failure → retry)
    var sw = id.charAt(0) === 'a' ? 'alpha' : 'bravo', nn = id.slice(1);
    var leader = id.charAt(0) === 'a' ? 'a1' : 'b1', color = cov.grid[id].color;
    if (id !== leader) { var p = W.posOf(id), l = W.posOf(leader); if (p && l && W.drawTrack) W.drawTrack('submit', [{ lon: p.lon, lat: p.lat }, { lon: l.lon, lat: l.lat }], color); }
    var body = openLogPanel('Drone ' + id + ' — finalize (sign) telemetry on L2');
    logLine(body, '[T/' + id + '] waiting for scans to settle, then signing…', false);
    execNode('convoy-machine-' + sw + '-' + nn, 'finalize', [sw, nn])   // REAL: sign + finalize_telemetry on L2
      .then(function (rr) {
        var bad = logOut(body, '[T/' + id + '] ', (rr && rr.out) || '');
        if (rr && rr.ok && !bad) { cov.submitted[id] = 'done'; logLine(body, '\u2713 ' + id + ' finalized on L2', false); }
        else { cov.submitted[id] = false; logLine(body, '\u2717 ' + id + ' finalize failed — retry T', true); }
        updateHUD();
      })
      .catch(function (err) { cov.submitted[id] = false; logLine(body, '\u2717 ' + id + ' finalize failed: ' + err, true); updateHUD(); });
    updateHUD();
  }

  function proveSwarm() {                                             // P → swarm LEADER generates the STARK proof and ships it to its relay (B/F)
    if (!cov.started) return;
    var id = W.selectedId && W.selectedId();
    if (id !== 'a1' && id !== 'b1') return;                           // only the leaders (sequencers) prove
    if (cov.proved[id]) return;                                       // already proving / proved
    cov.proved[id] = 'pending';                                       // lock (reset on refusal → retry)
    var sw = id === 'a1' ? 'alpha' : 'bravo';
    var relay = id === 'a1' ? 'F' : 'B', color = id === 'a1' ? GREEN : PURPLE;   // alpha→ship F, bravo→ship B
    var body = openLogPanel('Leader ' + id + ' — prove ' + sw + ' + ship to relay ' + relay);
    logLine(body, '[P/' + id + '] fetching swarm + triggering STARK prove… (async — watch convoy-prover-api-' + sw + ' with C)', false);
    execNode('convoy-prover-api-' + sw, 'prove', [sw])                 // REAL: fetch swarm + trigger STARK prove+submit
      .then(function (rr) {
        var bad = logOut(body, '[P/' + id + '] ', (rr && rr.out) || '');
        if (rr && rr.ok && !bad) {                                    // TRIGGER accepted (all finalized + fetched); prove runs async
          cov.proved[id] = 'done';
          var p = W.posOf(id), r = W.posOf(relay);
          if (p && r && W.drawTrack) W.drawTrack('prove', [{ lon: p.lon, lat: p.lat }, { lon: r.lon, lat: r.lat }], color);
          logLine(body, '\u2713 ' + sw + ' proving — on success it delivers to ship ' + relay + ', then press R there', false);
        } else {
          cov.proved[id] = false;                                      // refused (swarm not all finalized) → press T on each drone, retry P
          logLine(body, '\u2717 ' + id + ' not triggered — finalize (T) all 5 drones first, then P again', true);
        }
        updateHUD();
      })
      .catch(function (err) { cov.proved[id] = false; logLine(body, '\u2717 ' + id + ' prove failed: ' + err, true); updateHUD(); });
    updateHUD();
  }

  function reportL1() {                                               // R → relay ship SUBMITS its held proof to L1 (real); beams on success
    if (!cov.started) return;
    var id = W.selectedId && W.selectedId();
    if (id !== 'B' && id !== 'F') return;                            // only the relay ships settle on L1
    var needLeader = id === 'F' ? 'a1' : 'b1';                       // F carries alpha (a1), B carries bravo (b1)
    if (cov.proved[needLeader] !== 'done') return;                   // that swarm's proof must have really triggered (P)
    if (cov.reported[id]) return;                                    // in-flight or already done
    cov.reported[id] = true;                                         // lock (reset to false on failure → retry)
    var sw = id === 'F' ? 'alpha' : 'bravo';
    var body = openLogPanel('Relay ' + id + ' — submit ' + sw + ' proof to L1');
    logLine(body, '[R/' + id + '] ship ' + id + ' submitting its held ' + sw + ' proof to L1 (own relay key)…', false);
    execNode('convoy-submitter-' + sw, 'report', [])                 // REAL: ship runs convoy-submitter on the held bundle
      .then(function (rr) {
        var reverted = logOut(body, '[R/' + id + '] ', (rr && rr.out) || '');
        if (rr && rr.ok && !reverted) {
          cov.reported[id] = 'done';
          var p = W.posOf(id);                                       // consensus beams to the other 5 validators
          ['A', 'B', 'C', 'D', 'E', 'F'].forEach(function (s) {
            if (s === id) return;
            var q = W.posOf(s); if (p && q && W.drawTrack) W.drawTrack('settle', [{ lon: p.lon, lat: p.lat }, { lon: q.lon, lat: q.lat }], BLUE);
          });
          logLine(body, '\u2713 ' + sw + ' proof verified on L1 (isMissionSafe)', false);
          updateHUD();
          if (cov.reported['B'] === 'done' && cov.reported['F'] === 'done') setTimeout(showAdvance, 900);
        } else {
          cov.reported[id] = false;                                  // not shipped yet / failed → allow retry
          logLine(body, '\u2717 ' + id + ' submit failed — prove the swarm (P), wait for delivery, then R again', true);
        }
      })
      .catch(function (err) {
        cov.reported[id] = false;
        logLine(body, '\u2717 ' + id + ' report failed: ' + err, true);
      });
    updateHUD();
  }

  // ── commander's finale: gold Advance button on D once both swarms are dual-safe ──
  function showAdvance() {
    if (document.getElementById('adv-wrap')) return;
    var d = W.posOf('D') || center();
    pilot.id = null;                                                  // stop chasing; this is the bridge decision
    camTween({ lon: d.lon, lat: d.lat, rad: 7.5, phi: 1.26, theta: 0 }, 1600);
    if (W.select) W.select('D');
    var st = document.createElement('style'); st.id = 'poc1-adv-style';
    st.textContent =
      '#adv-wrap{position:fixed;z-index:17;transform:translateY(-50%);transition:opacity .3s ease;width:234px;opacity:0;' +
      'font-family:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;}' +
      '#adv-btn{cursor:pointer;font-size:14px;font-weight:700;color:#fde68a;width:100%;text-align:left;' +
      'background:linear-gradient(180deg,rgba(245,158,11,.26),rgba(245,158,11,.1));border:1px solid #d97706;border-radius:9px;' +
      'padding:10px 13px;box-shadow:0 6px 22px rgba(245,158,11,.4);transition:transform .12s,box-shadow .12s,border-color .12s,color .2s;}' +
      '#adv-btn:hover:not(:disabled){transform:translateY(-2px);border-color:#f59e0b;box-shadow:0 10px 30px rgba(245,158,11,.5);}' +
      '#adv-btn:disabled{cursor:default;}' +
      '#adv-btn.done{color:#34d399;border-color:#14543e;background:linear-gradient(180deg,rgba(16,84,62,.35),rgba(16,84,62,.12));}' +
      '#adv-wrap .ocap{margin-top:6px;font-size:11px;line-height:1.35;color:#cbd5e1;background:rgba(6,12,22,0.72);' +
      'border:1px solid #1e3a5f;border-radius:7px;padding:5px 8px;backdrop-filter:blur(4px);}' +
      '#adv-wrap .ocap b{color:#fde68a;font-weight:600;}';
    document.head.appendChild(st);
    var wrap = document.createElement('div'); wrap.id = 'adv-wrap';
    wrap.innerHTML =
      '<button id="adv-btn">⚡ Advance convoy</button>' +
      '<div class="ocap">Both swarms verified <b>dual-safe</b> on Layer&nbsp;1 — commander <b>D</b> may order the advance.</div>';
    document.body.appendChild(wrap);
    var ab = wrap.querySelector('#adv-btn'), done = false;
    ab.addEventListener('click', function () {
      if (done) return; done = true; ab.disabled = true; ab.textContent = '→ Ordering advance…';
      var body = openLogPanel('Commander D — advance (L1 CommandLog)');
      execNode('convoy-commander', 'advance', [])                     // REAL: advance.sh checks isDualSafe on L1, then advances
        .then(function (rr) {
          var reverted = logOut(body, '[advance] ', (rr && rr.out) || '');
          if (rr && rr.ok && !reverted) {
            ab.classList.add('done'); ab.textContent = '✓ Convoy advancing';
            logLine(body, '✓ advance recorded on L1 — convoy proceeding', false);
            advanceConvoy();                                          // cinematic ONLY after the real advance lands
          } else {
            ab.disabled = false; done = false; ab.textContent = '⚡ Advance convoy (retry)';
            logLine(body, '✗ advance rejected — both swarms must be proven dual-safe on L1 first', true);
          }
        })
        .catch(function (err) {
          ab.disabled = false; done = false; ab.textContent = '⚡ Advance convoy (retry)';
          logLine(body, '✗ advance failed: ' + err, true);
        });
    });
    (function track() {
      requestAnimationFrame(track);
      if (!W.screenOf) { wrap.style.opacity = '1'; wrap.style.left = '50%'; wrap.style.top = '50%'; return; }
      var s = W.screenOf('D');
      if (!s || !s.visible) { wrap.style.opacity = '0'; return; }
      wrap.style.opacity = '1'; wrap.style.left = (s.x + 26) + 'px'; wrap.style.top = (s.y - 14) + 'px';
    })();
  }

  function advanceConvoy() {                                          // the whole formation proceeds north through the cleared corridor
    cov.active = false; if (cov.timer) { clearInterval(cov.timer); cov.timer = 0; }
    var units = W.allUnits().filter(function (u) { return u.id !== 'DEVOPS'; });
    var start = units.map(function (u) { return { key: u.key, lon: u.lon, lat: u.lat }; });
    var clon = 0, clat = 0; start.forEach(function (s) { clon += s.lon; clat += s.lat; });
    clon /= start.length; clat /= start.length;
    var dLat = 2.3, t0 = performance.now(), ms = 6000;                // past 38°N — through BOTH verified zones, out the far side
    camTween({ lon: clon, lat: clat + dLat * 0.5, rad: 150, phi: 0.62, theta: 0 }, 2600);
    (function step(now) {
      var k = Math.min(1, (now - t0) / ms);
      var e = k < 0.5 ? 2 * k * k : 1 - Math.pow(-2 * k + 2, 2) / 2;
      start.forEach(function (s) { W.setUnit(s.key, s.lon, s.lat + dLat * e); });
      if (k < 1) requestAnimationFrame(step);
    })(t0);
  }

  // ── piloting: pick a unit → camera drops into its chase view and follows it ──
  function pilotView(id) {
    var p = W.posOf(id); if (!p) return;
    pilot.id = id; var k = CYCLE.indexOf(id); if (k >= 0) pilot.idx = k;
    if (W.select) W.select(id);
    camTween({ lon: p.lon, lat: p.lat, rad: 18, phi: 1.12, theta: 0 }, 1000);   // behind the unit, looking north
  }
  function cycleSel(dir) {
    if (!cov.started) return;
    pilot.idx = (pilot.idx + dir + CYCLE.length) % CYCLE.length;
    pilotView(CYCLE[pilot.idx]);
  }

  function liveLoop() {                                                 // highlight the cell under the selected drone
    requestAnimationFrame(liveLoop);
    if (!cov.started) return;
    // a click changed the engine selection → jump into its chase view
    var sel = W.selectedId && W.selectedId();
    if (sel && sel !== pilot.id && CYCLE.indexOf(sel) >= 0) pilotView(sel);
    // chase the piloted unit: cheap target move (keeps the user's zoom/orbit),
    // with a periodic full refresh so the ground grid keeps up.
    if (pilot.id) {
      var pp = W.posOf(pilot.id);
      if (pp) {
        if (W.follow) W.follow(pp.lon, pp.lat); else W.view({ lon: pp.lon, lat: pp.lat });
        if ((++pilot.gf % 20) === 0 && W.view) W.view({ lon: pp.lon, lat: pp.lat });
      }
    }
    var id = W.selectedId && W.selectedId(), shown = false;
    if (id && cov.grid[id]) {
      var p = W.posOf(id), g = cov.grid[id];
      if (p) {
        var fp = footprint(g, p);                                      // the 2×2 this position would scan
        if (fp.valid) {
          var seen = fp.cis.every(function (ci) { return g.byId[ci] && g.byId[ci].covered; });
          W.coverCell('live', fp.sLon, fp.sLat, fp.hFoot, fp.hFoot, seen ? 0xffffff : g.color, seen ? 0.10 : 0.62, 0.62);
          shown = true;
        }
      }
    }
    if (!shown) W.coverCell('live', 0, 0, 0.0001, 0.0001, 0x000000, 0, 0.60);   // off-strip → hide
  }

  function fmt(s) { var m = Math.floor(s / 60), ss = s % 60; return m + ':' + (ss < 10 ? '0' : '') + ss; }

  function updateHUD() {
    var hud = document.getElementById('game-hud'); if (!hud) return;
    var nDone = function (o) { return Object.keys(o).filter(function (k) { return o[k] === 'done'; }).length; };
    var t = hud.querySelector('#hud-timer'), cvt = hud.querySelector('#hud-cov'), bar = hud.querySelector('#hud-bar > i');
    var sub = hud.querySelector('#hud-sub');
    if (t) { t.textContent = fmt(cov.timeLeft); t.className = cov.timeLeft <= 60 ? 'low' : ''; }
    var selId = W.selectedId && W.selectedId(), selG = selId && cov.grid[selId];
    if (cvt) cvt.textContent = cov.scanned + ' / ' + cov.total + ' cells' + (selG ? '   (' + selId + ' ' + selG.got + '/' + selG.need + ')' : '');
    if (bar) bar.style.width = (cov.total ? (cov.scanned / cov.total * 100) : 0).toFixed(1) + '%';
    if (sub) sub.textContent = nDone(cov.submitted) + ' / 10 drones';
    var prf = hud.querySelector('#hud-prf');
    if (prf) prf.textContent = nDone(cov.proved) + ' / 2 swarms';
    var l1 = hud.querySelector('#hud-l1');
    if (l1) l1.textContent = nDone(cov.reported) + ' / 2 relays';
  }

  function showHUD() {
    var css =
      '#game-hud{position:fixed;right:18px;top:18px;z-index:16;width:222px;' +
      'font-family:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;' +
      'background:rgba(6,12,22,0.78);border:1px solid #1e3a5f;border-radius:12px;' +
      'padding:14px 15px;backdrop-filter:blur(5px);box-shadow:0 14px 40px rgba(2,8,20,.55);}' +
      '#game-hud .ttl{font-size:10.5px;letter-spacing:1.3px;text-transform:uppercase;color:#7dd3fc;font-weight:700;margin-bottom:8px;}' +
      '#game-hud #hud-timer{font-size:34px;font-weight:800;color:#e2e8f0;line-height:1;font-variant-numeric:tabular-nums;letter-spacing:1px;}' +
      '#game-hud #hud-timer.low{color:#f87171;}' +
      '#game-hud .lbl{font-size:10px;color:#64748b;text-transform:uppercase;letter-spacing:1px;margin:11px 0 4px;}' +
      '#game-hud #hud-cov,#game-hud #hud-sub,#game-hud #hud-prf,#game-hud #hud-l1{font-size:14px;font-weight:600;color:#cbd5e1;}' +
      '#game-hud #hud-bar{height:7px;border-radius:4px;background:rgba(148,163,184,.18);margin-top:6px;overflow:hidden;}' +
      '#game-hud #hud-bar > i{display:block;height:100%;width:0;border-radius:4px;' +
      'background:linear-gradient(90deg,#22c55e,#a855f7);transition:width .25s ease;}' +
      '#game-hud .hint{font-size:11px;line-height:1.4;color:#94a3b8;margin-top:12px;border-top:1px solid #1e2b40;padding-top:9px;}' +
      '#game-hud .hint b{color:#cbd5e1;font-weight:600;}' +
      '#game-hud .hint kbd{background:#1e293b;border:1px solid #334155;border-radius:4px;padding:1px 5px;color:#e2e8f0;font-size:10.5px;font-weight:700;}';
    var st = document.createElement('style'); st.id = 'poc1-hud-style'; st.textContent = css; document.head.appendChild(st);
    var hud = document.createElement('div'); hud.id = 'game-hud';
    hud.innerHTML =
      '<div class="ttl">Patrol window</div>' +
      '<div id="hud-timer">7:00</div>' +
      '<div class="lbl">Zone coverage</div>' +
      '<div id="hud-cov">0 / 0 cells</div>' +
      '<div id="hud-bar"><i></i></div>' +
      '<div class="lbl">Telemetry submitted</div>' +
      '<div id="hud-sub">0 / 10 drones</div>' +
      '<div class="lbl">Proofs → relay</div>' +
      '<div id="hud-prf">0 / 2 swarms</div>' +
      '<div class="lbl">L1 settlement</div>' +
      '<div id="hud-l1">0 / 2 relays</div>' +
      '<div class="hint">Sweep both zones before the window ends.</div>';
    document.body.appendChild(hud);
  }

  function endWindow() {
    cov.active = false;
    if (cov.timer) { clearInterval(cov.timer); cov.timer = 0; }
    W.coverCell('live', 0, 0, 0.0001, 0.0001, 0x000000, 0, 0.60);
    var hud = document.getElementById('game-hud');
    if (hud) {
      var h = hud.querySelector('.hint'), full = cov.scanned >= cov.total;
      if (h) h.innerHTML = full
        ? '<b style="color:#34d399">Zones fully covered.</b> Finalize, prove and report from the Commands panel.'
        : '<b style="color:#f87171">Window closed — ' + cov.scanned + '/' + cov.total + ' cells covered.</b> You can still finalize what you have.';
    }
    // NEXT SLICE: reveal the send-to-L2 → prove → send-to-L1 buttons here.
  }

  function showCmd() {                                                 // independent clickable command legend
    if (document.getElementById('cmd-panel')) return;
    var p = document.createElement('div'); p.id = 'cmd-panel';
    p.innerHTML =
      '<div class="ttl">Commands</div>' +
      '<div class="crow"><button class="cmd prev">A \u25C2</button><button class="cmd next">\u25B8 D</button><span class="cl">pick unit</span></div>' +
      '<div class="crow info"><kbd>\u2191 \u2193 \u2190 \u2192</kbd><span class="cl">fly the selected unit</span></div>' +
      '<button class="cmd row" data-a="scan"><kbd>S</kbd><span class="cl">scan here</span></button>' +
      '<button class="cmd row" data-a="fin"><kbd>T</kbd><span class="cl">finalize telemetry</span></button>' +
      '<button class="cmd row" data-a="prove"><kbd>P</kbd><span class="cl">prove \u2192 relay <em>(leader)</em></span></button>' +
      '<button class="cmd row" data-a="report"><kbd>R</kbd><span class="cl">settle on L1 <em>(relay)</em></span></button>' +
      '<button class="cmd row" data-a="logs"><kbd>C</kbd><span class="cl">node containers</span></button>';
    document.body.appendChild(p);
    var ph = document.getElementById('game-hud'); if (ph) p.style.top = (ph.getBoundingClientRect().bottom + 12) + 'px';
    function go(fn) { return function () { fn(); if (document.activeElement && document.activeElement.blur) document.activeElement.blur(); }; }
    function openLogs() { var id = W.selectedId && W.selectedId(); if (id) openPicker(id); }
    p.querySelector('.prev').onclick = go(function () { cycleSel(-1); });
    p.querySelector('.next').onclick = go(function () { cycleSel(1); });
    var acts = { scan: scanAt, fin: submitTelemetry, prove: proveSwarm, report: reportL1, logs: openLogs };
    var rows = p.querySelectorAll('.row');
    for (var i = 0; i < rows.length; i++) { (function (b) { b.onclick = go(acts[b.getAttribute('data-a')]); })(rows[i]); }
  }

  function startCoverage() {
    if (!cov.keyBound) {
      window.addEventListener('keydown', function (e) {
        if (!cov.started) return;
        if (e.key === 's' || e.key === 'S') { e.preventDefault(); scanAt(); }                 // scan (only while the window is open)
        else if (e.key === 't' || e.key === 'T') { e.preventDefault(); submitTelemetry(); }   // report to swarm leader
        else if (e.key === 'p' || e.key === 'P') { e.preventDefault(); proveSwarm(); }         // leader proves → relay
        else if (e.key === 'r' || e.key === 'R') { e.preventDefault(); reportL1(); }           // relay settles on L1
        else if (e.key === 'd' || e.key === 'D') { e.preventDefault(); cycleSel(1); }          // next unit
        else if (e.key === 'a' || e.key === 'A') { e.preventDefault(); cycleSel(-1); }         // previous unit
      });
      cov.keyBound = true;
    }
    if (W.clearTracks) W.clearTracks();                                         // wipe the L2-delivery beams
    var gc = document.getElementById('game-ctl'); if (gc) gc.remove();          // mission open -> drop the convoy-mission-start card
    var ow = document.getElementById('open-wrap'); if (ow) ow.remove();         // the open-mission step is done → drop its button
    buildGrid();
    pilot.id = null; pilot.idx = -1;
    if (W.select) W.select(null);                                               // drop the commander-D selection
    var d = W.posOf('D') || center();                                           // KEEP the ship-D view we opened from — no big zoom-out
    camTween({ lon: d.lon, lat: d.lat, rad: 7.5, phi: 1.26, theta: 0 }, 1600);
    showHUD(); showCmd();
    cov.timeLeft = 420; cov.active = true; cov.started = true; updateHUD();
    cov.timer = setInterval(function () {
      cov.timeLeft--; if (cov.timeLeft <= 0) { cov.timeLeft = 0; endWindow(); } updateHUD();
    }, 1000);
    liveLoop();
  }

  // ── sequence ────────────────────────────────────────────────────────────────
  function begin() {
    homes = W.allUnits().map(function (u) {
      return { key: u.key, id: u.id, lon: u.lon, lat: u.lat };           // sea start snapshot
    });
    gatherAtFactory();                                                    // everyone on the DEVOPS node
    var f = W.factoryPos;
    if (W.view) W.view({ lon: f.lon, lat: f.lat, rad: 70, phi: 0.95 });   // close on the factory
    else if (W.focus) W.focus(f.lon, f.lat, 70);
    injectUI();
    installLogViewerKeys();                                               // C → container-log viewer
  }

  // ── control bridge: talk to serve.py (/api/bringup, /api/exec, /api/stream) ──
  var logBox = null;
  function openLogPanel(title) {
    if (!logBox) {
      var p = document.createElement('div'); p.id = 'game-log';
      p.innerHTML = '<div class="lgh"><span class="lgt"></span>' +
        '<button class="lgx" title="hide">×</button></div><div class="lgb"></div>';
      document.body.appendChild(p);
      p.querySelector('.lgx').addEventListener('click', function () { p.style.display = 'none'; });
      logBox = p;
    }
    logBox.style.display = 'block';
    logBox.querySelector('.lgt').textContent = title || 'Convoy — live log';
    return logBox.querySelector('.lgb');
  }
  function logLine(body, text, err) {
    var d = document.createElement('div');
    d.className = 'lgl' + (err ? ' err' : '');
    d.textContent = text;
    body.appendChild(d);
    while (body.childNodes.length > 500) body.removeChild(body.firstChild);
    body.scrollTop = body.scrollHeight;
  }
  function parseSSE(block) {                        // "event: x\ndata: y" → {kind,text}
    var kind = 'message', data = [];
    block.split('\n').forEach(function (l) {
      if (l.indexOf('event:') === 0) kind = l.slice(6).trim();
      else if (l.indexOf('data:') === 0) data.push(l.slice(5).replace(/^ /, ''));
    });
    return { kind: kind, text: data.join('\n') };
  }
  function streamSSE(url, onEvent) {                // fetch-based SSE (no auto-reconnect)
    return fetch(url).then(function (resp) {
      var reader = resp.body.getReader(), dec = new TextDecoder(), buf = '';
      return (function pump() {
        return reader.read().then(function (r) {
          if (r.done) return;
          buf += dec.decode(r.value, { stream: true });
          var parts = buf.split('\n\n'); buf = parts.pop();
          parts.forEach(function (blk) { if (blk.trim()) onEvent(parseSSE(blk)); });
          return pump();
        });
      })();
    });
  }
  // run ONE whitelisted node action on-chain; returns {ok,code,out,cmd}
  function execNode(node, action, args) {
    return fetch('/api/exec', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ node: node, action: action, args: args || [] })
    }).then(function (r) { return r.json(); })
      .then(function (res) { return (res && res.async && res.job) ? pollJob(res.job) : res; });
  }
  function pollJob(key) {                                               // wait for a detached long action (T/P/R)
    return new Promise(function (resolve) {
      (function tick() {
        fetch('/api/job?key=' + encodeURIComponent(key))
          .then(function (r) { return r.json(); })
          .then(function (j) { if (j && j.status === 'done') resolve(j); else setTimeout(tick, 2000); })
          .catch(function () { setTimeout(tick, 2000); });
      })();
    });
  }
  // a cast revert slips past the script's exit code (it's piped), so sniff the text
  function looksReverted(out) {
    return /reverted|Error\(|Failed to estimate gas/.test(out || '') && !/already opened/.test(out || '');
  }
  function logOut(body, tag, out) {
    var err = looksReverted(out);
    (out || '').split('\n').forEach(function (l) { if (l.trim()) logLine(body, tag + l, err); });
    return err;
  }
  function gameLog(tag, rr) {                                        // route one exec result to the bottom-left panel
    var body = openLogPanel('Convoy — live mission log');
    if (rr && typeof rr.out === 'string' && rr.out.trim()) logOut(body, tag, rr.out);
    else logLine(body, tag + (rr && rr.ok === false ? '(failed — see container log)' : 'done'), !(rr && rr.ok));
  }

  // ── live container-log viewer: C on a selected unit → pick → W/X move → Enter opens ──
  var picker = null, pickIdx = 0, pickItems = [], clogN = 0;

  function titleFor(id) {                                              // derived from the id — no demo data
    if (/^[A-F]$/.test(id)) return 'Ship ' + id;
    if (/^[ab]1$/.test(id)) return 'Drone ' + id + ' · ' + (id[0] === 'a' ? 'Alpha' : 'Bravo') + ' leader';
    if (/^[ab][2-5]$/.test(id)) return 'Drone ' + id + ' · ' + (id[0] === 'a' ? 'Alpha' : 'Bravo') + ' follower';
    if (id === 'DEVOPS') return 'DevOps factory';
    if (id === 'HVU') return 'High-value unit';
    return id;
  }
  function closePicker() { if (picker) { picker.remove(); picker = null; } }
  function highlightPick() {
    if (!picker) return;
    var els = picker.querySelectorAll('.cp-i');
    els.forEach(function (el, i) { el.classList.toggle('sel', i === pickIdx); });
    if (els[pickIdx]) els[pickIdx].scrollIntoView({ block: 'nearest' });
  }
  function movePick(d) {
    if (!pickItems.length) return;
    pickIdx = (pickIdx + d + pickItems.length) % pickItems.length;
    highlightPick();
  }
  function openPicker(id) {
    // the real list comes straight from the bridge (docker ps), NOT the demo
    fetch('/api/containers?unit=' + encodeURIComponent(id))
      .then(function (r) { return r.json(); })
      .then(function (data) {
        var items = (data && data.containers) || [];
        if (!items.length) return;                                       // nothing running for this unit
        closePicker();
        pickItems = items.map(function (c) { return { name: c.name, desc: c.role || '' }; });
        pickIdx = 0;
        var rows = pickItems.map(function (c, i) {
          return '<div class="cp-i' + (i === 0 ? ' sel' : '') + '" data-i="' + i + '">' +
                 '<div class="nm">' + c.name + '</div><div class="ds">' + c.desc + '</div></div>';
        }).join('');
        var p = document.createElement('div'); p.id = 'ctr-pick';
        p.innerHTML =
          '<div class="cph"><div class="cpt">' + titleFor(id) + '</div>' +
          '<div class="cpn">' + pickItems.length + ' live containers · press Enter for logs</div></div>' +
          '<div class="cpl">' + rows + '</div>' +
          '<div class="cpf"><kbd>W</kbd>/<kbd>X</kbd> move · <kbd>Enter</kbd> open logs · <kbd>Esc</kbd> close</div>';
        document.body.appendChild(p);
        p.querySelectorAll('.cp-i').forEach(function (el) {
          el.addEventListener('click', function () {
            pickIdx = +el.getAttribute('data-i'); highlightPick();
            openContainerLog(pickItems[pickIdx].name, pickItems[pickIdx].desc);
          });
        });
        picker = p;
      })
      .catch(function () {});
  }

  function clogLine(body, text, err) {
    var d = document.createElement('div'); d.className = 'cll' + (err ? ' err' : '');
    d.textContent = text; body.appendChild(d);
    while (body.childNodes.length > 800) body.removeChild(body.firstChild);
    body.scrollTop = body.scrollHeight;
  }
  function makeDraggable(win, handle) {
    var sx, sy, ox, oy, drag = false;
    function mv(e) {
      if (!drag) return;
      win.style.left = (ox + e.clientX - sx) + 'px';
      win.style.top = (oy + e.clientY - sy) + 'px';
      win.style.right = 'auto'; win.style.bottom = 'auto';
    }
    function up() { drag = false; document.removeEventListener('mousemove', mv); document.removeEventListener('mouseup', up); }
    handle.addEventListener('mousedown', function (e) {
      if (e.target.classList.contains('clx')) return;
      drag = true; sx = e.clientX; sy = e.clientY;
      var r = win.getBoundingClientRect(); ox = r.left; oy = r.top;
      e.preventDefault();
      document.addEventListener('mousemove', mv); document.addEventListener('mouseup', up);
    });
  }
  function openContainerLog(name, desc) {
    clogN++;
    var win = document.createElement('div'); win.className = 'clog';
    win.style.left = (70 + (clogN % 6) * 28) + 'px';
    win.style.top = (96 + (clogN % 6) * 28) + 'px';
    win.innerHTML =
      '<div class="clh"><span class="clt" title="' + (desc || '') + '">' + name + '</span>' +
      '<button class="clx" title="close">×</button></div><div class="clb"></div>';
    document.body.appendChild(win);
    var body = win.querySelector('.clb');
    clogLine(body, '[logs] streaming ' + name + ' …', false);
    var ctrl = new AbortController();
    fetch('/api/stream?name=' + encodeURIComponent(name) + '&tail=80', { signal: ctrl.signal })
      .then(function (resp) {
        var reader = resp.body.getReader(), dec = new TextDecoder(), buf = '';
        return (function pump() {
          return reader.read().then(function (r) {
            if (r.done) { clogLine(body, '[stream ended]', true); return; }
            buf += dec.decode(r.value, { stream: true });
            var parts = buf.split('\n\n'); buf = parts.pop();
            parts.forEach(function (blk) {
              if (!blk.trim()) return;
              var ev = parseSSE(blk);
              if (ev.text) clogLine(body, ev.text, /error|revert|panic|FAILED|No such container/i.test(ev.text));
            });
            return pump();
          });
        })();
      })
      .catch(function (e) { if (!ctrl.signal.aborted) clogLine(body, '[stream closed] ' + e, true); });
    win.querySelector('.clx').addEventListener('click', function () { ctrl.abort(); win.remove(); });
    makeDraggable(win, win.querySelector('.clh'));
  }

  // capture-phase keys: beat the engine's own C/Enter/arrow handlers for the viewer
  function installLogViewerKeys() {
    window.addEventListener('keydown', function (e) {
      function stop() { e.preventDefault(); e.stopImmediatePropagation(); }
      var k = e.key;
      if (picker) {
        if (k === 'w' || k === 'W') { movePick(-1); stop(); }
        else if (k === 'x' || k === 'X') { movePick(1); stop(); }
        else if (k === 'Enter') { var c = pickItems[pickIdx]; closePicker(); if (c) openContainerLog(c.name, c.desc); stop(); }
        else if (k === 'Escape' || k === 'c' || k === 'C') { closePicker(); stop(); }
        return;
      }
      if (k === 'c' || k === 'C') {
        var id = W.selectedId && W.selectedId();
        if (id) { openPicker(id); stop(); }                              // bridge decides if it has containers
      }
    }, true);
  }

  // the gold ① button: run the real factory bring-up, stream its logs live
  function provisionAtFactory(bSetup, onDone) {
    bSetup.disabled = true; bSetup.textContent = '⏳ Provisioning…';
    var body = openLogPanel('Factory — provisioning the convoy (dockside)');
    streamSSE('/api/bringup', function (ev) {
      if (ev.kind === 'done') {
        logLine(body, '✓ convoy provisioned + registered — watchers held, ready to launch', false);
        onDone();
      } else if (ev.kind === 'error') {
        logLine(body, '✗ ' + ev.text, true);
        bSetup.disabled = false; bSetup.textContent = '① Set up at the factory (retry)';
      } else if (ev.text) {
        logLine(body, ev.text, false);
      }
    }).catch(function (e) {
      logLine(body, '✗ bring-up stream error: ' + e, true);
      bSetup.disabled = false; bSetup.textContent = '① Set up at the factory (retry)';
    });
  }

  function injectUI() {
    var css =
      '#game-ctl{position:fixed;right:18px;bottom:18px;z-index:14;width:300px;' +
      'font-family:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;' +
      'background:rgba(6,12,22,0.72);border:1px solid #3a2f12;border-radius:12px;' +
      'padding:16px 16px 14px;backdrop-filter:blur(5px);box-shadow:0 14px 40px rgba(2,8,20,.55);' +
      'transition:opacity .4s ease;}' +
      '#game-ctl .ttl{font-size:11px;letter-spacing:1.4px;text-transform:uppercase;color:#fbbf24;font-weight:700;margin-bottom:12px;}' +
      '#game-ctl .step{margin-bottom:12px;}#game-ctl .step:last-child{margin-bottom:0;}' +
      '#game-ctl button{display:block;width:100%;cursor:pointer;text-align:left;font-size:14px;font-weight:600;color:#fde68a;' +
      'background:linear-gradient(180deg,rgba(245,158,11,.16),rgba(245,158,11,.06));' +
      'border:1px solid #b45309;border-radius:9px;padding:11px 13px;' +
      'transition:transform .12s ease,box-shadow .12s ease,border-color .12s ease,opacity .2s,color .2s;}' +
      '#game-ctl button:hover:not(:disabled){transform:translateY(-2px);border-color:#f59e0b;' +
      'box-shadow:0 8px 24px rgba(245,158,11,.25),0 0 0 1px rgba(245,158,11,.4);}' +
      '#game-ctl button:disabled{cursor:default;}' +
      '#game-ctl button.wait{opacity:.4;filter:saturate(.5);cursor:not-allowed;}' +
      '#game-ctl button.done{color:#34d399;border-color:#14543e;' +
      'background:linear-gradient(180deg,rgba(16,84,62,.3),rgba(16,84,62,.12));cursor:default;}' +
      '#game-tear{position:fixed;top:18px;right:18px;z-index:20;' +
      'font-family:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;font-size:13px;font-weight:600;' +
      'padding:9px 15px;border-radius:9px;cursor:pointer;color:#fca5a5;' +
      'background:linear-gradient(180deg,rgba(127,29,29,.42),rgba(127,29,29,.22));border:1px solid #7f1d1d;' +
      'box-shadow:0 10px 30px rgba(127,29,29,.3);transition:all .18s;}' +
      '#game-tear:hover:not(:disabled){color:#fee2e2;border-color:#b91c1c;transform:translateY(-1px);' +
      'background:linear-gradient(180deg,rgba(153,27,27,.6),rgba(127,29,29,.32));box-shadow:0 12px 34px rgba(153,27,27,.42);}' +
      '#game-tear:disabled{opacity:.6;cursor:default;}' +
      '#game-ctl .cap{font-size:11.5px;line-height:1.4;color:#94a3b8;margin:5px 2px 0;}' +
      '#game-ctl .cap b{color:#cbd5e1;font-weight:500;}' +
      /* independent clickable Commands panel — right edge, between patrol window and mission card */
      '#cmd-panel{position:fixed;right:18px;top:320px;z-index:15;width:210px;' +
      'font-family:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;' +
      'background:rgba(6,12,22,0.72);border:1px solid #1e3250;border-radius:12px;' +
      'padding:13px 13px 12px;backdrop-filter:blur(5px);box-shadow:0 14px 40px rgba(2,8,20,.5);}' +
      '#cmd-panel .ttl{font-size:10.5px;letter-spacing:1.3px;text-transform:uppercase;color:#7dd3fc;font-weight:700;margin-bottom:8px;}' +
      '#cmd-panel .crow{display:flex;align-items:center;gap:8px;margin-bottom:7px;}' +
      '#cmd-panel .crow.info{color:#94a3b8;font-size:11px;padding:1px 0 5px;}' +
      '#cmd-panel .cl{font-size:11.5px;color:#cbd5e1;}' +
      '#cmd-panel .cl em{color:#7a8aa0;font-style:normal;font-size:10.5px;}' +
      '#cmd-panel button.cmd{cursor:pointer;background:rgba(30,41,59,.5);border:1px solid #334155;border-radius:7px;' +
      'color:#e2e8f0;font-weight:700;font-size:12px;padding:4px 0;transition:transform .12s,border-color .12s,background .12s;}' +
      '#cmd-panel button.row{display:flex;align-items:center;gap:9px;width:100%;text-align:left;padding:6px 10px;margin-bottom:5px;font-weight:600;}' +
      '#cmd-panel button.row:last-child{margin-bottom:0;}' +
      '#cmd-panel button.cmd:hover{border-color:#38bdf8;background:rgba(56,189,248,.14);transform:translateY(-1px);}' +
      '#cmd-panel .prev,#cmd-panel .next{flex:0 0 auto;min-width:42px;}' +
      '#cmd-panel kbd{background:#1e293b;border:1px solid #334155;border-radius:4px;padding:1px 6px;color:#e2e8f0;font-size:11px;font-weight:700;flex:0 0 auto;}' +
      '#cmd-panel button.row kbd{pointer-events:none;}' +
      '#cmd-panel .crow.info.sub{margin-top:9px;padding-top:9px;border-top:1px solid #1e2b40;font-size:10.5px;color:#7a8aa0;flex-wrap:wrap;gap:5px;}' +
      '#cmd-panel .crow.info.sub em{color:#64748b;font-style:normal;font-size:10px;width:100%;margin-top:2px;}' +
      /* floating open-mission button beside commander D */
      '#open-wrap{position:fixed;z-index:15;transform:translateY(-50%);transition:opacity .3s ease;width:210px;opacity:0;' +
      'font-family:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;}' +
      '#open-btn{cursor:pointer;font-size:14px;font-weight:600;color:#fde68a;width:100%;text-align:left;' +
      'background:linear-gradient(180deg,rgba(245,158,11,.22),rgba(245,158,11,.08));' +
      'border:1px solid #d97706;border-radius:9px;padding:9px 13px;box-shadow:0 6px 20px rgba(245,158,11,.3);' +
      'transition:transform .12s ease,box-shadow .12s ease,border-color .12s ease,color .2s;}' +
      '#open-btn:hover:not(:disabled){transform:translateY(-2px);border-color:#f59e0b;box-shadow:0 10px 28px rgba(245,158,11,.4);}' +
      '#open-btn:disabled{cursor:default;}' +
      '#open-btn.done{color:#34d399;border-color:#14543e;background:linear-gradient(180deg,rgba(16,84,62,.35),rgba(16,84,62,.12));}' +
      '#open-wrap .ocap{margin-top:6px;font-size:11px;line-height:1.35;color:#cbd5e1;' +
      'background:rgba(6,12,22,0.72);border:1px solid #1e3a5f;border-radius:7px;padding:5px 8px;backdrop-filter:blur(4px);}' +
      '#open-wrap .ocap b{color:#fde68a;font-weight:600;}' +
      /* live log panel — real bring-up / node output streamed into the game */
      '#game-log{position:fixed;left:18px;bottom:18px;z-index:16;width:440px;max-width:44vw;' +
      'font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;' +
      'background:rgba(4,8,16,0.86);border:1px solid #1e2a3f;border-radius:10px;' +
      'box-shadow:0 14px 40px rgba(2,8,20,.6);backdrop-filter:blur(5px);display:none;overflow:hidden;}' +
      '#game-log .lgh{display:flex;align-items:center;justify-content:space-between;' +
      'padding:8px 11px;border-bottom:1px solid #16202f;background:rgba(10,18,30,.7);}' +
      '#game-log .lgt{font-size:11px;letter-spacing:.6px;text-transform:uppercase;color:#7dd3fc;font-weight:700;}' +
      '#game-log .lgx{cursor:pointer;background:none;border:none;color:#64748b;font-size:16px;line-height:1;padding:0 2px;}' +
      '#game-log .lgx:hover{color:#e2e8f0;}' +
      '#game-log .lgb{max-height:230px;overflow-y:auto;padding:8px 11px;font-size:11px;line-height:1.5;color:#cbd5e1;}' +
      '#game-log .lgl{white-space:pre-wrap;word-break:break-word;}' +
      '#game-log .lgl.err{color:#f87171;}' +
      /* container picker — press C on a selected unit */
      '#ctr-pick{position:fixed;z-index:18;left:50%;top:16%;transform:translateX(-50%);width:430px;max-width:90vw;' +
      'font-family:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;' +
      'background:rgba(6,12,22,0.93);border:1px solid #27405f;border-radius:12px;' +
      'box-shadow:0 18px 50px rgba(2,8,20,.7);backdrop-filter:blur(6px);overflow:hidden;}' +
      '#ctr-pick .cph{padding:10px 13px;border-bottom:1px solid #16202f;background:rgba(10,18,30,.8);}' +
      '#ctr-pick .cpt{font-size:12px;font-weight:700;color:#7dd3fc;}' +
      '#ctr-pick .cpn{font-size:10.5px;color:#64748b;margin-top:2px;}' +
      '#ctr-pick .cpl{max-height:52vh;overflow-y:auto;padding:5px;}' +
      '#ctr-pick .cp-i{padding:8px 10px;border-radius:7px;cursor:pointer;}' +
      '#ctr-pick .cp-i .nm{font-family:ui-monospace,Menlo,Consolas,monospace;font-size:12px;color:#cbd5e1;}' +
      '#ctr-pick .cp-i .ds{font-size:10.5px;color:#7a8aa0;margin-top:1px;}' +
      '#ctr-pick .cp-i.sel{background:linear-gradient(180deg,rgba(56,189,248,.18),rgba(56,189,248,.06));' +
      'box-shadow:inset 0 0 0 1px rgba(56,189,248,.5);}' +
      '#ctr-pick .cp-i.sel .nm{color:#e0f2fe;}' +
      '#ctr-pick .cpf{padding:7px 13px;border-top:1px solid #16202f;font-size:10.5px;color:#64748b;}' +
      '#ctr-pick kbd{background:#1e293b;border:1px solid #334155;border-radius:4px;padding:0 5px;color:#cbd5e1;font-size:10px;}' +
      /* floating live-log windows — drag the header, resize from the corner */
      '.clog{position:fixed;z-index:19;width:470px;height:300px;min-width:260px;min-height:140px;' +
      'display:flex;flex-direction:column;resize:both;overflow:hidden;' +
      'font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;' +
      'background:rgba(4,8,16,0.94);border:1px solid #1e2a3f;border-radius:10px;box-shadow:0 16px 46px rgba(2,8,20,.7);}' +
      '.clog .clh{flex:0 0 auto;display:flex;align-items:center;justify-content:space-between;cursor:move;' +
      'padding:7px 10px;border-bottom:1px solid #16202f;background:rgba(10,18,30,.85);}' +
      '.clog .clt{font-size:11px;font-weight:700;color:#7dd3fc;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;}' +
      '.clog .clx{cursor:pointer;background:none;border:none;color:#64748b;font-size:15px;line-height:1;padding:0 4px;}' +
      '.clog .clx:hover{color:#e2e8f0;}' +
      '.clog .clb{flex:1 1 auto;overflow-y:auto;padding:7px 10px;font-size:11px;line-height:1.5;color:#b8c6d8;}' +
      '.clog .cll{white-space:pre-wrap;word-break:break-word;}' +
      '.clog .cll.err{color:#f87171;}';
    var st = document.createElement('style');
    st.id = 'poc1-game-style'; st.textContent = css;
    document.head.appendChild(st);

    var ctl = document.createElement('div');
    ctl.id = 'game-ctl';
    ctl.innerHTML =
      '<div class="ttl">Convoy — mission start</div>' +
      '<div class="step">' +
        '<button id="btn-setup">① Set up at the factory</button>' +
        '<div class="cap">Provision keys, contracts &amp; missions at the <b>DEVOPS</b> node — dockside.</div>' +
      '</div>' +
      '<div class="step">' +
        '<button id="btn-launch" class="wait" disabled>② Launch to sea</button>' +
        '<div class="cap">Send the convoy from the factory to its <b>start positions</b>.</div>' +
      '</div>';
    document.body.appendChild(ctl);

    var bSetup = ctl.querySelector('#btn-setup');
    var bLaunch = ctl.querySelector('#btn-launch');

    // standalone red Teardown, top-right — tears the convoy down, then back to the menu
    var bTear = document.createElement('button');
    bTear.id = 'game-tear';
    bTear.textContent = '⏻ Teardown';
    document.body.appendChild(bTear);
    bTear.addEventListener('click', function () {
      if (bTear.disabled) return;
      if (!window.confirm('Tear down the whole convoy (containers + volumes) and return to the menu?')) return;
      bTear.disabled = true; bTear.textContent = '⏳ Tearing down…';
      var body = openLogPanel('Teardown — clearing the convoy');
      streamSSE('/api/teardown', function (ev) {
        if (ev.kind === 'done') {
          logLine(body, '✓ convoy torn down — returning to the menu…', false);
          setTimeout(function () { location.reload(); }, 1300);         // fresh load = the mode menu
        } else if (ev.kind === 'error') {
          logLine(body, '✗ ' + ev.text, true);
          bTear.disabled = false; bTear.textContent = '⏻ Teardown';
        } else if (ev.text) {
          logLine(body, ev.text, false);
        }
      }).catch(function (e) {
        logLine(body, '✗ teardown stream error: ' + e, true);
        bTear.disabled = false; bTear.textContent = '⏻ Teardown';
      });
    });

    function markProvisioned() {
      bSetup.disabled = true; bSetup.classList.add('done');
      bSetup.textContent = '✓ Factory provisioned';
      bLaunch.disabled = false; bLaunch.classList.remove('wait');
    }
    bSetup.addEventListener('click', function () {
      if (bSetup.disabled) return;
      provisionAtFactory(bSetup, markProvisioned);                        // REAL bring-up via the bridge
    });
    // if a convoy is already at sea (provisioned earlier), skip to launch
    fetch('/api/status').then(function (r) { return r.json(); }).then(function (s) {
      if (s && s.commander) markProvisioned();
    }).catch(function () {});

    bLaunch.addEventListener('click', function () {
      if (bLaunch.disabled) return;
      bLaunch.disabled = true;
      bLaunch.textContent = '→ Launching…';
      var c = center();
      camTween({ lon: c.lon, lat: c.lat, rad: 150, phi: 0.75 }, 2600);
      disperse(2600, function () {
        bLaunch.classList.add('done');
        bLaunch.textContent = '✓ Convoy on station';
        showOpenMission();                                                // → step ③
      });
    });
  }

  // ── step ③: gold "Open mission" button pinned beside commander D ────────────
  function showOpenMission() {
    var d = W.posOf('D') || center();
    // drop onto commander D's bridge: close in, low angle, looking NORTH toward
    // the zones (theta 0 = camera due south of D). rad < ~10 keeps the camera
    // BETWEEN D and the DEVOPS factory (9.6u further south) so cristo stays behind.
    camTween({ lon: d.lon, lat: d.lat, rad: 7.5, phi: 1.26, theta: 0 }, 2200);
    if (W.select) W.select('D');

    var wrap = document.createElement('div');
    wrap.id = 'open-wrap';
    wrap.innerHTML =
      '<button id="open-btn">⚓ Open mission</button>' +
      '<div class="ocap">Commander <b>D</b> broadcasts the open-mission order to the fleet.</div>';
    document.body.appendChild(wrap);

    var ob = wrap.querySelector('#open-btn');
    var opened = false;
    ob.addEventListener('click', function () {
      if (opened) return; opened = true;
      ob.disabled = true; ob.textContent = '→ Broadcasting…';
      var body = openLogPanel('Commander D — open mission (L1→L2)');
      // fire the REAL openMission for BOTH swarms on-chain, then play the cinematic
      execNode('convoy-commander', 'open-mission', ['1'])
        .then(function (r1) {
          var e1 = logOut(body, '[mission 1] ', r1.out);
          return execNode('convoy-commander', 'open-mission', ['2']).then(function (r2) {
            var e2 = logOut(body, '[mission 2] ', r2.out);
            return e1 || e2;
          });
        })
        .then(function (reverted) {
          if (reverted) {
            logLine(body, '✗ open-mission reverted — see the log above', true);
            ob.disabled = false; opened = false; ob.textContent = '⚓ Open mission (retry)';
            return;
          }
          logLine(body, '✓ open-mission sent — L1→L2 reaching both leaders', false);
          openMissionBeams(1600, function () {                         // now the cinematic
            ob.classList.add('done'); ob.textContent = '✓ Mission opened';
            setTimeout(function () { deliverToL2(startCoverage); }, 700);  // L1→L2 → leaders → patrol window
          });
        })
        .catch(function (err) {
          logLine(body, '✗ open-mission failed: ' + err, true);
          ob.disabled = false; opened = false; ob.textContent = '⚓ Open mission (retry)';
        });
    });

    // pin the button beside ship D every frame (engine screenOf projection)
    (function track() {
      if (!document.body.contains(wrap)) return;                      // removed once the patrol opens → stop the loop
      requestAnimationFrame(track);
      if (!W.screenOf) { wrap.style.opacity = '1'; wrap.style.left = '50%'; wrap.style.top = '50%'; return; }
      var s = W.screenOf('D');
      if (!s || !s.visible) { wrap.style.opacity = '0'; return; }
      wrap.style.opacity = '1';
      wrap.style.left = (s.x + 26) + 'px';
      wrap.style.top = (s.y - 14) + 'px';
    })();
  }

  // ── DualSense / gamepad control (controller → browser → game) ───────────────
  //   Keyboard stays; this is a PARALLEL input feeding the SAME action functions.
  //   Browser 'standard' indices (fixed by Chrome): 0=×Cross 1=○Circle 2=□Square
  //   3=△Triangle 4=L1 5=R1 6=L2 7=R2 8=Create 9=Options 10=L3 11=R3
  //   12=Dpad↑ 13=Dpad↓ 14=Dpad← 15=Dpad→ 16=PS 17=Touchpad ; axes0/1=left stick
  function startPad() {
    if (window.__convoyPad) return; window.__convoyPad = true;
    var prev = [], DZ = 0.35;
    var arrow = { ArrowUp: false, ArrowDown: false, ArrowLeft: false, ArrowRight: false };
    function edge(gp, i) { var p = !!(gp.buttons[i] && gp.buttons[i].pressed), was = prev[i]; prev[i] = p; return p && !was; }
    function setArrow(key, on) { if (arrow[key] === on) return; arrow[key] = on; window.dispatchEvent(new KeyboardEvent(on ? 'keydown' : 'keyup', { key: key, bubbles: true })); }
    function clickBtn(id) { var b = document.getElementById(id); if (b && !b.disabled) b.click(); }
    (function poll() {
      requestAnimationFrame(poll);
      var pads = navigator.getGamepads ? navigator.getGamepads() : [], gp = null;
      for (var i = 0; i < pads.length; i++) { if (pads[i]) { gp = pads[i]; break; } }
      if (!gp) { if (W.setFlyScale) W.setFlyScale(1); return; }
      // compute all edges every frame (keeps prev fresh so held buttons never stale-fire)
      var eSq = edge(gp, 2), eTr = edge(gp, 3), eCi = edge(gp, 1), eCr = edge(gp, 0),
          eL1 = edge(gp, 4), eR1 = edge(gp, 5), eOpt = edge(gp, 9),
          eUp = edge(gp, 12), eDn = edge(gp, 13), eLf = edge(gp, 14),
          ePS = edge(gp, 16), eTP = edge(gp, 17);
      // play actions — gated on cov.started, mirroring the keyboard play handler
      if (cov.started) {
        if (eSq) scanAt();            // □ Square   → Scan (S)
        if (eTr) submitTelemetry();   // △ Triangle → Finalize (T)
        if (eCi) proveSwarm();        // ○ Circle   → Prove (P)
        if (eCr) reportL1();          // × Cross    → Report (R)
        if (eL1) cycleSel(-1);        // L1 → previous unit (A)
        if (eR1) cycleSel(1);         // R1 → next unit (D)
      }
      // containers viewer (any time a unit is selected)
      if (eOpt) { if (picker) closePicker(); else { var sid = W.selectedId && W.selectedId(); if (sid) openPicker(sid); } }  // Options → C
      if (picker) {
        if (eUp) movePick(-1);        // D-pad ↑ → W
        if (eDn) movePick(1);         // D-pad ↓ → X
        if (eLf) { var c = pickItems[pickIdx]; closePicker(); if (c) openContainerLog(c.name, c.desc); }  // D-pad ← → Enter
      }
      // commander gold buttons (click the DOM button if present + enabled)
      if (ePS) clickBtn('open-btn');  // PS       → Open mission
      if (eTP) clickBtn('adv-btn');   // Touchpad → Advance
      // left stick → fly (synthetic Arrow events into the engine's keys loop)
      var ax = gp.axes, x = ax[0] || 0, y = ax[1] || 0;
      setArrow('ArrowUp', y < -DZ); setArrow('ArrowDown', y > DZ);
      setArrow('ArrowLeft', x < -DZ); setArrow('ArrowRight', x > DZ);
      // L2/R2 → fly throttle (R2 faster up to 6×, L2 slower to ~0.15×, neutral 1×)
      var r2 = gp.buttons[7] ? gp.buttons[7].value : 0, l2 = gp.buttons[6] ? gp.buttons[6].value : 0;
      if (W.setFlyScale) W.setFlyScale(1 + r2 * 5 - l2 * 0.85);
    })();
  }
  window.addEventListener('gamepadconnected', function (e) { console.log('[pad] connected:', e.gamepad.id); });
})();
