import { launch, sleep } from './cdp.mjs';
const b = await launch(); const p = await b.newPage();
await p.goto('http://127.0.0.1:9240/render', 2000);
console.log('title', await p.eval('document.title'));
console.log('h1', await p.text('#render h1'));
console.log('nums', await p.eval(`[...document.querySelectorAll('#nums dd')].map(d=>d.previousSibling.textContent+'='+d.textContent+'|'+d.getAttribute('data-v')).join(' ')`));
console.log('tree li', await p.eval(`document.querySelectorAll('#tree li').length`));
console.log('logs', p.logs);
await b.close();
