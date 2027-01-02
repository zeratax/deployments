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
// Torrents go everywhere at once: who doesn't want them on the map says so once per device.
let torrents = true;
try { torrents = localStorage.getItem("torrents") !== "hide"; } catch { /* a browser that keeps nothing */ }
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
const minutes = (s) => (s < 5400 ? `${Math.floor(s / 60)} min` : `${(s / 3600).toFixed(1)} h`);
const uptime = (s) => (s < 7200 ? count(Math.round(s / 60), "minute", "minutes") : s < 172800 ? `${Math.round(s / 3600)} hours` : `${Math.floor(s / 86400)} days`);
const PLAIN = { live: "last 5 minutes", "1h": "last hour", "24h": "last 24 hours", "7d": "last 7 days", "30d": "last 30 days" };

// ── Drawing ──
// Every few seconds there is news. The page is not built anew for it: what is there stays and only changes
// where it differs, so focus, a finger on it, copied text and the place on the page survive.
const HANDLERS = ["onclick", "onpointerenter", "onpointerleave", "onpointermove", "onpointerdown"];

function become(old, now) {
  if (old.nodeType === Node.TEXT_NODE) {
    if (old.data !== now.data) old.data = now.data;
    return;
  }
  for (const { name } of [...old.attributes]) if (!now.hasAttribute(name)) old.removeAttribute(name);
  for (const { name, value } of now.attributes) if (name !== "style" && old.getAttribute(name) !== value) old.setAttribute(name, value);
  // Not as an attribute: the page's own policy (web.py) forbids those.
  if (old.style.cssText !== now.style.cssText) old.style.cssText = now.style.cssText;
  for (const h of HANDLERS) if (old[h] !== now[h]) old[h] = now[h];
  fill(old, [...now.childNodes]);
}

// `rows` are fresh elements. One with a data-id becomes the one that had it, the others go by their order.
function fill(box, rows) {
  const id = (e) => e.dataset?.id, named = new Map();
  for (const e of box.childNodes) if (id(e)) named.set(id(e), e);
  let next = box.firstChild;
  for (const now of rows) {
    let old = id(now) ? named.get(id(now)) : next;
    if (old && (old.nodeName !== now.nodeName || (!id(now) && id(old)))) old = undefined;
    if (!old) box.insertBefore(now, next);
    else {
      if (old === next) next = next.nextSibling;
      else box.insertBefore(old, next);
      become(old, now);
    }
  }
  while (next) {
    const gone = next;
    next = next.nextSibling;
    gone.remove();
  }
}

// What someone is reading stays where it is, also when something above gets taller. Pages scroll by whole
// pixels: what is left over is made up for the next time, or it would add up.
let left = 0;
function steady(draw) {
  if (scrollY < 1) return draw();
  const seen = (e) => { const r = e.getBoundingClientRect(); return r.bottom > 0 && r.top < innerHeight; };
  const row = [...document.querySelectorAll("#list [data-id] [data-id] [data-id]")].find(seen);
  const part = row ?? [...document.querySelectorAll("body > *")].find(seen), before = part?.getBoundingClientRect().top;
  draw();
  if (!part?.isConnected) return;
  const moved = part.getBoundingClientRect().top - before + left, whole = Math.round(moved);
  left = moved - whole;
  if (whole) scrollBy({ top: whole, behavior: "instant" });
}

// News waits until nobody is scrolling: changing the page then stops it under the finger.
let scrolled = 0;
for (const e of ["scroll", "touchmove"]) addEventListener(e, () => { scrolled = performance.now(); }, { passive: true });
async function still() {
  while (performance.now() - scrolled < 400) await new Promise((r) => setTimeout(r, 200));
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
  let news;
  try {
    news = await call("/api/state");
    misses = 0;
    connection = null;
  } catch (e) {
    misses++;
    if (e.signedOut) connection = { signedOut: true };
    else if (misses > 1) connection = { text: `The dashboard doesn't answer (${e.message}). Trying again.` };
  }
  await still();
  state = news ?? state;
  steady(drawState);
}

let trafficTurn = 0;
async function loadTraffic() {
  const turn = ++trafficTurn;
  try {
    const t = await call(`/api/traffic?range=${range}`);
    await still();
    if (turn !== trafficTurn) return; // the period was changed meanwhile
    traffic = t;
    trafficError = t.ok ? null : "The traffic data is not up to date.";
  } catch (e) {
    if (turn !== trafficTurn) return;
    trafficError = e.signedOut ? null : e.message;
  }
  steady(drawTraffic);
}

// ── Traffic ──
const LAND = fetch("land.txt").then((r) => r.text());
const VIEW = { World: [105, 12, 885, 308], Europe: [430, 45, 170, 75] }; // x, y, width, height that must be seen
const at = (r) => [(r.lon + 180) / 0.36, (84 - r.lat) / 0.36];

const hidden = (r) => !torrents && r.s === traffic.torrents && svc !== r.s; // picked by name it is wanted
const ofDirection = () => (traffic?.rows ?? []).filter((r) => (dir === "both" || r.d === dir) && !hidden(r));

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
    ul.append(el("li", "", `${g.org || "Unknown network"}, ${place(g)}: ${names.join(", ")}`));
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
  const notes = [], without = (traffic?.rows ?? []).filter(hidden), sum = (key) => without.reduce((n, r) => n + r[key], 0);
  $("torrents").hidden = !traffic?.torrents;
  $("torrents").textContent = torrents ? "Hide torrents" : "Show torrents";
  if (without.length) notes.push(`Torrents are hidden: ${bytes(sum("rx") + sum("tx"))} over ${count(sum("n"), "connection", "connections")}.`);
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
  if (state.ups?.onBattery) {
    const box = el("div", "down power"), what = el("div");
    what.append(el("b", "", `About ${minutes(state.ups.runtime)} left`),
      el("p", "", `The NAS has been running on the UPS since ${when(state.ups.since)}, now ${state.ups.charge} % charged. At ${state.ups.low} % it shuts itself down.`));
    box.append(what);
    out.unshift(box);
  }
  if (state.ups?.replace) warn("The UPS asks for a new battery.");
  for (const p of state.problems) warn(`${p}.`);
  return out;
}

// ── The tiles ──
function meter(share) {
  const m = el("div", "meter"), on = Math.min(20, share > 0 ? Math.max(1, Math.round(share * 20)) : 0);
  for (let i = 0; i < 20; i++) m.append(el("i", i < on ? "on" : ""));
  return m;
}

function tile(kind, name, big, unit, picture, below, hot) {
  const t = button("", () => openPop(kind, kind === "disk" ? name : undefined)), b = el("b", "", big);
  t.className = hot ? "tile hot" : "tile";
  t.setAttribute("aria-haspopup", "dialog");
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
    tile("cpu", "CPU", h.cpu == null ? "…" : percent(h.cpu).replace(" %", ""), "%", meter((h.cpu ?? 0) / 100), cpu?.cpu >= 0.5 ? `${cpu.name} ${percent(cpu.cpu)}` : "nothing busy", h.cpuMinute >= HIGH.cpu),
    tile("ram", "RAM", ramUsed, `${ramUnit} of ${bytes(h.ramTotal)}`, meter(h.ram / h.ramTotal), ram ? `${ram.name} ${bytes(ram.ram)}` : "", (100 * h.ram) / h.ramTotal >= HIGH.ram),
    net ? tile("net", "Internet", rx, `${rxUnit}/s down`, spark(net), `${bytes(net.tx)}/s up`) : tile("net", "Internet", "…", "", meter(0), "no data"),
    ...(state.ups ? [battery(state.ups)] : []),
    ...h.disks.map((d) => { const [n, u] = size(d.free); return tile("disk", d.name, n, `${u} free`, meter(d.used / d.total), `${Math.round((100 * d.used) / d.total)} % used`, (100 * d.used) / d.total >= HIGH.disk); }),
  ];
}

// Here full is good: the whole meter has one colour.
function battery(u) {
  const m = meter(u.charge / 100);
  m.classList.add(u.charge <= u.low + 10 ? "empty" : u.charge < 50 ? "half" : "full");
  return tile("ups", "UPS", String(u.charge), "% charged", m, u.onBattery ? `on battery, ${minutes(u.runtime)}` : `${u.watts} W, for ${minutes(u.runtime)}`, u.onBattery);
}

// ── The tiles' pop-ups: what they showed over time, and what takes the space ──
const RANGE = { "1h": "1 h", "24h": "24 h", "7d": "7 days", "30d": "30 days" };
const rate = (n) => `${bytes(n)}/s`, watt = (n) => `${Math.round(n)} W`;
const POPS = {
  cpu: { title: "CPU", say: percent, now: () => [state.host.cpu], lines: ["whole NAS"], by: "By service, average" },
  ram: { title: "RAM", say: bytes, now: () => [state.host.ram], lines: ["without file cache"], by: "By service, average" },
  net: { title: "Internet", say: rate, now: () => [state.net?.rx, state.net?.tx], lines: ["down", "up"], by: "By service, down and up" },
  ups: { title: "UPS", say: watt, now: () => [state.ups?.watts], lines: ["load"], by: "Power cuts" },
};
let pop = null; // { kind, disk, data, error, at: a moment in the graph, path: folders opened, pick: a rectangle }
let popRange = "24h", popTurn = 0;

function openPop(kind, disk) {
  pop = { kind, disk, path: [] };
  $("pop").showModal(); // first: the rectangles need its width
  $("pop").scrollTop = 0;
  drawPop();
  loadPop();
}

async function loadPop() {
  const turn = ++popTurn, mine = pop;
  try {
    const data = await call(mine.disk ? `/api/space?disk=${encodeURIComponent(mine.disk)}` : `/api/history?metric=${mine.kind}&range=${popRange}`);
    if (turn !== popTurn || pop !== mine) return;
    Object.assign(pop, { data, error: null });
  } catch (e) {
    if (turn !== popTurn || pop !== mine) return;
    pop.error = e.signedOut ? "You are signed out." : e.message;
  }
  drawPop();
}

function drawPop() {
  if (!pop || !state) return;
  $("pop-h").textContent = POPS[pop.kind]?.title ?? "What takes the space";
  const tabs = pop.disk ? state.host.disks.map((d) => [d.name, d.name]) : Object.entries(RANGE);
  fill($("pop-tabs"), tabs.map(([v, text]) => {
    const b = button(text, () => {
      if (pop.disk) return openPopAgain(v);
      popRange = v;
      Object.assign(pop, { data: null, at: null });
      drawPop();
      loadPop();
    });
    b.setAttribute("aria-pressed", v === (pop.disk ?? popRange));
    return b;
  }));
  fill($("pop-body"), pop.disk ? space() : past());
}

function openPopAgain(disk) {
  pop = { kind: "disk", disk, path: [] };
  drawPop();
  loadPop();
}

// Four steps of a round number, from zero to above the highest point.
function steps(most) {
  const unit = 10 ** Math.floor(Math.log10(most / 4)), by = [1, 2, 2.5, 5, 10].find((x) => x * unit * 4 >= most * 0.999) * unit;
  return [4, 3, 2, 1, 0].map((i) => i * by);
}

function past() {
  const p = POPS[pop.kind], d = pop.data, now = p.now(), out = [];
  const figure = (name, values, big) => {
    const f = el("div", big ? "now" : "");
    f.append(el("p", "", name), ...values.map((v) => el("b", "", v == null ? "…" : p.say(v))));
    return f;
  };
  const figures = el("div", "figures");
  figures.append(figure("now", now, true), figure("average", d?.average ?? now.map(() => null)), figure("highest minute", d?.peak ?? now.map(() => null)));
  out.push(figures);
  if (pop.error) return [...out, el("p", "note", `${pop.error}.`)];
  out.push(graph(p, d));
  if (d?.first == null || d.first > d.since + 2 * d.step) out.push(el("p", "note", !d ? "Loading" : d.first ? `Recorded since ${when(d.first)}.` : "Nothing recorded yet."));
  if (!d) return out;

  out.push(el("h3", "", p.by));
  if (pop.kind === "ups") {
    if (!d.cuts.length) out.push(el("p", "", "None in this time."));
    for (const [t, min] of d.cuts.slice(-12).reverse()) {
      const row = el("div", "by");
      row.append(el("span", "nm", when(t)), el("span"), el("span", "n", count(min, "minute", "minutes")));
      out.push(row);
    }
    return out;
  }
  const sum = (x) => x[1] + (x[2] ?? 0), items = d.items.slice(0, 8), rest = d.items.slice(8), most = items[0] ? sum(items[0]) : 1;
  if (rest.length) items.push([`${rest.length} others`, ...[1, 2].slice(0, now.length).map((i) => rest.reduce((n, x) => n + x[i], 0))]);
  if (!items.length) out.push(el("p", "", "Nothing recorded yet."));
  for (const [name, ...values] of items) {
    const row = el("div", values.length > 1 ? "by two" : "by"), rail = el("span", "rail");
    values.forEach((v, i) => {
      const bar = el("i", `l${i}`);
      bar.style.width = `${Math.min(100, (100 * v) / (most || 1))}%`;
      rail.append(bar);
    });
    row.append(el("span", "nm", name), rail, el("span", "n", values.map((v) => (pop.kind === "net" ? bytes(v) : p.say(v))).join(" / ")));
    out.push(row);
  }
  return out;
}

function graph(p, d) {
  const box = el("div", "graph"), marks = el("div", "marks"), area = el("div", "area"), below = el("div", "below"), said = el("p", "said");
  const points = d?.points ?? [], rows = p.lines.map((_, i) => points.map((x) => [x[0], x[i + 1] ?? 0]));
  const levels = steps(Math.max(...rows.flat().map((x) => x[1]), pop.kind === "cpu" ? 4 : pop.kind === "net" ? 4000 : pop.kind === "ups" ? 40 : 4e9));
  marks.append(...levels.map((v) => el("span", "", v ? p.say(v) : "0")));
  const s = svg("svg", { viewBox: "0 0 1000 200", preserveAspectRatio: "none", role: "img", "aria-label": `${p.title}, ${PLAIN[popRange]}` });
  s.append(svg("path", { class: "grid", d: [0, 50, 100, 150, 200].map((y) => `M0 ${y}H1000`).join("") }));
  if (d) {
    const x = (t) => ((1000 * (t - d.since)) / (d.until - d.since - d.step)).toFixed(1), y = (v) => (200 - (200 * v) / levels[0]).toFixed(1);
    for (const [t, min] of d.cuts ?? []) s.append(svg("path", { class: "cut", d: `M${x(t)} 0H${Math.max(x(t + min * 60), +x(t) + 3)}V200H${x(t)}Z` }));
    rows.forEach((row, i) => {
      // What was not recorded stays empty.
      const parts = [];
      for (const q of row) {
        const last = parts.at(-1)?.at(-1);
        if (last && q[0] - last[0] <= 2.5 * d.step) parts.at(-1).push(q);
        else parts.push([q]);
      }
      const line = (part) => (part.length > 1 ? part : [part[0], [part[0][0] + d.step / 2, part[0][1]]]).map(([t, v]) => `${x(t)} ${y(v)}`).join("L");
      if (!i) s.append(svg("path", { class: "under", d: parts.map((part) => `M${x(part[0][0])} 200L${line(part)}V200Z`).join("") }));
      s.append(svg("path", { class: `l${i}`, d: parts.map((part) => `M${line(part)}`).join("") }));
    });
    const at = pop.at == null ? null : points.reduce((a, b) => (Math.abs(b[0] - pop.at) < Math.abs(a[0] - pop.at) ? b : a), points[0]);
    if (at) s.append(svg("path", { class: "at", d: `M${x(at[0])} 0V200` }));
    const day = popRange === "7d" || popRange === "30d";
    for (const i of [0, 1, 2, 3, 4]) {
      const t = new Date(1000 * (d.since + (i * (d.until - d.since - d.step)) / 4));
      below.append(el("span", "", i === 4 ? "now" : day ? t.toLocaleDateString(undefined, { day: "numeric", month: "short" }) : t.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" })));
    }
    if (at) said.append(el("b", "", `${when(at[0])}: ${p.lines.map((name, i) => `${p.say(at[i + 1] ?? 0)}${p.lines.length > 1 ? ` ${name}` : ""}`).join(", ")}`));
    area.onpointermove = area.onpointerdown = (e) => {
      const r = $("pop-body").querySelector(".area").getBoundingClientRect();
      pop.at = d.since + Math.max(0, Math.min(1, (e.clientX - r.left) / r.width)) * (d.until - d.since - d.step);
      drawPop();
    };
    area.onpointerleave = (e) => { if (e.pointerType === "mouse" && pop) { pop.at = null; drawPop(); } };
  }
  if (!said.childNodes.length) p.lines.forEach((name, i) => { const k = el("span"); k.append(el("i", `l${i}`), name); said.append(k); });
  area.append(s);
  box.append(said, marks, area, el("span"), below);
  return box;
}

// Rectangles as square as they get (Bruls, Huizing, van Wijk). `list`: { size }, biggest first.
function squares(list, x, y, w, h) {
  const out = [], per = (w * h) / list.reduce((n, a) => n + a.size, 0);
  for (let i = 0; i < list.length && w > 0.5 && h > 0.5;) {
    const side = Math.min(w, h), row = [];
    let area = 0, worst = Infinity;
    while (i + row.length < list.length) {
      const a = list[i + row.length].size * per, all = area + a, most = row[0] ?? a;
      const next = Math.max((most * side * side) / (all * all), (all * all) / (a * side * side));
      if (next > worst) break;
      row.push(a);
      area = all;
      worst = next;
    }
    const deep = area / side;
    let along = 0;
    for (const a of row) {
      const long = a / deep;
      out.push({ ...(w >= h ? { x, y: y + along, w: deep, h: long } : { x: x + along, y, w: long, h: deep }), of: list[i++] });
      along += long;
    }
    if (w >= h) { x += deep; w -= deep; } else { y += deep; h -= deep; }
  }
  return out;
}

const folder = ([name, size, inside], up) => {
  const f = { name, size, up, kids: [] };
  if (Array.isArray(inside)) f.kids = inside.map((k) => folder(k, f));
  else f.name = `${inside.toLocaleString("en")} smaller ones`;
  return f;
};
const COLOURS = 6;

// What gets a colour of its own: the folders here; the one that has more than half of it all is opened already.
function parts(disk) {
  const into = pop.path.at(-1);
  let list = into ? into.kids : pop.data.folders.map((f) => folder(f));
  if (!into) {
    const all = list.reduce((n, f) => n + f.size, 0), big = list[0];
    if (big?.size > all / 2 && big.kids.some((k) => k.kids.length)) list = [...big.kids, ...list.slice(1)];
    if (disk.used - all > disk.used / 100) list.push({ name: "Snapshots and the rest", size: disk.used - all, kids: [], rest: true });
  } else if (!list.some((f) => f.kids.length)) return [{ ...into, colour: into.colour ?? 0, open: true }];
  list.sort((a, b) => b.size - a.size);
  const own = list.filter((f) => !f.rest).slice(0, COLOURS), others = list.filter((f) => !f.rest && !own.includes(f)), rest = list.filter((f) => f.rest);
  own.forEach((f, i) => { f.colour = i; });
  if (others.length) own.push({ name: others.length === 1 ? others[0].name : `${others.length} others`, size: others.reduce((n, f) => n + f.size, 0), kids: others, colour: "other" });
  return [...own, ...rest.map((f) => ({ ...f, colour: "rest" }))];
}

const much = (n) => (n >= 1e12 ? `${(n / 1e12).toFixed(1)} TB` : bytes(n));
const trail = (f) => (f.up ? `${trail(f.up)} / ${f.name}` : f.name);
let rects = []; // what is under the finger, by data-i

function space() {
  const disk = state.host.disks.find((d) => d.name === pop.disk), d = pop.data, out = [];
  if (!disk) return [el("p", "", "This disk isn't there.")];
  const share = (n) => `${n < disk.total / 200 ? "under 1" : Math.round((100 * n) / disk.total)} %`;
  const facts = [`${much(disk.used)} of ${much(disk.total)} used, ${much(disk.free)} free`];
  if (d?.week != null) facts.push(Math.abs(d.week) < disk.total / 5000 ? "hardly changing" : `about ${much(Math.abs(d.week))} ${d.week > 0 ? "more" : "less"} every week`);
  out.push(el("p", "facts", `${facts.join(", ")}.`));
  if (pop.error) return [...out, el("p", "note", `${pop.error}.`)];
  if (!d) return [...out, el("p", "note", "Loading")];
  if (!d.folders) return [...out, el("p", "note", "The folders are counted at night, once a week. The first count is still to come.")];

  const list = parts(disk), into = pop.path.at(-1), whole = into?.size ?? disk.used + disk.free;
  const look = (f) => () => { pop.path.push(f); pop.pick = null; drawPop(); };
  const opens = (f) => !f.open && !f.rest && f.kids.length > 0;
  if (into) {
    const crumbs = el("div", "crumbs");
    [null, ...pop.path].forEach((f, i, all) => {
      if (i) crumbs.append(el("span", "", "/"));
      crumbs.append(i === all.length - 1 ? el("b", "", f.name) : button(f?.name ?? pop.disk, () => { pop.path.length = i; pop.pick = null; drawPop(); }));
    });
    crumbs.append(el("span", "n", `${much(into.size)}, ${share(into.size)}`));
    out.push(crumbs);
  }
  if (list.length > 1 || !into) {
    const bar = el("div", "whole"), legend = el("div", "legend");
    for (const f of [...list, ...(into ? [] : [{ name: "Free", size: disk.free, kids: [], colour: "free" }])]) {
      const piece = el("i", `c-${f.colour}`), k = opens(f) ? button("", look(f)) : el("span");
      piece.style.width = `${(100 * f.size) / whole}%`;
      bar.append(piece);
      k.append(el("i", `c-${f.colour}`), el("span", "nm", f.name), el("span", "n", much(f.size)));
      legend.append(k);
    }
    out.push(bar, legend);
  }

  const said = el("p", "said");
  said.id = "pick";
  said.append(...picked());
  const map = el("div", "rects"), w = $("pop-body").clientWidth, h = w < 600 ? 460 : 440;
  map.setAttribute("role", "img");
  map.setAttribute("aria-label", `Rectangles, each as large as its folder: ${list.slice(0, 6).map((f) => `${f.name} ${much(f.size)}`).join(", ")}`);
  map.style.height = `${h}px`;
  rects = [];
  for (const g of squares(list, 0, 0, w, h)) {
    const f = g.of, pad = list.length > 1 ? 2 : 0;
    const inside = f.kids.length ? squares([...f.kids].sort((a, b) => b.size - a.size), g.x + pad, g.y + pad, g.w - 2 * pad, g.h - 2 * pad) : [{ ...g, x: g.x + pad, y: g.y + pad, w: g.w - 2 * pad, h: g.h - 2 * pad, of: f }];
    for (const r of inside) {
      if (r.w < 2.5 || r.h < 2.5) continue; // too small to see
      const e = el("div", `c-${f.colour}`), lines = Math.floor((r.h - 26) / 17);
      Object.assign(e.style, { left: `${r.x.toFixed(1)}px`, top: `${r.y.toFixed(1)}px`, width: `${(r.w - 1.5).toFixed(1)}px`, height: `${(r.h - 1.5).toFixed(1)}px` });
      e.dataset.i = rects.push({ of: r.of, group: opens(f) ? f : null }) - 1;
      if (r.w > 62 && lines > 0) {
        const name = el("b", "", r.of.name);
        name.style.webkitLineClamp = String(lines);
        e.className += " named";
        e.append(name, el("small", "", much(r.of.size)));
      }
      map.append(e);
    }
  }
  map.onpointermove = map.onpointerdown = (e) => {
    const r = rects[e.target.closest("[data-i]")?.dataset.i];
    if (!r || r.of === pop.pick?.of) return;
    pop.pick = { ...r, open: r.group && look(r.group) };
    fill($("pick"), picked());
  };
  out.push(said, map);
  if (list.length === 1 && list[0].kids.length) {
    out.push(el("h3", "", "The biggest"));
    for (const f of list[0].kids.slice(0, 12)) {
      const row = el("div", "by"), rail = el("span", "rail"), bar = el("i", `c-${list[0].colour}`);
      bar.style.width = `${(100 * f.size) / list[0].kids[0].size}%`;
      rail.append(bar);
      row.append(el("span", "nm", f.name), rail, el("span", "n", much(f.size)));
      out.push(row);
    }
  }
  out.push(el("p", "note", `Counted ${when(d.at)}, once a week. Files with two names count once.`));
  return out;
}

function picked() {
  const k = pop.pick;
  if (!k) return [el("span", "", "Tap one for its name and size.")];
  return [el("b", "", `${trail(k.of)}: ${much(k.of.size)}`), ...(k.open ? [button(`Look into ${k.group.name}`, k.open)] : [])];
}

// ── What is deployed ──
function deployed() {
  const d = state.deployed, line = (...parts) => { const p = el("p"); p.append(...parts.filter(Boolean)); return p; };
  if (d.kind === "unknown") return [line("Just switched, or not looked up yet: known within a few minutes.")];
  if (d.kind === "hand") return [line(el("b", "", "By hand, no release of main"), el("span", "", `since ${when(d.since)}`))];
  const link = (text, path) => { const a = el("a", "", text); a.href = `${d.url}/${path}`; a.target = "_blank"; a.rel = "noreferrer"; return a; };
  const pull = (w) => (w.pr ? link(`#${w.pr}`, `pull/${w.pr}`) : link(w.sha.slice(0, 8), `commit/${w.sha}`));
  // The IDs as `jj log` shows them, eight characters each.
  const ids = (name, c) => {
    const s = el("span"), git = link("", `commit/${c.id}`);
    git.append(el("code", "", c.id.slice(0, 8)));
    s.append(`${name}git `, git);
    if (c.change) s.append(" jj ", el("code", "", c.change.slice(0, 8)));
    return s;
  };
  const commit = d.commit ?? { id: d.rev }, change = d.merged ?? commit, title = el("span");
  title.append(el("b", "", change.title ?? `Release ${d.version}`));
  if (d.pr) title.append(" ", pull(d));
  const out = [line(title, el("span", "", `since ${when(d.since)}`)), line(ids("", change), d.merged && ids("merged as ", commit))];
  if (d.waiting.length) {
    const list = el("span");
    list.append(el("b", "", "Not live yet: "));
    d.waiting.slice(0, 8).forEach((w, i) => list.append(i ? ", " : "", pull(w)));
    if (d.waiting.length > 8) list.append(` and ${d.waiting.length - 8} more`);
    out.push(line(list, el("span", "", d.waiting[0].why || "waiting for the next look")));
  }
  return out;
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
  g.dataset.id = `|${title}`;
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
  const rows = columns.filter((c) => c.tables.length).map((c, i) => { const d = el("div"); d.dataset.id = `|${i}`; d.append(...c.tables.map((g) => table(g.name, g.list))); return d; });
  fill($("list"), rows.length ? rows : [el("p", "", "No service matches.")]);
}

function drawState() {
  fill($("alerts"), alerts());
  if (!state) return;
  const n = (k) => state.services.filter((s) => kind(s) === k).length;
  const down = state.services.filter((s) => s.state === "bad").length;
  const wrong = down + state.failed.length + state.problems.length + (state.ups?.onBattery ? 1 : 0) + (state.ups?.replace ? 1 : 0);
  const dark = state.ups?.onBattery; // nothing else matters as much: without power all of it stops
  $("sum").textContent = dark ? "The power is out" : !wrong ? "All services healthy" : wrong === down ? `${count(down, "service is", "services are")} down` : `${count(wrong, "thing needs", "things need")} attention`;
  $("light").className = wrong ? "bad" : "ok";
  document.title = dark ? `Power out, ${minutes(state.ups.runtime)}` : wrong ? `(${wrong}) NAS` : "NAS";
  $("sum2").textContent = [dark && wrong > 1 && `${count(wrong - 1, "other thing needs", "other things need")} attention`, `${n("ok")} running`, n("busy") && `${n("busy")} changing`, n("stopped") && `${n("stopped")} stopped`, n("asleep") && `${n("asleep")} asleep until used`,
    `up ${uptime(state.host.uptime)}`].filter(Boolean).join(", ");
  $("at").textContent = `updated ${new Date(state.at * 1000).toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit", second: "2-digit" })}`;
  fill($("host"), tiles());
  $("deploy").hidden = !state.deployed;
  if (state.deployed) fill($("deployed"), deployed());
  $("watch").hidden = !state.watching;
  if (state.watching) fill($("watching"), watching());
  drawServices();
  if (pop && !pop.disk) drawPop();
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
$("torrents").onclick = () => {
  torrents = !torrents;
  try { localStorage.setItem("torrents", torrents ? "show" : "hide"); } catch { /* then only until the page is closed */ }
  if (!torrents && svc === traffic?.torrents) svc = "";
  drawTraffic();
};
$("svc").onchange = (e) => choose(e.target.value);
$("sort").onchange = (e) => { sort = e.target.value; if (state) drawServices(); };
$("find").oninput = (e) => { find = e.target.value; if (state) drawServices(); };
$("map").onpointermove = $("map").onpointerdown = point;
$("map").onpointerleave = leave;
$("pop-x").onclick = () => $("pop").close();
$("pop").onclick = (e) => { if (e.target === $("pop")) $("pop").close(); }; // beside it
$("pop").onclose = () => { if (!$("pop").open) pop = null; }; // it comes late: the next one may be open already
setInterval(() => { if (pop && !pop.disk && !document.hidden) loadPop(); }, 60000);
let columns = 0;
addEventListener("resize", () => {
  if (pop) drawPop();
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
