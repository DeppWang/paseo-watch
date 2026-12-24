import { createHash, randomBytes } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { request as httpRequest } from 'node:http';
import { homedir } from 'node:os';
import { join } from 'node:path';

const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const MAX_FRAME_BYTES = 100 * 1024 * 1024;

export function readOwnerEndpoint(paseoHome = process.env.PASEO_HOME || join(homedir(), '.paseo')) {
  try {
    const raw = readFileSync(join(paseoHome, 'paseo.pid'), 'utf8');
    const parsed = JSON.parse(raw);
    return typeof parsed?.ownerEndpoint === 'string' && parsed.ownerEndpoint.trim()
      ? parsed.ownerEndpoint.trim()
      : null;
  } catch {
    return null;
  }
}

function encodeClientFrame(opcode, payload) {
  const data = Buffer.isBuffer(payload) ? payload : Buffer.from(payload, 'utf8');
  const len = data.length;
  let headerLen = 2;
  if (len >= 126 && len <= 0xffff) headerLen = 4;
  else if (len > 0xffff) headerLen = 10;

  const mask = randomBytes(4);
  const frame = Buffer.allocUnsafe(headerLen + 4 + len);
  frame[0] = 0x80 | (opcode & 0x0f);
  if (len < 126) {
    frame[1] = 0x80 | len;
  } else if (len <= 0xffff) {
    frame[1] = 0x80 | 126;
    frame.writeUInt16BE(len, 2);
  } else {
    frame[1] = 0x80 | 127;
    frame.writeBigUInt64BE(BigInt(len), 2);
  }
  mask.copy(frame, headerLen);
  const outOffset = headerLen + 4;
  for (let i = 0; i < len; i += 1) {
    frame[outOffset + i] = data[i] ^ mask[i & 3];
  }
  return frame;
}

export class UnixWebSocket {
  static CONNECTING = 0;
  static OPEN = 1;
  static CLOSING = 2;
  static CLOSED = 3;

  constructor(resolveSocketPath, path = '/ws') {
    this.readyState = UnixWebSocket.CONNECTING;
    this._listeners = { open: new Set(), message: new Set(), error: new Set(), close: new Set() };
    this._socket = null;
    this._req = null;
    this._buffer = Buffer.alloc(0);
    this._fragments = [];
    this._fragmentOpcode = 0;
    this._closed = false;

    const socketPath = typeof resolveSocketPath === 'function' ? resolveSocketPath() : resolveSocketPath;
    if (!socketPath) {
      queueMicrotask(() => this._fail(new Error('Owner Unix socket path unavailable.')));
      return;
    }

    const key = randomBytes(16).toString('base64');
    const expectedAccept = createHash('sha1').update(key + WS_GUID).digest('base64');
    const req = httpRequest({
      socketPath,
      path,
      headers: {
        Host: 'localhost',
        Upgrade: 'websocket',
        Connection: 'Upgrade',
        'Sec-WebSocket-Key': key,
        'Sec-WebSocket-Version': '13',
      },
    });
    this._req = req;

    req.on('upgrade', (res, socket, head) => {
      if (this._closed) {
        socket.destroy();
        return;
      }
      if (res.statusCode !== 101 || res.headers['sec-websocket-accept'] !== expectedAccept) {
        socket.destroy();
        this._fail(new Error('Invalid WebSocket upgrade response.'));
        return;
      }
      this._socket = socket;
      this.readyState = UnixWebSocket.OPEN;
      socket.on('data', chunk => this._onData(chunk));
      socket.on('error', err => this._fail(err));
      socket.on('close', () => this._finishClose());
      this._emit('open', {});
      if (head?.length) this._onData(head);
    });
    req.on('response', res => {
      res.resume();
      this._fail(new Error(`Unexpected HTTP status ${res.statusCode}`));
    });
    req.on('error', err => this._fail(err));
    req.end();
  }

  addEventListener(type, fn) {
    this._listeners[type]?.add(fn);
  }

  removeEventListener(type, fn) {
    this._listeners[type]?.delete(fn);
  }

  send(data) {
    if (this.readyState !== UnixWebSocket.OPEN || !this._socket) {
      throw new Error('WebSocket is not open.');
    }
    const payload = typeof data === 'string' ? Buffer.from(data, 'utf8') : Buffer.from(data);
    const opcode = typeof data === 'string' ? 0x01 : 0x02;
    this._socket.write(encodeClientFrame(opcode, payload));
  }

  close() {
    if (this._closed) return;
    this._closed = true;
    const wasOpen = this.readyState === UnixWebSocket.OPEN;
    this.readyState = UnixWebSocket.CLOSING;
    if (wasOpen && this._socket && !this._socket.destroyed) {
      try { this._socket.write(encodeClientFrame(0x08, Buffer.alloc(0))); } catch { /* ignore */ }
    }
    this._req?.destroy();
    this._socket?.destroy();
    this._finishClose();
  }

  _emit(type, event) {
    for (const fn of this._listeners[type] ?? []) {
      try { fn(event); } catch { /* ignore listener errors */ }
    }
  }

  _fail(error) {
    if (this._closed) return;
    this._emit('error', { error });
    this.close();
  }

  _finishClose() {
    if (this.readyState === UnixWebSocket.CLOSED) return;
    this._closed = true;
    this.readyState = UnixWebSocket.CLOSED;
    this._buffer = Buffer.alloc(0);
    this._fragments = [];
    this._emit('close', {});
  }

  _onData(chunk) {
    if (this._closed) return;
    this._buffer = this._buffer.length ? Buffer.concat([this._buffer, chunk]) : chunk;
    while (this._buffer.length >= 2 && !this._closed) {
      const b0 = this._buffer[0];
      const b1 = this._buffer[1];
      const fin = (b0 & 0x80) !== 0;
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let length = b1 & 0x7f;
      let offset = 2;

      if (length === 126) {
        if (this._buffer.length < 4) return;
        length = this._buffer.readUInt16BE(2);
        offset = 4;
      } else if (length === 127) {
        if (this._buffer.length < 10) return;
        const big = this._buffer.readBigUInt64BE(2);
        if (big > BigInt(MAX_FRAME_BYTES)) {
          this._fail(new Error('WebSocket frame too large.'));
          return;
        }
        length = Number(big);
        offset = 10;
      }
      if (length > MAX_FRAME_BYTES) {
        this._fail(new Error('WebSocket frame too large.'));
        return;
      }

      const maskLen = masked ? 4 : 0;
      if (this._buffer.length < offset + maskLen + length) return;

      let payload = this._buffer.subarray(offset + maskLen, offset + maskLen + length);
      if (masked) {
        const mask = this._buffer.subarray(offset, offset + 4);
        const unmasked = Buffer.allocUnsafe(length);
        for (let i = 0; i < length; i += 1) unmasked[i] = payload[i] ^ mask[i & 3];
        payload = unmasked;
      } else {
        payload = Buffer.from(payload);
      }
      this._buffer = this._buffer.subarray(offset + maskLen + length);

      if (opcode === 0x08) {
        this.close();
        return;
      }
      if (opcode === 0x09) {
        if (this.readyState === UnixWebSocket.OPEN && this._socket && !this._socket.destroyed) {
          this._socket.write(encodeClientFrame(0x0a, payload));
        }
        continue;
      }
      if (opcode === 0x0a) continue;

      if (opcode !== 0x00) {
        this._fragmentOpcode = opcode;
        this._fragments = [payload];
      } else {
        this._fragments.push(payload);
      }

      if (fin) {
        const full = this._fragments.length === 1 ? this._fragments[0] : Buffer.concat(this._fragments);
        const msgOpcode = this._fragmentOpcode;
        this._fragments = [];
        this._fragmentOpcode = 0;
        if (msgOpcode === 0x01) {
          this._emit('message', { data: full.toString('utf8') });
        } else if (msgOpcode === 0x02) {
          this._emit('message', { data: full });
        }
      }
    }
  }
}
