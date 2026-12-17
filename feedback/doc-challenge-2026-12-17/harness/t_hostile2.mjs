import { launch, sleep } from './cdp.mjs';
const b = await launch(); const p = await b.newPage();
await p.goto('http://127.0.0.1:9240/hostile2', 1500);
console.log('textarea ssr', JSON.stringify(await p.eval(`document.querySelector('#ta2').value`)));
await p.click('#tab', 300);
console.log('textarea after', JSON.stringify(await p.eval(`document.querySelector('#ta2').value`)));
const payloads = ['javascript:alert(1)', ' JaVaScRiPt:alert(1)', 'java\tscript:alert(1)', 'data:text/html,<script>alert(1)</script>', 'data:image/svg+xml,<svg onload=alert(1)>', 'vbscript:x', '//evil.example/x', '"><img src=x onerror=window.__pwn=1>', 'red;position:fixed;top:0', '\u0000\u0001x'];
for (const pl of payloads) {
  await p.type('#hin', pl, 200);
  const r = await p.eval(`({href: document.querySelector('#hlink').getAttribute('href'), src: document.querySelector('#himg').getAttribute('src'), st: document.querySelector('#hstyle').getAttribute('style'), st2: document.querySelector('#hstyle2').getAttribute('style'), title: document.querySelector('#htext').getAttribute('title'), pwn: window.__pwn||0})`);
  console.log(JSON.stringify(pl).padEnd(46), JSON.stringify(r));
}
await p.type('#hin', '<script>alert(1)</script>‮\u0000end');
await p.click('#hrpc', 600);
console.log('rpc echo', JSON.stringify(await p.text('#hrtext')));
console.log('rpc html elems', await p.eval(`document.querySelectorAll('#hrtext i, #hrtext script').length`));
for (const pl of ['javascript:alert(1)', '//evil.example/x', 'https://evil.example/']) {
  await p.type('#hin', pl); await p.click('#hnav', 600);
  console.log('navigate', pl, '->', await p.eval('location.href'));
  if (!(await p.eval('location.href')).startsWith('http://127.0.0.1:9240')) { await p.goto('http://127.0.0.1:9240/hostile2', 1200); }
}
console.log('LOGS', p.logs.map(l => l.slice(0, 200)));
await b.close();
