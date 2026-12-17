import { launch, sleep } from './cdp.mjs';
const B = 'http://127.0.0.1:9240';
const b = await launch(); const p = await b.newPage();
await p.goto(B + '/parselab', 1500);
const ssrMd = await p.html('#mdout');
await p.type('#src', '(1+2)*3^2^0.5 - -4 % 3'); await p.click('#ev', 600); console.log('expr', await p.text('#val'), '| err', await p.text('#lerr'));
await p.type('#src', '1 +* 2'); await p.click('#ev', 600); console.log('bad expr', JSON.stringify(await p.text('#val')), '| err', await p.text('#lerr'));
await p.type('#src', '(' .repeat(300) + '1' + ')'.repeat(300)); await p.click('#ev', 600); console.log('deep expr', await p.text('#val'), '| err', await p.text('#lerr'));
await p.type('#src', '# Title **bold *nested*** `code`\n- one\n  - two [link](javascript:alert(1))\n    - three\n- four'); await p.click('#md', 800);
const cliMd = await p.html('#mdout');
const strip = s => s.replace(/<!--[^>]*-->/g, '');
console.log('md same as SSR?', strip(ssrMd) === strip(cliMd)); if (strip(ssrMd) !== strip(cliMd)) { console.log('SSR', strip(ssrMd).slice(0, 400)); console.log('CLI', strip(cliMd).slice(0, 400)); }
await p.type('#src', '## <img src=x onerror=window.__pwn=1> **x**\n- [a](https://ok.example/?q=<b>)\n- [b](JaVaScRiPt:alert(1))'); await p.click('#md', 800);
console.log('md hostile', strip(await p.html('#mdout')).slice(0, 400), 'pwn', await p.eval('window.__pwn||0'));
await p.type('#src', 'a,"b ""q""",c\n1,"multi\nline",3\n"unterminated'); await p.click('#csv', 600); console.log('csv bad err', await p.text('#lerr'));
await p.type('#src', 'a,"b ""q""",c\n1,"multi\nline",3'); await p.click('#csv', 600); console.log('csv rows', JSON.stringify(await p.eval(`[...document.querySelectorAll('#csvout tr')].map(r=>[...r.cells].map(c=>c.textContent))`)));
console.log('LOGS', p.logs.map(l => l.slice(0, 200)));
// big table
const q = await b.newPage();
const t0 = Date.now(); await q.goto(B + '/bigtable', 100); await q.waitFor(`document.querySelectorAll('tbody tr').length > 0 && window.__lyn`, 20000); await sleep(500);
console.log('bigtable load+hydrate ~', Date.now() - t0, 'ms; rows shown', await q.eval(`document.querySelectorAll('tbody tr').length`));
const timeIt = async (label, js, cond) => { const r = await q.eval(`(async()=>{const t=performance.now(); ${js}; await new Promise(r=>setTimeout(r,0)); return performance.now()-t})()`); await sleep(300); console.log(label, Math.round(r), 'ms', await q.eval(cond)); };
await timeIt('search "zür"', `const i=document.querySelector('input[type=search], input'); i.value='zür'; i.dispatchEvent(new Event('input',{bubbles:true}))`, `[...document.querySelectorAll('tbody tr')].slice(0,2).map(r=>r.textContent).join(' / ')`);
await timeIt('sort by score', `[...document.querySelectorAll('th')].find(t=>/Score/.test(t.textContent)).click()`, `[...document.querySelectorAll('tbody tr')].slice(0,3).map(r=>r.cells[3]?.textContent).join(',')`);
await timeIt('sort by score again', `[...document.querySelectorAll('th')].find(t=>/Score/.test(t.textContent)).click()`, `[...document.querySelectorAll('tbody tr')].slice(0,3).map(r=>r.cells[3]?.textContent).join(',')`);
console.log('LOGS q', q.logs.map(l => l.slice(0, 200)));
await b.close();
