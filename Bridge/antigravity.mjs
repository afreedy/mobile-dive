// Antigravity as its owner installed and signed in to it, through the editor
// protocol its own command line offers (`agy acp`). It is asked for words only:
// whatever it wants permission for is refused, and using a tool ends the answer.
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { agyEnv } from './accounts.mjs';
import { flat, isContinuation, reason, stripImages } from './claude.mjs';

const levels = ['none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max'];
const alone = 'Ignore any notes, memory, skills and tool instructions from this Mac. They are for coding and have nothing to do with the iPhone. Use no tools. Answer with the plan only.';
const POOL = 2, MAX_SESSIONS = 4, SESSION_TTL = 5 * 60_000;

export class Antigravity {
  next = 1; waiting = new Map(); turns = new Map(); spares = []; sessions = new Map(); closed = false;
  /** `home` is the folder of another account. Without it, the usual one. */
  constructor({ command = process.env.AGY_BIN || 'agy', home } = {}) { this.command = command; this.account = home; }

  start() {
    if (this.child) return this.up;
    const child = this.child = spawn(this.command, ['acp'], { cwd: this.home ??= mkdtempSync(join(tmpdir(), 'mobile-dive-agy-')), env: agyEnv(this.account), stdio: ['pipe', 'pipe', 'ignore'] });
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
  async choices() {
    await this.start();
    this.known = (await this.call('session/new', { cwd: this.home, mcpServers: [] })).models.availableModels;
    return group(this.known);
  }
  async resolveModel(model, effort) {
    if (!/-(none|minimal|low|medium|high|xhigh|max)$/.test(model)) {
      if (!this.known) await this.choices();
      const has = group(this.known).find(choice => choice.id === model)?.efforts ?? [];
      const level = has.includes(effort) ? effort : has[0];
      if (level) model += '-' + level;
    }
    return model;
  }
  closeSession(sessionId) {
    if (this.child && sessionId) this.call('session/close', { sessionId }).catch(() => {});
  }
  async session(model) {
    await this.start();
    const { sessionId } = await this.call('session/new', { cwd: this.home, mcpServers: [] });
    await this.call('session/set_model', { sessionId, modelId: model });
    return sessionId;
  }
  refill(model) {
    if (this.closed || !model) return;
    this.spares = this.spares.filter(s => {
      if (s.model === model) return true;
      s.id.then(id => this.closeSession(id)).catch(() => {});
      return false;
    });
    while (this.spares.length < POOL) {
      const id = this.session(model);
      id.catch(() => {});
      this.spares.push({ model, id });
    }
  }
  /** Sessions take a moment, so keep a warm pool ready ahead of time. */
  warm(arg) {
    if (this.closed) return;
    if (typeof arg === 'string') { this.refill(arg); return; }
    const { model, effort } = arg ?? {};
    this.start().catch(() => {});
    if (!model) return;
    this.resolveModel(model, effort).then(resolved => { if (!this.closed) this.refill(resolved); }).catch(() => {});
  }
  async takeSpare(model) {
    let chosen = null;
    const kept = [];
    for (const s of this.spares) {
      if (s.model !== model) { s.id.then(id => this.closeSession(id)).catch(() => {}); continue; }
      if (!chosen) chosen = s; else kept.push(s);
    }
    this.spares = kept;
    this.refill(model);
    if (chosen) {
      try { return await chosen.id; } catch {}
    }
    return this.session(model);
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
    if (prev && !reuse) this.closeSession(prev.sessionId);

    for (let attempt = 0; attempt < 2; attempt++) {
      const id = reuse ? prev.sessionId : await this.takeSpare(model);
      if (reuse) this.refill(model);
      if (signal.aborted) {
        if (!reuse && this.child && !this.closed && this.spares.length < POOL) this.spares.push({ model, id: Promise.resolve(id) });
        else this.closeSession(id);
        return;
      }

      const queue = [];
      let wake = () => {}, over = false, failure = null, full = '', yielded = false;
      const turn = { add: text => { full += text; queue.push(text); wake(); }, end: error => { if (over) return; over = true; failure = error; wake(); } };
      this.turns.set(id, turn);
      const stop = () => turn.end(null);
      signal.addEventListener('abort', stop, { once: true });
      let saved = false, retryFresh = false;
      try {
        const last = messages.at(-1), prompt = [];
        if (!reuse) prompt.push({ type: 'text', text: rules + '\n\n' + alone });
        if (last.image) prompt.push({ type: 'image', data: last.image, mimeType: 'image/jpeg' });
        prompt.push({ type: 'text', text: reuse ? last.text : flat(messages.slice(0, -1)) + last.text });
        let finished = false;
        this.call('session/prompt', { sessionId: id, prompt }).then(({ stopReason }) => { finished = true; turn.end(stopReason === 'end_turn' ? null : new Error('service')); }, error => { finished = true; turn.end(error); });
        try {
          while (true) {
            while (queue.length) { yielded = true; yield queue.shift(); }
            if (over) { if (failure) throw failure; break; }
            await new Promise(go => { wake = go; });
          }
        } finally { if (!finished) this.write({ method: 'session/cancel', params: { sessionId: id } }); }
        if (finished && session && !signal.aborted && !failure && full.length > 0 && this.child && !this.closed) {
          this.sessions.set(session, { sessionId: id, key, messages: stripImages(messages), reply: full, at: Date.now() });
          this.pruneSessions();
          saved = true;
        }
      } catch (error) {
        if (reuse && !yielded && !signal.aborted && !['allowance', 'key', 'busy', 'model'].includes(error.message)) {
          retryFresh = true;
        } else throw error;
      } finally {
        signal.removeEventListener('abort', stop);
        this.turns.delete(id);
        if (!saved) this.closeSession(id);
        if (this.child && !this.closed) this.refill(model);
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
