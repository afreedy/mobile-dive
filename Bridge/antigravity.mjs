// Antigravity as its owner installed and signed in to it, through the editor
// protocol its own command line offers (`agy acp`). It is asked for words only:
// whatever it wants permission for is refused, and using a tool ends the answer.
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { agyEnv } from './accounts.mjs';
import { ending, flat, imageBase64, isContinuation, reason, stripImages, waitDrain } from './claude.mjs';

const levels = ['none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max'];
// An agent of its own takes the place of the coding one, with its tools, skills, rules and servers.
const agent = `---
name: kestrel
description: Plans steps on an iPhone
tools: []
enabledTools: []
inheritMcp: false
---

You plan steps on an iPhone. You are not working on this Mac. Use no tools and make no files. Answer with the plan only.
`;
const POOL = 2, MAX_SESSIONS = 4, SESSION_TTL = 5 * 60_000;

export class Antigravity {
  next = 1; waiting = new Map(); turns = new Map(); spares = []; sessions = new Map(); closed = false;
  /** `home` is the folder of another account. Without it, the usual one. */
  constructor({ command = process.env.AGY_BIN || 'agy', home } = {}) { this.command = command; this.account = home; }

  start() {
    if (this.child) return this.up;
    if (!this.home) {
      this.home = realpathSync(mkdtempSync(join(tmpdir(), 'mobile-dive-agy-')));
      mkdirSync(join(this.home, '.agents/agents'), { recursive: true });
      writeFileSync(join(this.home, '.agents/agents/kestrel.md'), agent);
    }
    // The usual account signs in from the Keychain, so its pictures and notes can go to a folder that is
    // thrown away. Another one keeps its sign-in in its own. A relative path costs a second at the start.
    const args = ['acp', '--gemini-dir', this.account ? join(this.account, '.gemini') : join(this.home, 'gemini'), '--include-default-customizations=false', '--disable-telemetry', '--agent', 'kestrel'];
    const child = this.child = spawn(this.command, args, { cwd: this.home, env: agyEnv(this.account), stdio: ['pipe', 'pipe', 'ignore'] });
    const gone = () => {
      if (this.child !== child) return;
      this.child = null;
      this.spares = [];
      this.sessions.clear();
      for (const { no } of this.waiting.values()) no(new Error('service'));
      for (const turn of this.turns.values()) turn.end(new Error('service'));
      this.waiting.clear(); this.turns.clear();
    };
    child.on('error', gone); child.on('exit', gone); child.stdin.on('error', () => {});
    createInterface({ input: child.stdout }).on('line', line => { try { this.hear(JSON.parse(line)); } catch {} });
    this.up = this.call('initialize', { protocolVersion: 1, clientCapabilities: {}, clientInfo: { name: 'mobile-dive', version: '1' } });
    return this.up;
  }
  write(message) { this.child?.stdin.write(JSON.stringify({ jsonrpc: '2.0', ...message }) + '\n'); }
  call(method, params) {
    const id = this.next++;
    return new Promise((yes, no) => { if (!this.child) return no(new Error('service')); this.waiting.set(id, { yes, no }); this.write({ id, method, params }); });
  }
  hear(message) {
    if (message.method && message.id !== undefined) return this.write({ id: message.id, error: { code: -32000, message: 'Not allowed here.' } });
    if (message.id !== undefined) {
      const { yes, no } = this.waiting.get(message.id) ?? {};
      this.waiting.delete(message.id);
      return message.error ? no?.(new Error(reason(message.error.message + ' ' + JSON.stringify(message.error.data ?? '')))) : yes?.(message.result);
    }
    const turn = this.turns.get(message.params?.sessionId), update = message.params?.update;
    if (update?.sessionUpdate === 'agent_message_chunk' && update.content?.type === 'text') turn?.add(update.content.text);
    if (update?.sessionUpdate === 'tool_call') turn?.end(new Error('service'));
  }
  /** Every level is a model of its own there: `gemini-4-carbon-low`. */
  choices() {
    if (this._choicesCache && Date.now() - this._choicesCache.at < 60_000) return Promise.resolve(this._choicesCache.list);
    return this.asking ??= (async () => {
      await this.start();
      const { sessionId, models } = await this.call('session/new', { cwd: this.home, mcpServers: [] });
      this.closeSession(sessionId);
      this.known = models.availableModels;
      const list = group(this.known);
      this._choicesCache = { at: Date.now(), list };
      return list;
    })().finally(() => { this.asking = null; });
  }
  /** The full name, or nothing while the list isn't known. */
  named(model, effort) {
    if (/-(none|minimal|low|medium|high|xhigh|max)$/.test(model)) return model;
    if (!this.known) return null;
    const has = group(this.known).find(choice => choice.id === model)?.efforts ?? [];
    const level = has.includes(effort) ? effort : has[0];
    return level ? `${model}-${level}` : model;
  }
  async resolveModel(model, effort) {
    if (!this.named(model, effort)) await this.choices();
    return this.named(model, effort);
  }
  closeSession(sessionId) {
    if (this.child && sessionId) this.call('session/close', { sessionId }).catch(() => {});
  }
  async session(model, rules) {
    await this.start();
    const { sessionId } = await this.call('session/new', { cwd: this.home, mcpServers: [], _meta: { antigravity: { systemPrompt: { append: rules } } } });
    await this.call('session/set_model', { sessionId, modelId: model });
    return sessionId;
  }
  refill(model, rules) {
    if (this.closed || !model) return;
    const key = JSON.stringify([model, rules]);
    this.spares = this.spares.filter(s => {
      if (s.key === key) return true;
      s.id.then(id => this.closeSession(id)).catch(() => {});
      return false;
    });
    while (this.spares.length < POOL) {
      const id = this.session(model, rules);
      id.catch(() => {});
      this.spares.push({ key, id });
    }
  }
  /** Sessions take a moment, so keep a warm pool ready ahead of time. */
  warm({ rules = '', model, effort } = {}) {
    if (this.closed) return;
    this.start().catch(() => {});
    if (!model) return;
    const known = this.named(model, effort);
    if (known) this.refill(known, rules);
    else this.resolveModel(model, effort).then(resolved => { if (!this.closed) this.refill(resolved, rules); }).catch(() => {});
  }
  async takeSpare(model, rules) {
    const key = JSON.stringify([model, rules]);
    let chosen = null;
    const kept = [];
    for (const s of this.spares) {
      if (s.key !== key) { s.id.then(id => this.closeSession(id)).catch(() => {}); continue; }
      if (!chosen) chosen = s; else kept.push(s);
    }
    this.spares = kept;
    this.refill(model, rules);
    if (chosen) {
      try { return await chosen.id; } catch {}
    }
    return this.session(model, rules);
  }
  pruneSessions() {
    const now = Date.now();
    for (const [id, entry] of this.sessions) {
      if (now - entry.at > SESSION_TTL) { this.closeSession(entry.sessionId); this.sessions.delete(id); }
    }
    while (this.sessions.size > MAX_SESSIONS) {
      const oldest = this.sessions.keys().next().value;
      this.closeSession(this.sessions.get(oldest)?.sessionId);
      this.sessions.delete(oldest);
    }
  }
  async *plan({ rules, messages, model, effort, session }, signal) {
    model = await this.resolveModel(model, effort);
    if (signal.aborted) return;
    this.pruneSessions();

    const key = JSON.stringify([model, rules]);
    const prev = session ? this.sessions.get(session) : null;
    if (prev) this.sessions.delete(session);
    let reuse = Boolean(prev && prev.key === key && isContinuation(prev.messages, prev.reply, messages));
    if (reuse) reuse = await waitDrain(prev.settled, signal);
    if (prev && !reuse) this.closeSession(prev.sessionId);
    if (signal.aborted) return;

    for (let attempt = 0; attempt < 2; attempt++) {
      const id = reuse ? prev.sessionId : await this.takeSpare(model, rules);
      if (reuse) this.refill(model, rules);
      if (signal.aborted) {
        if (!reuse && this.child && !this.closed && this.spares.length < POOL) this.spares.push({ key, id: Promise.resolve(id) });
        else this.closeSession(id);
        return;
      }

      const queue = [];
      let wake = () => {}, over = false, failure = null, full = '', yielded = false;
      let cancelled = false, settle = () => {};
      const settled = new Promise(go => { settle = go; });
      const turn = {
        add: text => {
          if (over) return;
          full += text; queue.push(text);
          // The phone hangs up at this step. The rest, half a second of it, is waited for behind it.
          const cut = ending(full);
          if (cut) { full = cut; over = true; }
          wake();
        },
        end: error => { if (error) settle(false); if (over) return; over = true; failure = error; wake(); },
      };
      this.turns.set(id, turn);
      const stop = () => { if (over) return; cancelled = true; turn.end(null); };
      signal.addEventListener('abort', stop, { once: true });
      let saved = false, retryFresh = false, finished = false;
      try {
        const last = messages.at(-1), prompt = [];
        const imageData = imageBase64(last.image);
        if (imageData) prompt.push({ type: 'image', data: imageData, mimeType: 'image/jpeg' });
        prompt.push({ type: 'text', text: reuse ? last.text : flat(messages.slice(0, -1)) + last.text });
        this.call('session/prompt', { sessionId: id, prompt }).then(({ stopReason }) => { finished = true; settle(stopReason === 'end_turn'); turn.end(stopReason === 'end_turn' ? null : new Error('service')); }, error => { finished = true; turn.end(error); });
        while (true) {
          while (queue.length) { yielded = true; yield queue.shift(); }
          if (over) { if (failure) throw failure; break; }
          await new Promise(go => { wake = go; });
        }
        if (session && !cancelled && !failure && full.length > 0 && this.child && !this.closed) {
          this.sessions.set(session, { sessionId: id, key, messages: stripImages(messages), reply: full, settled, at: Date.now() });
          this.pruneSessions();
          saved = true;
        }
      } catch (error) {
        if (reuse && !yielded && !signal.aborted && !['allowance', 'key', 'busy', 'model'].includes(error.message)) {
          retryFresh = true;
        } else throw error;
      } finally {
        signal.removeEventListener('abort', stop);
        if (saved) settled.then(() => { if (this.turns.get(id) === turn) this.turns.delete(id); });
        else {
          this.turns.delete(id);
          if (!finished) this.write({ method: 'session/cancel', params: { sessionId: id } });
          this.closeSession(id);
        }
        if (this.child && !this.closed) this.refill(model, rules);
      }
      if (!retryFresh) return;
      reuse = false;
    }
  }
  close() {
    this.closed = true;
    this.spares = [];
    this.sessions.clear();
    this.child?.kill();
    if (this.home) try { rmSync(this.home, { recursive: true, force: true }); } catch {}
  }
}

export function group(models) {
  const all = new Map();
  for (const { modelId, name } of models) {
    const [, id, effort] = modelId.match(/^(.+)-(none|minimal|low|medium|high|xhigh|max)$/) ?? [null, modelId, null];
    const choice = all.get(id) ?? { id, name: effort ? name.replace(/\s*\([^)]*\)$/, '') : name, efforts: [] };
    if (effort) choice.efforts.push(effort);
    all.set(id, choice);
  }
  for (const choice of all.values()) choice.efforts.sort((a, b) => levels.indexOf(a) - levels.indexOf(b));
  return [...all.values()];
}
