// PC-side client for the iPad's in-app loopback debug API.
//
// The iOS shell (BrowserViewController) runs a tiny loopback HTTP server
// (127.0.0.1:8123) exposing:
//   GET  /state     -> { ok, tabCount, activeTabIndex, activeTabUrl, extractReady, analyzeVia, logs }
//   GET  /logs      -> { logs: [ ... ] }
//   POST /log       -> { msg }                      -> { ok }
//   POST /eval      -> { js }                       -> { ok, result }  (in-page eval)
//   POST /navigate  -> { url }                      -> { ok }
//
// Usage:
//   node tools/ipad-api.cjs state --ip <ip>
//   node tools/ipad-api.cjs logs  --ip <ip>
//   node tools/ipad-api.cjs log   --ip <ip> "hello from the PC"
//   node tools/ipad-api.cjs eval  --ip <ip> --js "document.title"
//   node tools/ipad-api.cjs navigate --ip <ip> "https://youtube.com/watch?v=xxxx"
//
// --ip defaults to the resolved LAN IP (see tools/lan-ip.cjs) or $VD_IPAD_IP.

const PORT = 8123;

function resolveIp(explicit) {
  const ip = explicit || process.env.VD_IPAD_IP || null;
  if (ip) return ip;
  const { resolveLanIp } = require('./lan-ip.cjs');
  const lan = resolveLanIp();
  if (!lan) {
    console.error('ipad-api: could not resolve this PC\'s LAN IP — pass --ip explicitly');
    process.exit(1);
  }
  return lan;
}

async function api(ip, method, path, body) {
  const res = await fetch(`http://${ip}:${PORT}${path}`, {
    method,
    headers: { 'Content-Type': 'application/json' },
    body: body ? JSON.stringify(body) : undefined,
  });
  const json = await res.json().catch(() => null);
  if (!res.ok) {
    throw new Error(`${method} ${path} -> ${res.status}: ${JSON.stringify(json)}`);
  }
  return json;
}

async function cmdState(ip) {
  const j = await api(ip, 'GET', '/state');
  console.log(JSON.stringify(j, null, 2));
}

async function cmdLogs(ip) {
  const j = await api(ip, 'GET', '/logs');
  console.log(JSON.stringify(j, null, 2));
}

async function cmdLog(ip, msg) {
  const j = await api(ip, 'POST', '/log', { msg });
  console.log(JSON.stringify(j));
}

async function cmdEval(ip, js) {
  const j = await api(ip, 'POST', '/eval', { js });
  console.log(JSON.stringify(j));
}

async function cmdNavigate(ip, url) {
  const j = await api(ip, 'POST', '/navigate', { url });
  console.log(JSON.stringify(j));
}

async function main() {
  const args = process.argv.slice(2);
  const cmd = args[0];
  const ip = resolveIp(args.includes('--ip') ? args[args.indexOf('--ip') + 1] : undefined);
  if (!cmd || cmd === 'help' || cmd === '--help' || cmd === '-h') {
    console.log('usage: node tools/ipad-api.cjs <state|logs|log|eval|navigate> [--ip <ip>] [--js "<code>"] [args...]');
    return;
  }
  if (cmd === 'state') return await cmdState(ip);
  if (cmd === 'logs') return await cmdLogs(ip);
  if (cmd === 'log') {
    const msg = args.slice(1).join(' ');
    if (!msg) throw new Error('log needs a message');
    return await cmdLog(ip, msg);
  }
  if (cmd === 'eval') {
    const js = args.includes('--js') ? args[args.indexOf('--js') + 1] : args[1];
    if (js === undefined) throw new Error('eval needs --js "<code>"');
    return await cmdEval(ip, js);
  }
  if (cmd === 'navigate') {
    const url = args.slice(1).join(' ');
    if (!url) throw new Error('navigate needs a URL');
    return await cmdNavigate(ip, url);
  }
  throw new Error(`unknown command: ${cmd}`);
}

main().catch((e) => {
  console.error(String(e && e.message ? e.message : e));
  process.exit(1);
});
