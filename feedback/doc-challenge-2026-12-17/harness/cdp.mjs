// Minimal CDP driver for headless Chrome (Node 22+ global WebSocket).
import { spawn } from 'node:child_process';
import { mkdtempSync } from 'node:fs';
const CHROME = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
const PORT = 9249;
const sleep = (ms) => new Promise(r => setTimeout(r, ms));

export async function launch() {
  const dir = mkdtempSync('/private/tmp/claude-501/s/977337805110/scratchpad/perlchal/chrome-');
  const proc = spawn(CHROME, ['--headless=new', `--remote-debugging-port=${PORT}`, `--user-data-dir=${dir}`,
    '--no-first-run', '--no-default-browser-check', '--disable-gpu', 'about:blank'], { stdio: 'ignore' });
  let ver;
  for (let i = 0; i < 50; i++) { try { ver = await (await fetch(`http://127.0.0.1:${PORT}/json/version`)).json(); break; } catch { await sleep(200); } }
  const ws = new WebSocket(ver.webSocketDebuggerUrl);
  await new Promise(r => ws.addEventListener('open', r));
  let id = 0; const pending = new Map(); const listeners = [];
  ws.addEventListener('message', (ev) => {
    const m = JSON.parse(ev.data);
    if (m.id && pending.has(m.id)) { const p = pending.get(m.id); pending.delete(m.id); m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result); }
    else for (const l of listeners) l(m);
  });
  const send = (method, params = {}, sessionId) => new Promise((res, rej) => { const i = ++id; pending.set(i, { res, rej }); ws.send(JSON.stringify({ id: i, method, params, sessionId })); });
  async function newPage({ isolated = false } = {}) {
    let browserContextId;
    if (isolated) browserContextId = (await send('Target.createBrowserContext')).browserContextId;
    const { targetId } = await send('Target.createTarget', { url: 'about:blank', browserContextId });
    const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
    const logs = []; const reqs = [];
    listeners.push((m) => {
      if (m.sessionId !== sessionId) return;
      if (m.method === 'Runtime.consoleAPICalled') logs.push(m.params.type + ': ' + m.params.args.map(a => a.value ?? a.description).join(' '));
      if (m.method === 'Runtime.exceptionThrown') logs.push('EXCEPTION: ' + (m.params.exceptionDetails.exception?.description || m.params.exceptionDetails.text));
      if (m.method === 'Network.requestWillBeSent') reqs.push({ id: m.params.requestId, method: m.params.request.method, url: m.params.request.url, body: m.params.request.postData });
      if (m.method === 'Network.responseReceived') { const r = reqs.find(x => x.id === m.params.requestId); if (r) r.status = m.params.response.status; }
    });
    await send('Runtime.enable', {}, sessionId); await send('Page.enable', {}, sessionId); await send('Network.enable', {}, sessionId);
    const page = {
      logs, reqs, sessionId,
      send: (m, p) => send(m, p, sessionId),
      async goto(url, wait = 800) { await send('Page.navigate', { url }, sessionId); await sleep(wait); },
      async eval(expr) {
        const r = await send('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true }, sessionId);
        if (r.exceptionDetails) throw new Error('eval: ' + (r.exceptionDetails.exception?.description || r.exceptionDetails.text));
        return r.result.value;
      },
      async click(sel, wait = 300) { const ok = await page.eval(`(()=>{const e=document.querySelector(${JSON.stringify(sel)}); if(!e) return false; e.click(); return true})()`); if (!ok) throw new Error('no element ' + sel); await sleep(wait); },
      async type(sel, text, wait = 200) {
        await page.eval(`(()=>{const e=document.querySelector(${JSON.stringify(sel)}); e.focus(); e.value=${JSON.stringify(text)}; e.dispatchEvent(new Event('input',{bubbles:true})); e.dispatchEvent(new Event('change',{bubbles:true}));})()`); await sleep(wait);
      },
      text: (sel) => page.eval(`document.querySelector(${JSON.stringify(sel)})?.textContent`),
      html: (sel) => page.eval(`document.querySelector(${JSON.stringify(sel)})?.innerHTML`),
      async waitFor(expr, timeout = 5000) { const t0 = Date.now(); while (Date.now() - t0 < timeout) { try { if (await page.eval(expr)) return true; } catch {} await sleep(100); } return false; },
    };
    return page;
  }
  return { newPage, send, async close() { try { await send('Browser.close'); } catch {} proc.kill(); } , sleep };
}
export { sleep };
