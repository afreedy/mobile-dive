#!/usr/bin/env node
// Every Codex, Claude Code and Antigravity account signed in on this Mac, each in
// a folder of its own. The phone is told names, never where they are or a token.
//   node Bridge/accounts.mjs                       lists them
//   node Bridge/accounts.mjs add codex|claude|antigravity <name>   signs in to another one
import { execFile, spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const read = file => { try { return JSON.parse(readFileSync(file, 'utf8')); } catch { return null; } };
const folders = at => { try { return readdirSync(at, { withFileTypes: true }).filter(d => d.isDirectory()).map(d => d.name); } catch { return []; } };
const safe = name => String(name).toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 40);
const title = word => word ? word[0].toUpperCase() + word.slice(1) : '';
const own = (user, maker) => join(user, 'Library/Application Support/Mobile Dive/accounts', maker);

/** Whose sign-in a Codex folder holds. Only the name and plan are taken out of it. */
function codexOwner(home) {
  const file = join(home, 'auth.json'), auth = read(file);
  if (!auth) return null;
  if (!auth.tokens?.id_token) return auth.OPENAI_API_KEY ? { who: 'key:' + home, email: 'API key', plan: '', at: statSync(file).mtimeMs } : null;
  try {
    const claims = JSON.parse(Buffer.from(auth.tokens.id_token.split('.')[1], 'base64url')), more = claims['https://api.openai.com/auth'] ?? {};
    return { who: `${claims.email}|${more.chatgpt_account_id ?? ''}`, email: claims.email ?? '', plan: title(more.chatgpt_plan_type), at: statSync(file).mtimeMs };
  } catch { return null; }
}
export function codexAccounts(user = homedir()) {
  const browser = join(user, 'Library/Application Support/CodexBrowser');
  const labels = new Map((read(join(browser, 'accounts.json'))?.accounts ?? []).map(a => [a.id, a.label]));
  const places = [{ home: join(user, '.codex'), main: true },
    ...folders(user).filter(n => n.startsWith('.codex-')).map(n => ({ home: join(user, n), name: title(n.slice(7)) })),
    ...folders(own(user, 'codex')).map(n => ({ home: join(own(user, 'codex'), n), name: title(n) })),
    // Codex Browser keeps a folder for each account and history.
    ...folders(join(browser, 'profiles')).map(n => { const id = n.split('-history-')[0]; return { home: join(browser, 'profiles', n), name: title(labels.get(id) ?? id) }; })];
  const found = new Map();
  for (const place of places) {
    const owner = codexOwner(place.home);
    if (!owner) continue;
    const before = found.get(owner.who);
    // Codex swaps its token now and then, and an older copy of the same one stops working. The newest wins.
    const newest = !before || owner.at > before.at ? { home: place.home, at: owner.at } : { home: before.home, at: before.at };
    found.set(owner.who, { ...owner, ...newest, main: !!(before?.main || place.main), name: before?.name || place.name });
  }
  return named([...found.values()].map(({ email, plan, home, main, name }) => ({ email, plan, main, name, options: main && home === join(user, '.codex') ? {} : { home } })));
}
export async function claudeAccounts(user = homedir(), command = process.env.CLAUDE_BIN || 'claude') {
  const places = [{ main: true, options: {} },
    ...folders(user).filter(n => n.startsWith('.claude-')).map(n => ({ name: title(n.slice(8)), options: { config: join(user, n) } })),
    ...folders(own(user, 'claude')).map(n => ({ name: title(n), options: { config: join(own(user, 'claude'), n) } }))];
  const all = await Promise.all(places.map(place => new Promise(go => execFile(command, ['auth', 'status'], { timeout: 8_000, env: claudeEnv(place.options.config) }, (_, out) => {
    let said = null;
    try { said = JSON.parse(out); } catch {}
    go(said?.loggedIn ? { ...place, email: said.email ?? '', plan: title(said.subscriptionType) } : null);
  }))));
  return named(all.filter(Boolean));
}
export async function antigravityAccounts(user = homedir(), command = process.env.AGY_BIN || 'agy') {
  const places = [{ main: true, options: {} }, ...folders(own(user, 'antigravity')).map(n => ({ name: title(n), options: { home: join(own(user, 'antigravity'), n) } }))];
  const all = await Promise.all(places.map(place => new Promise(go => execFile(command, ['login', '--status'], { timeout: 8_000, env: agyEnv(place.options.home) }, error => go(error ? null : { ...place, email: '', plan: '' })))));
  return named(all.filter(Boolean));
}
/** Set when this runs inside another Claude Code session, or for another account. */
export function claudeEnv(config) {
  const env = { ...process.env };
  for (const name of Object.keys(env)) if (name === 'CLAUDECODE' || name.startsWith('CLAUDE_CODE_') || name === 'CLAUDE_CONFIG_DIR') delete env[name];
  return config ? { ...env, CLAUDE_CONFIG_DIR: config } : env;
}
/** With a home of its own, Antigravity keeps the sign-in in a file there. */
export const agyEnv = home => ({ ...process.env, AGY_CLI_DISABLE_AUTO_UPDATE: '1', ...(home ? { HOME: home } : {}) });

function named(list) {
  const used = new Set();
  return list.map(one => {
    const name = one.name || 'Main';
    let id = one.main ? 'main' : safe(name) || 'account';
    for (let n = 2; used.has(id); n++) id = `${safe(name)}-${n}`;
    used.add(id);
    return { id, name, email: one.email, plan: one.plan, main: !!one.main, options: one.options };
  });
}

/** One maker's accounts as one engine. Each account has a process of its own, started when it is first asked. */
export class Accounts {
  running = new Map(); known = null;
  constructor(find, make) { this.find = find; this.make = make; }
  async accounts(fresh = false) {
    if (!fresh && this.known) return this.known;
    return this.known = await this.find();
  }
  /** Never another account than the one that was asked for. */
  async engine(id = 'main') {
    let one = (await this.accounts()).find(a => a.id === id);
    one ??= (await this.accounts(true)).find(a => a.id === id);
    if (!one && id !== 'main') throw new Error('account');
    const options = one?.options ?? {}, at = JSON.stringify(options);
    let run = this.running.get(id);
    if (run?.at !== at) { run?.engine.close(); this.running.set(id, run = { at, engine: this.make(options) }); }
    return run.engine;
  }
  async choices(account) { return (await this.engine(account)).choices(); }
  async *plan({ account, ...ask }, signal) { yield* (await this.engine(account)).plan(ask, signal); }
  close() { for (const { engine } of this.running.values()) engine.close(); }
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  const [, , verb, maker, ...rest] = process.argv, name = safe(rest.join(' '));
  if (verb === 'add') {
    const ways = { codex: home => ['codex', ['login'], { ...process.env, CODEX_HOME: home }], claude: home => ['claude', ['auth', 'login'], claudeEnv(home)], antigravity: home => ['agy', ['login'], agyEnv(home)] };
    if (!Object.hasOwn(ways, maker ?? '') || !name || name === 'main') { console.error('Use: node Bridge/accounts.mjs add codex|claude|antigravity <name>'); process.exit(1); }
    const home = join(own(homedir(), maker), name);
    if (!existsSync(home)) mkdirSync(home, { recursive: true, mode: 0o700 });
    chmodSync(home, 0o700);
    const [command, args, env] = ways[maker](home);
    process.exit(spawnSync(command, args, { env, stdio: 'inherit' }).status ?? 1);
  }
  const all = await Promise.all([codexAccounts(), claudeAccounts(), antigravityAccounts()]);
  for (const [i, maker] of ['Codex', 'Claude Code', 'Antigravity'].entries()) for (const a of all[i]) console.log([maker.padEnd(12), a.id.padEnd(12), a.name.padEnd(10), a.email, a.plan].join('  ').trimEnd());
}
