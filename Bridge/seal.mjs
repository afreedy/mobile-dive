// The same seal as iOS/App/Planner/MacLink.swift: ChaCha20-Poly1305, with what a
// line belongs to as part of it.
import { createCipheriv, createDecipheriv, randomBytes } from 'node:crypto';

const method = 'chacha20-poly1305', options = { authTagLength: 16 };

export function close(data, key, about) {
  const nonce = randomBytes(12), box = createCipheriv(method, key, nonce, options);
  box.setAAD(Buffer.from(about));
  return Buffer.concat([nonce, box.update(data), box.final(), box.getAuthTag()]).toString('base64');
}
export function open(line, key, about) {
  const raw = Buffer.from(line, 'base64');
  if (raw.length < 28) throw new Error('short');
  const box = createDecipheriv(method, key, raw.subarray(0, 12), options);
  box.setAAD(Buffer.from(about));
  box.setAuthTag(raw.subarray(-16));
  return Buffer.concat([box.update(raw.subarray(12, -16)), box.final()]);
}

/** Questions are good once, and only for two minutes. */
export class Door {
  seen = new Map();
  constructor(key, now = () => Date.now() / 1000) { this.key = key; this.now = now; }
  read(line) {
    const ask = JSON.parse(open(line, this.key, 'ask'));
    const now = this.now();
    for (const [id, at] of this.seen) if (now - at > 300) this.seen.delete(id);
    if (typeof ask.id !== 'string' || ask.id.length > 64 || !(Math.abs(now - ask.at) < 120) || this.seen.has(ask.id)) throw new Error('stale');
    this.seen.set(ask.id, now);
    return ask;
  }
}
