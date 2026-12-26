// Codex as its owner installed and signed in to it, through its own app-server.
// Its tools are off, and anything it still asks permission for is refused.
import { execFileSync, spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { delimiter, join } from 'node:path';
import { ending, flat, imageBase64, isContinuation, stripImages, waitDrain } from './claude.mjs';

const off = ['shell_tool', 'unified_exec', 'apps', 'plugins', 'hooks', 'multi_agent', 'browser_use', 'browser_use_external', 'computer_use', 'in_app_browser',
  'image_generation', 'memories', 'goals', 'tool_suggest', 'workspace_dependencies', 'skill_mcp_dependency_install', 'code_mode_host', 'shell_snapshot', 'view_image', 'sleep_tool', 'model_catalog_in_context'];

// What it would tell the model about this Mac.
const quiet = ['skills.include_instructions', 'include_permissions_instructions', 'include_environment_context', 'include_apps_instructions', 'include_collaboration_mode_instructions'];

/** The owner's tool servers, each switched off by name: an empty list is merged with theirs, not put in its place. */
export function servers(home) {
  let text = '';
  try { text = readFileSync(join(home, 'config.toml'), 'utf8'); } catch {}
  return [...new Set([...text.matchAll(/^\s*\[mcp_servers\.("[^"\n]+"|[\w-]+)/gm)].map(m => m[1]))];
}

/** Codex's own list of models, without the tools it hands each of them: running code, other agents, messages to its owner. */
export function lean(home) {
  try {
    const { models } = JSON.parse(readFileSync(join(home, 'models_cache.json'), 'utf8'));
    if (!Array.isArray(models) || !models.length) return null;
    return JSON.stringify({ models: models.map(m => ({ ...m, tool_mode: null, multi_agent_version: null, experimental_supported_tools: [], apply_patch_tool_type: null, supports_search_tool: false })) });
  } catch { return null; }
}

const inApp = 'Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex';
const versions = new Map(), refused = new Set();
/** Every Codex on this Mac: on the path, and the one inside the ChatGPT app, which updates by itself. */
const places = () => [...(process.env.PATH ?? '').split(delimiter).filter(Boolean).map(folder => join(folder, 'codex')),
  join('/Applications/ChatGPT.app', inApp), join(homedir(), 'Applications/ChatGPT.app', inApp)];
/** The newest of them. OpenAI doesn't tell an old one about new models. `stamp` changes when it is updated. */
export function newest(files = places()) {
  let best = { command: 'codex', stamp: '', version: [-1] };
  for (const command of new Set(files)) {
    let stamp;
    try { stamp = `${command} ${statSync(command).ctimeMs}`; } catch { continue; }
    if (refused.has(stamp)) continue;
    if (!versions.has(stamp)) {
      let version = null;
      try { version = execFileSync(command, ['--version'], { encoding: 'utf8', timeout: 5_000, stdio: ['ignore', 'pipe', 'ignore'] }).match(/(\d+)\.(\d+)\.(\d+)/)?.slice(1).map(Number) ?? null; } catch {}
      versions.set(stamp, version);
    }
    const version = versions.get(stamp);
    const step = version?.map((n, i) => n - (best.version[i] ?? 0)).find(n => n);
    if (version && (best.version[0] < 0 || step > 0)) best = { command, stamp, version };
  }
  return best;
}

// Codex adds its owner's own AGENTS.md and has no switch for that.
const alone = 'Ignore any AGENTS.md, notes, memory and tool instructions that follow. They are for coding on this Mac and have nothing to do with the iPhone.';
const POOL = 2, MAX_SESSIONS = 4, SESSION_TTL = 5 * 60_000;

/** Models worth Codex's Fast tier: first step about a third sooner, for more of the allowance. Luna gained nothing. */
const quick = /-(sol|astra)$/;

export class Codex {
  next = 1; waiting = new Map(); turns = new Map(); spares = []; sessions = new Map(); closed = false;
  /** `home` is the folder of another account. Without it, the usual one. */
  constructor({ command = process.env.CODEX_BIN, home, find = newest } = {}) { this.command = command; this.account = home; this.find = find; }
  get folder() { return this.account ?? process.env.CODEX_HOME ?? join(homedir(), '.codex'); }

  start() {
    if (this.child) return this.up;
    const using = this.using = this.command ? { command: this.command } : this.find();
    const args = ['app-server', ...off.flatMap(name => ['-c', `features.${name}=false`]), ...quiet.flatMap(name => ['-c', `${name}=false`]), '-c', 'web_search="disabled"',
      ...servers(this.folder).flatMap(name => ['-c', `mcp_servers.${name}.enabled=false`]), '-c', 'project_doc_max_bytes=0'];
    this.home ??= mkdtempSync(join(tmpdir(), 'mobile-dive-codex-'));
    const models = this.models = this.full ? null : lean(this.folder);
    if (models) {
      const file = join(this.home, 'models.json');
      writeFileSync(file, models);
      args.push('-c', `model_catalog_json=${JSON.stringify(file)}`);
    }
    const child = this.child = spawn(using.command, args, { cwd: this.home, env: this.account ? { ...process.env, CODEX_HOME: this.account } : process.env, stdio: ['pipe', 'pipe', 'ignore'] });
    const gone = () => { if (this.child === child) this.forget(); };
    child.on('error', gone); child.on('exit', gone); child.stdin.on('error', () => {});
    createInterface({ input: child.stdout }).on('line', line => { try { this.hear(JSON.parse(line)); } catch {} });
    this.up = this.call('initialize', { clientInfo: { name: 'mobile_dive', title: 'Kestrel', version: '1' }, capabilities: null }).then(() => this.write({ method: 'initialized' }), error => {
      // An update may turn down a setting above. The next newest takes its place until there is another update.
      if (this.closed) throw error;
      if (models) { this.full = true; return this.start(); }
      if (!using.stamp) throw error;
      refused.add(using.stamp);
      return this.start();
    });
    return this.up;
  }
  forget() {
    this.child = null;
    this.spares = [];
    this.sessions.clear();
    for (const { no } of this.waiting.values()) no(new Error('service'));
    for (const turn of this.turns.values()) turn.end(new Error('service'));
    this.waiting.clear(); this.turns.clear();
  }
  /** Moves on to an updated Codex or list of models, unless this one is in the middle of something. */
  renew() {
    if (!this.child || this.turns.size || this.waiting.size) return;
    const updated = !this.command && this.find().stamp !== this.using.stamp;
    if (!updated && (this.full || lean(this.folder) === this.models)) return;
    if (updated) this.full = false;
    const old = this.child;
    this.forget();
    old.kill();
  }
  write(message) { this.child?.stdin.write(JSON.stringify(message) + '\n'); }
  call(method, params) {
    const id = this.next++;
    return new Promise((yes, no) => {
      if (!this.child) return no(new Error('service'));
      this.waiting.set(id, { yes, no });
      this.write({ id, method, params });
    });
  }
  hear(message) {
    if (message.method && message.id !== undefined) return this.write({ id: message.id, error: { code: -32000, message: 'Not allowed here.' } });
    if (message.id !== undefined) {
      const { yes, no } = this.waiting.get(message.id) ?? {};
      this.waiting.delete(message.id);
      return message.error ? no?.(new Error(why(message.error.message))) : yes?.(message.result);
    }
    const turn = this.turns.get(message.params?.threadId);
    if (!turn) return;
    if (message.method === 'item/agentMessage/delta') turn.add(message.params.delta);
    if (message.method === 'turn/started') {
      turn.id = message.params.turn.id;
      if (turn.aborted) this.call('turn/interrupt', { threadId: message.params.threadId, turnId: turn.id }).catch(() => {});
    }
    if (message.method === 'turn/completed') {
      const { status, error } = message.params.turn;
      turn.end(status === 'completed' ? null : new Error(why(error?.codexErrorInfo ?? error?.message)));
    }
  }
  unsubscribe(threadId) {
    if (this.child && threadId) this.call('thread/unsubscribe', { threadId }).catch(() => {});
  }
  async newThread(model, rules) {
    await this.start();
    const start = tier => this.call('thread/start', {
      ...tier,
      model: model === 'default' ? null : model,
      cwd: this.home,
      approvalPolicy: 'never',
      sandbox: 'read-only',
      ephemeral: true,
      baseInstructions: rules + '\n\n' + alone,
    });
    // An account or an older Codex may turn Fast down. The usual speed is still an answer.
    const { thread } = quick.test(model) ? await start({ serviceTier: 'priority' }).catch(() => start()) : await start();
    return thread.id;
  }
  refill(model, rules) {
    if (this.closed || !model) return;
    const key = JSON.stringify([model, rules]);
    this.spares = this.spares.filter(s => {
      if (s.key === key) return true;
      s.promise.then(id => this.unsubscribe(id)).catch(() => {});
      return false;
    });
    while (this.spares.length < POOL) {
      const promise = this.newThread(model, rules);
      promise.catch(() => {});
      this.spares.push({ key, promise });
    }
  }
  /** Pre-boot app-server and keep two spare threads ready for zero-latency turn/start. */
  warm({ rules = '', model } = {}) {
    if (this.closed) return;
    this.start().catch(() => {});
    if (model) this.refill(model, rules);
  }
  async takeSpare(model, rules) {
    const key = JSON.stringify([model, rules]);
    let chosen = null;
    const kept = [];
    for (const s of this.spares) {
      if (s.key !== key) { s.promise.then(id => this.unsubscribe(id)).catch(() => {}); continue; }
      if (!chosen) chosen = s; else kept.push(s);
    }
    this.spares = kept;
    this.refill(model, rules);
    if (chosen) {
      try { return await chosen.promise; } catch {}
    }
    return this.newThread(model, rules);
  }
  pruneSessions() {
    const now = Date.now();
    for (const [id, entry] of this.sessions) {
      if (now - entry.at > SESSION_TTL) { this.unsubscribe(entry.threadId); this.sessions.delete(id); }
    }
    while (this.sessions.size > MAX_SESSIONS) {
      const oldest = this.sessions.keys().next().value;
      this.unsubscribe(this.sessions.get(oldest)?.threadId);
      this.sessions.delete(oldest);
    }
  }
  async choices() {
    const stamp = this.command ?? this.find().stamp;
    const catalog = lean(this.folder);
    const cacheKey = `${stamp}\0${catalog ?? ''}`;
    if (this._choicesCache && this._choicesCache.key === cacheKey && Date.now() - this._choicesCache.at < 60_000) {
      this.renew();
      return this._choicesCache.list;
    }
    // Asked of one with nothing changed: the list above is a copy, and only this brings it up to date.
    const plain = new Codex({ command: this.command, home: this.account, find: this.find });
    plain.full = true;
    let data;
    try { await plain.start(); ({ data } = await plain.call('model/list', {})); } finally { plain.close(); }
    this.renew();
    const list = data.filter(m => m.inputModalities.includes('image'))
      .map(m => ({ id: m.model, name: m.displayName ?? m.model, efforts: (m.supportedReasoningEfforts ?? []).map(e => e.reasoningEffort) }));
    this._choicesCache = { key: cacheKey, at: Date.now(), list };
    return list;
  }
  async *plan({ rules, messages, model, effort, session }, signal) {
    await this.start();
    if (signal.aborted) return;
    this.pruneSessions();

    const key = JSON.stringify([model, rules]), eff = effort ?? null;
    const prev = session ? this.sessions.get(session) : null;
    if (prev) this.sessions.delete(session);
    let reuse = Boolean(prev && prev.key === key && prev.effort === eff && isContinuation(prev.messages, prev.reply, messages));
    if (reuse) reuse = await waitDrain(prev.settled, signal);
    if (prev && !reuse) this.unsubscribe(prev.threadId);
    if (signal.aborted) return;

    for (let attempt = 0; attempt < 2; attempt++) {
      const threadId = reuse ? prev.threadId : await this.takeSpare(model, rules);
      if (reuse) this.refill(model, rules);
      if (signal.aborted) {
        if (!reuse && this.child && !this.closed && this.spares.length < POOL) this.spares.push({ key, promise: Promise.resolve(threadId) });
        else this.unsubscribe(threadId);
        return;
      }

      const queue = [];
      let wake = () => {}, over = false, failure = null, full = '', yielded = false;
      let settle = () => {};
      const settled = new Promise(go => { settle = go; });
      const turn = {
        aborted: false,
        add: text => {
          if (over) return;
          full += text; queue.push(text);
          // The phone hangs up at this step. Codex finishes behind it, and the thread stays usable.
          const cut = ending(full);
          if (cut) { full = cut; over = true; }
          wake();
        },
        end: error => { settle(!error); if (over) return; over = true; failure = error; wake(); },
      };
      this.turns.set(threadId, turn);
      const stop = () => {
        if (over) return;
        turn.aborted = true;
        if (turn.id) this.call('turn/interrupt', { threadId, turnId: turn.id }).catch(() => {});
        turn.end(null);
      };
      signal.addEventListener('abort', stop, { once: true });
      let saved = false, retryFresh = false;
      try {
        const last = messages.at(-1);
        const text = reuse ? last.text : flat(messages.slice(0, -1)) + last.text;
        const input = [{ type: 'text', text, text_elements: [] }];
        const imageData = imageBase64(last.image);
        if (imageData) input.push({ type: 'image', url: 'data:image/jpeg;base64,' + imageData });
        await this.call('turn/start', { threadId, input, ...(effort ? { effort } : {}) });
        while (true) {
          while (queue.length) { yielded = true; yield queue.shift(); }
          if (over) { if (failure) throw failure; break; }
          await new Promise(go => { wake = go; });
        }
        if (session && !turn.aborted && !failure && full.length > 0 && this.child && !this.closed) {
          this.sessions.set(session, { threadId, key, effort: eff, messages: stripImages(messages), reply: full, settled, at: Date.now() });
          this.pruneSessions();
          saved = true;
        }
      } catch (error) {
        if (reuse && !yielded && !signal.aborted && !['allowance', 'key', 'busy', 'model'].includes(error.message)) {
          retryFresh = true;
        } else throw error;
      } finally {
        signal.removeEventListener('abort', stop);
        if (!over) stop();
        if (saved) settled.then(() => { if (this.turns.get(threadId) === turn) this.turns.delete(threadId); });
        else this.turns.delete(threadId);
        if (!saved) this.unsubscribe(threadId);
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
function why(info) {
  const text = typeof info === 'string' ? info : JSON.stringify(info ?? '');
  if (/usageLimit|sessionBudget|limit reached/i.test(text)) return 'allowance';
  if (/unauthorized|log ?in|401/i.test(text)) return 'key';
  if (/overloaded|rateLimit/i.test(text)) return 'busy';
  if (/modelNotFound|not supported|model/i.test(text)) return 'model';
  return 'service';
}
