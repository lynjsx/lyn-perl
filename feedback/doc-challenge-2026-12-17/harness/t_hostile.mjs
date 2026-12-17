import { launch, sleep } from './cdp.mjs';
const b = await launch(); const p = await b.newPage();
const dialogs = [];
await p.send('Page.enable');
const enc = encodeURIComponent;
const Q = `"><script>alert(1)</script><img src=x onerror=alert(2)>'\`</textarea></script></style>\${7*7}{{x}}`;
await p.goto(`http://127.0.0.1:9240/hostile?q=${enc(Q)}&u=${enc('javascript:alert(document.cookie)')}`, 2000);
const info = await p.eval(`({
  title: document.title,
  injectedScripts: [...document.querySelectorAll('#hostile script')].map(s=>s.id+':'+s.textContent.slice(0,40)),
  imgs: [...document.querySelectorAll('#hostile img')].map(i=>i.id+':'+i.getAttribute('src')),
  links: [...document.querySelectorAll('#hostile a')].map(a=>a.id+':'+a.getAttribute('href')),
  form: document.querySelector('#f').getAttribute('action'), iframe: document.querySelector('#ifr').getAttribute('src'),
  style: document.querySelector('#s').getAttribute('style'), ta: document.querySelector('#ta').value.slice(0,30),
  css: document.querySelector('#css').textContent.slice(0,60), jsblock: document.querySelector('#js')?.textContent.slice(0,40),
  t: document.querySelector('#t').textContent.slice(0,30), alerted: window.__alerted || 0 })`);
console.log(JSON.stringify(info, null, 1));
console.log('LOGS', p.logs.map(l => l.slice(0, 200)));
// island behaviour
await p.type('#hin', 'red; background: url(javascript:alert(1)); x');
console.log('after typing', JSON.stringify(await p.eval(`({t: document.querySelector('#htext').textContent, s1: document.querySelector('#hstyle').getAttribute('style'), s2: document.querySelector('#hstyle2').getAttribute('style')})`)));
await b.close();
