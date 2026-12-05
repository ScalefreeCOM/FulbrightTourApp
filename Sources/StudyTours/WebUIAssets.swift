#if os(macOS)
/// The browser side of the web remote control: one page, no external files or libraries.
/// All data is inserted with textContent (never as HTML), so mail subjects etc. cannot inject markup.
enum WebUIAssets {
    static let html = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>Fulbright Study Tours – Remote</title>
<link rel="stylesheet" href="/app.css">
<script src="/app.js" defer></script>
</head>
<body>
<div id="login" class="login hidden">
  <form id="loginForm" class="card">
    <h1>★ Study Tours</h1>
    <p class="muted">Remote control of the app running on this Mac. Sign in with the Mac user's name and password.</p>
    <label>User name<input id="user" autocomplete="username" required></label>
    <label>Password<input id="password" type="password" autocomplete="current-password" required></label>
    <button type="submit">Sign in</button>
    <p id="loginError" class="error"></p>
  </form>
</div>
<div id="app" class="hidden">
  <header>
    <div class="brand">★ STUDY TOURS</div>
    <select id="program" title="Study tour (program)"></select>
    <div id="conn" class="conn"></div>
    <div class="spacer"></div>
    <span id="who" class="muted"></span>
    <button id="logout" class="ghost">Sign out</button>
  </header>
  <div id="status" class="status"></div>
  <main>
    <nav id="nav"></nav>
    <section id="content"></section>
    <aside id="glance"></aside>
  </main>
</div>
</body>
</html>
"""#

    static let css = #"""
:root { --bg:#0b1d3a; --panel:#13294d; --inset:#1b3762; --text:#f3f6fb; --muted:#a9b6cc; --accent:#3da5d9; --red:#c8102e; --ok:#3fb950; --warn:#e3a008; }
* { box-sizing:border-box; }
body { margin:0; font:15px/1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; background:var(--bg); color:var(--text); }
.hidden { display:none !important; }
.muted { color:var(--muted); }
.error { color:#ff8a8a; min-height:1.2em; }
button, select, input { font:inherit; color:inherit; }
button { background:var(--accent); color:#06182f; font-weight:600; border:0; border-radius:8px; padding:7px 12px; cursor:pointer; }
button.ghost { background:transparent; color:var(--text); font-weight:400; border:1px solid #ffffff40; }
button.small { padding:3px 9px; font-size:13px; }
button:disabled { opacity:.5; cursor:default; }
select, input { background:var(--inset); border:1px solid #ffffff30; border-radius:8px; padding:7px 10px; }
a { color:#8fd0ff; }
.login { min-height:100vh; display:flex; align-items:center; justify-content:center; padding:16px; }
.card { background:var(--panel); border-radius:16px; padding:24px; width:min(380px, 100%); display:flex; flex-direction:column; gap:12px; }
.card h1 { margin:0; font-size:20px; letter-spacing:2px; }
.card label { display:flex; flex-direction:column; gap:4px; font-size:13px; color:var(--muted); }
header { display:flex; align-items:center; gap:12px; padding:10px 16px; background:var(--panel); flex-wrap:wrap; }
.brand { font-weight:800; letter-spacing:2px; }
#program { max-width:360px; }
.spacer { flex:1; }
.conn { display:flex; gap:10px; font-size:12px; }
.dot { display:inline-block; width:8px; height:8px; border-radius:50%; margin-right:4px; background:gray; }
.dot.on { background:var(--ok); } .dot.problem { background:var(--warn); }
.status { padding:0 16px; }
.status > div { margin-top:8px; padding:8px 12px; border-radius:10px; display:flex; gap:10px; align-items:center; }
.status .busy { background:var(--inset); } .status .err { background:#6b0d17; } .status .warn { background:#ffd15a; color:#000; display:flex; gap:8px; align-items:center; } .status .toast { background:#1d4d2c; }
main { display:grid; grid-template-columns:220px 1fr 260px; gap:12px; padding:12px 16px; }
nav, #content, aside { background:var(--panel); border-radius:14px; padding:12px; min-width:0; }
nav button { display:flex; width:100%; justify-content:space-between; background:transparent; color:var(--text); font-weight:400; text-align:left; padding:7px 10px; }
nav button.sel { background:var(--inset); }
nav .label { font-size:11px; letter-spacing:1.5px; color:var(--muted); margin:12px 10px 4px; }
h2 { margin:0 0 4px; font-size:19px; }
h3 { margin:16px 0 6px; font-size:15px; }
.actions { display:flex; flex-wrap:wrap; gap:8px; margin:10px 0; }
.task { display:flex; align-items:flex-start; gap:10px; padding:7px 4px; border-bottom:1px solid #ffffff14; }
.task input { margin-top:3px; width:18px; height:18px; }
.task.done .title { text-decoration:line-through; color:var(--muted); }
.task .meta { font-size:12px; color:var(--muted); }
.task .overdue { color:#ff8a8a; }
.bar { height:6px; background:var(--inset); border-radius:3px; overflow:hidden; margin:6px 0 10px; }
.bar > div { height:100%; background:var(--accent); }
.tiles { display:grid; grid-template-columns:1fr 1fr; gap:8px; }
.tile { background:var(--inset); border-radius:10px; padding:8px; }
.tile .v { font-size:22px; font-weight:600; } .tile .l { font-size:11px; color:var(--muted); }
.tile.alert { background:#6b0d17; }
table { width:100%; border-collapse:collapse; font-size:14px; }
td, th { text-align:left; padding:6px 4px; border-bottom:1px solid #ffffff14; vertical-align:top; }
th { color:var(--muted); font-weight:500; font-size:12px; }
.tag { font-size:11px; padding:1px 6px; border-radius:6px; background:var(--inset); margin-left:4px; }
.tag.red { background:var(--red); }
.add { display:flex; gap:8px; margin-top:10px; } .add input { flex:1; }
@media (max-width: 900px) {
  main { grid-template-columns:1fr; }
  nav { display:flex; flex-wrap:wrap; gap:4px; } nav button { width:auto; } nav .label { display:none; }
}
"""#

    static let js = #"""
"use strict";
let state = null, view = "overview", lastJSON = "", pollTimer = null;

function h(tag, attrs, ...children) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) {
    if (v === null || v === undefined || v === false) continue;
    if (k.startsWith("on")) e.addEventListener(k.slice(2), v);
    else if (k === "class") e.className = v;
    else if (k === "style") e.style.cssText = v;   // CSSOM: allowed by the page's content security policy
    else if (k === "checked" || k === "disabled" || k === "selected") e[k] = !!v;
    else e.setAttribute(k, v);
  }
  for (const c of children.flat()) if (c !== null && c !== undefined && c !== false) e.append(c instanceof Node ? c : String(c));
  return e;
}
const $ = id => document.getElementById(id);
// replaceChildren() would print null/undefined/false as text: drop them (they mean "nothing to show")
function fill(el, ...children) { el.replaceChildren(...children.flat().filter(c => c !== null && c !== undefined && c !== false)); }
const fmtDate = s => s ? new Date(s).toLocaleDateString(undefined, { weekday: "short", day: "numeric", month: "short" }) : "";
const fmtTime = s => new Date(s).toLocaleString(undefined, { weekday: "short", day: "numeric", month: "short", hour: "2-digit", minute: "2-digit" });
const safeURL = u => (typeof u === "string" && u.startsWith("https://")) ? u : null;

async function api(path, body) {
  const opts = body === undefined ? {} : { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) };
  const r = await fetch(path, { credentials: "same-origin", cache: "no-store", ...opts });
  if (r.status === 401 && path !== "/api/login") { showLogin(); throw new Error("signed out"); }
  if (!r.ok) { let m = r.statusText; try { m = (await r.json()).error || m; } catch (_) {} throw new Error(m); }
  return r.status === 204 ? null : r.json();
}

function showLogin() {
  clearInterval(pollTimer); pollTimer = null; state = null; lastJSON = "";
  $("app").classList.add("hidden"); $("login").classList.remove("hidden");
  $("password").value = ""; $("user").focus();
}

async function load() {
  try {
    const s = await api("/api/state");
    $("login").classList.add("hidden"); $("app").classList.remove("hidden");
    const json = JSON.stringify(s);
    // don't re-draw while something is being typed into the page (it would clear the field)
    const typing = document.activeElement && document.activeElement.tagName === "INPUT" && document.activeElement.value;
    if (json !== lastJSON && !typing) { lastJSON = json; state = s; render(); }
    if (!pollTimer) pollTimer = setInterval(load, 2500);
  } catch (e) { if (e.message !== "signed out") console.warn(e); }
}

async function act(action, extra) {
  try { await api("/api/action", { action, ...(extra || {}) }); }
  catch (e) { if (e.message !== "signed out") flashError(e.message); }
  setTimeout(load, 300);
}
let localError = null;
function flashError(m) { localError = m; renderStatus(); setTimeout(() => { localError = null; renderStatus(); }, 6000); }

function render() {
  if (!state) return;
  // program selector
  const sel = $("program"); const current = state.tour.campaignId;
  fill(sel, h("option", { value: "" }, state.programs.length ? "Choose program…" : "No programs loaded"),
    ...(current && !state.programs.some(p => p.id === current) ? [h("option", { value: current, selected: true }, state.tour.name)] : []),
    ...state.programs.map(p => h("option", { value: p.id, selected: p.id === current }, p.name)));
  const c = state.connections;
  fill($("conn"), 
    h("span", { title: c.salesforceProblem || "" }, h("span", { class: "dot " + (c.salesforce ? (c.salesforceProblem ? "problem" : "on") : "") }), "Salesforce"),
    h("span", {}, h("span", { class: "dot " + (c.google ? "on" : "") }), "Google"),
    h("span", {}, h("span", { class: "dot " + (c.ai ? "on" : "") }), c.aiName));
  $("who").textContent = state.user + " · " + state.computer;
  renderStatus(); renderNav(); renderContent(); renderGlance();
}

function renderStatus() {
  const s = state || {};
  fill($("status"), 
    s.busy ? h("div", { class: "busy" }, "⏳ ", s.busy) : null,
    s.error ? h("div", { class: "err" }, h("span", {}, "⚠️ ", s.error), h("span", { class: "spacer" }),
      s.connections && s.connections.salesforceProblem ? h("button", { class: "small", onclick: () => act("reconnectSalesforce") }, "Reconnect") : null,
      h("button", { class: "small ghost", onclick: () => act("dismissError") }, "Dismiss")) : null,
    localError ? h("div", { class: "err" }, "⚠️ ", localError) : null,
    s.missingFields && s.missingFields.length ? h("div", { class: "warn" },
      h("span", {}, "⚠️ " + s.missingFields.length + " Salesforce field(s) missing: " + s.missingFields.slice(0, 4).join(", ") + (s.missingFields.length > 4 ? " …" : "")),
      h("span", { class: "spacer" }),
      s.canCreateFields && s.creatableFields ? h("button", { class: "small", onclick: () => {
        if (confirm("Create " + s.creatableFields + " field(s) in Salesforce for everyone?\n\n" + s.missingFields.join("\n"))) act("createMissingFields");
      } }, "Create fields") : null) : null,
    s.toast ? h("div", { class: "toast" }, "✓ ", s.toast) : null);
}

function navButton(id, label, right) {
  return h("button", { class: view === id ? "sel" : "", onclick: () => { view = id; render(); } }, h("span", {}, label), right ? h("span", { class: "muted" }, right) : null);
}
function renderNav() {
  fill($("nav"), 
    navButton("overview", "Overview"), navButton("agenda", "Agenda"), navButton("inbox", "Inbox", state.inbox.length ? String(state.inbox.length) : ""),
    navButton("hosts", "Host visits"),
    h("div", { class: "label" }, "PHASES"),
    ...state.phases.map(p => navButton("phase" + p.id, (p.id + " " + p.title).replace(/ &.*/, ""), Math.round(p.progress * 100) + "%")));
}

function button(label, action, extra) {
  return h("button", { disabled: !!state.busy, onclick: () => act(action, extra) }, label);
}
function showOnMac(screen) { return h("button", { class: "ghost", onclick: () => act("showOnMac", { screen }) }, "Show on Mac"); }
function link(label, url) { const u = safeURL(url); return u ? h("a", { href: u, target: "_blank", rel: "noopener noreferrer" }, label) : null; }

function renderContent() {
  const t = state.tour, el = $("content");
  if (view === "overview") {
    const d = t.daysUntilStart;
    fill(el, 
      h("h2", {}, t.name),
      h("div", { class: "muted" }, [t.city, fmtDate(t.start) + " – " + fmtDate(t.end)].filter(Boolean).join(" · "),
        " · ", d > 0 ? d + " days until the tour" : d === 0 ? "the tour starts today" : -d + " days since the start"),
      h("div", { class: "muted" }, state.syncStatus),
      h("div", { class: "actions" }, button("Reload", "refresh"), button("Scan inbox", "scanInbox"), button("Sync calendar & agenda", "syncAgenda"),
        button("Load members & check data", "loadMembers"), button("Reload programs", "loadPrograms"), showOnMac("overview")),
      h("h3", {}, "Links"),
      h("div", { class: "actions" }, link("Tour folder", t.folderURL), link("Agenda slides", t.agendaURL), link("Feedback form", t.feedbackFormURL), link("Responses sheet", t.responsesURL), link("Report for publication", t.reportURL), link("Internal report", t.internalReportURL)),
      h("h3", {}, "Phases"),
      ...state.phases.map(p => h("div", {},
        h("div", {}, h("a", { href: "#", onclick: e => { e.preventDefault(); view = "phase" + p.id; render(); } }, p.id + " · " + p.title),
          h("span", { class: "muted" }, " " + p.tasks.filter(x => x.done).length + "/" + p.tasks.length)),
        h("div", { class: "bar" }, h("div", { style: "width:" + Math.round(p.progress * 100) + "%" })))));
  } else if (view.startsWith("phase")) {
    const p = state.phases.find(x => "phase" + x.id === view);
    if (!p) { view = "overview"; return renderContent(); }
    const input = h("input", { placeholder: "New task in this phase", maxlength: "255" });
    const add = () => { const v = input.value.trim(); if (v) { act("addTask", { phase: p.id, title: v }); input.value = ""; } };
    input.addEventListener("keydown", e => { if (e.key === "Enter") add(); });
    fill(el, 
      h("h2", {}, p.id + " · " + p.title), h("div", { class: "muted" }, p.summary),
      h("div", { class: "bar" }, h("div", { style: "width:" + Math.round(p.progress * 100) + "%" })),
      h("div", { class: "actions" }, ...phaseActions(p.id), showOnMac("phase" + p.id)),
      p.tasks.length ? null : h("p", { class: "muted" }, "No tasks in this phase."),
      ...p.tasks.map(k => h("div", { class: "task" + (k.done ? " done" : "") },
        h("input", { type: "checkbox", checked: k.done, onchange: e => act("setTask", { id: k.id, done: e.target.checked }) }),
        h("div", {}, h("div", { class: "title" }, k.title),
          h("div", { class: "meta" }, h("span", { class: k.overdue ? "overdue" : "" }, "due " + fmtDate(k.due)), k.owner ? " · " + k.owner : "",
            k.notes ? h("div", {}, k.notes) : null)))),
      h("div", { class: "add" }, input, h("button", { onclick: add }, "Add")));
  } else if (view === "agenda") {
    fill(el, h("h2", {}, "Agenda"),
      h("div", { class: "actions" }, button("Sync calendar & agenda", "syncAgenda"), button("Add host visits", "addVisitsToAgenda"),
        button("Create agenda slides", "generateAgendaSlides"), showOnMac("agenda")),
      state.agenda.length ? h("table", {}, h("tr", {}, h("th", {}, "When"), h("th", {}, "What"), h("th", {}, "Where")),
        ...state.agenda.map(a => h("tr", {}, h("td", {}, fmtTime(a.start)), h("td", {}, a.title, h("span", { class: "tag" }, a.kind)), h("td", {}, a.location))))
        : h("p", { class: "muted" }, "Nothing on the agenda from today on."));
  } else if (view === "inbox") {
    fill(el, h("h2", {}, "Inbox"),
      h("p", { class: "muted" }, "Overview only — read, answer and send mails in the app on the Mac."),
      h("div", { class: "actions" }, button("Scan inbox", "scanInbox"), showOnMac("inbox")),
      state.inbox.length ? h("table", {}, h("tr", {}, h("th", {}, "Received"), h("th", {}, "From"), h("th", {}, "Subject")),
        ...state.inbox.map(m => h("tr", {}, h("td", {}, fmtTime(m.date)), h("td", {}, m.from, h("span", { class: "tag" }, m.kind)),
          h("td", {}, m.subject, m.important && !m.answered ? h("span", { class: "tag red" }, "important") : null,
            m.hasDraft && !m.answered ? h("span", { class: "tag" }, "draft ready") : null, m.answered ? h("span", { class: "tag" }, "answered") : null))))
        : h("p", { class: "muted" }, "No mails scanned yet."));
  } else if (view === "hosts") {
    fill(el, h("h2", {}, "Host visits"),
      h("div", { class: "actions" }, button("Reload host visits", "loadHostVisits"), showOnMac("phase4")),
      state.hostVisits.length ? h("table", {}, h("tr", {}, h("th", {}, "Organization"), h("th", {}, "Stage"), h("th", {}, "Visit"), h("th", {}, "List due")),
        ...state.hostVisits.map(v => h("tr", {}, h("td", {}, v.organization), h("td", {}, v.stage), h("td", {}, v.start ? fmtTime(v.start) : ""), h("td", {}, fmtDate(v.listDeadline)))))
        : h("p", { class: "muted" }, "No host visits loaded."));
  }
}

function phaseActions(id) {
  const a = [];
  if (id === 0) a.push(button("Create tour folder & agenda", "createDriveFolder"), button("Create default checklist", "createChecklist"));
  if (id === 2) a.push(button("Create agenda slides", "generateAgendaSlides"));
  if (id === 3) a.push(button("Load members & check data", "loadMembers"));
  if (id === 4) a.push(button("Reload host visits", "loadHostVisits"), button("Create feedback form", "createFeedbackForm"));
  if (id === 6) a.push(button("Fill tour into form", "fillFeedbackForm"), button("Load feedback", "loadFeedback"), button("Draft report for publication", "draftReport"), button("Draft internal report", "draftInternalReport"),
    button("Thank-you campaign (hosts)", "createThankYouCampaign"), button("Survey campaign (attendees)", "createSurveyCampaign"));
  if ((id === 4 || id === 6) && state.feedback) a.push(h("span", { class: "muted" }, state.feedback));
  return a;
}

function renderGlance() {
  fill($("glance"), h("h3", { style: "margin-top:0" }, "At a Glance"),
    h("div", { class: "tiles" }, ...state.metrics.map(m => h("div", { class: "tile" + (m.alert ? " alert" : "") }, h("div", { class: "v" }, m.value), h("div", { class: "l" }, m.label)))),
    state.agenda.length ? h("div", {}, h("h3", {}, "Next on the agenda"), h("div", {}, state.agenda[0].title), h("div", { class: "muted" }, fmtTime(state.agenda[0].start))) : null);
}

document.addEventListener("DOMContentLoaded", () => {
  $("loginForm").addEventListener("submit", async e => {
    e.preventDefault();
    $("loginError").textContent = "";
    const btn = e.submitter; if (btn) btn.disabled = true;
    try { await api("/api/login", { user: $("user").value, password: $("password").value }); $("password").value = ""; await load(); }
    catch (err) { $("loginError").textContent = err.message; }
    finally { if (btn) btn.disabled = false; }
  });
  $("logout").addEventListener("click", async () => { try { await api("/api/logout", {}); } catch (_) {} showLogin(); });
  $("program").addEventListener("change", e => { if (e.target.value) act("selectProgram", { id: e.target.value }); });
  load().then(() => { if (!state) showLogin(); });
});
"""#
}
#endif
