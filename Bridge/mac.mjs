#!/usr/bin/env node
// Lets Kestrel on your iPhone plan with the Claude Code, Codex or
// Antigravity you are signed in to on this Mac. Run `node Bridge/mac.mjs`, copy the link it prints
// and paste it on the iPhone. Nothing here can act on the Mac: the phone sends a
// picture and words, and gets a plan back.
import { createServer } from 'node:net';
import { createHmac, randomBytes } from 'node:crypto';
import { execFileSync, spawn } from 'node:child_process';
import { chmodSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { homedir, networkInterfaces } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import {
  close, closeRaw, openRaw, Door,
  encodeFrame, FRAME_MAGIC, FRAME_HEADER_LEN, FRAME_REQUEST, FRAME_DATA, FRAME_CANCEL,
} from './seal.mjs';
import { Claude } from './claude.mjs';
import { Codex } from './codex.mjs';
import { Antigravity } from './antigravity.mjs';
import { Accounts, antigravityAccounts, claudeAccounts, codexAccounts } from './accounts.mjs';

const makers = { claude: 'Claude Code', codex: 'Codex', antigravity: 'Antigravity' };
const biggest = 12_000_000, most = 4;
// From the internet, someone who hasn't shown the key yet gets little room and little time.
const strangers = 8, strangerSize = 4_000_000, strangerTime = 30_000;

/** `away` is the internet address the phone is told. `outside` is for the door that faces it. */
export function serve(key, engines, { log = () => {}, away = '', outside = false, door = new Door(key), patience = strangerTime } = {}) {
  const unknown = new Set();
  let busy = 0;
  return createServer(socket => {
    let rest = [], size = 0, active = null, limit = outside ? strangerSize : biggest, late = null;
    // Protocol mode auto-detected on first incoming byte: null (undecided) | 'binary' | 'line'.
    let mode = null;
    // Multiplexed active streams for v2 binary framing: streamId -> AbortController.
    const streams = new Map();
    const known = () => { clearTimeout(late); unknown.delete(socket); limit = biggest; };
    // Avoid idle cellular keepalives that trigger radio tail energy.
    socket.setKeepAlive(false);
    socket.setNoDelay(true);
    if (outside) {
      unknown.add(socket);
      // The oldest makes room, so holding every place open doesn't keep the owner out.
      if (unknown.size > strangers) unknown.values().next().value.destroy();
      late = setTimeout(() => socket.destroy(), patience);
    }
    // Says who this is. Other apps on the phone, a VPN for one, can answer for an address nobody is at.
    socket.write(close(Buffer.from(JSON.stringify(away ? { away } : {})), key, 'here') + '\n');
    socket.setTimeout(15_000, () => { if (!active && streams.size === 0) socket.destroy(); });
    socket.on('error', () => {});
    socket.on('close', () => {
      clearTimeout(late);
      unknown.delete(socket);
      active?.abort();
      for (const controller of streams.values()) controller.abort();
      streams.clear();
    });

    const refreshIdleTimeout = () => {
      if (socket.destroyed) return;
      if (active || streams.size > 0) socket.setTimeout(0);
      // Shorter passive idle close on outside/cellular door (no keepalive probes sent).
      else socket.setTimeout(outside ? 90_000 : 180_000);
    };

    const takeBinary = () => {
      if (socket.destroyed) return;
      let buf = rest.length === 1 ? rest[0] : Buffer.concat(rest);
      let offset = 0;
      while (buf.length - offset >= FRAME_HEADER_LEN) {
        if (buf[offset] !== FRAME_MAGIC) return socket.destroy();
        const type = buf[offset + 1];
        const streamId = buf.readUInt32BE(offset + 2);
        const payloadLen = buf.readUInt32BE(offset + 6);
        if (payloadLen > limit) return socket.destroy();
        if (buf.length - offset < FRAME_HEADER_LEN + payloadLen) break;
        const payload = buf.subarray(offset + FRAME_HEADER_LEN, offset + FRAME_HEADER_LEN + payloadLen);
        offset += FRAME_HEADER_LEN + payloadLen;

        if (type === FRAME_CANCEL) {
          // Verify authenticated cancel frame so only the paired phone can abort a stream.
          try { openRaw(payload, key, `v2:cancel:${streamId}`); } catch { return socket.destroy(); }
          known();
          const controller = streams.get(streamId);
          if (controller) {
            streams.delete(streamId);
            controller.abort();
            refreshIdleTimeout();
          }
        } else if (type === FRAME_REQUEST) {
          let ask;
          try { ask = door.readBinary(payload, streamId); } catch { return socket.destroy(); }
          known();
          // Duplicate streamId replaces/aborts any stale entry cleanly.
          if (streams.has(streamId)) { streams.get(streamId).abort(); streams.delete(streamId); }
          const controller = new AbortController();
          streams.set(streamId, controller);
          refreshIdleTimeout();
          let seq = 0;
          const sayBinary = body => {
            if (socket.destroyed || controller.signal.aborted) return;
            const sealed = closeRaw(Buffer.from(JSON.stringify(body), 'utf8'), key, `v2:ans:${streamId}:${seq++}`);
            socket.write(encodeFrame(FRAME_DATA, streamId, sealed));
          };
          answer(ask, socket, controller.signal, sayBinary).then(() => {
            if (streams.get(streamId) === controller) streams.delete(streamId);
            refreshIdleTimeout();
          }, () => {
            if (streams.get(streamId) === controller) streams.delete(streamId);
            socket.destroy();
          });
        } else {
          return socket.destroy();
        }
      }
      const tail = offset > 0 ? buf.subarray(offset) : buf;
      rest = tail.length ? [tail] : [];
      size = tail.length;
    };

    const takeLine = () => {
      if (active || socket.destroyed) return;
      const buf = rest.length === 1 ? rest[0] : Buffer.concat(rest);
      const end = buf.indexOf(10);
      if (end < 0) {
        if (buf.length) rest = [buf];
        return;
      }
      const raw = buf.subarray(0, end).toString();
      const tail = buf.subarray(end + 1);
      rest = tail.length ? [tail] : [];
      size = tail.length;
      let ask;
      // Someone without the key learns nothing, not even that it was wrong.
      try { ask = door.read(raw); } catch { return socket.destroy(); }
      known();
      const over = active = new AbortController();
      refreshIdleTimeout();
      let index = 0;
      const sayLine = body => { if (!socket.destroyed) socket.write(close(Buffer.from(JSON.stringify(body)), key, `${ask.id}:${index++}`) + '\n'); };
      answer(ask, socket, over.signal, sayLine).then(keep => {
        if (active === over) active = null;
        if (!keep || socket.destroyed) return socket.end();
        refreshIdleTimeout();
        if (rest.length) takeLine();
      }, () => socket.destroy());
    };

    socket.on('data', chunk => {
      size += chunk.length;
      if (size > limit) return socket.destroy();
      rest.push(chunk);
      if (mode === null && chunk.length > 0) {
        mode = rest[0][0] === FRAME_MAGIC ? 'binary' : 'line';
      }
      if (mode === 'binary') takeBinary();
      else if (!active && chunk.includes(10)) takeLine();
    });
  });

  async function answer(ask, socket, signal, say) {
    const keep = ask.keep === true;
    if (busy >= most) { say({ error: 'busy' }); return keep; }
    busy++;
    const start = Date.now();
    let first = 0;
    // Which account to use for each maker, by the names `accounts` gave.
    const account = name => { const id = ask.accounts && Object.hasOwn(ask.accounts, name) ? ask.accounts[name] : undefined; if (id !== undefined && !/^[a-z0-9-]{1,60}$/.test(id)) throw new Error('account'); return id; };
    try {
      if (ask.kind === 'accounts') {
        const all = await Promise.all(Object.entries(engines).map(async ([name, engine]) => (await engine.accounts?.(true).catch(() => []) ?? []).map(a => ({ maker: name, service: makers[name] ?? name, id: a.id, name: a.name, email: a.email, plan: a.plan }))));
        say({ accounts: all.flat() });
      } else if (ask.kind === 'models') {
        // One that isn't installed or signed in is left out.
        const lists = await Promise.all(Object.entries(engines).map(async ([name, engine]) => {
          const late = new Promise(go => setTimeout(go, 9_000, []).unref());
          const list = await Promise.race([Promise.resolve().then(() => engine.choices?.(account(name))).catch(() => []), late]) ?? [];
          return list.map(choice => ({ maker: makers[name] ?? name, ...choice, id: `${name}:${choice.id}` }));
        }));
        say({ models: lists.flat().map(choice => choice.id), choices: lists.flat() });
      } else if (ask.kind === 'warm') {
        const raw = String(ask.model ?? '');
        if (raw) {
          const [name, ...model] = raw.split(':'), engine = Object.hasOwn(engines, name) ? engines[name] : null;
          if (!engine || !/^[\w.\-\[\]]{1,80}$/.test(model.join(':')) || !(ask.effort == null || /^[a-z]{2,10}$/.test(ask.effort))) throw new Error('model');
          const id = account(name);
          const target = typeof engine.engine === 'function' ? await engine.engine(id) : engine;
          target.warm?.({ rules: String(ask.rules ?? ''), model: model.join(':'), effort: ask.effort });
        }
      } else if (ask.kind === 'plan') {
        const [name, ...model] = String(ask.model).split(':'), engine = Object.hasOwn(engines, name) ? engines[name] : null;
        if (!engine || !/^[\w.\-\[\]]{1,80}$/.test(model.join(':')) || !(ask.effort == null || /^[a-z]{2,10}$/.test(ask.effort)) || !Array.isArray(ask.messages) || !ask.messages.length || !(ask.session == null || (typeof ask.session === 'string' && /^[\w-]{1,64}$/.test(ask.session)))) throw new Error('model');
        for await (const text of engine.plan({ rules: String(ask.rules ?? ''), messages: ask.messages, model: model.join(':'), effort: ask.effort, account: account(name), session: ask.session }, signal)) {
          if (signal.aborted) break;
          first ||= Date.now() - start;
          say({ text });
        }
      } else throw new Error('service');
      if (!signal.aborted) {
        say({ done: true });
        log(`${ask.kind} ${ask.model ?? ''}${ask.kind === 'plan' ? ` as ${ask.accounts?.[String(ask.model).split(':')[0]] ?? 'main'}` : ''} first ${first} ms, all ${Date.now() - start} ms`);
      }
    } catch (error) {
      if (!signal.aborted) {
        const code = ['allowance', 'key', 'busy', 'model', 'account'].includes(error.message) ? error.message : 'service';
        say({ error: code });
        log(`${ask.kind} ${ask.model ?? ''} failed: ${code}`);
      }
    } finally { busy--; }
    return keep && !signal.aborted;
  }
}

function pairing(folder) {
  const file = join(folder, 'bridge.json');
  try {
    const saved = JSON.parse(readFileSync(file, 'utf8'));
    if (Buffer.from(saved.key, 'base64url').length === 32) return Buffer.from(saved.key, 'base64url');
  } catch {}
  const key = randomBytes(32);
  mkdirSync(folder, { recursive: true, mode: 0o700 });
  writeFileSync(file, JSON.stringify({ key: key.toString('base64url') }), { mode: 0o600 });
  chmodSync(file, 0o600);
  return key;
}
// The name this Mac announces itself by, so the phone finds it on any Wi-Fi.
export const tag = key => createHmac('sha256', key).update('find').digest('hex').slice(0, 16);
function announce(key, port) {
  const child = spawn('/usr/bin/dns-sd', ['-R', tag(key), '_mobiledive._tcp', 'local', String(port)], { stdio: 'ignore' });
  child.on('error', () => {});
  process.on('exit', () => child.kill());
}
function address() {
  const all = Object.entries(networkInterfaces()).flatMap(([name, list]) => list.filter(a => a.family === 'IPv4' && !a.internal).map(a => ({ name, address: a.address })));
  return (all.find(a => a.name === 'en0') ?? all.find(a => a.name.startsWith('en')) ?? all[0])?.address;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  const port = Number(process.env.PORT || 8765), key = pairing(join(homedir(), 'Library/Application Support/Mobile Dive'));
  const host = process.env.HOST_NAME || address();
  if (!host) { console.error('Connect this Mac to Wi-Fi first.'); process.exit(1); }
  const engines = {
    claude: new Accounts(claudeAccounts, options => new Claude(options)),
    codex: new Accounts(codexAccounts, options => new Codex(options)),
    antigravity: new Accounts(antigravityAccounts, options => new Antigravity(options)),
  };
  // Set by Tools/anywhere.sh: the address Tailscale Funnel answers at, and the port here it hands on to.
  const away = process.env.AWAY || '', awayPort = Number(process.env.AWAY_PORT || port + 1), door = new Door(key);
  const log = line => console.log(new Date().toLocaleTimeString(), line);
  const server = serve(key, engines, { log, away, door });
  if (away) {
    // The same door, so a question used at one can't be used again at the other.
    const outer = serve(key, engines, { log: line => log(`away: ${line}`), away, outside: true, door });
    outer.on('error', error => { console.error(`Away port ${awayPort}: ${error.message}`); process.exit(1); });
    outer.listen(awayPort, '127.0.0.1');
  }
  server.on('error', error => { console.error(error.code === 'EADDRINUSE' ? `Port ${port} is in use. Is the bridge already running?` : error.message); process.exit(1); });
  server.listen(port, () => {
    announce(key, port);
    const link = `mobiledive://mac?h=${encodeURIComponent(host)}&p=${port}&k=${key.toString('base64url')}${away ? `&a=${encodeURIComponent(away)}` : ''}`;
    console.log('Ready. Keep this window open.\n');
    // For a phone that already has the link, so it isn't shown or copied again.
    if (process.argv.includes('--quiet')) return;
    if (process.argv.includes('--copy')) { execFileSync('pbcopy', { input: link }); console.log('The link is on your clipboard. On the iPhone, open Your AI, Your Mac, and paste it.'); } else console.log('Paste this on the iPhone, under Your AI, Your Mac. Treat it like a password:\n\n' + link);
    console.log('');
  });
  for (const sign of ['SIGINT', 'SIGTERM']) process.on(sign, () => { Object.values(engines).forEach(e => e.close()); process.exit(0); });
}
