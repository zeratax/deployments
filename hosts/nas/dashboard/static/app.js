// The NAS dashboard: what runs (/api/state), who it talks to (/api/traffic), and start, stop, restart
// (/api/act). No library, no build step. Text from outside only ever goes in as text.
const $ = (id) => document.getElementById(id);
const NS = "http://www.w3.org/2000/svg";
const el = (tag, cls, text) => {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text != null) e.textContent = text;
  return e;
};
const svg = (tag, attrs) => {
  const e = document.createElementNS(NS, tag);
  for (const k in attrs) e.setAttribute(k, attrs[k]);
  return e;
};
const button = (text, onclick) => {
  const b = el("button", "", text);
  b.onclick = onclick;
  return b;
};

let state, traffic, trafficError, connection; // connection: what is wrong between here and the server
let dir = "both", svc = "", range = "live", zoom = "World", sort = "group", find = "";
let open = null, ask = null, openDest = null, allDest = false;
const pending = new Map(); // service id -> what we just asked for, until the server says so itself
const failure = new Map(); // service id -> why an action failed
const DEST = 8, MOST = 200; // destinations shown at first, and at most
// From here on a number turns yellow, in percent: of the whole NAS, and what one service may have of it.
const HIGH = { cpu: 80, ram: 85, disk: 90, serviceCpu: 50, serviceRam: 25 };

// ── Words and numbers ──
const size = (n) => {
  let i = 0;
  while (n >= 1000 && i < 4) { n /= 1000; i++; }
  return [`${n < 10 && i ? n.toFixed(1) : Math.round(n)}`, ["B", "kB", "MB", "GB", "TB"][i]];
};
const bytes = (n) => (n == null ? "" : size(n).join(" "));
const percent = (n) => (n == null ? "" : `${n < 10 ? n.toFixed(1) : Math.round(n)} %`);
const country = new Intl.DisplayNames(["en"], { type: "region" });
const place = (r) => {
  let c = "";
  try { c = r.cc ? country.of(r.cc) : ""; } catch { c = r.cc; }
  return [r.city, c].filter(Boolean).join(", ") || "Unknown place";
};
const when = (t) => new Date(t * 1000).toLocaleString(undefined, {
  ...(Date.now() / 1000 - t < 6 * 86400 ? { weekday: "short" } : { day: "numeric", month: "short" }), hour: "2-digit", minute: "2-digit",
});
const count = (n, one, many) => `${n.toLocaleString("en")} ${n === 1 ? one : many}`;
const uptime = (s) => (s < 7200 ? count(Math.round(s / 60), "minute", "minutes") : s < 172800 ? `${Math.round(s / 3600)} hours` : `${Math.floor(s / 86400)} days`);
const PLAIN = { live: "last 5 minutes", "24h": "last 24 hours", "7d": "last 7 days", "30d": "last 30 days" };

// Replaces what is in a box, unless someone is copying text from it; the focus stays where it was.
function fill(box, rows) {
  const picked = getSelection();
  if (!picked.isCollapsed && box.contains(picked.anchorNode)) return;
  const at = document.activeElement, item = box.contains(at) ? at.closest("[data-id]") : null;
  const id = item?.dataset.id, n = item ? [...item.querySelectorAll("button, a")].indexOf(at) : -1;
  box.replaceChildren(...rows);
  if (n >= 0) box.querySelector(`[data-id="${CSS.escape(id)}"]`)?.querySelectorAll("button, a")[n]?.focus({ preventScroll: true });
}

// ── The server ──
async function call(path, body) {
  const r = await fetch(path, {
    redirect: "manual",
    ...(body && { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }),
  });
  if (r.type === "opaqueredirect" || r.status === 401) throw Object.assign(new Error("Signed out"), { signedOut: true });
  const data = await r.json().catch(() => ({ error: `HTTP ${r.status}` }));
  if (!r.ok) throw new Error(data.error || `HTTP ${r.status}`);
  return data;
}

let misses = 0;
async function loadState() {
  try {
    state = await call("/api/state");
    misses = 0;
    connection = null;
  } catch (e) {
    misses++;
    if (e.signedOut) connection = { signedOut: true };
    else if (misses > 1) connection = { text: `The dashboard doesn't answer (${e.message}). Trying again.` };
  }
  drawState();
}

let trafficTurn = 0;
async function loadTraffic() {
  const turn = ++trafficTurn;
  try {
    const t = await call(`/api/traffic?range=${range}`);
    if (turn !== trafficTurn) return; // the period was changed meanwhile
    traffic = t;
    trafficError = t.ok ? null : "The traffic data is not up to date.";
  } catch (e) {
    if (turn !== trafficTurn) return;
    trafficError = e.signedOut ? null : e.message;
  }
  drawTraffic();
}

// ── Traffic ──
const LAND = fetch("land.txt").then((r) => r.text());
const VIEW = { World: [105, 12, 885, 308], Europe: [430, 45, 170, 75] }; // x, y, width, height that must be seen
const at = (r) => [(r.lon + 180) / 0.36, (84 - r.lat) / 0.36];

const ofDirection = () => (traffic?.rows ?? []).filter((r) => dir === "both" || r.d === dir);

function groups() {
  const all = new Map();
  for (const r of ofDirection()) {
    if (svc && r.s !== svc) continue;
    const k = [r.d, r.cc, r.city, r.org].join("|");
    let g = all.get(k);
    if (!g) all.set(k, (g = { ...r, key: k, n: 0, rx: 0, tx: 0, rate: 0, s: new Map(), peers: [], more: 0 }));
    g.n += r.n; g.rx += r.rx; g.tx += r.tx; g.rate += r.rate ?? 0;
    g.s.set(r.s, (g.s.get(r.s) ?? 0) + r.rx + r.tx);
    g.peers.push(...(r.peers ?? []).map((p) => [p, r.s]));
    g.more += r.more ?? 0;
  }
  return [...all.values()].sort((a, b) => b.rx + b.tx - a.rx - a.tx || b.n - a.n);
}

const drawn = new Map(); // key -> its elements, kept so that the moving dots don't start over
let spots = [];

function highlight(keys) {
  for (const [k, e] of drawn) for (const x of Object.values(e)) x.classList.toggle("dim", keys != null && !keys.includes(k));
}

function drawMap(list) {
  const s = $("svg"), v = VIEW[zoom], box = $("map");
  if (!box.clientWidth || !box.clientHeight) return; // no style yet: drawn once it has a size
  const k = Math.max(v[2] / box.clientWidth, v[3] / box.clientHeight); // map units per pixel
  const w = box.clientWidth * k, h2 = box.clientHeight * k;
  s.setAttribute("viewBox", [v[0] + (v[2] - w) / 2, v[1] + (v[3] - h2) / 2, w, h2].join(" "));
  const home = at(traffic?.home ?? { lat: 51, lon: 10 });
  const places = new Map();
  for (const g of list) {
    if (g.lat == null) continue;
    const key = `${g.d}|${g.lat}|${g.lon}`;
    let p = places.get(key);
    if (!p) places.set(key, (p = { d: g.d, lat: g.lat, lon: g.lon, b: 0, list: [] }));
    p.b += g.rx + g.tx;
    p.list.push(g);
  }
  // A month has thousands of places: past the busiest ones the map is only a tangle (the list has them all).
  for (const [key] of [...places].sort((a, b) => b[1].b - a[1].b).slice(150)) places.delete(key);
  for (const [key, e] of drawn) {
    if (!places.has(key)) {
      Object.values(e).forEach((x) => x.remove());
      drawn.delete(key);
    }
  }
  const thin = places.size > 40 ? 0.55 : 1;
  for (const [key, p] of places) {
    const a = at(p), len = Math.hypot(home[0] - a[0], home[1] - a[1]);
    const lift = Math.min(len * (p.d === "in" ? 0.2 : 0.32), 60);
    const mid = `${(a[0] + home[0]) / 2} ${(a[1] + home[1]) / 2 - lift}`;
    const path = p.d === "in" ? `M${a}Q${mid} ${home}` : `M${home}Q${mid} ${a}`;
    const heavy = Math.min(5, 1 + Math.log10(1 + p.b / 20000)) * thin;
    let e = drawn.get(key);
    if (!e) {
      e = { arc: svg("path", { class: `arc ${p.d}` }), flow: svg("path", { class: `flow ${p.d}` }), spot: svg("circle", { class: `spot ${p.d}` }) };
      drawn.set(key, e);
      $("arcs").append(e.arc, e.flow);
      $("spots").append(e.spot);
    }
    for (const x of [e.arc, e.flow]) if (x.getAttribute("d") !== path) x.setAttribute("d", path);
    e.arc.setAttribute("stroke-width", heavy);
    e.spot.setAttribute("cx", a[0]);
    e.spot.setAttribute("cy", a[1]);
    e.spot.setAttribute("r", (2.5 + heavy) * k);
  }
  const h = $("home");
  h.firstChild.setAttribute("cx", home[0]); h.firstChild.setAttribute("cy", home[1]);
  h.firstChild.setAttribute("r", 5 * k); h.firstChild.setAttribute("stroke-width", 2 * k);
  h.lastChild.setAttribute("x", home[0]); h.lastChild.setAttribute("y", home[1] + 17 * k);
  h.lastChild.setAttribute("font-size", 12 * k); h.lastChild.setAttribute("stroke-width", 3 * k);

  const by = new Map();
  for (const [key, p] of places) {
    const w = `${p.lat}|${p.lon}`;
    if (!by.has(w)) by.set(w, { at: at(p), keys: [], list: [] });
    by.get(w).keys.push(key);
    by.get(w).list.push(...p.list);
  }
  spots = [...by.values()];
}

// The nearest place to the pointer, so that neighbours can be told apart with a finger, too.
function point(e) {
  const m = $("svg").getScreenCTM(), box = $("map").getBoundingClientRect(), tip = $("tip");
  let best, far = 28;
  for (const p of spots) {
    const x = p.at[0] * m.a + m.e, y = p.at[1] * m.d + m.f, away = Math.hypot(x - e.clientX, y - e.clientY);
    if (away < far) { far = away; best = { ...p, x: x - box.left, y: y - box.top }; }
  }
  if (!best || e.target.closest("#zoom")) return leave();
  tip.replaceChildren(el("b", "", place(best.list[0])));
  for (const g of best.list.slice(0, 6)) tip.append(el("div", "", `${g.d === "in" ? "in from" : "out to"} ${g.org || "unknown network"}: ${bytes(g.rx + g.tx)}`));
  if (best.list.length > 6) tip.append(el("div", "", `and ${best.list.length - 6} more networks`));
  tip.style.display = "block";
  tip.style.left = `${Math.max(6, Math.min(best.x + 12, box.width - tip.offsetWidth - 6))}px`;
  tip.style.top = `${Math.max(6, Math.min(best.y + 14, box.height - tip.offsetHeight - 6))}px`;
  highlight(best.keys);
}
function leave() {
  $("tip").style.display = "none";
  highlight(null);
}

function destination(g) {
  const row = el("div", `d ${g.d}`), b = el("button"), what = el("span"), n = el("span", "n", bytes(g.rx + g.tx));
  const names = [...g.s].sort((x, y) => y[1] - x[1]).map(([s]) => s);
  what.append(el("span", "nm", g.org || "Unknown network"),
    el("small", "", `${place(g)} · ${names.slice(0, 3).join(", ")}${names.length > 3 ? ` and ${names.length - 3} more` : ""}`));
  n.append(el("small", "", g.rate > 1000 ? `${bytes(g.rate)}/s` : count(g.n, "conn.", "conn.")));
  b.append(el("em", "", g.d), what, n);
  row.dataset.id = g.key;
  b.setAttribute("aria-expanded", openDest === g.key);
  b.onclick = () => { openDest = openDest === g.key ? null : g.key; drawTraffic(); };
  b.onpointerenter = () => highlight([`${g.d}|${g.lat}|${g.lon}`]);
  b.onpointerleave = () => highlight(null);
  row.append(b);
  if (openDest === g.key) {
    const ul = el("ul");
    ul.append(el("li", "", `${bytes(g.rx)} received, ${bytes(g.tx)} sent, ${count(g.n, "connection", "connections")}`));
    for (const [p, s] of g.peers) {
      const [ip, proto, port] = p.split(" ");
      ul.append(el("li", "", `${ip}, ${proto} port ${port}, ${s}`));
    }
    if (g.more) ul.append(el("li", "", `and ${g.more} more addresses`));
    if (range !== "live") ul.append(el("li", "", "Single addresses are only kept for the live view."));
    row.append(ul);
  }
  return row;
}

// The busiest services, as bars and as the quickest filter.
function shares() {
  const all = new Map();
  for (const r of ofDirection()) {
    let s = all.get(r.s);
    if (!s) all.set(r.s, (s = { name: r.s, in: 0, out: 0 }));
    s[r.d] += r.rx + r.tx;
  }
  const list = [...all.values()].sort((a, b) => b.in + b.out - a.in - a.out), top = list.slice(0, 6), most = top[0] ? top[0].in + top[0].out : 1;
  if (svc && all.has(svc) && !top.some((s) => s.name === svc)) top[5] = all.get(svc);
  return top.map((s) => {
    const b = button("", () => choose(svc === s.name ? "" : s.name)), rail = el("span", "rail"), sum = s.in + s.out;
    for (const d of ["in", "out"]) {
      const i = el("i", d);
      i.style.width = `${(100 * s[d]) / (most || 1)}%`;
      rail.append(i);
    }
    b.append(el("span", "nm", s.name), el("span", "n", bytes(sum)), rail);
    b.setAttribute("aria-pressed", svc === s.name);
    const wrap = el("div");
    wrap.dataset.id = s.name;
    b.style.width = "100%";
    wrap.append(b);
    return wrap;
  });
}

function choose(name) {
  svc = name;
  drawTraffic();
  if (state) drawServices();
}

function press(box, value) {
  for (const b of $(box).children) b.setAttribute("aria-pressed", b.dataset.v === value);
}

function drawTraffic() {
  press("dir", dir); press("range", range); press("zoom", zoom);
  const names = [...new Set((traffic?.rows ?? []).map((r) => r.s))].sort((a, b) => a.localeCompare(b));
  if (svc && !names.includes(svc)) names.push(svc);
  if ([...$("svc").options].slice(1).map((o) => o.value).join("|") !== names.join("|")) {
    $("svc").replaceChildren(new Option("All services", ""), ...names.map((n) => new Option(n, n)));
  }
  $("svc").value = svc;
  const list = groups();
  drawMap(list);
  fill($("shares"), shares());
  $("count").textContent = `${PLAIN[range]}${traffic ? `, ${count(list.reduce((n, g) => n + g.n, 0), "connection", "connections")}` : ""}`;

  const shown = list.slice(0, allDest ? MOST : DEST), rows = shown.map(destination);
  if (trafficError) rows.unshift(el("p", "note", trafficError));
  else if (!list.length) rows.push(el("p", "note", traffic ? "Nothing to show for this choice." : "Loading"));
  if (allDest && list.length > MOST) rows.push(el("p", "note", `The ${MOST} biggest of ${list.length.toLocaleString("en")}. Pick a service to see others.`));
  if (list.length > DEST) {
    const more = el("div");
    more.dataset.id = "|more";
    more.append(button(allDest ? "Show fewer" : `Show all ${list.length.toLocaleString("en")}`, () => { allDest = !allDest; drawTraffic(); }));
    more.style.marginTop = "12px";
    rows.push(more);
  }
  fill($("dest"), rows);
  const notes = [];
  if (range !== "live" && traffic?.first && traffic.first > Date.now() / 1000 - { "24h": 86400, "7d": 604800, "30d": 2592000 }[range]) notes.push(`Recorded since ${when(traffic.first)}.`);
  if (traffic?.tries.in && dir !== "out") notes.push(`${count(traffic.tries.in, "attempt", "attempts")} from outside got no answer or gave up, mostly scanners. Not on the map.`);
  if (traffic) notes.push(traffic.vpn ? "Downloads run through the VPN: the map shows their real destinations." : "The VPN can't be looked into right now: its downloads are missing.");
  $("tries").textContent = notes.join(" ");
}

// ── What needs someone ──
const kind = (s) => (pending.has(s.id) ? "busy" : s.state);
const DOING = { start: "Starting", stop: "Stopping", restart: "Restarting" };

function act(s, action) {
  ask = null;
  failure.delete(s.id);
  pending.set(s.id, { action });
  drawState();
  call("/api/act", { id: s.id, action })
    .catch((e) => {
      // Restarting Caddy or the login cuts this very answer off: then the next state tells how it went.
      if (!(e instanceof TypeError) && !e.signedOut && !/HTTP 50[234]/.test(e.message)) failure.set(s.id, e.message);
    })
    .finally(async () => {
      await loadState();
      pending.delete(s.id);
      drawState();
    });
}

// The question before an action, or the actions themselves.
function actions(s, more = []) {
  const acts = el("div", "acts"), now = kind(s), asked = ask?.id === s.id && now !== "busy";
  let text = null;
  if (asked) {
    const stop = ask.action === "stop";
    text = stop ? `Stop ${s.name}? ${s.kind === "container" ? "It stays off until you start it here, also after a reboot." : "It stays off until you start it here. A reboot or a deploy can start it, too."}` : s.core;
    acts.append(button(stop ? "Yes, stop" : "Yes, restart", () => act(s, ask.action)), button("Cancel", () => { ask = null; drawState(); }));
  } else if (now !== "busy") {
    const off = now === "stopped" || now === "asleep", question = (action) => () => { ask = { id: s.id, action }; drawState(); };
    if (off) acts.append(button("Start", () => act(s, "start")));
    else acts.append(button("Restart", s.core ? question("restart") : () => act(s, "restart")));
    if (!off && now !== "bad" && !s.core && s.kind !== "vm") acts.append(button("Stop", question("stop")));
    acts.append(...more);
  }
  return [text, acts];
}

function alerts() {
  const out = [];
  const warn = (text, ...rest) => {
    const w = el("div", "warn");
    w.append(el("div", "", text), ...rest);
    out.push(w);
  };
  if (connection) warn(connection.signedOut ? "You are signed out." : connection.text, ...(connection.signedOut ? [button("Sign in", () => location.reload())] : []));
  if (!state) return out;
  for (const s of state.services) {
    // One we are just restarting keeps its block, so that it doesn't jump away under the pointer.
    if (s.state !== "bad") continue;
    const box = el("div", "down"), what = el("div"), [question, acts] = actions(s);
    box.dataset.id = s.id;
    const busy = pending.get(s.id);
    what.append(el("b", "", s.name), el("p", "", busy ? DOING[busy.action] : question ?? `${s.text}${s.since ? `. Since ${when(s.since)}` : ""}.`));
    if (failure.has(s.id)) what.append(el("p", "", `That didn't work: ${failure.get(s.id)}`));
    box.append(what, acts);
    out.push(box);
  }
  for (const u of state.failed) {
    const box = el("div", "down"), what = el("div");
    what.append(el("b", "", u.unit.replace(/\.service$/, "")), el("p", "", `Failed: ${u.description}. Its log: journalctl -u ${u.unit}`));
    box.append(what);
    out.push(box);
  }
  for (const p of state.problems) warn(`${p}.`);
  return out;
}

// ── The tiles ──
function meter(share) {
  const m = el("div", "meter"), on = Math.min(20, share > 0 ? Math.max(1, Math.round(share * 20)) : 0);
  for (let i = 0; i < 20; i++) m.append(el("i", i < on ? "on" : ""));
  return m;
}

function tile(name, big, unit, picture, below, hot) {
  const t = el("div", hot ? "tile hot" : "tile"), b = el("b", "", big);
  b.append(" ", el("small", "", unit));
  t.append(el("p", "", name), b, picture, el("p", "", below));
  return t;
}

function spark(net) {
  const s = svg("svg", { class: "spark", viewBox: "0 0 100 20", preserveAspectRatio: "none", "aria-hidden": "true" });
  const top = Math.max(1000, ...net.received, ...net.sent);
  for (const line of [net.received, net.sent]) {
    s.append(svg("path", { d: `M${line.map((v, i) => `${((100 * i) / (line.length - 1)).toFixed(1)} ${(18.5 - (17 * v) / top).toFixed(1)}`).join("L")}` }));
  }
  return s;
}

function tiles() {
  const h = state.host, net = state.net;
  const most = (key) => state.services.filter((s) => s[key] != null).sort((a, b) => b[key] - a[key])[0];
  const cpu = most("cpu"), ram = most("ram"), [ramUsed, ramUnit] = size(h.ram), [rx, rxUnit] = size(net?.rx ?? 0);
  return [
    tile("CPU", h.cpu == null ? "…" : percent(h.cpu).replace(" %", ""), "%", meter((h.cpu ?? 0) / 100), cpu?.cpu >= 0.5 ? `${cpu.name} ${percent(cpu.cpu)}` : "nothing busy", h.cpuMinute >= HIGH.cpu),
    tile("RAM", ramUsed, `${ramUnit} of ${bytes(h.ramTotal)}`, meter(h.ram / h.ramTotal), ram ? `${ram.name} ${bytes(ram.ram)}` : "", (100 * h.ram) / h.ramTotal >= HIGH.ram),
    net ? tile("Internet", rx, `${rxUnit}/s received`, spark(net), `${bytes(net.tx)}/s sent`) : tile("Internet", "…", "", meter(0), "no data"),
    ...h.disks.map((d) => { const [n, u] = size(d.free); return tile(d.name, n, `${u} free`, meter(d.used / d.total), `${Math.round((100 * d.used) / d.total)} % used`, (100 * d.used) / d.total >= HIGH.disk); }),
  ];
}

// ── Who is watching ──
const work = (w) => [w.series, w.season != null && w.episode != null && `S${String(w.season).padStart(2, "0")}E${String(w.episode).padStart(2, "0")}`, w.title].filter(Boolean).join(" ");

function watching() {
  const w = state.watching;
  if (w.error) return [el("p", "", `${w.error}.`)];
  if (!w.now.length) return [el("p", "", w.last ? `Nobody right now. Last: ${w.last.user}, ${work(w.last)}, until ${when(w.last.ended)}.` : "Nobody right now.")];
  return w.now.map((x) => {
    const row = el("div", x.paused ? "w paused" : "w"), what = el("span", "", work(x));
    what.title = work(x);
    row.append(el("i"), el("b", "", x.user), what,
      el("span", "where", [x.paused && "paused", x.device, x.converting && "converting", `${Math.max(1, Math.round(x.seconds / 60))} min`].filter(Boolean).join(", ")));
    return row;
  });
}

// ── The list ──
const shownName = (s) => (sort === "group" && s.group === "Virtual machines" ? s.name.replace(/^VM: /, "") : s.name);

function service(s) {
  const now = kind(s), on = open === s.id, off = now === "asleep" || now === "stopped", row = el("div"), b = el("button", off ? "r off" : "r");
  b.append(el("i", now === "ok" ? "q" : `q ${now}`), el("span", "nm", shownName(s)), el("span", "ver", s.version.split(" ")[0]),
    el("span", s.cpu >= HIGH.serviceCpu ? "high" : s.cpu >= 0.05 ? "" : "z", off || now === "busy" ? "" : percent(s.cpu)),
    el("span", off || now === "busy" ? "z" : (100 * s.ram) / state.host.ramTotal >= HIGH.serviceRam ? "high" : "", now === "busy" ? "…" : off || now === "unknown" ? now : bytes(s.ram)));
  row.dataset.id = s.id;
  b.setAttribute("aria-expanded", on);
  b.onclick = () => { open = on ? null : s.id; ask = null; drawState(); };
  row.append(b);
  if (!on) return row;

  const box = el("div", "open"), more = [];
  if (traffic?.rows.some((r) => r.s === s.name)) {
    more.push(button(svc === s.name ? "All traffic" : "Show traffic", () => {
      dir = "both";
      choose(svc === s.name ? "" : s.name);
      $("h-traffic").scrollIntoView({ behavior: matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth" });
    }));
  }
  if (s.url && now === "ok") {
    const a = el("a", "", "Open");
    a.href = s.url; a.target = "_blank"; a.rel = "noreferrer";
    more.push(a);
  }
  const [question, acts] = actions(s, more), busy = pending.get(s.id);
  if (failure.has(s.id)) box.append(el("p", "bad", `That didn't work: ${failure.get(s.id)}`));
  const facts = [s.version && `version ${s.version}`, s.parts > 1 && `${s.parts} parts`].filter(Boolean).join(", ");
  box.append(el("p", "", busy ? DOING[busy.action] : question ?? [`${s.text}${s.since ? `, since ${when(s.since)}` : ""}`, facts].filter(Boolean).join(", ")));
  if (s.note && !question) box.append(el("p", "", s.note));
  if (acts.childNodes.length) box.append(acts);
  row.append(box);
  return row;
}

function table(title, rows) {
  const g = el("div", "group"), h = el("div", "cols");
  h.append(el("span"), el("b", "", title), el("span", "", "Version"), el("span", "", "CPU"), el("span", "", "RAM"));
  g.append(h, ...rows.map(service));
  return g;
}

function drawServices() {
  const words = find.toLowerCase().split(/\s+/).filter(Boolean);
  const list = state.services.filter((s) => words.every((w) => `${s.name} ${s.group} ${s.state}`.toLowerCase().includes(w)));
  const n = innerWidth < 700 ? 1 : innerWidth < 1240 ? 2 : 3, columns = Array.from({ length: n }, () => ({ rows: 0, tables: [] }));
  if (sort === "group") {
    // The biggest group first, each to the shortest column; inside a column in the usual order. An opened
    // row doesn't count, or the groups would jump.
    const all = [...new Set(state.services.map((s) => s.group))].map((name, i) => ({ name, i, list: list.filter((s) => s.group === name) })).filter((g) => g.list.length);
    for (const g of [...all].sort((a, b) => b.list.length - a.list.length || a.i - b.i)) {
      const c = columns.reduce((a, b) => (b.rows < a.rows ? b : a));
      c.rows += g.list.length + 2;
      c.tables.push(g);
    }
    for (const c of columns) c.tables.sort((a, b) => a.i - b.i);
    columns.sort((a, b) => (a.tables[0]?.i ?? 99) - (b.tables[0]?.i ?? 99));
  } else {
    list.sort(sort === "name" ? (a, b) => a.name.localeCompare(b.name) : (a, b) => (b[sort] ?? -1) - (a[sort] ?? -1));
    const each = Math.ceil(list.length / n);
    columns.forEach((c, i) => { const part = list.slice(i * each, (i + 1) * each); if (part.length) c.tables.push({ name: "Service", list: part }); });
  }
  $("list").style.setProperty("--n", n);
  const rows = columns.filter((c) => c.tables.length).map((c) => { const d = el("div"); d.append(...c.tables.map((g) => table(g.name, g.list))); return d; });
  fill($("list"), rows.length ? rows : [el("p", "", "No service matches.")]);
}

function drawState() {
  fill($("alerts"), alerts());
  if (!state) return;
  const n = (k) => state.services.filter((s) => kind(s) === k).length;
  const down = state.services.filter((s) => s.state === "bad").length, wrong = down + state.failed.length + state.problems.length;
  $("sum").textContent = !wrong ? "All services healthy" : wrong === down ? `${count(down, "service is", "services are")} down` : `${count(wrong, "thing needs", "things need")} attention`;
  $("light").className = wrong ? "bad" : "ok";
  document.title = wrong ? `(${wrong}) NAS` : "NAS";
  $("sum2").textContent = [`${n("ok")} running`, n("busy") && `${n("busy")} changing`, n("stopped") && `${n("stopped")} stopped`, n("asleep") && `${n("asleep")} asleep until used`,
    `up ${uptime(state.host.uptime)}`].filter(Boolean).join(", ");
  $("at").textContent = `updated ${new Date(state.at * 1000).toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit", second: "2-digit" })}`;
  $("host").replaceChildren(...tiles());
  $("watch").hidden = !state.watching;
  if (state.watching) fill($("watching"), watching());
  drawServices();
}

// ── Setting up ──
function segment(box, items, set) {
  $(box).replaceChildren(...items.map(([v, text]) => {
    const b = button(text, () => set(v));
    b.dataset.v = v;
    return b;
  }));
}
segment("dir", [["both", "Both"], ["in", "In"], ["out", "Out"]], (v) => { dir = v; drawTraffic(); });
segment("zoom", [["World", "World"], ["Europe", "Europe"]], (v) => { zoom = v; leave(); drawTraffic(); });
segment("range", [["live", "Live"], ["24h", "24 h"], ["7d", "7 days"], ["30d", "30 days"]], (v) => { range = v; openDest = null; press("range", v); wakeTraffic(); });
$("svc").onchange = (e) => choose(e.target.value);
$("sort").onchange = (e) => { sort = e.target.value; if (state) drawServices(); };
$("find").oninput = (e) => { find = e.target.value; if (state) drawServices(); };
$("map").onpointermove = $("map").onpointerdown = point;
$("map").onpointerleave = leave;
let columns = 0;
addEventListener("resize", () => {
  const n = innerWidth < 700 ? 1 : innerWidth < 1240 ? 2 : 3;
  if (state && n !== columns) drawServices();
  columns = n;
});

const home = svg("g", { id: "home" });
const label = svg("text", { "text-anchor": "middle", "font-weight": 600, "paint-order": "stroke", fill: "var(--text)", stroke: "var(--bg)" });
label.textContent = "NAS";
home.append(svg("circle", { fill: "var(--bg)", stroke: "var(--text)" }), label);
const land = svg("path", { class: "land" });
const lines = [60, 30, 0, -30].map((lat) => `M0 ${(84 - lat) / 0.36}H1000`).concat([-150, -120, -90, -60, -30, 0, 30, 60, 90, 120, 150].map((lon) => `M${(lon + 180) / 0.36} -200V600`));
$("svg").append(svg("path", { class: "net", d: lines.join("") }), land, svg("g", { id: "arcs" }), svg("g", { id: "spots" }), home);
LAND.then((d) => land.setAttribute("d", d.trim()));
new ResizeObserver(() => drawMap(groups())).observe($("map"));

// One request after the other, none while the page is in the background. Answers what asks for one now.
function repeat(load, pause) {
  let timer, turn = 0;
  const go = async () => {
    const mine = ++turn;
    clearTimeout(timer);
    if (!document.hidden) await load();
    if (mine === turn) timer = setTimeout(go, pause());
  };
  document.addEventListener("visibilitychange", go);
  go();
  return go;
}
drawTraffic();
repeat(loadState, () => 4000);
const wakeTraffic = repeat(loadTraffic, () => (range === "live" ? 4000 : 60000));
