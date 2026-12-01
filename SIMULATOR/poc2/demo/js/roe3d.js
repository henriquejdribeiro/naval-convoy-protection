(function () {
  const T = THREE, VEN = '/world/js/vendor/', M = VEN + 'models/', world = document.getElementById('world');

  const renderer = new T.WebGLRenderer({ antialias: true });
  renderer.setPixelRatio(Math.min(devicePixelRatio, 2)); renderer.setSize(innerWidth, innerHeight);
  renderer.toneMapping = T.ACESFilmicToneMapping; renderer.toneMappingExposure = 0.5;
  world.appendChild(renderer.domElement);
  const scene = new T.Scene();
  const camera = new T.PerspectiveCamera(55, innerWidth / innerHeight, 0.05, 80000);

  // ── ocean + sky + sun (PoC1 base) ──────────────────────
  const sun = new T.Vector3();
  scene.add(new T.AmbientLight(0x6a7a94, 0.55));
  const dir = new T.DirectionalLight(0xffffff, 1.0); scene.add(dir);
  let water = null;
  if (T.Water) {
    water = new T.Water(new T.PlaneGeometry(60000, 60000), {
      textureWidth: 512, textureHeight: 512,
      waterNormals: new T.TextureLoader().load(VEN + 'waternormals.jpg', t => { t.wrapS = t.wrapT = T.RepeatWrapping; }),
      sunDirection: new T.Vector3(), sunColor: 0xffffff, waterColor: 0x0a3550, distortionScale: 3.7, fog: false
    });
    water.rotation.x = -Math.PI / 2; scene.add(water);
  }
  if (T.Sky) {
    const sky = new T.Sky(); sky.scale.setScalar(60000); scene.add(sky);
    const u = sky.material.uniforms;
    u['turbidity'].value = 10; u['rayleigh'].value = 2; u['mieCoefficient'].value = 0.005; u['mieDirectionalG'].value = 0.8;
    sun.setFromSphericalCoords(1, T.MathUtils.degToRad(90 - 22), T.MathUtils.degToRad(165));
    u['sunPosition'].value.copy(sun);
    if (water) water.material.uniforms['sunDirection'].value.copy(sun).normalize();
    dir.position.copy(sun).multiplyScalar(1000);
    try { scene.environment = new T.PMREMGenerator(renderer).fromScene(sky).texture; } catch (e) { console.warn('PMREM skipped', e); }
  } else { sun.set(0.4, 0.7, 0.3); dir.position.copy(sun).multiplyScalar(1000); }

  function label(text, color) {
    const f = 44, pad = 12, c = document.createElement('canvas'), x = c.getContext('2d');
    x.font = `700 ${f}px system-ui, sans-serif`;
    c.width = Math.ceil(x.measureText(text).width) + pad * 2; c.height = f + pad * 2;
    x.font = `700 ${f}px system-ui, sans-serif`; x.fillStyle = color || '#e2e8f0'; x.textBaseline = 'middle';
    x.fillText(text, pad, c.height / 2);
    const tex = new T.CanvasTexture(c); tex.minFilter = T.LinearFilter;
    const sp = new T.Sprite(new T.SpriteMaterial({ map: tex, transparent: true, depthTest: false, depthWrite: false }));
    const h = 9; sp.scale.set(h * (c.width / c.height), h, 1); return sp;
  }
  const loader = T.GLTFLoader ? new T.GLTFLoader() : null;
  function node(name, pos, color, size, file, rotY, lift) {
    const g = new T.Group(); g.position.copy(pos); scene.add(g);
    const sph = new T.Mesh(new T.SphereGeometry(Math.max(2, size * 0.22), 18, 14), new T.MeshStandardMaterial({ color, emissive: color, emissiveIntensity: 0.5, roughness: 0.4 }));
    g.add(sph);
    const lb = label(name); lb.position.set(0, size * 0.7 + 6, 0); g.add(lb);
    if (file && loader) loader.load(M + file, gltf => {
      const m = gltf.scene, box = new T.Box3().setFromObject(m), sz = new T.Vector3(), ctr = new T.Vector3();
      box.getSize(sz); box.getCenter(ctr);
      const sc = size / (Math.max(sz.x, sz.y, sz.z) || 1); m.scale.setScalar(sc);
      m.position.set(-ctr.x * sc, -ctr.y * sc + (lift || 0), -ctr.z * sc);
      if (rotY != null) m.rotation.y = rotY; sph.visible = false; g.add(m);
    }, undefined, err => console.warn('[roe] model failed:', file, err));
    return g;
  }

  // ── asset + the two RoE spheres ────────────────────────
  const ASSET = new T.Vector3(0, 0, 0), R_EXCL = 150, R_DET = 360;
  function wireSphere(r, color, op) {
    const m = new T.Mesh(new T.SphereGeometry(r, 40, 28), new T.MeshBasicMaterial({ color, wireframe: true, transparent: true, opacity: op }));
    m.position.copy(ASSET); scene.add(m); return m;
  }
  function groundRing(r, color, op) {
    const m = new T.Mesh(new T.RingGeometry(r - 0.8, r + 0.8, 128), new T.MeshBasicMaterial({ color, transparent: true, opacity: op, side: T.DoubleSide }));
    m.rotation.x = -Math.PI / 2; m.position.y = 0.3; scene.add(m); return m;
  }
  // outer = detector sensing limit (green) · inner = exclusion / engagement envelope (blue→red)
  const detSphere = wireSphere(R_DET, 0x22c55e, 0.05), detRing = groundRing(R_DET, 0x22c55e, 0.20);
  const sphere = wireSphere(R_EXCL, 0x38bdf8, 0.09), ring = groundRing(R_EXCL, 0x38bdf8, 0.40);

  // ── actors (kept as vars so the comm-beams can address them) ──
  const c1 = node('COALITION 1', new T.Vector3(-96, 2, 44), 0x60a5fa, 16, 'arleigh_burke_flight_iv_u.s.s._thomas_g._kelley.glb', - Math.PI / 2, 0.5);
  const c2 = node('COALITION 2', new T.Vector3(96, 2, 44), 0x60a5fa, 16, 'arleigh_burke_flight_iv_u.s.s._thomas_g._kelley.glb', - Math.PI / 2, 0.5);
  const asset = node('COALITION 3 · ASSET', ASSET, 0x7dd3fc, 34, 'german_super_aircraft_carrier_-_oswald_boelcke.glb', Math.PI, 2);
  const c4 = node('COALITION 4', new T.Vector3(0, 2, 104), 0x60a5fa, 16, 'arleigh_burke_flight_iv_u.s.s._thomas_g._kelley.glb', - Math.PI/ 2, 0.5);
  const COALITION = [c1, c2, asset, c4];

  const factory = node('FACTORY · operator', new T.Vector3(0, 7, 205), 0xfbbf24, 28, 'cristo_rei.glb', Math.PI / 4, 1);

  const detectorG = node('DETECTOR', new T.Vector3(-58, 38, -30), 0x22c55e, 17, 'boeing_e-3_sentry.glb', -Math.PI / 2, 1);
  const leaderG = node('LEADER', new T.Vector3(46, 30, 10), 0xa855f7, 13, 'f-35_lightning_ii_-_fighter_jet_-_free.glb', Math.PI / 2, 1);
  const interceptorG = node('INTERCEPTOR', new T.Vector3(72, 24, -92), 0xef4444, 17, 'f-22_raptor_-_fighter_jet_-_free.glb', Math.PI / 2, 1);

  // every node (L1 coalition + L2 swarm) is dispatched from the factory → glides to station on the Open step
  const DISPATCH = [c1, c2, asset, c4, detectorG, leaderG, interceptorG];
  const HOME = new Map(DISPATCH.map(g => [g, g.position.clone()]));

  // threat = the Black Pearl — a MAGIC flying ship, so it cruises at altitude like the aircraft
  const FAR = new T.Vector3(0, 44, -560), MID = new T.Vector3(0, 40, -300), CROSS = new T.Vector3(0, 34, -150), INTERCEPT = CROSS.clone();
  const threatG = node('THREAT', FAR.clone(), 0xf59e0b, 18, 'the_black_pearl.glb', 0, 2);   // rotY 0 → flip to Math.PI if it flies stern-first
  const hostileMark = new T.Mesh(new T.SphereGeometry(18, 16, 12), new T.MeshBasicMaterial({ color: 0xef4444, wireframe: true, transparent: true, opacity: 0.5 }));
  hostileMark.visible = false; threatG.add(hostileMark);

  // ── missile = red bird (model, sphere fallback) ────────
  const MISSILE_SIZE = 13, BIRD_YAW = Math.PI;   // BIRD_YAW: spin the bird so its nose leads the flight
  const missile = new T.Group(); missile.visible = false; scene.add(missile);
  const missileFB = new T.Mesh(new T.SphereGeometry(2.6, 16, 12), new T.MeshBasicMaterial({ color: 0xef4444 })); missile.add(missileFB);
  if (loader) loader.load(M + 'red_bird.glb', gltf => {
    const m = gltf.scene, box = new T.Box3().setFromObject(m), sz = new T.Vector3(), ctr = new T.Vector3();
    box.getSize(sz); box.getCenter(ctr);
    const sc = MISSILE_SIZE / (Math.max(sz.x, sz.y, sz.z) || 1); m.scale.setScalar(sc);
    m.position.set(-ctr.x * sc, -ctr.y * sc, -ctr.z * sc); missileFB.visible = false; missile.add(m);
  }, undefined, err => console.warn('[roe] missile model failed', err));

  const effLine = new T.Line(new T.BufferGeometry().setFromPoints([interceptorG.position.clone(), INTERCEPT.clone()]), new T.LineBasicMaterial({ color: 0xef4444, transparent: true, opacity: 0.7 }));
  effLine.visible = false; scene.add(effLine);
  function flyMissile(e) {
    missile.position.lerpVectors(interceptorG.position, INTERCEPT, e);
    const d = new T.Vector3().subVectors(INTERCEPT, interceptorG.position);
    missile.rotation.y = Math.atan2(d.x, d.z) + BIRD_YAW;
  }

  // ── comm beams = the "light messages" (PoC1 beams analogue) ──
  const beams = [];
  const vpos = p => (p.position || p).clone();
  function comm(from, to, color, ms) {
    const a = vpos(from), b = vpos(to);
    const line = new T.Line(new T.BufferGeometry().setFromPoints([a, b]), new T.LineBasicMaterial({ color, transparent: true, opacity: 0 }));
    const pulse = new T.Mesh(new T.SphereGeometry(2.6, 12, 10), new T.MeshBasicMaterial({ color, transparent: true, opacity: 0 }));
    pulse.position.copy(a); scene.add(line); scene.add(pulse);
    beams.push({ line, pulse, a, b, t0: performance.now(), ms });
  }
  function clearBeams() { beams.forEach(b => { scene.remove(b.line); scene.remove(b.pulse); b.line.geometry.dispose(); }); beams.length = 0; }

  // ── movers = factory-dispatch glide (runs in the render loop, concurrent) ──
  const movers = [];
  function fly(g, from, to, ms, delay) { g.position.copy(from); movers.push({ g, from: from.clone(), to: to.clone(), ms, t0: performance.now() + (delay || 0) }); }

  // ── stepped animation ──────────────────────────────────
  let raf = 0, timers = [];
  function later(fn, ms) { const id = setTimeout(fn, ms); timers.push(id); return id; }
  function tween(ms, onStep, onDone) {
    cancelAnimationFrame(raf); const t0 = performance.now();
    (function s(now) { const k = Math.min(1, (now - t0) / ms), e = k < .5 ? 2 * k * k : 1 - Math.pow(-2 * k + 2, 2) / 2; onStep(e, k); if (k < 1) raf = requestAnimationFrame(s); else if (onDone) onDone(); })(t0);
  }
  function setHostile(on) { hostileMark.visible = on; sphere.material.color.setHex(on ? 0xf87171 : 0x38bdf8); ring.material.color.setHex(on ? 0xf87171 : 0x38bdf8); }
  function verdicts(on) { document.getElementById('vb-auth').classList.toggle('on', on); document.getElementById('vb-neut').classList.toggle('on', on); }
  function reset() {
    cancelAnimationFrame(raf); timers.forEach(clearTimeout); timers = []; clearBeams();
    movers.length = 0; DISPATCH.forEach(g => g.position.copy(HOME.get(g)));   // snap every node to station
    threatG.visible = true; threatG.scale.setScalar(1); threatG.position.copy(FAR);
    setHostile(false); missile.visible = false; missile.scale.setScalar(1); effLine.visible = false; verdicts(false);
  }

  const STEPS = [
    { tag: 'Open', title: 'The coalition opens the mission', body: 'The four-node coalition reaches <b>QBFT consensus</b> and records the <b>Rules of Engagement</b> on L1 — exclusion radius, closing-speed bound, mandatory IFF — then the <b>factory</b> dispatches the swarm, which flies out to station.',
      enter() { reset(); const fac = factory.position.clone(); DISPATCH.forEach((g, i) => fly(g, fac.clone(), HOME.get(g), 2800, 200 + i * 170)); later(() => COALITION.forEach((n, i2) => later(() => comm(n, COALITION[(i2 + 1) % 4], 0x60a5fa, 1100), i2 * 150)), 2700); } },
    { tag: 'Detect', title: 'Detector picks up the contact', body: 'A surface contact crosses the <b style="color:#86efac">detector range</b> (outer sphere). The <b>detector</b> acquires it and sends its <b>first signed track</b> to the leader — a normal, unclassified contact. No raw sensor feed leaves Layer 2.',
      enter() { reset(); tween(6000, e => threatG.position.lerpVectors(FAR, MID, e), () => comm(detectorG, leaderG, 0x22c55e, 1200)); } },
    { tag: 'Track #2', title: 'It closes — detector re-reports', body: 'The contact keeps closing and crosses the <b style="color:#7dd3fc">exclusion sphere</b>. The <b>detector</b> sends a <b>second signed track</b> to the leader — now inside the exclusion radius, closing &gt; 30 kn, still no IFF. Two reports from the same signer.',
      enter() { reset(); threatG.position.copy(MID); tween(2400, e => threatG.position.lerpVectors(MID, CROSS, e), () => comm(detectorG, leaderG, 0x22c55e, 1200)); } },
    { tag: 'Identify · RoE', title: 'Leader classifies it HOSTILE', body: 'From the <b>two detector reports</b> the <b>leader</b> evaluates the RoE predicate — inside the radius, closing &gt; 30 kn, no IFF, held across both updates. Every condition holds together, so a normal track becomes <b style="color:#fca5a5">HOSTILE</b> (the inner sphere turns red).',
      enter() { reset(); threatG.position.copy(CROSS); later(() => setHostile(true), 250); } },
    { tag: '→ Decide', title: 'Leader authorises the engagement', body: 'The <b>decide</b> link of detect→decide→act: only once the RoE predicate is satisfied, the leader sends a <b>signed ENGAGE order</b> to the interceptor.',
      enter() { reset(); threatG.position.copy(CROSS); setHostile(true); later(() => comm(leaderG, interceptorG, 0xa855f7, 1200), 120); later(() => comm(leaderG, interceptorG, 0xa855f7, 1200), 780); } },
    { tag: '→ Act', title: 'Interceptor commits the effector', body: 'The <b>act</b> link: the <b>interceptor</b> commits its effector, signs an <b>engage attestation</b> back to the leader, and launches the <b>missile</b> down the effector path to the intercept point.',
      enter() { reset(); threatG.position.copy(CROSS); setHostile(true); effLine.visible = true; missile.visible = true; later(() => comm(interceptorG, leaderG, 0xef4444, 1000), 60); tween(1700, e => flyMissile(e)); } },
    { tag: 'Assess · BDA', title: 'Threat neutralised in the envelope', body: 'The hostile track terminates <b>inside the engagement envelope</b>, coincident with the interceptor reaching its intercept point; the detector reports <b>battle-damage assessment</b> — a sound kill, not a contact that merely left sensor range.',
      enter() { reset(); threatG.position.copy(CROSS); setHostile(true); effLine.visible = true; missile.position.copy(INTERCEPT); missile.visible = true; tween(700, e => { threatG.scale.setScalar(1 - e); missile.scale.setScalar(1 - e); }, () => { threatG.visible = false; missile.visible = false; later(() => comm(detectorG, leaderG, 0x22c55e, 1100), 0); }); } },
    { tag: 'Prove', title: 'Leader compiles one STARK proof', body: 'Every signed record — both tracks, the RoE decision, the engage attestation, the BDA — <b>converges on the leader</b>, which binds them into a single STARK proof. True coordinates, kinematics and the classified signature library stay <b>private witnesses</b>.',
      enter() { reset(); threatG.visible = false; missile.visible = false; setHostile(true); later(() => comm(detectorG, leaderG, 0x22c55e, 1300), 0); later(() => comm(interceptorG, leaderG, 0xef4444, 1300), 180); later(() => comm(detectorG, leaderG, 0x22c55e, 1300), 520); } },
    { tag: 'Verify · Settle', title: 'Two verdicts settle on L1', body: 'The swarm <b>leader</b> submits the proof to its relay, <b>coalition 3</b> — the only L1 node it talks to. Coalition 3 verifies it against the pinned program and <b>propagates it across the coalition</b>, which records the two public verdicts — <b style="color:#86efac">ENGAGE_AUTHORISED</b> and <b style="color:#86efac">THREAT_NEUTRALISED</b> — immutably on L1. No raw sensor data crosses the boundary.',
      enter() { reset(); threatG.visible = false; missile.visible = false; setHostile(false); comm(leaderG, asset, 0x34d399, 1300); [c1, c2, c4].forEach((n, i) => later(() => comm(asset, n, 0x60a5fa, 1200), 1100 + i * 180)); later(() => verdicts(true), 2100); } },
  ];

  let idx = 0; const dots = document.getElementById('pdots');
  STEPS.forEach(() => { const d = document.createElement('div'); d.className = 'd'; dots.appendChild(d); });
  function go(i) {
    idx = Math.max(0, Math.min(STEPS.length - 1, i)); const s = STEPS[idx];
    document.getElementById('ptag').textContent = s.tag;
    document.getElementById('ptitle').textContent = s.title;
    document.getElementById('pbody').innerHTML = s.body;
    document.getElementById('pcount').textContent = idx + ' / ' + (STEPS.length - 1);
    document.getElementById('pnext').textContent = idx === STEPS.length - 1 ? 'Replay' : 'Next ›';
    [...dots.children].forEach((d, i2) => d.classList.toggle('on', i2 <= idx));
    try { s.enter(); } catch (e) { console.warn('[roe] step', idx, e); }
  }
  document.getElementById('pprev').onclick = () => go(idx - 1);
  document.getElementById('pnext').onclick = () => go(idx === STEPS.length - 1 ? 0 : idx + 1);

  // ── camera: left-drag orbit · right-drag (or shift) pan · scroll zoom ──
  const CTR = new T.Vector3(0, 16, -70);
  let theta = 0.55, phi = 0.92, radius = 700, mode = null, lx = 0, ly = 0;
  function place() { camera.position.set(CTR.x + radius * Math.sin(phi) * Math.sin(theta), CTR.y + radius * Math.cos(phi), CTR.z + radius * Math.sin(phi) * Math.cos(theta)); camera.lookAt(CTR); }
  const el = renderer.domElement;
  el.addEventListener('mousedown', e => { mode = (e.button === 2 || e.shiftKey) ? 'pan' : 'orbit'; lx = e.clientX; ly = e.clientY; e.preventDefault(); });
  el.addEventListener('contextmenu', e => e.preventDefault());
  addEventListener('mouseup', () => mode = null);
  addEventListener('mousemove', e => {
    if (!mode) return;
    const dx = e.clientX - lx, dy = e.clientY - ly; lx = e.clientX; ly = e.clientY;
    if (mode === 'orbit') { theta -= dx * 0.005; phi = Math.max(0.16, Math.min(1.45, phi - dy * 0.005)); place(); }
    else { const fwd = new T.Vector3(); camera.getWorldDirection(fwd); fwd.y = 0; fwd.normalize(); const rgt = new T.Vector3(-fwd.z, 0, fwd.x); const k = (2 * radius * Math.tan(camera.fov * Math.PI / 360)) / innerHeight; CTR.addScaledVector(rgt, -dx * k); CTR.addScaledVector(fwd, dy * k); place(); }
  });
  el.addEventListener('wheel', e => { radius = Math.max(200, Math.min(1600, radius + e.deltaY * 0.24)); place(); e.preventDefault(); }, { passive: false });
  addEventListener('resize', () => { camera.aspect = innerWidth / innerHeight; camera.updateProjectionMatrix(); renderer.setSize(innerWidth, innerHeight); });

  place(); go(0);
  (function loop() {
    requestAnimationFrame(loop); const now = performance.now();
    if (water) water.material.uniforms['time'].value += 1 / 60;
    for (let i = movers.length - 1; i >= 0; i--) {
      const m = movers[i], k = (now - m.t0) / m.ms;
      if (k < 0) continue;
      if (k >= 1) { m.g.position.copy(m.to); movers.splice(i, 1); continue; }
      const e = k < .5 ? 2 * k * k : 1 - Math.pow(-2 * k + 2, 2) / 2; m.g.position.lerpVectors(m.from, m.to, e);
    }
    for (let i = beams.length - 1; i >= 0; i--) {
      const b = beams[i], k = (now - b.t0) / b.ms;
      if (k >= 1) { scene.remove(b.line); scene.remove(b.pulse); b.line.geometry.dispose(); beams.splice(i, 1); continue; }
      b.pulse.position.lerpVectors(b.a, b.b, k);
      const f = k < 0.25 ? k / 0.25 : (k > 0.7 ? (1 - k) / 0.3 : 1);
      b.line.material.opacity = 0.5 * f; b.pulse.material.opacity = f;
    }
    renderer.render(scene, camera);
  })();
})();