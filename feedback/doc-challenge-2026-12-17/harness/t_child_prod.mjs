import { launch, sleep } from './cdp.mjs';
const b = await launch(); const p = await b.newPage();
await p.goto('http://127.0.0.1:9242/childlist', 1500);
console.log('ssr', await p.text('#clout'), '|', await p.text('#cl2'));
await p.click('#cladd', 500);
console.log('after add', await p.text('#clout'), '|', await p.text('#cl2'));
console.log('LOGS', p.logs.map(l => l.slice(0, 160)));
await b.close();
