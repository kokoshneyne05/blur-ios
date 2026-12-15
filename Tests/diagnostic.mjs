import { readFileSync } from 'node:fs';
import { runInNewContext } from 'node:vm';
import assert from 'node:assert/strict';
const swift = readFileSync(new URL('../BLUR/Launcher.swift',import.meta.url), 'utf8');
const script = swift.split('static let script = #"""')[1].split('"""#')[0];
const events = {};
const captured = [];
const window = { webkit:{ messageHandlers:{ blurDiagnostic:{ postMessage:e=>captured.push(e) } } } };
const env = {
  window, URL, location:new URL('http://127.0.0.1:8888/index.html'),
  addEventListener:(name, fn)=>{ events[name]=fn; }
};
runInNewContext(script,env);
events.securitypolicyviolation({blockedURI:'https://assets.example/maps/a?token=secret',effectiveDirective:'connect-src'});
events.error({target:{src:'/tracks/route66.dat?secret=1'}});
events.error({target:window,filename:'/game.js',lineno:21,error:{name:'RuntimeError'}});
events.unhandledrejection({reason:{name:'TypeError'}});
events.error({target:{src:'/tracks/route66.dat?secret=2'}});
assert.deepEqual(captured.map(({type, target, info})=>[type,target,info]),[
  ['csp','assets.example','connect-src'],['resource','/tracks/route66.dat',''],
  ['js','/game.js','RuntimeError · 21'],['promise','','TypeError']
]);
assert.throws(() => runInNewContext('JSON.parse("<!doctype html>")',env),
  e=>e.name==='SyntaxError');
assert.equal(captured[4].type,'json');
assert.ok(captured[4].info.includes('HTML вместо JSON/JS'));
assert.equal(runInNewContext('JSON.parse("42")',env),42);
events.error({target:window,filename:'/blur_server/engine/race.js?token=secret',lineno:12,colno:3,
  error:{name:'SyntaxError',message:"Importing binding name 'loadRace' is not found."}});
assert.equal(captured.at(-1).target,'/blur_server/engine/race.js');
assert.equal(captured.at(-1).info,'SyntaxError · Importing binding name loadRace is not found. · 12:3');
events.unhandledrejection({reason:{name:'SyntaxError',
  message:'Importing binding name "режимГонки" is not found.',
  stack:'module@http://127.0.0.1:8888/blur_server/engine/start.js:42:8'}});
assert.equal(captured.at(-1).info,'SyntaxError · Importing binding name режимГонки is not found. · /blur_server/engine/start.js:42:8');
events.error({target:window,error:{name:'SyntaxError',
  message:"Importing binding name 'private data secret' is not found."}});
assert.equal(captured.at(-1).info,'SyntaxError · Importing binding name […] is not found.');
for (let i=0;i<100;i++) events.error({target:{src:'/tracks/t'+i}});
assert.equal(captured.length,90);
assert.ok(!JSON.stringify(captured).includes('secret'));
console.log('Diagnostic listeners: event types, redaction, deduplication and limit OK');
