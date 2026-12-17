import { launch, sleep } from './cdp.mjs';
const B = 'http://127.0.0.1:9240';
const b = await launch();
const nav = async (p, href) => { await p.eval(`document.querySelector('#nav a[href="${href}"]').click()`); await sleep(1200); };
// A: direct load
let p = await b.newPage({ isolated: true });
await p.goto(B + '/workbench', 1500); await p.click('#add', 400); console.log('A direct load + add:', await p.text('#summary'));
// B: SPA nav once
p = await b.newPage({ isolated: true });
await p.goto(B + '/', 1500); await nav(p, '/workbench'); console.log('B ssr after nav:', await p.text('#summary'));
await p.click('#add', 400); console.log('B after add:', await p.text('#summary'), JSON.stringify(await p.eval(`[...document.querySelectorAll('#items li')].map(l=>l.dataset.id)`)));
console.log('B state script:', (await p.eval(`[...document.querySelectorAll('script[data-pe-state]')].map(s=>s.dataset.peState+':'+s.textContent.slice(0,120))`)));
console.log('B logs', p.logs.map(l => l.slice(0, 200)));
// C: SPA nav to live then add
p = await b.newPage({ isolated: true });
await p.goto(B + '/', 1500); await nav(p, '/live'); await p.type('#draft', 'via spa'); await p.click('#addo', 600); console.log('C live after spa:', await p.text('#count'), await p.text('#lerr'));
await b.close();
