// kuma-maint.js -- installed root-owned as /usr/local/lib/fleet-docker/kuma-maint.js by bootstrap.sh (fleet 85,
// goldfish 2026-12-14): fleet-docker kuma-maint runs exactly this inside the uptime-kuma container. stdin carries only
// its arguments as JSON ({u, p, mode, title, hours}), never code. See tools/kuma-maint.
const A = JSON.parse(require("fs").readFileSync(0, "utf8"));
if (!["on", "off", "test"].includes(A.mode) || !Number.isInteger(A.hours) || typeof A.title !== "string") {
  console.log("kuma-maint: bad arguments"); process.exit(2);
}
const io = require("/app/node_modules/socket.io-client");
const s = io("http://127.0.0.1:3001", { transports: ["websocket"], reconnection: false });
const done = (msg, rc) => { console.log("kuma-maint: " + msg); s.close(); process.exit(rc); };
setTimeout(() => done("no answer from Kuma in 20 s", 1), 20000);
const em = (...a) => new Promise(res => s.emit(...a, res));
let monitors = null, maints = null, started = false;
// test (alert drill, chores/alert-drill): Kuma sends each notification a test message, as its "Test" button does;
// proves the path Kuma -> ntfy -> Ben's phone that a silent outage would otherwise hide (fleet 81).
s.on("notificationList", async l => {
  if (A.mode !== "test" || started) return; started = true;
  if (!l.length) done("test: Kuma has no notifications", 1);
  let bad = 0;
  for (const n of l) { const r = await em("testNotification", JSON.parse(n.config)); if (!r.ok) bad++;
    console.log(`kuma-maint: test ${n.name}: ${r.ok ? "sent" : "FAILED " + r.msg}`); }
  done(`test: ${l.length - bad} of ${l.length} sent`, bad ? 1 : 0);
});
s.on("monitorList", l => { monitors = Object.values(l); go(); });
s.on("maintenanceList", l => { maints = Object.values(l); go(); });
s.on("connect", () => s.emit("login", { username: A.u, password: A.p, token: "" }, r => { if (!r.ok) done("login failed: " + r.msg, 1); }));
// The window's dates in UTC, with timezone "UTC" (not SAME_AS_SERVER: Kuma's setting is America/Toronto while its
// container clock is UTC, so a "now" read in the server zone started 5 h late; found 2026-12-12).
const fmt = d => d.toISOString().slice(0, 19).replace("T", " ");
async function go() {
  if (A.mode === "test" || started || monitors === null || maints === null) return;
  started = true;
  for (const m of maints.filter(m => m.title === A.title)) {
    const r = await em("deleteMaintenance", m.id); if (!r.ok) done("delete failed: " + r.msg, 1);
  }
  if (A.mode === "off") done(`off: ${A.title}`, 0);
  const now = new Date(), end = new Date(now.getTime() + A.hours * 3600000);
  const r = await em("addMaintenance", { title: A.title, description: "tools/kuma-maint: planned fleet work (fleet 39)",
    strategy: "single", active: true, intervalDay: 1, timezoneOption: "UTC", dateRange: [fmt(now), fmt(end)],
    timeRange: [{ hours: 0, minutes: 0 }, { hours: 0, minutes: 0 }], weekdays: [], daysOfMonth: [], cron: "", durationMinutes: 60 });
  if (!r.ok) done("add failed: " + r.msg, 1);
  const r2 = await em("addMonitorMaintenance", r.maintenanceID, monitors.map(m => ({ id: m.id })));
  done(r2.ok ? `on: ${A.title}, ${monitors.length} monitors, until ${fmt(end)} UTC` : "monitors not added: " + r2.msg, r2.ok ? 0 : 1);
}
