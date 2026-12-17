import { launch, sleep } from './cdp.mjs';
const b = await launch(); const p = await b.newPage();
await p.goto('http://127.0.0.1:9240/upload', 1500);
console.log('ssr', await p.text('#ustatus'));
const setFile = async (path) => {
  const { root } = await p.send('DOM.getDocument', {});
  const { nodeId } = await p.send('DOM.querySelector', { nodeId: root.nodeId, selector: '#file' });
  await p.send('DOM.setFileInputFiles', { nodeId, files: [path] });
};
const seen = new Set();
await setFile('/private/tmp/claude-501/s/977337805110/scratchpad/perlchal/mid.png');
for (let i = 0; i < 40; i++) { seen.add(await p.text('#ustatus')); await sleep(50); }
console.log('statuses seen', [...seen]);
console.log('data', await p.text('#udata'), 'err', await p.text('#uerr'));
await setFile('/private/tmp/claude-501/s/977337805110/scratchpad/perlchal/evil.png'); await sleep(1500);
console.log('evil', await p.text('#ustatus'), 'err', await p.text('#uerr'), 'data', await p.text('#udata'));
await setFile('/private/tmp/claude-501/s/977337805110/scratchpad/perlchal/big.bin'); await sleep(2500);
console.log('big', await p.text('#ustatus'), 'err', await p.text('#uerr'));
console.log('reqs', p.reqs.filter(r => r.url.includes('/api/upload')).map(r => r.method + ' ' + r.status));
console.log('LOGS', p.logs.map(l => l.slice(0, 200)));
await b.close();
