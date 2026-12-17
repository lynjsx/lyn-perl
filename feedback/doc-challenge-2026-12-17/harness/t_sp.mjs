import { launch } from './cdp.mjs';
const b = await launch(); const p = await b.newPage();
await p.goto('http://127.0.0.1:9240/mini_sprintf', 1500);
const g = () => p.eval(`[...document.querySelectorAll('#sp pre')].map(e=>[e.dataset.f, e.textContent])`);
const a = await g(); await p.click('#spf', 400); const c = await g();
a.forEach(([f, v], i) => { const s = v.replace(/^0:/, ''), cl = c[i][1].replace(/^1:/, ''); console.log((s === cl ? 'SAME ' : 'DIFF ') + f.padEnd(8), JSON.stringify(s), s === cl ? '' : JSON.stringify(cl)); });
console.log('locallist ssr', await p.text('#ll ul')); await p.click('#llb', 300); console.log('locallist after', await p.text('#ll ul'));
console.log(p.logs.map(l => l.slice(0, 160))); await b.close();
