// Trackex mockup helpers: an icon sprite, a procedural dark city map with glowing routes drawn the
// way GlowRenderCore draws them (additive, halo under a core, clip circles cut out before drawing),
// and the day speed chart. Fictional city, fictional data; deterministic for every page load.
(function () {
  "use strict";

  // ---------- Tokens read from tokens.css ----------
  const css = (name) => getComputedStyle(document.documentElement).getPropertyValue(name).trim();

  // ---------- Icons (stand-ins for SF Symbols) ----------
  const ICONS = {
    "chev-l": '<path d="M15 5l-7 7 7 7"/>',
    "chev-r": '<path d="M9 5l7 7-7 7"/>',
    "chev-up": '<path d="m6 15 6-6 6 6"/>',
    "chev-down": '<path d="m6 9 6 6 6-6"/>',
    "back": '<path d="M20 12H4m7-7-7 7 7 7"/>',
    "chart": '<path d="M3 4v16h18M6 15l4-6 4 4 6-9"/>',
    "share": '<path d="M6 10H4v11h16V10h-2M12 15V3m-4 4 4-4 4 4"/>',
    "walk": '<circle cx="14" cy="4" r="2"/><path d="m6 12 4-5 4 1 2 5 4 1m-8-5-2 6 5 3 2 4m-7-7-4 7"/>',
    "run": '<circle cx="16" cy="4" r="2"/><path d="m5 10 5-3 4 2 2 4 5-2m-8-2-4 6 5 2-2 5m-3-7-4 3H2"/>',
    "cycle": '<circle cx="5" cy="16" r="4"/><circle cx="19" cy="16" r="4"/><path d="m5 16 5-8 4 8H5m13-10 1 10M15 6h3M8 7h4"/>',
    "car": '<path d="m3 12 2-6h14l2 6v7H3zm0 0h18M6 15h2m8 0h2M5 19v2m14-2v2"/>',
    "lock": '<rect x="5" y="10" width="14" height="11" rx="3"/><path d="M8 10V7a4 4 0 0 1 8 0v3m-4 4v3"/>',
    "hub": '<rect x="3" y="4" width="18" height="7" rx="2"/><rect x="3" y="13" width="18" height="7" rx="2"/><path d="M6 7.5h2m-2 9h2"/>',
    "qr": '<path d="M3 9V3h6m6 0h6v6m0 6v6h-6m-6 0H3v-6M7 7h3v3H7zm7 0h3v3h-3zM7 14h3v3H7zm7 0h3v3h-3z"/>',
    "speed": '<path d="M4.5 17a8.5 8.5 0 1 1 15 0"/><path d="M12 14l4.5-5"/><circle cx="12" cy="14" r="1.2" fill="currentColor"/>',
    "ellipsis": '<circle cx="5" cy="12" r="1.6" fill="currentColor" stroke="none"/><circle cx="12" cy="12" r="1.6" fill="currentColor" stroke="none"/><circle cx="19" cy="12" r="1.6" fill="currentColor" stroke="none"/>',
    "loc-fill": '<path d="M20 4L4 11l7 2 2 7z" fill="currentColor"/>',
    "loc": '<path d="M20 4L4 11l7 2 2 7z"/>',
    "loc-slash": '<path d="M20 4L4 11l7 2 2 7z"/><path d="M3 3l18 18"/>',
    "moon": '<path d="M19 14.5A8 8 0 0 1 9.5 5a8 8 0 1 0 9.5 9.5z" fill="currentColor"/>',
    "excl-circle": '<circle cx="12" cy="12" r="10" fill="currentColor" stroke="none"/><path d="M12 7v6" stroke="var(--onFill)"/><circle cx="12" cy="16.5" r="1.2" fill="var(--onFill)" stroke="none"/>',
    "wifi-slash": '<path d="M2 8.5a15 15 0 0 1 20 0M5 12a10 10 0 0 1 14 0M8.5 15.5a5 5 0 0 1 7 0"/><circle cx="12" cy="19" r="1" fill="currentColor"/><path d="M3 3l18 18"/>',
    "check-circle": '<circle cx="12" cy="12" r="10" fill="currentColor" stroke="none"/><path d="M7.5 12.5l3 3 6-6.5" stroke="var(--onFill)"/>',
    "up-circle": '<circle cx="12" cy="12" r="9.5"/><path d="M12 16.5v-9M8 11l4-4 4 4"/>',
    "warn": '<path d="M12 3L2 20h20z" fill="currentColor" stroke="none"/><path d="M12 9v5" stroke="var(--onFill)"/><circle cx="12" cy="17" r="1.1" fill="var(--onFill)" stroke="none"/>',
    "trash": '<path d="M4 7h16M9 7V4h6v3M6 7l1 13h10l1-13"/>',
    "map": '<path d="M9 4L3 6v14l6-2 6 2 6-2V4l-6 2z"/><path d="M9 4v14M15 6v14"/>',
    "zones": '<circle cx="12" cy="12" r="8" stroke-dasharray="3 3"/>',
    "import": '<path d="M12 3v12M7 10l5 5 5-5M4 19h16"/>',
    "calendar": '<rect x="3" y="5" width="18" height="16" rx="3"/><path d="M3 10h18M8 3v4M16 3v4M8 14h2M14 14h2M8 17h2"/>',
    "watch": '<rect x="6" y="6" width="12" height="12" rx="4"/><path d="M8 6l1-4h6l1 4M8 18l1 4h6l1-4M12 9v3l2 1"/>',
    "clock": '<circle cx="12" cy="12" r="9"/><path d="M12 6v6l4 2"/>',
    "number": '<path d="M10 3L7 21M17 3l-3 18M4 9h17M3 15h17"/>',
    "ruler": '<path d="m3 15 12-12 6 6L9 21zM7 11l2 2M10 8l2 2M13 5l2 2"/>',
    "gear": '<circle cx="12" cy="12" r="3"/><path d="M10 2h4l.6 2.4 2 .9 2.3-.9 2 3.4-1.8 1.8.2 2.3 1.9 1.6-1.5 3.7-2.4-.1-1.7 1.6-.5 2.4h-4l-.6-2.4-2-.9-2.3.9-2-3.4 1.8-1.8-.2-2.3-1.9-1.6 1.5-3.7 2.4.1 1.7-1.6z"/>',
    "sync": '<path d="M20 11a8 8 0 0 0-14-5l-2 2M4 13a8 8 0 0 0 14 5l2-2"/><path d="M4 4v4h4M20 20v-4h-4"/>',
    "bell": '<path d="M6 16V11a6 6 0 0 1 12 0v5l2 2H4z"/><path d="M10 21h4"/>',
    "bell-slash": '<path d="M6 16V11a6 6 0 0 1 12 0v5l2 2H4z"/><path d="M10 21h4M3 3l18 18"/>',
    "heart": '<path d="M12 20s-8-5-8-11a4.5 4.5 0 0 1 8-2.5A4.5 4.5 0 0 1 20 9c0 6-8 11-8 11z" fill="currentColor"/>',
    "doc": '<path d="M6 3h8l4 4v14H6z"/><path d="M14 3v4h4"/>',
    "link": '<path d="M10 14a4 4 0 0 0 6 0l3-3a4 4 0 0 0-6-6l-1 1"/><path d="M14 10a4 4 0 0 0-6 0l-3 3a4 4 0 0 0 6 6l1-1"/>',
    "plus": '<path d="M12 5v14M5 12h14"/>',
    "dot": '<circle cx="12" cy="12" r="5" fill="currentColor" stroke="none"/>',
  };
  function injectSprite() {
    const symbols = Object.entries(ICONS).map(([k, v]) => `<symbol id="i-${k}" viewBox="0 0 24 24">${v}</symbol>`).join("");
    const holder = document.createElement("div");
    holder.style.display = "none";
    holder.innerHTML = `<svg xmlns="http://www.w3.org/2000/svg">${symbols}</svg>`;
    document.body.prepend(holder);
  }

  // ---------- Seeded random ----------
  function rng(seed) {
    let a = seed >>> 0;
    return function () {
      a |= 0; a = (a + 0x6d2b79f5) | 0;
      let t = Math.imul(a ^ (a >>> 15), 1 | a);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  // ---------- The fictional city ----------
  const COLS = 24, ROWS = 40, STEP = 50;
  const riverY = (x) => 1080 + 60 * Math.sin(x / 170) + 25 * Math.sin(x / 61);
  const PARK = { x: 420, y: 640, rx: 130, ry: 95 };
  const inPark = (p) => ((p.x - PARK.x) / PARK.rx) ** 2 + ((p.y - PARK.y) / PARK.ry) ** 2 < 1;

  function buildCity() {
    const r = rng(7);
    const nodes = [];
    const id = (i, j) => j * COLS + i;
    for (let j = 0; j < ROWS; j++) for (let i = 0; i < COLS; i++) {
      nodes.push({ i, j, x: i * STEP + (r() - 0.5) * 16 + (j % 2) * 4, y: j * STEP + (r() - 0.5) * 16, adj: [] });
    }
    const edges = [];
    const add = (a, b, type) => {
      const na = nodes[a], nb = nodes[b];
      const len = Math.hypot(na.x - nb.x, na.y - nb.y);
      const e = { a, b, type, len };
      edges.push(e); na.adj.push(e); nb.adj.push(e);
    };
    const majorCol = (i) => i % 5 === 2, majorRow = (j) => j % 6 === 2;
    const crossesRiver = (na, nb) => (na.y - riverY(na.x)) * (nb.y - riverY(nb.x)) < 0;
    for (let j = 0; j < ROWS; j++) for (let i = 0; i < COLS; i++) {
      const n = nodes[id(i, j)];
      if (i + 1 < COLS) {
        const m = nodes[id(i + 1, j)];
        const major = majorRow(j);
        const mid = { x: (n.x + m.x) / 2, y: (n.y + m.y) / 2 };
        if (!crossesRiver(n, m) && (major || r() > 0.2)) add(id(i, j), id(i + 1, j), inPark(mid) ? "path" : major ? "major" : "minor");
      }
      if (j + 1 < ROWS) {
        const m = nodes[id(i, j + 1)];
        const major = majorCol(i);
        const mid = { x: (n.x + m.x) / 2, y: (n.y + m.y) / 2 };
        const bridge = crossesRiver(n, m);
        if ((bridge && major) || (!bridge && (major || r() > 0.2))) add(id(i, j), id(i, j + 1), inPark(mid) ? "path" : major ? "major" : "minor");
      }
    }
    // Motorway: a diagonal chain from the north-west edge to the south-east edge.
    let i = 0, j = 5;
    const chain = [id(i, j)];
    while (i < COLS - 1 || j < ROWS - 1) {
      if (i < COLS - 1 && (j >= ROWS - 1 || r() < 0.42)) i++; else j++;
      chain.push(id(i, j));
    }
    for (let k = 0; k + 1 < chain.length; k++) add(chain[k], chain[k + 1], "motorway");
    return { nodes, edges, id, chain };
  }

  const SPEED = { walk: () => 1.4, run: () => 3.3, cycle: () => 5.6, drive: (t) => ({ minor: 9, major: 14, motorway: 31 }[t]) };
  function route(city, from, to, mode, avoid) {
    const N = city.nodes.length, dist = new Float64Array(N).fill(Infinity), prev = new Array(N);
    dist[from] = 0;
    const open = new Set([from]);
    while (open.size) {
      let u = -1, best = Infinity;
      for (const v of open) if (dist[v] < best) { best = dist[v]; u = v; }
      open.delete(u);
      if (u === to) break;
      for (const e of city.nodes[u].adj) {
        if (mode === "drive" && e.type === "path") continue;
        if (mode !== "drive" && e.type === "motorway") continue;
        const v = e.a === u ? e.b : e.a;
        let w = mode === "drive" ? e.len / SPEED.drive(e.type) : e.len * (e.type === "path" ? 0.7 : 1);
        if (avoid && avoid.has(e)) w *= 4;
        if (dist[u] + w < dist[v]) { dist[v] = dist[u] + w; prev[v] = { u, e }; open.add(v); }
      }
    }
    const path = [to], es = [];
    let c = to;
    while (c !== from && prev[c]) { es.unshift(prev[c].e); c = prev[c].u; path.unshift(c); }
    return { nodes: path, edges: es, mode };
  }
  const via = (city, stops, mode) => {
    const out = { nodes: [], edges: [], mode };
    for (let k = 0; k + 1 < stops.length; k++) {
      const p = route(city, stops[k], stops[k + 1], mode);
      out.nodes.push(...(k ? p.nodes.slice(1) : p.nodes)); out.edges.push(...p.edges);
    }
    return out;
  };

  let CITY = null, ROUTES = null, PLACES = null, DAY_LEGS = null;
  function ensureWorld() {
    if (CITY) return;
    CITY = buildCity();
    const P = (i, j) => CITY.id(i, j);
    PLACES = { home: P(6, 8), work: P(17, 30), gym: P(12, 14), shop: P(8, 12), friend1: P(20, 10), friend2: P(3, 26), parents: P(23, 39), park: P(8, 13) };
  }

  // Only the city map draws these, so their route searches wait until it asks.
  function cityRoutes() {
    if (ROUTES) return ROUTES;
    const P = (i, j) => CITY.id(i, j);
    const r = rng(11);
    const R = [];
    const push = (p, visits, tag) => { p.visits = visits; p.tag = tag || "life"; R.push(p); };
    push(route(CITY, PLACES.home, PLACES.work, "drive"), 420, "commute");
    push(via(CITY, [PLACES.home, P(13, 20), PLACES.work], "drive"), 70, "commute");
    push(route(CITY, PLACES.home, PLACES.gym, "cycle"), 90);
    push(via(CITY, [P(9, 10), P(6, 14), P(8, 17)], "run"), 5);
    push(route(CITY, PLACES.home, PLACES.shop, "walk"), 140);
    push(via(CITY, [PLACES.home, P(7, 12), P(10, 13), P(9, 10), PLACES.home], "walk"), 60);
    push(route(CITY, PLACES.home, PLACES.friend1, "drive"), 30);
    push(route(CITY, PLACES.home, PLACES.friend2, "drive"), 26);
    push(via(CITY, [PLACES.home, CITY.chain[8], PLACES.parents], "drive"), 18);
    push(via(CITY, [PLACES.home, P(2, 2), P(11, 3), P(15, 9), PLACES.home], "cycle"), 9);
    push(via(CITY, [PLACES.work, P(19, 33), P(15, 35), PLACES.work], "walk"), 35);
    const hubs = [PLACES.home, PLACES.home, PLACES.shop, PLACES.gym, PLACES.work, PLACES.friend1];
    for (let k = 0; k < 70; k++) {
      const from = hubs[Math.floor(r() * hubs.length)], f = CITY.nodes[from];
      const i2 = Math.max(0, Math.min(COLS - 1, f.i + Math.round((r() - 0.5) * 16)));
      const j2 = Math.max(0, Math.min(ROWS - 1, f.j + Math.round((r() - 0.5) * 18)));
      const mode = r() < 0.45 ? "drive" : r() < 0.55 ? "cycle" : "walk";
      push(route(CITY, from, CITY.id(i2, j2), mode), 2 + Math.floor(r() * r() * 30), "local");
    }
    for (let k = 0; k < 30; k++) {
      const a = Math.floor(r() * CITY.nodes.length), b = Math.floor(r() * CITY.nodes.length);
      const mode = r() < 0.6 ? "drive" : r() < 0.5 ? "cycle" : "walk";
      push(route(CITY, r() < 0.5 ? PLACES.home : a, b, mode), 1 + Math.floor(r() * 2), "rare");
    }
    return (ROUTES = R);
  }

  // Zones and a deleted area: clipped, never drawn on the map or the day view.
  const zones = () => [
    { x: CITY.nodes[PLACES.home].x, y: CITY.nodes[PLACES.home].y, r: 44, name: "Home" },
    { x: CITY.nodes[PLACES.work].x, y: CITY.nodes[PLACES.work].y, r: 30, name: "Office" },
  ];
  const deleted = () => [{ x: CITY.nodes[PLACES.friend2].x, y: CITY.nodes[PLACES.friend2].y, r: 36 }];

  // ---------- Colour ----------
  const speedEdges = [7, 15, 35, 90];
  const bandNames = ["Walk", "Run", "Cycle", "Drive", "Fast"];
  const bandSymbols = ["walk", "run", "cycle", "car", "speed"];
  function speedColour(v) {
    if (!Number.isFinite(v) || v < 0) return css("--routeGlow");
    const band = speedEdges.filter(edge => v >= edge / 3.6).length;
    return css(`--speedRamp${band}`);
  }
  // Equal widths denote categories. The numbers sit at their shared edges.
  function scale(miles = false) {
    const values = speedEdges.map(edge => miles ? Math.round(edge / 1.609344) : edge);
    const ticks = values.map((value, index) =>
      `<span style="left:${(index + 1) * 20}%">${value}</span>`).join("");
    return `<div class="band-strip" aria-hidden="true"></div><div class="band-ticks t-stripLabel">${ticks}</div>`;
  }
  function bandList(miles = false) {
    const edges = speedEdges.map(edge => miles ? Math.round(edge / 1.609344) : edge);
    const unit = miles ? "mph" : "km/h";
    return bandNames.map((name, i) => {
      const range = i === 0 ? `Under ${edges[0]}` : i === 4 ? `${edges[3]}+` : `${edges[i-1]} to <${edges[i]}`;
      return `<div class="key-row t-label"><span class="mode-symbol" style="--ink:var(--speedRamp${i})"><svg class="i"><use href="#i-${bandSymbols[i]}"/></svg></span>${name}<span>${range} ${unit}</span></div>`;
    }).join("");
  }
  const edgeSpeed = (e, mode) => SPEED[mode](e.type);
  function speedStretches(route) {
    const stretches = [];
    route.edges.forEach((edge, i) => {
      const colour = speedColour(edgeSpeed(edge, route.mode));
      const last = stretches.at(-1);
      if (last && last.colour === colour) last.nodes.push(route.nodes[i+1]);
      else stretches.push({ colour, nodes: route.nodes.slice(i, i+2) });
    });
    return stretches;
  }

  // ---------- Drawing ----------
  function fit(bounds, w, h, mode) {
    const sx = w / bounds.w, sy = h / bounds.h;
    const s = mode === "contain" ? Math.min(sx, sy) : Math.max(sx, sy);
    return { s, ox: (w - bounds.w * s) / 2 - bounds.x * s, oy: (h - bounds.h * s) / 2 - bounds.y * s };
  }

  function drawBase(ctx, T, w, h, zoomed) {
    const sw = (px) => px * (zoomed ? 1.8 : 1);
    ctx.fillStyle = css("--mapBackdrop"); ctx.fillRect(0, 0, w, h);
    // Park
    ctx.fillStyle = css("--fixturePark");
    ctx.beginPath(); ctx.ellipse(PARK.x * T.s + T.ox, PARK.y * T.s + T.oy, PARK.rx * T.s, PARK.ry * T.s, 0, 0, Math.PI * 2); ctx.fill();
    ctx.beginPath(); ctx.ellipse(980 * T.s + T.ox, 1560 * T.s + T.oy, 80 * T.s, 60 * T.s, 0.4, 0, Math.PI * 2); ctx.fill();
    // River
    ctx.strokeStyle = css("--fixtureWater"); ctx.lineWidth = 30 * T.s; ctx.lineCap = "round";
    ctx.beginPath();
    for (let x = -60; x <= 1260; x += 10) { const X = x * T.s + T.ox, Y = riverY(x) * T.s + T.oy; x === -60 ? ctx.moveTo(X, Y) : ctx.lineTo(X, Y); }
    ctx.stroke();
    // Roads
    const styles = { path: [css("--fixturePath"), sw(0.8)], minor: [css("--fixtureStreet"), sw(1.1)], major: [css("--fixtureRoad"), sw(2.2)], motorway: [css("--fixtureMotorway"), sw(3.4)] };
    for (const type of ["path", "minor", "major", "motorway"]) {
      ctx.strokeStyle = styles[type][0]; ctx.lineWidth = styles[type][1];
      if (type === "path") ctx.setLineDash([3, 3]); else ctx.setLineDash([]);
      ctx.beginPath();
      for (const e of CITY.edges) if (e.type === type) {
        const a = CITY.nodes[e.a], b = CITY.nodes[e.b];
        ctx.moveTo(a.x * T.s + T.ox, a.y * T.s + T.oy); ctx.lineTo(b.x * T.s + T.ox, b.y * T.s + T.oy);
      }
      ctx.stroke();
    }
    ctx.setLineDash([]);
    // The cartography veil is below labels, routes, user dots and zone rings.
    ctx.save();
    ctx.fillStyle = css("--surfaceRaised");
    ctx.globalAlpha = Number(css("--mapVeil"));
    ctx.fillRect(0, 0, w, h);
    ctx.restore();
    ctx.fillStyle = css("--fixtureMapLabel"); ctx.font = `600 ${zoomed ? 11 : 9}px ${css("--font")}`; ctx.textAlign = "center";
    const label = (t, x, y) => { ctx.save(); ctx.letterSpacing = "1.5px"; ctx.fillText(t, x * T.s + T.ox, y * T.s + T.oy); ctx.restore(); };
    label("NORTH PARK", PARK.x, PARK.y + 4); label("OLD TOWN", 640, 860); label("RIVERSIDE", 300, 1180);
    label("THE DOCKS", 900, 1260); label("HILLCREST", 820, 300); label("SOUTHGATE", 520, 1640);
  }

  function clipOut(ctx, T, w, h, circles) {
    for (const c of circles) {
      ctx.beginPath(); ctx.rect(-10, -10, w + 20, h + 20);
      ctx.arc(c.x * T.s + T.ox, c.y * T.s + T.oy, c.r * T.s, 0, Math.PI * 2);
      ctx.clip("evenodd");
    }
  }

  function strokeRoute(ctx, T, rt, colour, width, alpha) {
    const pts = rt.nodes.map((n) => CITY.nodes[n]);
    if (pts.length < 2) return;
    ctx.beginPath();
    pts.forEach((p, k) => (k ? ctx.lineTo(p.x * T.s + T.ox, p.y * T.s + T.oy) : ctx.moveTo(p.x * T.s + T.ox, p.y * T.s + T.oy)));
    ctx.strokeStyle = colour;
    ctx.globalAlpha = Math.min(1, alpha) * 0.4; ctx.lineWidth = width * 3; ctx.stroke();
    ctx.globalAlpha = Math.min(1, alpha); ctx.lineWidth = width; ctx.stroke();
  }

  function routesFor(period) {
    if (period !== "all" && period !== "year" && period !== "month") return [];
    const all = cityRoutes();
    if (period === "all") return all.map((r) => ({ r, v: r.visits }));
    if (period === "year") return all.filter((r, k) => r.tag === "life" || r.tag === "commute" || k % 3 === 0).map((r) => ({ r, v: Math.max(1, Math.round(r.visits * 0.22)) }));
    return all.filter((r, k) => r.tag === "commute" || (r.tag === "life" && k % 2 === 0) || k % 11 === 0).map((r) => ({ r, v: Math.max(1, Math.round(r.visits * 0.03)) }));
  }

  function dayRoute() {
    if (DAY_LEGS) return DAY_LEGS;
    ensureWorld();
    const P = (i, j) => CITY.id(i, j);
    return (DAY_LEGS = [
      route(CITY, PLACES.home, PLACES.friend1, "drive"),
      via(CITY, [PLACES.friend1, P(16, 14), P(19, 17), PLACES.friend1], "walk"),
      via(CITY, [PLACES.friend1, CITY.chain[22], CITY.chain[30], P(14, 22)], "drive"),
      via(CITY, [P(14, 22), PLACES.shop, PLACES.home], "cycle"),
    ]);
  }

  // The editor's radius words (ZoneRadiusText), metric only.
  function radiusText(metres, spoken) {
    const km = metres >= 1000;
    const n = String(km ? Math.round(metres / 10) / 100 : metres);
    return `${n} ${spoken ? `${km ? "kilo" : ""}metre${n === "1" ? "" : "s"}` : km ? "km" : "m"}`;
  }

  function draw(canvas) {
    ensureWorld();
    const o = canvas.dataset;
    const dpr = window.devicePixelRatio || 1;
    const w = canvas.clientWidth, h = canvas.clientHeight;
    if (!w || !h) return;
    canvas.width = Math.round(w * dpr); canvas.height = Math.round(h * dpr);
    const ctx = canvas.getContext("2d");
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    const view = o.view || "city";
    let bounds = { x: 120, y: 120, w: 980, h: 1780 };
    let legs = null;
    if (view === "day") {
      legs = dayRoute();
      const xs = [], ys = [];
      legs.forEach((l) => l.nodes.forEach((n) => { xs.push(CITY.nodes[n].x); ys.push(CITY.nodes[n].y); }));
      const pad = Number(o.sidePad || 40), top = Number(o.topPad || 110), bottom = Number(o.bottomPad || 230);
      const bx = Math.min(...xs), by = Math.min(...ys), bw = Math.max(...xs) - bx, bh = Math.max(...ys) - by;
      const s = Math.min((w - pad * 2) / bw, (h - top - bottom) / bh);
      var T = { s, ox: pad + (w - pad * 2 - bw * s) / 2 - bx * s, oy: top + (h - top - bottom - bh * s) / 2 - by * s };
    } else if (view === "zones") {
      const centreNode = o.draft ? CITY.id(8, 10) : PLACES.home;
      const c = CITY.nodes[centreNode];
      bounds = { x: c.x - 170, y: c.y - 200, w: 340, h: 400 };
      var T = fit(bounds, w, h, "cover");
      const screen = canvas.closest(".screen");
      if (screen) {
        const top = screen.querySelector(".compact-top");
        const panel = screen.querySelector(".zone-panel");
        const centreY = (top.offsetTop + top.offsetHeight + panel.getBoundingClientRect().top - screen.getBoundingClientRect().top) / 2;
        T.oy = centreY - c.y * T.s;
        const cross = screen.querySelector(".zone-cross");
        if (cross) {
          cross.style.top = centreY + "px";
          T.ox -= 48;
          T.oy -= 32;
        }
      }
    } else {
      var T = fit(bounds, w, h, "cover");
    }
    drawBase(ctx, T, w, h, view !== "city");
    if (view === "zones") {
      if (!o.empty) drawZones(ctx, T, o, canvas.closest(".screen"));
      return;
    }

    ctx.save();
    clipOut(ctx, T, w, h, [...zones(), ...deleted()]);
    ctx.globalCompositeOperation = "screen";
    ctx.lineCap = "round"; ctx.lineJoin = "round";
    const speed = o.mode === "speed";
    const glow = css("--routeGlow");
    if (view === "day") {
      for (const l of legs) for (const e of l.edges) {
        const seg = { nodes: [e.a, e.b], edges: [e], mode: l.mode };
        strokeRoute(ctx, T, seg, speedColour(edgeSpeed(e, l.mode)), 4, 0.95);
      }
    } else {
      for (const { r, v } of routesFor(o.period || "all")) {
        const alpha = Math.max(0.6, Math.min(1, 0.35 * v));
        if (speed) {
          for (const stretch of speedStretches(r)) strokeRoute(ctx, T, stretch, stretch.colour, 1.7, alpha);
        } else strokeRoute(ctx, T, r, glow, 1.7, alpha);
      }
    }
    ctx.restore();
  }

  function drawZones(ctx, T, o, screen) {
    const accent = css("--trackexAccent");
    const sel = o.selected ? Number(o.selected) : -1;
    const radiusMetres = Number(screen?.querySelector(".zone-slider")?.value || 150);
    const list = zones();
    list.forEach((z, k) => {
      const X = z.x * T.s + T.ox, Y = z.y * T.s + T.oy, R = z.r * T.s * (k === sel ? radiusMetres / 150 : 1);
      ctx.beginPath(); ctx.arc(X, Y, R, 0, Math.PI * 2);
      ctx.fillStyle = accent; ctx.globalAlpha = k === sel ? 0.18 : 0.12; ctx.fill();
      ctx.globalAlpha = 1; ctx.strokeStyle = accent; ctx.lineWidth = k === sel ? 3 : 1.5; ctx.stroke();
      if (k === sel) { ctx.beginPath(); ctx.arc(X, Y, 3, 0, Math.PI * 2); ctx.fillStyle = accent; ctx.fill(); }
    });
    if (o.draft) {
      const c = CITY.nodes[CITY.id(8, 10)];
      const X = c.x * T.s + T.ox, Y = c.y * T.s + T.oy, R = 44 * T.s * radiusMetres / 150;
      ctx.beginPath(); ctx.arc(X, Y, R, 0, Math.PI * 2);
      ctx.fillStyle = accent; ctx.globalAlpha = 0.18; ctx.fill();
      ctx.globalAlpha = 1; ctx.strokeStyle = accent; ctx.lineWidth = 3; ctx.stroke();
      ctx.beginPath(); ctx.arc(X, Y, 3, 0, Math.PI * 2); ctx.fillStyle = accent; ctx.fill();
    }
    // A fictional last fix. Keep it distinct from the placement cross.
    const fix = CITY.nodes[CITY.id(6, 9)];
    ctx.beginPath();
    ctx.arc(fix.x * T.s + T.ox, fix.y * T.s + T.oy, 4, 0, Math.PI * 2);
    ctx.fillStyle = css("--textPrimary");
    ctx.fill();
  }

  // ---------- Day speed chart ----------
  function speedChart(svg, index) {
    const legs = dayRoute();
    const samples = [];
    let t = 0;
    legs.forEach((l, k) => {
      if (k) { samples.push([t, 0]); t += 900 + k * 400; samples.push([t, 0]); }
      for (const e of l.edges) {
        const v = edgeSpeed(e, l.mode) * (0.85 + 0.3 * Math.abs(Math.sin(t / 97)));
        const dt = (e.len * 6) / v; // world units to metres, then seconds
        samples.push([t, v]); t += dt; samples.push([t, v]);
      }
    });
    const W = 330, H = 150, L = 30, B = 20, top = 8;
    const tMax = t, vMax = 36;
    const X = (s) => L + (s / tMax) * (W - L - 4), Y = (v) => top + (1 - v / vMax) * (H - B - top);
    const kmh = [0, 50, 100];
    const grads = [0, ...speedEdges].map((edge, i) => {
      const start = edge / 3.6 / vMax;
      const end = speedEdges[i] === undefined ? 1 : speedEdges[i] / 3.6 / vMax;
      return [start, end].map(offset =>
        `<stop offset="${offset}" stop-color="${css(`--speedRamp${i}`)}"/>`).join("");
    }).join("");
    const d = samples.map(([s, v], k) => `${k ? "L" : "M"}${X(s).toFixed(1)},${Y(v).toFixed(1)}`).join("");
    const grid = kmh.map((k) => `<line x1="${L}" x2="${W - 4}" y1="${Y(k / 3.6)}" y2="${Y(k / 3.6)}" stroke="${css("--hairline")}" stroke-dasharray="4 5" stroke-width="0.7"/><text x="${L - 6}" y="${Y(k / 3.6) + 3.5}" text-anchor="end">${k}</text>`).join("");
    const hours = Math.floor(tMax / 3600);
    const hx = Array.from({ length: hours + 1 }, (_, k) => `<text x="${X(k * 3600)}" y="${H - 5}" text-anchor="middle">${k} h</text>`).join("");
    svg.setAttribute("viewBox", `0 0 ${W} ${H}`);
    svg.innerHTML = `<defs><linearGradient id="chart-ramp-${index}" gradientUnits="userSpaceOnUse" x1="0" y1="${H - B}" x2="0" y2="${top}">${grads}</linearGradient></defs>
      <g fill="${css("--textTertiary")}" font-size="10" font-weight="600" style="font-family:var(--font);font-variant-numeric:tabular-nums">${grid}${hx}</g>
      <path d="${d}L${X(tMax)},${Y(0)}L${X(0)},${Y(0)}Z" fill="${css("--trackexAccent")}" fill-opacity="0.08"/>
      <path d="${d}" fill="none" stroke="url(#chart-ramp-${index})" stroke-width="2" stroke-linejoin="round"/>`;
  }

  // Status bar, Dynamic Island and home indicator for every phone screen.
  function decorate() {
    document.querySelectorAll(".screen").forEach((s) => {
      s.insertAdjacentHTML("afterbegin",
        '<div class="island"></div><div class="statusbar"><span>9:41</span><span class="sb-icons">' +
        '<span class="bars"><i style="height:4px"></i><i style="height:6px"></i><i style="height:9px"></i><i style="height:12px"></i></span>' +
        '<span class="batt"><i></i></span></span></div>');
      s.insertAdjacentHTML("beforeend", '<div class="homebar"></div>');
    });
  }

  function renderAll() {
    document.querySelectorAll(".day-key").forEach(key => { key.innerHTML = scale() + bandList() +
      '<div class="key-row t-label"><b class="unknown-line"></b>No speed recorded</div>'; });
    document.querySelectorAll("canvas.map").forEach(draw);
    document.querySelectorAll("svg.speedchart").forEach(speedChart);
  }
  window.Trackex = { renderAll, speedColour, scale, bandList };
  document.addEventListener("DOMContentLoaded", () => { injectSprite(); decorate(); renderAll();
    document.querySelectorAll(".zone-slider").forEach((slider) => {
      slider.addEventListener("input", () => {
        const metres = Number(slider.value);
        slider.previousElementSibling.lastElementChild.textContent = radiusText(metres);
        slider.setAttribute("aria-valuetext", radiusText(metres, true));
        draw(slider.closest(".screen").querySelector("canvas.map"));
      });
    });
    document.querySelectorAll(".month-chips").forEach((rail) => {
      const selected = rail.querySelector(".sel");
      if (selected) rail.scrollLeft = selected.offsetLeft - rail.clientWidth / 2;
    }); });
  window.addEventListener("resize", renderAll);
})();
