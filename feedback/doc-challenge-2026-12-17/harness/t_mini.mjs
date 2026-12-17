import { launch, sleep } from './cdp.mjs';
const b = await launch(); const p = await b.newPage();
await p.goto('http://127.0.0.1:9240/mini', 2000);
const grab = () => p.eval(`Object.fromEntries([...document.querySelectorAll('#mini pre')].map(e=>[e.dataset.k, e.textContent]))`);
const ssr = await grab();
console.log('LOGS1', JSON.stringify(p.logs));
await p.click('#flip', 500);
const cli = await grab();
for (const k of Object.keys(ssr)) { const a = ssr[k].replace(/^0:/, ''), c = (cli[k] || '').replace(/^1:/, ''); console.log((a === c ? 'SAME ' : 'DIFF ') + k.padEnd(16) + ' ssr=' + JSON.stringify(a) + (a === c ? '' : '  client=' + JSON.stringify(c))); }
console.log('accum ssr', await p.text('#accum pre')); await p.click('#acc', 300); console.log('accum after', await p.text('#accum pre'));
console.log('strinc ssr', await p.text('#strinc pre')); await p.click('#si', 300); console.log('strinc after', await p.text('#strinc pre'));
console.log('LOGS', JSON.stringify(p.logs));
await b.close();
