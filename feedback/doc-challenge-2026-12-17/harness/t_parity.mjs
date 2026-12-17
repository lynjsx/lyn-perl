import { launch, sleep } from './cdp.mjs';
const b = await launch(); const p = await b.newPage();
await p.goto('http://127.0.0.1:9240/parity', 2500);
const ssr = await p.eval(`[...document.querySelectorAll('.pcase .out')].map(e=>e.textContent)`);
console.log('LOGS', JSON.stringify(p.logs));
const n = ssr.length;
for (let i = 0; i < n; i++) {
  await p.click(`.pcase[data-idx="${i}"] .recompute`, 150);
  await p.click(`.pcase[data-idx="${i}"] .ask`, 400);
}
const cli = await p.eval(`[...document.querySelectorAll('.pcase .out')].map(e=>e.textContent)`);
const srv = await p.eval(`[...document.querySelectorAll('.pcase .srv')].map(e=>e.textContent)`);
const out = [];
for (let i = 0; i < n; i++) {
  const a = ssr[i].split(' ¦ ').slice(1), c = cli[i].split(' ¦ ').slice(1), s = srv[i].split(' ¦ ').slice(1);
  const diffs = [];
  for (let k = 0; k < Math.max(a.length, c.length, s.length); k++) if (a[k] !== c[k] || a[k] !== s[k]) diffs.push({ k, ssr: a[k], client: c[k], rpc: s[k] });
  out.push({ i, diffs });
}
for (const o of out) for (const d of o.diffs) console.log(o.i, d.k, JSON.stringify(d));
console.log('LOGS', JSON.stringify(p.logs));
await b.close();
