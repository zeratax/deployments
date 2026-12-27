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

let state, traffic, trafficError;
let dir = "both", svc = "", range = "live", zoom = "World", sort = "group";
let open = null, ask = null, openDest = null, allDest = false;
const pending = new Map(); // service id -> what we just asked for, until the server says so itself
const failure = new Map(); // service id -> why an action failed

// ── Words and numbers ──
const bytes = (n) => {
  if (n == null) return "";
  let i = 0;
  while (n >= 1000 && i < 4) { n /= 1000; i++; }
  return `${n < 10 && i ? n.toFixed(1) : Math.round(n)} ${["B", "kB", "MB", "GB", "TB"][i]}`;
};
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
const count = (n, one, many) => `${n} ${n === 1 ? one : many}`;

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

function alertText(text, button, onclick) {
  $("alert").hidden = !text;
  $("alert").replaceChildren(text || "");
  if (button) {
    const b = el("button", "", button);
    b.onclick = onclick;
    $("alert").append(b);
  }
}

let misses = 0;
async function loadState() {
  try {
    state = await call("/api/state");
    misses = 0;
    alertText(state.problems.join(". "));
  } catch (e) {
    misses++;
    if (e.signedOut) alertText("You are signed out.", "Sign in", () => location.reload());
    else if (misses > 1) alertText(`The dashboard doesn't answer (${e.message}). Trying again.`);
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
  if (state) drawState();
}

// ── Traffic ──
const LAND = fetch("land.txt").then((r) => r.text());
const VIEW = { World: [110, 12, 820, 308], Europe: [430, 45, 170, 75] }; // x, y, width, height that must be seen
const at = (r) => [(r.lon + 180) / 0.36, (84 - r.lat) / 0.36];

const wanted = () => (traffic?.rows ?? []).filter((r) => (dir === "both" || r.d === dir) && (!svc || r.s === svc));

function groups() {
  const all = new Map();
  for (const r of wanted()) {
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
  const k = Math.max(v[2] / box.clientWidth, v[3] / box.clientHeight) || 1; // map units per pixel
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
  for (const [key, p] of places) {
    const a = at(p), len = Math.hypot(home[0] - a[0], home[1] - a[1]);
    const lift = Math.min(len * (p.d === "in" ? 0.2 : 0.32), 60);
    const mid = `${(a[0] + home[0]) / 2} ${(a[1] + home[1]) / 2 - lift}`;
    const path = p.d === "in" ? `M${a}Q${mid} ${home}` : `M${home}Q${mid} ${a}`;
    const heavy = Math.min(5.5, 1 + Math.log10(1 + p.b / 20000) * 1.1);
    let e = drawn.get(key);
    if (!e) {
      e = { arc: svg("path", { class: `arc ${p.d}` }), flow: svg("path", { class: "flow" }), spot: svg("circle", { class: `spot ${p.d}` }) };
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
  const row = el("div", `d ${g.d}`), b = el("button"), what = el("span", "", g.org || "Unknown network"), n = el("span", "n", bytes(g.rx + g.tx));
  const names = [...g.s].sort((x, y) => y[1] - x[1]).map(([s]) => s);
  what.append(el("small", "", `${place(g)} · ${names.slice(0, 3).join(", ")}${names.length > 3 ? ` and ${names.length - 3} more` : ""}`));
  n.append(el("small", "", g.rate > 1000 ? `${bytes(g.rate)}/s` : count(g.n, "connection", "connections")));
  b.append(el("em", "", g.d), what, n);
  row.dataset.key = g.key;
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
  const shown = allDest ? list : list.slice(0, 12), rows = shown.map(destination);
  if (trafficError) rows.unshift(el("p", "note", trafficError));
  else if (!list.length) rows.push(el("p", "note", traffic ? "Nothing to show for this choice." : "Loading…"));
  if (list.length > 12) {
    const b = el("button", "", allDest ? "Show fewer" : `Show all ${list.length}`);
    b.className = "all";
    b.onclick = () => { allDest = !allDest; drawTraffic(); };
    rows.push(b);
  }
  // Someone may be copying an address, or be here with the keyboard.
  const picked = getSelection(), box = $("dest");
  if (picked.isCollapsed || !box.contains(picked.anchorNode)) {
    const focus = document.activeElement?.closest?.(".d")?.dataset.key;
    box.replaceChildren(...rows);
    if (focus) [...box.children].find((r) => r.dataset.key === focus)?.firstChild.focus({ preventScroll: true });
  }
  const notes = [];
  if (range === "live") notes.push("Live shows the last 5 minutes.");
  else if (traffic?.first && traffic.first > Date.now() / 1000 - { "24h": 86400, "7d": 604800, "30d": 2592000 }[range]) notes.push(`Recorded since ${when(traffic.first)}.`);
  if (traffic?.tries.in && dir !== "out") notes.push(`${count(traffic.tries.in, "attempt", "attempts")} from outside got no answer or gave up, mostly scanners. Not on the map.`);
  if (traffic) notes.push(traffic.vpn ? "Downloads run through the VPN: the map shows their real destinations." : "The VPN can't be looked into right now: its downloads are missing.");
  $("tries").textContent = notes.join(" ");
}

// ── Services ──
const RANK = { bad: 0, unknown: 1 };

function act(s, action) {
  ask = null;
  failure.delete(s.id);
  pending.set(s.id, { action, until: Date.now() + 200000 });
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

function usage(s) {
  const parts = [];
  if (s.version) parts.push(`Version ${s.version}`);
  if (s.cpu != null) parts.push(`${percent(s.cpu)} CPU`);
  if (s.ram != null) parts.push(`${bytes(s.ram)} RAM${s.parts > 1 ? ` in ${s.parts} parts` : ""}`);
  return parts.join(", ");
}

function service(s) {
  const busy = pending.get(s.id), now = busy ? "busy" : s.state;
  const row = el("div", "s"), b = el("button"), on = open === s.id || now === "bad";
  b.append(el("i", `dot ${now}`), el("span", "nm", s.name), el("span", "ver", s.version),
    el("span", "num", now === "busy" ? "" : percent(s.cpu)),
    el("span", "num", now === "ok" || now === "bad" ? bytes(s.ram) : now === "busy" ? "…" : now));
  b.setAttribute("aria-expanded", on);
  b.onclick = () => { open = open === s.id ? null : s.id; ask = null; drawState(); };
  row.append(b);
  if (!on) return row;

  const box = el("div", "open"), acts = el("div", "acts");
  const button = (text, f) => {
    const x = el("button", "", text);
    x.onclick = f;
    acts.append(x);
  };
  const words = busy ? { start: "Starting", stop: "Stopping", restart: "Restarting" }[busy.action] : s.text + (s.since ? `, ${when(s.since)}` : "");
  if (failure.has(s.id)) box.append(el("p", "bad", `That didn't work: ${failure.get(s.id)}`));
  if (ask?.id === s.id && now !== "busy") {
    const stop = ask.action === "stop";
    const back = { container: "It stays off until you start it here, also after a reboot.", unit: "It stays off until you start it here. A reboot or a deploy can start it, too." }[s.kind];
    box.append(el("p", "", stop ? `Stop ${s.name}? ${back}` : s.core));
    button(stop ? "Yes, stop" : "Yes, restart", () => act(s, ask.action));
    button("Cancel", () => { ask = null; drawState(); });
  } else {
    box.append(el("p", "", words), el("p", "", usage(s)));
    if (s.note) box.append(el("p", "", s.note));
    if (now !== "busy") {
      const down = now === "stopped" || now === "asleep";
      if (!down) button("Restart", () => { if (s.core) { open = s.id; ask = { id: s.id, action: "restart" }; drawState(); } else act(s, "restart"); });
      if (down || (now === "bad" && !s.core)) button("Start", () => act(s, "start"));
      if (!down && !s.core && s.kind !== "vm") button("Stop", () => { open = s.id; ask = { id: s.id, action: "stop" }; drawState(); });
      if (traffic?.rows.some((r) => r.s === s.name)) {
        button(svc === s.name ? "Show all traffic" : "Show traffic", () => {
          svc = svc === s.name ? "" : s.name;
          dir = "both";
          drawTraffic();
          drawState();
          if (innerWidth < 1100) $("map").scrollIntoView({ behavior: "smooth", block: "center" });
        });
      }
      if (s.url && now === "ok") {
        const a = el("a", "", "Open");
        a.href = s.url; a.target = "_blank"; a.rel = "noreferrer";
        a.style.alignSelf = "center";
        acts.append(a);
      }
    }
  }
  box.append(acts);
  row.append(box);
  return row;
}

function drawState() {
  if (!state) return;
  const all = state.services, kind = (s) => (pending.has(s.id) ? "busy" : s.state);
  const bad = all.filter((s) => kind(s) in RANK).sort((a, b) => RANK[kind(a)] - RANK[kind(b)]);
  const n = (k) => all.filter((s) => kind(s) === k).length, wrong = bad.length + state.failed.length;
  $("sum").textContent = wrong ? `${count(wrong, "thing needs", "things need")} attention` : "All services healthy";
  document.title = wrong ? `(${wrong}) NAS` : "NAS";
  $("sum2").textContent = [`${n("ok")} running`, n("busy") && `${n("busy")} changing`, n("stopped") && `${n("stopped")} stopped`, n("asleep") && `${n("asleep")} asleep until used`].filter(Boolean).join(", ");

  const h = state.host, meter = (name, text, share) => {
    const d = el("div"), dd = el("dd", "", text), bar = el("i"), fill = el("b", share > 0.95 ? "full" : "");
    fill.style.width = `${Math.round(100 * Math.min(1, share))}%`;
    bar.append(fill);
    dd.append(bar);
    d.append(el("dt", "", name), dd);
    return d;
  };
  $("host").replaceChildren(
    meter("CPU", h.cpu == null ? "…" : percent(h.cpu), (h.cpu ?? 0) / 100),
    meter("RAM", `${bytes(h.ram)} of ${bytes(h.ramTotal)}`, h.ram / h.ramTotal),
    ...h.disks.map((d) => meter(d.name, `${bytes(d.free)} free`, d.used / d.total)),
  );

  // Typing or choosing must not be interrupted by a redraw: the list has only buttons, so keep the focus.
  const list = [], focus = document.activeElement?.closest?.(".s")?.dataset.id, inside = document.activeElement?.closest?.(".acts") ? [...document.activeElement.parentNode.children].indexOf(document.activeElement) : -1;
  const head = () => { const c = el("div", "cols"); c.append(el("span"), el("span"), el("span", "", "Version"), el("span", "", "CPU"), el("span", "", "RAM")); return c; };
  const add = (title, rows) => { if (rows.length) list.push(el("h3", "", title), ...rows); };
  add("Needs attention", [...state.failed.map((u) => { const f = el("div", "failed", u.unit); f.append(el("small", "", `Failed: ${u.description}`)); return f; }), ...bad.map(service)]);
  const rest = all.filter((s) => !bad.includes(s));
  list.push(head());
  if (sort === "group") for (const g of new Set(all.map((s) => s.group))) add(g, rest.filter((s) => s.group === g).map(service));
  else list.push(...rest.sort((a, b) => (b[sort] ?? -1) - (a[sort] ?? -1)).map(service));
  $("list").replaceChildren(...list);
  const names = [...bad, ...rest];
  $("list").querySelectorAll(".s").forEach((r) => { const s = names.find((x) => x.name === r.querySelector(".nm").textContent); if (s) r.dataset.id = s.id; });
  if (focus) {
    const r = $("list").querySelector(`.s[data-id="${CSS.escape(focus)}"]`);
    (inside >= 0 ? r?.querySelector(".acts")?.children[inside] : r?.firstChild)?.focus({ preventScroll: true });
  }
}

// ── Setting up ──
function segment(box, items, set) {
  $(box).replaceChildren(...items.map(([v, text]) => {
    const b = el("button", "", text);
    b.dataset.v = v;
    b.onclick = () => set(v);
    return b;
  }));
}
segment("dir", [["both", "Both"], ["in", "In"], ["out", "Out"]], (v) => { dir = v; drawTraffic(); });
segment("zoom", [["World", "World"], ["Europe", "Europe"]], (v) => { zoom = v; leave(); drawTraffic(); });
segment("range", [["live", "Live"], ["24h", "24 h"], ["7d", "7 days"], ["30d", "30 days"]], (v) => { range = v; openDest = null; press("range", v); wakeTraffic(); });
$("svc").onchange = (e) => { svc = e.target.value; drawTraffic(); drawState(); };
$("sort").onchange = (e) => { sort = e.target.value; drawState(); };
$("map").onpointermove = $("map").onpointerdown = point;
$("map").onpointerleave = leave;

const home = svg("g", { id: "home" });
const label = svg("text", { "text-anchor": "middle", "font-weight": 600, "paint-order": "stroke", fill: "var(--text)", stroke: "var(--bg)" });
label.textContent = "NAS";
home.append(svg("circle", { fill: "var(--text)", stroke: "var(--bg)" }), label);
const land = svg("path", { class: "land" });
$("svg").append(land, svg("g", { id: "arcs" }), svg("g", { id: "spots" }), home);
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
