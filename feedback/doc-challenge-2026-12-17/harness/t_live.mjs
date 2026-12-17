import { launch, sleep } from './cdp.mjs';
const B = 'http://127.0.0.1:9240';
const b = await launch();
const a = await b.newPage({ isolated: true }), c = await b.newPage({ isolated: true });
await a.goto(B + '/live', 1500); await c.goto(B + '/live', 1500);
console.log('A', await a.text('#count'), 'C', await c.text('#count'));
await a.type('#draft', 'first <i>order</i>'); await a.click('#addo', 600);
console.log('A after add', await a.text('#count'), JSON.stringify(await a.text('#olist')));
const t0 = Date.now(); const ok = await c.waitFor(`document.querySelector('#count').textContent.startsWith('${''}' ) && document.querySelectorAll('#olist li').length >= 1`, 15000);
console.log('C saw it:', ok, 'after', Date.now() - t0, 'ms:', JSON.stringify(await c.text('#olist')));
await a.type('#draft', ''); await a.click('#addo', 600); console.log('A empty add err', await a.text('#lerr'));
await a.type('#draft', 'x'.repeat(51)); await a.click('#addo', 600); console.log('A long add err', await a.text('#lerr'));
// burst: both add 10 quickly
await Promise.all([0,1].map(async k => { const p = k ? c : a; for (let i = 0; i < 10; i++) { await p.type('#draft', `p${k}-${i}`, 0); await p.click('#addo', 0); } }));
await sleep(6000);
console.log('A count', await a.text('#count'), 'C count', await c.text('#count'));
console.log('live reqs A', a.reqs.filter(r => r.url.includes('/_lyn/live')).slice(0, 5).map(r => r.status + ' ' + r.url.replace(B, '')));
console.log('LOGS', a.logs, c.logs);
await b.close();
