import { launch, sleep } from './cdp.mjs';
const B = 'http://127.0.0.1:9241';
const b = await launch();
async function flow(p, email, pw, tag) {
  const log = (...a) => console.log(`[${tag}]`, ...a);
  await p.goto(B + '/wizard/step1', 1500);
  log('landed', await p.eval('location.pathname + location.search'));
  await p.eval(`document.querySelector('#login [name=email]').value=${JSON.stringify(email)}; document.querySelector('#login [name=password]').value=${JSON.stringify(pw)}; document.querySelector('#login button').click()`);
  await sleep(3500);
  log('after login', await p.eval('location.pathname'), await p.text('h2'));
  const submit = async (form, vals) => { await p.eval(`(()=>{const f=document.querySelector(${JSON.stringify(form)}); const v=${JSON.stringify(vals)}; for (const k in v) { const el=f.querySelector('[name='+k+']'); if (el.type==='checkbox') el.checked=!!v[k]; else el.value=v[k]; } f.querySelector('button').click(); })()`); await sleep(1200); };
  await submit('#w1', { name: '', email: '' }); log('empty', await p.eval('location.pathname + decodeURIComponent(location.search)'), await p.text('.err'));
  await submit('#w1', { name: '<script>x</script>Zoë 👩‍👩‍👧', email: 'not-an-email' }); log('bad email', await p.text('.err'));
  await submit('#w1', { name: 'Zoë <b>x</b>', email: email }); log('step1 ok ->', await p.eval('location.pathname'), await p.text('h2'));
  await submit('#w2', { plan: 'team', seats: 'abc' }); log('seats abc', await p.text('.err'));
  await submit('#w2', { plan: 'team', seats: '9999' }); log('seats 9999', await p.text('.err'));
  await submit('#w2', { plan: 'team', seats: '3' }); log('step2 ok ->', await p.eval('location.pathname'));
  await submit('#w3', { agree: false, notes: 'n' }); log('no agree', await p.text('.err'));
  await submit('#w3', { agree: true, notes: 'line1\nline2 <b>' }); log('step3 ok ->', await p.eval('location.pathname'));
  await p.click('#load', 800); log('review', await p.text('#sum'), 'err=', await p.text('#werr'));
  // rapid repeated clicks
  await p.eval(`for (let i=0;i<6;i++) document.querySelector('#submit').click()`);
  await sleep(2500);
  log('after 6 rapid clicks', await p.text('#wdone'), 'err=', await p.text('#werr'));
  const rpcs = p.reqs.filter(r => r.url.includes('/_lyn/rpc')).map(r => r.status + ':' + (r.body || '').slice(0, 40));
  log('rpc statuses', JSON.stringify(rpcs));
  log('LOGS', JSON.stringify(p.logs.map(l => l.slice(0, 150))));
}
const p1 = await b.newPage({ isolated: true }); const p2 = await b.newPage({ isolated: true });
await Promise.all([flow(p1, 'bob@example.com', 'hunter22', 'bob'), flow(p2, 'ada@example.com', 'correct horse', 'ada')]);
await b.close();
