// The same seal as iOS/App/Planner/MacLink.swift: ChaCha20-Poly1305, with what a
// line or binary frame belongs to as part of the AAD.
import { createCipheriv, createDecipheriv, randomBytes } from 'node:crypto';

const method = 'chacha20-poly1305', options = { authTagLength: 16 };

/** Raw binary ChaCha20-Poly1305 seal: [12B nonce][ciphertext][16B tag], zero Base64. */
export function closeRaw(data, key, about) {
  const nonce = randomBytes(12), box = createCipheriv(method, key, nonce, options);
  box.setAAD(Buffer.from(about));
  return Buffer.concat([nonce, box.update(data), box.final(), box.getAuthTag()]);
}
/** Raw binary ChaCha20-Poly1305 open from a Buffer, zero Base64. */
export function openRaw(raw, key, about) {
  if (!Buffer.isBuffer(raw) || raw.length < 28) throw new Error('short');
  const box = createDecipheriv(method, key, raw.subarray(0, 12), options);
  box.setAAD(Buffer.from(about));
  box.setAuthTag(raw.subarray(-16));
  return Buffer.concat([box.update(raw.subarray(12, -16)), box.final()]);
}

export function close(data, key, about) {
  return closeRaw(data, key, about).toString('base64');
}
export function open(line, key, about) {
  return openRaw(Buffer.from(line, 'base64'), key, about);
}

// Binary Multiplexed Frame v2 constants (shared with MacLink.swift).
export const FRAME_MAGIC = 0x02;
export const FRAME_HEADER_LEN = 10;
export const FRAME_REQUEST = 0x01;
export const FRAME_DATA = 0x02;
export const FRAME_CANCEL = 0x03;

/** Encode a v2 binary frame: [magic:1][type:1][streamId:4 BE][payloadLen:4 BE][sealed payload]. */
export function encodeFrame(type, streamId, payload) {
  const header = Buffer.allocUnsafe(FRAME_HEADER_LEN);
  header[0] = FRAME_MAGIC;
  header[1] = type;
  header.writeUInt32BE(streamId >>> 0, 2);
  header.writeUInt32BE(payload.length >>> 0, 6);
  return Buffer.concat([header, payload]);
}

/**
 * Unpack a zero-copy v2 REQUEST plaintext:
 *   [jsonLen:4 BE][UTF-8 JSON metadata][raw binary image bytes...]
 * Re-attaches raw binary Buffer slices to messages with `imageBytes > 0`.
 */
export function unpackRequestPayload(plain) {
  if (plain.length < 4) throw new Error('short');
  const jsonLen = plain.readUInt32BE(0);
  if (4 + jsonLen > plain.length) throw new Error('bounds');
  const ask = JSON.parse(plain.subarray(4, 4 + jsonLen).toString('utf8'));
  let offset = 4 + jsonLen;
  if (Array.isArray(ask.messages)) {
    for (const msg of ask.messages) {
      if (typeof msg.imageBytes === 'number' && msg.imageBytes > 0) {
        if (offset + msg.imageBytes > plain.length) throw new Error('bounds');
        msg.image = plain.subarray(offset, offset + msg.imageBytes);
        offset += msg.imageBytes;
        delete msg.imageBytes;
      }
    }
  }
  return ask;
}

/**
 * Pack a zero-copy v2 REQUEST plaintext (used in tests and binary clients).
 * Messages with `image` (Buffer or base64 string) are emitted as raw trailing bytes.
 */
export function packRequestPayload(body) {
  const attachments = [];
  const meta = { ...body };
  if (Array.isArray(body.messages)) {
    meta.messages = body.messages.map(m => {
      if (!m.image) return { owner: !!m.owner, text: m.text };
      const raw = Buffer.isBuffer(m.image) ? m.image : Buffer.from(m.image, 'base64');
      attachments.push(raw);
      return { owner: !!m.owner, text: m.text, imageBytes: raw.length };
    });
  }
  const jsonBuf = Buffer.from(JSON.stringify(meta), 'utf8');
  const lenBuf = Buffer.allocUnsafe(4);
  lenBuf.writeUInt32BE(jsonBuf.length, 0);
  return Buffer.concat([lenBuf, jsonBuf, ...attachments]);
}

/** Questions are good once, and only for two minutes. */
export class Door {
  seen = new Map();
  constructor(key, now = () => Date.now() / 1000) { this.key = key; this.now = now; }
  check(ask) {
    const now = this.now();
    for (const [id, at] of this.seen) if (now - at > 300) this.seen.delete(id);
    if (typeof ask?.id !== 'string' || ask.id.length > 64 || !(Math.abs(now - ask.at) < 120) || this.seen.has(ask.id)) throw new Error('stale');
    this.seen.set(ask.id, now);
    return ask;
  }
  read(line) {
    return this.check(JSON.parse(open(line, this.key, 'ask')));
  }
  readBinary(payload, streamId) {
    const plain = openRaw(payload, this.key, `v2:ask:${streamId}`);
    return this.check(unpackRequestPayload(plain));
  }
}
