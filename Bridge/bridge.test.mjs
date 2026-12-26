// Offline. The engines are stand-ins, so nobody's allowance is used.
import { Antigravity, group } from './antigravity.mjs';
import { Claude, content, ending, isContinuation, named, reason } from './claude.mjs';
import { Codex, lean, newest, servers } from './codex.mjs';
import test from 'node:test';
import assert from 'node:assert/strict';
import { connect } from 'node:net';
import { randomUUID } from 'node:crypto';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  close, open, closeRaw, openRaw, Door,
  encodeFrame, packRequestPayload, FRAME_MAGIC, FRAME_HEADER_LEN, FRAME_REQUEST, FRAME_DATA, FRAME_CANCEL,
} from './seal.mjs';
import { serve, tag } from './mac.mjs';

const key = Buffer.alloc(32, 5);
const question = (more = {}, id = randomUUID()) => ({ kind: 'plan', id, at: Math.floor(Date.now() / 1000), model: 'fake:one', rules: 'r', messages: [{ owner: true, text: 'hi' }], ...more });
const engines = {
  fake: { async *plan({ model }) { if (model === 'broke') throw new Error('allowance'); if (model === 'odd') throw new Error('a private sentence'); yield 'a'; yield 'b'; }, choices: async () => [{ id: 'one', name: 'One', efforts: ['low'] }] },
  slow: { async *plan(_, signal) { yield 'x'; await new Promise(go => signal.addEventListener('abort', go)); engines.stopped = true; } },
};
async function ask(port, line, id) {
  return new Promise(done => {
    let all = '';
    const link = connect(port, '127.0.0.1', () => link.write(line + '\n'));
    link.on('data', data => { all += data; }); link.on('error', () => {});
    link.on('close', () => done(all.split('\n').filter(Boolean).filter((l, i) => i || String(open(l, key, 'here')) !== '{}').map((l, i) => JSON.parse(open(l, key, `${id}:${i}`)))));
  });
}

function makeFakeBin(dir, name, source) {
  const file = join(dir, name);
  writeFileSync(file, `#!/usr/bin/env node\n${source}\n`, { mode: 0o755 });
  chmodSync(file, 0o755);
  return file;
}

test('the bridge answers its phone and nobody else', { timeout: 10_000 }, async t => {
  const server = serve(key, engines).listen(0, '127.0.0.1');
  t.after(() => server.close());
  await new Promise(go => server.once('listening', go));
  const { port } = server.address(), send = (body, k = key) => ask(port, close(Buffer.from(JSON.stringify(body)), k, 'ask'), body.id);
  assert.deepEqual(await send(question()), [{ text: 'a' }, { text: 'b' }, { done: true }]);
  assert.deepEqual(await send(question({ kind: 'models' })), [{ models: ['fake:one'], choices: [{ maker: 'fake', id: 'fake:one', name: 'One', efforts: ['low'] }] }, { done: true }]);
  assert.deepEqual(await send(question({ model: 'fake:broke' })), [{ error: 'allowance' }]);
  assert.deepEqual(await send(question({ model: 'fake:odd' })), [{ error: 'service' }], 'no words of an error leave the Mac');
  for (const model of ['none:x', 'fake:--dangerously; rm', 'constructor:x']) assert.deepEqual(await send(question({ model })), [{ error: 'model' }]);
  assert.deepEqual(await send(question(), Buffer.alloc(32, 6)), [], 'another key gets silence');
  assert.deepEqual(await ask(port, 'hello', ''), []);
  const slow = question({ model: 'slow:x' }), link = connect(port, '127.0.0.1', () => link.write(close(Buffer.from(JSON.stringify(slow)), key, 'ask') + '\n'));
  let seen = '';
  await new Promise(go => link.on('data', data => { seen += data; if (seen.split('\n').length > 2) go(); }));
  link.destroy();
  for (let i = 0; i < 100 && !engines.stopped; i++) await new Promise(go => setTimeout(go, 10));
  assert.ok(engines.stopped, 'hanging up stops the model');
});

test('persistent keep-alive connections, warm pre-warming, and replay protection', { timeout: 10_000 }, async t => {
  const warmed = [], sessions = [];
  const wrapped = {
    async engine(id = 'main') {
      return {
        warm(opts) { warmed.push({ account: id, ...opts }); },
      };
    },
    async *plan(ask) {
      sessions.push(ask.session ?? null);
      yield 'ok:' + ask.messages.at(-1).text;
    },
    choices: async () => [{ id: 'one', name: 'One', efforts: ['low'] }],
  };
  const server = serve(key, { fake: wrapped }).listen(0, '127.0.0.1');
  t.after(() => server.close());
  await new Promise(go => server.once('listening', go));
  const { port } = server.address();

  const link = connect(port, '127.0.0.1');
  t.after(() => link.destroy());
  let buf = '';
  const lines = [];
  let waitLine = null;
  link.on('data', chunk => {
    buf += chunk;
    let idx;
    while ((idx = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, idx);
      buf = buf.slice(idx + 1);
      if (waitLine) { const r = waitLine; waitLine = null; r(line); }
      else lines.push(line);
    }
  });
  const nextLine = () => lines.length ? Promise.resolve(lines.shift()) : new Promise(go => { waitLine = go; });

  // Single greeting on connect.
  assert.equal(String(open(await nextLine(), key, 'here')), '{}');

  const sendKeep = async body => {
    const sealed = close(Buffer.from(JSON.stringify({ ...body, keep: true })), key, 'ask');
    link.write(sealed + '\n');
    const out = [];
    for (let i = 0; ; i++) {
      const msg = JSON.parse(open(await nextLine(), key, `${body.id}:${i}`));
      out.push(msg);
      if (msg.done || msg.error) return out;
    }
  };

  // 1. Warm request over persistent socket (with account resolution through Accounts-like wrapper).
  const w = question({ kind: 'warm', model: 'fake:one', effort: 'low', rules: 'SYS', accounts: { fake: 'work' } });
  delete w.messages;
  assert.deepEqual(await sendKeep(w), [{ done: true }]);
  assert.deepEqual(warmed, [{ account: 'work', rules: 'SYS', model: 'one', effort: 'low' }]);

  // 2. Two sequential plan requests over the SAME TCP socket, carrying session IDs.
  const q1 = question({ session: 'sess-1', messages: [{ owner: true, text: 'first' }] });
  assert.deepEqual(await sendKeep(q1), [{ text: 'ok:first' }, { done: true }]);
  const q2 = question({ session: 'sess-1', messages: [{ owner: true, text: 'second' }] });
  assert.deepEqual(await sendKeep(q2), [{ text: 'ok:second' }, { done: true }]);
  assert.deepEqual(sessions, ['sess-1', 'sess-1']);

  // 3. Invalid session ID is rejected cleanly while keeping socket alive.
  assert.deepEqual(await sendKeep(question({ session: 'bad session!' })), [{ error: 'model' }]);

  // 4. Replaying an old request ID on the persistent socket closes it immediately.
  const closed = new Promise(go => link.once('close', go));
  link.write(close(Buffer.from(JSON.stringify({ ...q1, keep: true })), key, 'ask') + '\n');
  await closed;
});

test('Codex pre-warms spare threads and reuses threads across continuation turns', { timeout: 10_000 }, async t => {
  const dir = mkdtempSync(join(tmpdir(), 'codex-test-'));
  const logFile = join(dir, 'events.jsonl');
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const bin = makeFakeBin(dir, 'fake-codex', `
    import { createInterface } from 'node:readline';
    import { appendFileSync } from 'node:fs';
    let tid = 1, turnId = 1;
    const log = e => appendFileSync(${JSON.stringify(logFile)}, JSON.stringify(e) + '\\n');
    createInterface({ input: process.stdin }).on('line', line => {
      const m = JSON.parse(line);
      log({ method: m.method, params: m.params });
      if (m.method === 'initialize') {
        process.stdout.write(JSON.stringify({ id: m.id, result: {} }) + '\\n');
      } else if (m.method === 'thread/start') {
        const id = 'th-' + (tid++);
        process.stdout.write(JSON.stringify({ id: m.id, result: { thread: { id } } }) + '\\n');
      } else if (m.method === 'thread/unsubscribe') {
        process.stdout.write(JSON.stringify({ id: m.id, result: {} }) + '\\n');
      } else if (m.method === 'turn/start') {
        const id = 'tu-' + (turnId++);
        process.stdout.write(JSON.stringify({ id: m.id, result: {} }) + '\\n');
        process.stdout.write(JSON.stringify({ method: 'turn/started', params: { threadId: m.params.threadId, turn: { id } } }) + '\\n');
        const reply = '{"do":"tap","on":"' + m.params.threadId + '"}';
        process.stdout.write(JSON.stringify({ method: 'item/agentMessage/delta', params: { threadId: m.params.threadId, delta: reply } }) + '\\n');
        process.stdout.write(JSON.stringify({ method: 'turn/completed', params: { threadId: m.params.threadId, turn: { id, status: 'completed' } } }) + '\\n');
      }
    });
  `);

  const codex = new Codex({ command: bin });
  t.after(() => codex.close());

  // Warm should pre-start app-server + 2 spare threads.
  codex.warm({ rules: 'R', model: 'gpt-test', effort: 'low' });
  await Promise.all(codex.spares.map(s => s.promise));
  assert.equal(codex.spares.length, 2);

  const collect = async args => {
    let out = '';
    for await (const chunk of codex.plan(args, new AbortController().signal)) out += chunk;
    return out;
  };

  // Turn 1 uses spare th-1.
  const r1 = await collect({ rules: 'R', model: 'gpt-test', effort: 'low', session: 'call-1', messages: [{ owner: true, text: 'The owner says: hi\nThe screen now:' }] });
  assert.equal(r1, '{"do":"tap","on":"th-1"}');

  // Turn 2 continues call-1 (note PlanCall strips "\nThe screen now:" when saving to history).
  const r2 = await collect({
    rules: 'R', model: 'gpt-test', effort: 'low', session: 'call-1',
    messages: [
      { owner: true, text: 'The owner says: hi' },
      { owner: false, text: r1 },
      { owner: true, text: 'What happened: ok. Plan what is left:' },
    ],
  });
  assert.equal(r2, '{"do":"tap","on":"th-1"}', 'reused the exact same Codex thread');

  // Turn 3 with mismatched history (dropped assistant turn) must NOT reuse th-1.
  const r3 = await collect({
    rules: 'R', model: 'gpt-test', effort: 'low', session: 'call-1',
    messages: [
      { owner: true, text: 'The owner says: hi' },
      { owner: false, text: '{"do":"say","text":"I stopped there"}' },
      { owner: true, text: 'New request' },
    ],
  });
  assert.notEqual(r3, '{"do":"tap","on":"th-1"}', 'mismatched prefix starts a fresh spare thread');

  const events = readFileSync(logFile, 'utf8').trim().split('\n').map(l => JSON.parse(l));
  const turnStarts = events.filter(e => e.method === 'turn/start');
  assert.equal(turnStarts[0].params.threadId, 'th-1');
  assert.equal(turnStarts[1].params.threadId, 'th-1');
  assert.equal(turnStarts[1].params.input[0].text, 'What happened: ok. Plan what is left:', 'continuation sends only delta text');
  assert.match(turnStarts[2].params.input[0].text, /EARLIER IN THIS CALL/, 'fresh thread sends full flattened history');
});

test('Claude keeps a 2-process warm pool, reuses live stream-json process, and falls back if it exits', { timeout: 10_000 }, async t => {
  const dir = mkdtempSync(join(tmpdir(), 'claude-test-'));
  const logFile = join(dir, 'claude.jsonl');
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const bin = makeFakeBin(dir, 'fake-claude', `
    import { createInterface } from 'node:readline';
    import { appendFileSync } from 'node:fs';
    const pid = process.pid;
    let count = 0;
    appendFileSync(${JSON.stringify(logFile)}, JSON.stringify({ event: 'spawn', pid }) + '\\n');
    createInterface({ input: process.stdin }).on('line', line => {
      const msg = JSON.parse(line);
      count++;
      const text = msg.message.content.find(p => p.type === 'text').text;
      appendFileSync(${JSON.stringify(logFile)}, JSON.stringify({ event: 'turn', pid, count, text }) + '\\n');
      if (text.includes('DIE_ON_REUSE') && count > 1) { process.exit(1); }
      const out = '{"do":"tap","on":"pid-' + pid + '-t' + count + '"}';
      process.stdout.write(JSON.stringify({ type: 'stream_event', event: { type: 'content_block_delta', delta: { type: 'text_delta', text: out } } }) + '\\n');
      process.stdout.write(JSON.stringify({ type: 'stream_event', event: { type: 'message_stop' } }) + '\\n');
      process.stdout.write(JSON.stringify({ type: 'result', subtype: 'success', is_error: false }) + '\\n');
    });
  `);

  const claude = new Claude({ command: bin });
  t.after(() => claude.close());

  claude.warm({ rules: 'R', model: 'sonnet', effort: 'low' });
  assert.equal(claude.spares.length, 2, 'two warm spares booted ahead of time');
  const warmPids = claude.spares.map(p => p.child.pid);

  const collect = async args => {
    let out = '';
    for await (const chunk of claude.plan(args, new AbortController().signal)) out += chunk;
    return out;
  };

  // Turn 1 pops warm spare #1 and immediately refills pool to 2.
  const r1 = await collect({ rules: 'R', model: 'sonnet', effort: 'low', session: 'c-1', messages: [{ owner: true, text: 'first\nThe screen now:' }] });
  assert.equal(r1, `{"do":"tap","on":"pid-${warmPids[0]}-t1"}`);
  assert.equal(claude.spares.length, 2, 'pool immediately refilled to 2');

  // Turn 2 reuses the SAME live claude process with delta text only!
  const r2 = await collect({
    rules: 'R', model: 'sonnet', effort: 'low', session: 'c-1',
    messages: [{ owner: true, text: 'first' }, { owner: false, text: r1 }, { owner: true, text: 'second' }],
  });
  assert.equal(r2, `{"do":"tap","on":"pid-${warmPids[0]}-t2"}`, 'reused live stream-json claude process');

  // Turn 3 simulates the reused process crashing before emitting tokens -> transparently falls back to warm spare #2!
  const r3 = await collect({
    rules: 'R', model: 'sonnet', effort: 'low', session: 'c-1',
    messages: [
      { owner: true, text: 'first' }, { owner: false, text: r1 },
      { owner: true, text: 'second' }, { owner: false, text: r2 },
      { owner: true, text: 'DIE_ON_REUSE' },
    ],
  });
  assert.equal(r3, `{"do":"tap","on":"pid-${warmPids[1]}-t1"}`, 'fell back cleanly to warm spare #2');

  const events = readFileSync(logFile, 'utf8').trim().split('\n').map(l => JSON.parse(l));
  const turns = events.filter(e => e.event === 'turn');
  assert.equal(turns[1].text, 'second', 'reused Claude turn received only delta text');
  assert.match(turns[3].text, /EARLIER IN THIS CALL[\s\S]*DIE_ON_REUSE/, 'fallback spare received full history');
});

test('Antigravity pre-warms spare sessions and reuses sessions on continuation turns', { timeout: 10_000 }, async t => {
  const dir = mkdtempSync(join(tmpdir(), 'agy-test-'));
  const logFile = join(dir, 'agy.jsonl');
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const bin = makeFakeBin(dir, 'fake-agy', `
    import { createInterface } from 'node:readline';
    import { appendFileSync } from 'node:fs';
    let sid = 1;
    const log = e => appendFileSync(${JSON.stringify(logFile)}, JSON.stringify(e) + '\\n');
    createInterface({ input: process.stdin }).on('line', line => {
      const m = JSON.parse(line);
      log({ method: m.method, params: m.params });
      if (m.method === 'initialize') {
        process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: m.id, result: {} }) + '\\n');
      } else if (m.method === 'session/new') {
        const sessionId = 'ag-' + (sid++);
        process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: m.id, result: { sessionId, models: { availableModels: [{ modelId: 'g-4-low', name: 'G (Low)' }] } } }) + '\\n');
      } else if (m.method === 'session/set_model' || m.method === 'session/close') {
        process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: m.id, result: {} }) + '\\n');
      } else if (m.method === 'session/prompt') {
        const text = '{"do":"tap","on":"' + m.params.sessionId + '"}';
        process.stdout.write(JSON.stringify({ jsonrpc: '2.0', method: 'session/update', params: { sessionId: m.params.sessionId, update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text } } } }) + '\\n');
        process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: m.id, result: { stopReason: 'end_turn' } }) + '\\n');
      }
    });
  `);

  const agy = new Antigravity({ command: bin });
  t.after(() => agy.close());

  agy.warm({ rules: 'R', model: 'g-4-low', effort: 'low' });
  await new Promise(go => setTimeout(go, 80));
  await Promise.all(agy.spares.map(s => s.id));
  assert.equal(agy.spares.length, 2);

  const collect = async args => {
    let out = '';
    for await (const chunk of agy.plan(args, new AbortController().signal)) out += chunk;
    return out;
  };

  const r1 = await collect({ rules: 'R', model: 'g-4-low', effort: 'low', session: 'a-1', messages: [{ owner: true, text: 'hello\nThe screen now:' }] });
  assert.equal(r1, '{"do":"tap","on":"ag-1"}');

  const r2 = await collect({
    rules: 'R', model: 'g-4-low', effort: 'low', session: 'a-1',
    messages: [{ owner: true, text: 'hello' }, { owner: false, text: r1 }, { owner: true, text: 'next step' }],
  });
  assert.equal(r2, '{"do":"tap","on":"ag-1"}', 'reused the same ACP session');

  const prompts = readFileSync(logFile, 'utf8').trim().split('\n').map(l => JSON.parse(l)).filter(e => e.method === 'session/prompt');
  assert.deepEqual(prompts.map(p => p.params.prompt.length), [1, 1], 'the rules are not part of what the owner says');
  const news = readFileSync(logFile, 'utf8').trim().split('\n').map(l => JSON.parse(l)).filter(e => e.method === 'session/new');
  assert.ok(news.every(e => e.params._meta.antigravity.systemPrompt.append === 'R'), 'they come with the session');
  assert.equal(prompts[1].params.prompt[0].text, 'next step', 'continuation sends only delta text');
});

test('the phone and the Mac agree on the announced name', () => assert.equal(tag(Buffer.alloc(32, 7)), '17b2760320b0a43a'));
test('every level of a model is one choice', () => {
  assert.deepEqual(group([{ modelId: 'g-4-high', name: 'G (High)' }, { modelId: 'g-4-low', name: 'G (Low)' }, { modelId: 'solo', name: 'Solo (Fast)' }]),
    [{ id: 'g-4', name: 'G', efforts: ['low', 'high'] }, { id: 'solo', name: 'Solo (Fast)', efforts: [] }]);
});
test('a question counts once and only now', () => {
  const door = new Door(key), line = close(Buffer.from(JSON.stringify(question())), key, 'ask');
  door.read(line);
  assert.throws(() => door.read(line));
  assert.throws(() => door.read(close(Buffer.from(JSON.stringify(question({ at: Math.floor(Date.now() / 1000) - 600 }))), key, 'ask')));
});
test('one message carries the call so far and the newest picture', () => {
  const parts = content([{ owner: true, text: 'first' }, { owner: false, text: 'plan' }, { owner: true, text: 'last', image: 'AAAA' }]);
  assert.equal(parts[0].source.data, 'AAAA');
  assert.match(parts[1].text, /first[\s\S]*Your plan:\nplan[\s\S]*NOW\nlast$/);
  assert.equal(reason('You have hit your limit'), 'allowance');
});
test('continuation matching normalizes PlanCall history and rejects partial/dropped turns', () => {
  assert.ok(isContinuation(
    [{ owner: true, text: 'The owner says: hi\nThe screen now:' }],
    '```json\n{"do":"open","app":"Settings"}\n```\n',
    [{ owner: true, text: 'The owner says: hi' }, { owner: false, text: '{"do":"open","app":"Settings"}' }, { owner: true, text: 'next' }],
  ));
  assert.ok(!isContinuation(
    [{ owner: true, text: 'The owner says: hi\nThe screen now:' }],
    '{"do":"open","app":"Settings"}\n{"do":"tap","on":"Display"}',
    [{ owner: true, text: 'The owner says: hi' }, { owner: false, text: '{"do":"open","app":"Settings"}' }, { owner: true, text: 'next' }],
  ), 'partial step execution rejects reuse');
});

test('the door that faces the internet', { timeout: 10_000 }, async t => {
  const door = new Door(key), start = async options => {
    const server = serve(key, engines, { door, away: 'm.ts.net', ...options }).listen(0, '127.0.0.1');
    t.after(() => server.close());
    await new Promise(go => server.once('listening', go));
    return server.address().port;
  };
  const inner = await start({}), outer = await start({ outside: true, patience: 400 });
  const dial = port => { const link = connect(port, '127.0.0.1'); link.on('error', () => {}); link.gone = new Promise(go => link.on('close', go)); link.hello = new Promise(go => link.once('data', go)); t.after(() => link.destroy()); return link; };
  const raw = body => close(Buffer.from(JSON.stringify(body)), key, 'ask');
  const reply = (port, line) => new Promise(done => { const link = connect(port, '127.0.0.1', () => link.write(line + '\n')); let all = ''; link.on('data', d => { all += d; }); link.on('error', () => {}); link.on('close', () => done(all.split('\n').filter(Boolean).length)); });

  assert.equal(String(open(String(await dial(outer).hello).trim(), key, 'here')), '{"away":"m.ts.net"}', 'names its address');
  const line = raw(question());
  assert.equal(await reply(outer, line), 4, 'the owner is answered');
  assert.equal(await reply(inner, line), 1, 'not again at the other door');
  assert.equal(await reply(outer, 'hello'), 1, 'a stranger gets only the sealed hello');

  // Dripping doesn't buy time.
  const slow = dial(outer), began = Date.now(), drip = setInterval(() => slow.write('x'), 50);
  await slow.gone; clearInterval(drip);
  assert.ok(Date.now() - began < 2_000, 'a stranger is out of time');
  const big = dial(outer); await big.hello; big.write(Buffer.alloc(4_100_000, 120));
  await big.gone;

  const crowd = [];
  for (let i = 0; i < 8; i++) { crowd.push(dial(outer)); await crowd[i].hello; }
  assert.equal(await reply(outer, raw(question())), 4, 'a full house still lets the owner in');

  // Once known, a connection outlives the stranger's time.
  const keep = dial(outer); await keep.hello;
  keep.write(raw(question({ keep: true })) + '\n');
  await new Promise(go => setTimeout(go, 700));
  assert.equal(keep.destroyed, false, 'the owner stays');
});

test('an answer ends with the step the phone stops at', () => {
  const plan = '{"do":"open","app":"Clock"}\n{"do":"look"}';
  assert.equal(ending(plan), plan);
  assert.equal(ending(plan + '\n{"do":"tap","on":"x"}'), plan, 'nothing after it counts');
  for (const open of ['', '{"do":"open","app":"Clock"}\n', '{"do":"loo', '{"do":"type","text":"done"}', 'look']) assert.equal(ending(open), null);
  const next = [{ owner: true, text: 'a' }, { owner: false, text: plan }, { owner: true, text: 'b' }];
  assert.ok(isContinuation([{ owner: true, text: 'a' }], 'Sure:\n' + plan, next), 'a sentence around the steps is not kept by the phone');
});
test('Codex plans on the Fast tier with Sol and Astra, and at the usual speed if that is turned down', { timeout: 10_000 }, async t => {
  const asked = [];
  const codex = new Codex(); t.after(() => codex.close());
  codex.start = async () => {};
  let refuse = false;
  codex.call = async (method, params) => {
    asked.push(params.serviceTier);
    if (refuse && params.serviceTier) throw new Error('service');
    return { thread: { id: 'th' } };
  };
  await codex.newThread('gpt-6.3-astra', 'R'); await codex.newThread('gpt-6.2-sol', 'R'); await codex.newThread('gpt-6-luna', 'R');
  assert.deepEqual(asked.splice(0), ['priority', 'priority', undefined]);
  refuse = true;
  assert.equal(await codex.newThread('gpt-6.2-sol', 'R'), 'th');
  assert.deepEqual(asked, ['priority', undefined]);
});

test('Codex runs without the tool servers of its owner', t => {
  const dir = mkdtempSync(join(tmpdir(), 'codex-home-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  assert.deepEqual(servers(dir), []);
  writeFileSync(join(dir, 'config.toml'), 'model = "x"\n[mcp_servers.node_repl]\ncommand = "a"\n[mcp_servers.node_repl.env]\nK = "v"\n[mcp_servers."a b"]\nurl = "u"\n# [mcp_servers.gone]\n');
  assert.deepEqual(servers(dir), ['node_repl', '"a b"']);
});
test('hanging up at the last step keeps the call, hanging up before it does not', { timeout: 10_000 }, async t => {
  const dir = mkdtempSync(join(tmpdir(), 'tail-test-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  // Each says its last step at once and takes its time to finish.
  const codexBin = makeFakeBin(dir, 'codex', `
    import { createInterface } from 'node:readline';
    const out = m => process.stdout.write(JSON.stringify(m) + '\\n'); let n = 1;
    createInterface({ input: process.stdin }).on('line', line => {
      const { id, method, params: p } = JSON.parse(line);
      if (method === 'thread/start') return out({ id, result: { thread: { id: 'th-' + n++ } } });
      if (id !== undefined) out({ id, result: {} });
      if (method !== 'turn/start') return;
      const threadId = p.threadId, slow = p.input[0].text.includes('SLOW');
      out({ method: 'item/agentMessage/delta', params: { threadId, delta: slow ? '{"do":"open","app":"' + threadId + '"}\\n' : '{"do":"answer","text":"' + threadId + '"}' } });
      setTimeout(() => out({ method: 'turn/completed', params: { threadId, turn: { id: 't', status: 'completed' } } }), 200);
    });`);
  const agyBin = makeFakeBin(dir, 'agy', `
    import { createInterface } from 'node:readline';
    const out = m => process.stdout.write(JSON.stringify({ jsonrpc: '2.0', ...m }) + '\\n'); let n = 1;
    createInterface({ input: process.stdin }).on('line', line => {
      const { id, method, params: p } = JSON.parse(line);
      if (method === 'session/new') return out({ id, result: { sessionId: 'th-' + n++, models: { availableModels: [] } } });
      if (method !== 'session/prompt') return id !== undefined && out({ id, result: {} });
      const slow = p.prompt.at(-1).text.includes('SLOW');
      out({ method: 'session/update', params: { sessionId: p.sessionId, update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: slow ? '{"do":"open","app":"' + p.sessionId + '"}\\n' : '{"do":"answer","text":"' + p.sessionId + '"}' } } } });
      setTimeout(() => out({ id, result: { stopReason: 'end_turn' } }), 200);
    });`);
  const claudeBin = makeFakeBin(dir, 'claude', `
    import { createInterface } from 'node:readline';
    const out = m => process.stdout.write(JSON.stringify(m) + '\\n'), me = 'th-' + process.pid;
    createInterface({ input: process.stdin }).on('line', line => {
      const slow = line.includes('SLOW');
      out({ type: 'stream_event', event: { type: 'content_block_delta', delta: { type: 'text_delta', text: slow ? '{"do":"open","app":"' + me + '"}\\n' : '{"do":"answer","text":"' + me + '"}' } } });
      setTimeout(() => out({ type: 'result', subtype: 'success' }), 200);
    });`);
  for (const [engine, model] of [[new Codex({ command: codexBin }), 'm'], [new Antigravity({ command: agyBin }), 'm-low'], [new Claude({ command: claudeBin }), 'm']]) {
    t.after(() => engine.close());
    const name = engine.constructor.name;
    const turn = async messages => {
      const phone = new AbortController();
      let out = '';
      for await (const text of engine.plan({ rules: 'R', model, session: 's', messages }, phone.signal)) { out += text; setTimeout(() => phone.abort(), 20); }
      return out.trim();
    };
    const who = text => JSON.parse(text).text ?? JSON.parse(text).app;
    const one = [{ owner: true, text: 'one' }], a = await turn(one);
    // At once, while the first is still finishing.
    const two = [...one, { owner: false, text: a }, { owner: true, text: 'two' }], b = await turn(two);
    assert.equal(who(b), who(a), `${name} goes on in the same call`);
    const three = [...two, { owner: false, text: b }, { owner: true, text: 'SLOW' }], c = await turn(three);
    assert.equal(who(c), who(a));
    assert.equal(engine.sessions.size, 0, `${name} drops a call cut short`);
    assert.notEqual(who(await turn([...three, { owner: false, text: c }, { owner: true, text: 'four' }])), who(a), `${name} starts afresh`);
  }
});

test('Claude Code lists its own versions', { timeout: 10_000 }, async t => {
  const dir = mkdtempSync(join(tmpdir(), 'claude-list-')); t.after(() => rmSync(dir, { recursive: true, force: true }));
  const models = [{ value: 'default', displayName: 'Default' }, { value: 'opus', displayName: 'Opus 5.6', supportsEffort: true, supportedEffortLevels: ['low', 'max'] },
    { value: 'claude-opus-5-5', displayName: 'Opus 5.5', supportsEffort: true, supportedEffortLevels: ['low'] }, { value: 'claude-haiku-4-5', displayName: 'Haiku 4.5' }, { value: '--bad; x' }];
  const talks = makeFakeBin(dir, 'talks', `process.stdin.once('data', () => console.log(JSON.stringify({ type: 'control_response', response: { response: { models: ${JSON.stringify(models)} } } })));`);
  const want = [{ id: 'opus', name: 'Opus 5.6', efforts: ['low', 'max'] }, { id: 'claude-opus-5-5', name: 'Opus 5.5', efforts: ['low'] }, { id: 'claude-haiku-4-5', name: 'Haiku 4.5', efforts: [] }];
  assert.deepEqual(await new Claude({ command: talks }).choices(), want);
  assert.deepEqual(named(undefined), []);
  const old = await new Claude({ command: makeFakeBin(dir, 'old', 'process.exit(1)') }).choices();
  assert.deepEqual(old.map(m => m.id), ['opus', 'sonnet', 'fable', 'haiku'], 'an older one still gets the short names');
  await assert.rejects(new Claude({ command: join(dir, 'missing') }).choices());
});

test('the newest Codex on the Mac is used, and an update is picked up', { timeout: 10_000 }, async t => {
  const dir = mkdtempSync(join(tmpdir(), 'codex-newest-')); t.after(() => rmSync(dir, { recursive: true, force: true }));
  const fake = (name, version) => makeFakeBin(dir, name, `
    if (process.argv[2] === '--version') { console.log('codex-cli ${version}'); process.exit(); }
    require('node:readline').createInterface({ input: process.stdin }).on('line', line => { const { id, method } = JSON.parse(line);
      if (id) console.log(JSON.stringify({ id, result: method === 'model/list' ? { data: [{ model: 'v${version}', inputModalities: ['image'] }] } : {} })); });`);
  const files = [fake('a', '0.163.0'), fake('b', '0.179.0'), fake('c', '0.99.9'), makeFakeBin(dir, 'broken', 'process.exit(1)'), join(dir, 'missing')];
  assert.equal(newest(files).command, files[1], 'numbers, not letters, and a broken one is passed over');
  assert.equal(newest([]).command, 'codex');
  const home = join(dir, 'home'); mkdirSync(home);
  const codex = new Codex({ home, find: () => newest(files) }); t.after(() => codex.close());
  const first = async () => (await codex.choices())[0].id;
  assert.equal(await first(), 'v0.179.0');
  await codex.start(); const child = codex.child;
  await first(); assert.equal(codex.child, child, 'kept while nothing changed');
  files.push(fake('d', '1.0.0'));
  codex.turns.set('busy', { end() {} }); await first(); assert.equal(codex.child, child, 'not in the middle of a plan');
  codex.turns.clear();
  assert.equal(await first(), 'v1.0.0'); assert.equal(codex.child, null);
  await codex.start(); assert.equal(codex.using.command, files.at(-1));
  files.push(makeFakeBin(dir, 'e', `if (process.argv[2] === '--version') console.log('codex-cli 2.0.0'); else process.exit(1);`));
  assert.equal(await first(), 'v1.0.0', 'one that will not start gives way');
});

test('Codex gets its models without their tools, and does without the list if it is turned down', { timeout: 10_000 }, async t => {
  const dir = mkdtempSync(join(tmpdir(), 'codex-lean-')); t.after(() => rmSync(dir, { recursive: true, force: true }));
  assert.equal(lean(dir), null);
  const list = join(dir, 'models_cache.json'), save = name => writeFileSync(list, JSON.stringify({ models: [{ slug: name, context_window: 9, tool_mode: 'code_mode_only', multi_agent_version: 'v2', experimental_supported_tools: ['clock'] }] }));
  save('one');
  const [model] = JSON.parse(lean(dir)).models;
  assert.deepEqual([model.slug, model.context_window, model.tool_mode, model.multi_agent_version, model.experimental_supported_tools], ['one', 9, null, null, []]);
  const fake = (name, picky) => makeFakeBin(dir, name, `
    if (${picky} && process.argv.some(a => a.startsWith('model_catalog_json'))) process.exit(1);
    require('node:readline').createInterface({ input: process.stdin }).on('line', line => { const { id } = JSON.parse(line); if (id) console.log(JSON.stringify({ id, result: { data: [] } })); });`);
  const codex = new Codex({ command: fake('fine', false), home: dir }); t.after(() => codex.close());
  await codex.start(); assert.ok(codex.models);
  const child = codex.child; await codex.choices(); assert.equal(codex.child, child);
  save('two'); await codex.choices(); assert.equal(codex.child, null, 'a new list is taken up');
  const picky = new Codex({ command: fake('picky', true), home: dir }); t.after(() => picky.close());
  await picky.start(); assert.equal(picky.models, null); assert.ok(picky.child);
});

test('v2 zero-copy binary framing, stream multiplexing, and in-band cancel without socket teardown', { timeout: 10_000 }, async t => {
  const seenImages = [];
  let cancelledSlow = false;
  const muxEngines = {
    fast: {
      async *plan({ messages }) {
        const last = messages.at(-1);
        if (last.image) seenImages.push(last.image);
        yield 'fast:' + last.text;
      },
      choices: async () => [],
    },
    slow: {
      async *plan(_, signal) {
        yield 'slow:start';
        await new Promise(go => signal.addEventListener('abort', go, { once: true }));
        cancelledSlow = true;
      },
      choices: async () => [],
    },
  };
  const server = serve(key, muxEngines).listen(0, '127.0.0.1');
  t.after(() => server.close());
  await new Promise(go => server.once('listening', go));
  const { port } = server.address();

  const link = connect(port, '127.0.0.1');
  t.after(() => link.destroy());
  let rawBuf = Buffer.alloc(0);
  let greeted = false;
  const frames = [];
  const waiters = [];
  const notify = () => { while (waiters.length && frames.length) waiters.shift()(frames.shift()); };

  link.on('data', chunk => {
    rawBuf = Buffer.concat([rawBuf, chunk]);
    if (!greeted) {
      const nl = rawBuf.indexOf(10);
      if (nl < 0) return;
      assert.equal(String(open(rawBuf.subarray(0, nl).toString(), key, 'here')), '{}');
      rawBuf = rawBuf.subarray(nl + 1);
      greeted = true;
    }
    while (rawBuf.length >= FRAME_HEADER_LEN) {
      assert.equal(rawBuf[0], FRAME_MAGIC);
      const type = rawBuf[1], sid = rawBuf.readUInt32BE(2), len = rawBuf.readUInt32BE(6);
      if (rawBuf.length < FRAME_HEADER_LEN + len) break;
      const payload = rawBuf.subarray(FRAME_HEADER_LEN, FRAME_HEADER_LEN + len);
      rawBuf = rawBuf.subarray(FRAME_HEADER_LEN + len);
      frames.push({ type, sid, payload });
      notify();
    }
  });
  const nextFrame = () => frames.length ? Promise.resolve(frames.shift()) : new Promise(go => waiters.push(go));

  const sendReq = (sid, body) => {
    const plain = packRequestPayload(body);
    const sealed = closeRaw(plain, key, `v2:ask:${sid}`);
    link.write(encodeFrame(FRAME_REQUEST, sid, sealed));
  };
  const sendCancel = sid => {
    const sealed = closeRaw(Buffer.from('{}'), key, `v2:cancel:${sid}`);
    link.write(encodeFrame(FRAME_CANCEL, sid, sealed));
  };

  // Start stream 1 (slow) and stream 2 (fast with raw binary JPEG bytes) concurrently on ONE socket!
  const jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe1, 0x00, 0x10, 0x45, 0x78, 0x69, 0x66]);
  sendReq(1, question({ model: 'slow:x', messages: [{ owner: true, text: 'hang' }] }));
  sendReq(2, question({ model: 'fast:x', messages: [{ owner: true, text: 'quick', image: jpeg }] }));

  const seqs = new Map(), byStream = new Map();
  const readUntil = async predicate => {
    while (!predicate()) {
      const f = await nextFrame();
      assert.equal(f.type, FRAME_DATA);
      const seq = seqs.get(f.sid) ?? 0;
      seqs.set(f.sid, seq + 1);
      const msg = JSON.parse(openRaw(f.payload, key, `v2:ans:${f.sid}:${seq}`).toString('utf8'));
      const list = byStream.get(f.sid) ?? [];
      list.push(msg);
      byStream.set(f.sid, list);
    }
  };

  // Stream 2 finishes WITHOUT waiting for stream 1 (zero head-of-line blocking).
  await readUntil(() => byStream.get(2)?.some(m => m.done) && byStream.get(1)?.length >= 1);
  assert.deepEqual(byStream.get(2), [{ text: 'fast:quick' }, { done: true }]);
  assert.equal(seenImages.length, 1);
  assert.ok(Buffer.isBuffer(seenImages[0]), 'image stays raw binary Buffer without base64 on wire');
  assert.deepEqual(seenImages[0], jpeg);

  // In-band CANCEL aborts stream 1 WITHOUT closing the socket!
  sendCancel(1);
  for (let i = 0; i < 100 && !cancelledSlow; i++) await new Promise(go => setTimeout(go, 10));
  assert.ok(cancelledSlow, 'in-band CANCEL aborted slow stream');
  assert.equal(link.destroyed, false, 'socket remains open after in-band cancel');

  // Stream 3 runs immediately on the exact same open socket.
  sendReq(3, question({ model: 'fast:x', messages: [{ owner: true, text: 'after-cancel' }] }));
  await readUntil(() => byStream.get(3)?.some(m => m.done));
  assert.deepEqual(byStream.get(3), [{ text: 'fast:after-cancel' }, { done: true }]);
});

test('isContinuation preserves live bridge KV cache across ModelTurn.shortened compaction', () => {
  const goal = { owner: true, text: 'The owner says: do all of it\nThe screen now:' };
  const prev = [goal, { owner: false, text: '{"do":"open","app":"Settings"}' }];
  for (let i = 0; i < 29; i++) {
    prev.push({ owner: true, text: `report ${i}` });
    prev.push({ owner: false, text: `{"do":"tap","on":"row ${i}"}` });
  }
  prev.push({ owner: true, text: 'report 29' });
  const prevReply = '{"do":"tap","on":"row 29"}';
  // Simulate ModelTurn.shortened keeping [goal, {"do":"look"}, ...last 38] + [prevReply, nextUser]
  const compacted = [goal, { owner: false, text: '{"do":"look"}' }, ...prev.slice(-38), { owner: false, text: prevReply }, { owner: true, text: 'report 30' }];
  assert.ok(isContinuation(prev, prevReply, compacted), 'compacted continuation preserves live session');
  // Tampering with the previous reply still rejects reuse.
  const broken = [...compacted.slice(0, -2), { owner: false, text: '{"do":"say","text":"stopped"}' }, { owner: true, text: 'report 30' }];
  assert.ok(!isContinuation(prev, prevReply, broken), 'mismatched reply still rejects reuse');
});
