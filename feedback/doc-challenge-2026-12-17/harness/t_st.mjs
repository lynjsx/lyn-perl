import { launch, sleep } from './cdp.mjs';
const b = await launch(); const p = await b.newPage();
await p.goto('http://127.0.0.1:9240/search_titled?q=perl', 1500);
console.log('title', await p.eval('document.title'), '| h1', await p.text('#srch h1'));
await p.click('#c2b', 300); await p.click('#c2b', 300);
console.log('counter after 2 clicks:', await p.text('#c2v'));
console.log('LOGS', p.logs.map(l => l.slice(0, 160)));
await b.close();
