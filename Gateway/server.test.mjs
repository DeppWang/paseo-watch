import assert from 'node:assert/strict';
import { once } from 'node:events';
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import test from 'node:test';
import { Readable } from 'node:stream';
import { createGateway } from './server.mjs';

const TOKEN = 'local-test-token-0123456789';
const agent = (id, updatedAt, pendingPermissions = []) => ({
  id, title: id, status: 'running', provider: 'codex', updatedAt, pendingPermissions,
});

async function listen(server) {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return server.address().port;
}

function frame(message) {
  const data = Buffer.from(JSON.stringify(message));
  const length = data.length < 126 ? Buffer.from([0x81, data.length]) : Buffer.from([0x81, 126, data.length >> 8, data.length & 255]);
  return Buffer.concat([length, data]);
}

function respond(packet, requests, send, top) {
  if (packet.type === 'hello') {
    requests.push(packet);
    send('status', { status: 'server_info', serverId: 'mini' });
    return;
  }
  if (packet.type === 'ping') { top({ type: 'pong' }); return; }
  const message = packet.message;
  requests.push(message);
  const { requestId, agentId } = message;
  switch (message.type) {
    case 'fetch_agents_request':
      send('fetch_agents_response', { requestId, entries: [
        { agent: agent('a', '2026-01-01T00:00:00Z', [{ id: 'p1', name: 'Shell' }]) },
        { agent: agent('b', '2026-01-02T00:00:00Z') },
      ] });
      send('agent_update', { kind: 'upsert', agent: agent('c', '2026-01-03T00:00:00Z') });
      break;
    case 'fetch_workspaces_request':
      send('fetch_workspaces_response', { requestId, entries: [{ id: 'w', name: 'Workspace', workspaceDirectory: '/tmp/work' }] });
      break;
    case 'create_agent_request':
      if (message.initialPrompt === 'reject') {
        send('status', { status: 'agent_create_failed', requestId, error: 'test failure' });
      } else {
        send('status', { status: 'agent_created', requestId, agentId: 'new', agent: agent('new', '2026-01-04T00:00:00Z') });
      }
      break;
    case 'fetch_agent_timeline_request':
      send('fetch_agent_timeline_response', { requestId, agentId, agent: { status: 'running' }, entries: [
        { seqEnd: 4, item: { type: 'assistant_message', text: 'Done' } },
      ] });
      break;
    case 'send_agent_message_request':
      send('send_agent_message_response', { requestId, accepted: true });
      break;
    case 'cancel_agent_request':
      send('cancel_agent_response', { requestId, error: null });
      break;
    case 'agent_permission_response':
      send('agent_permission_resolved', { requestId, agentId, resolution: message.response });
      break;
  }
}

function inProcessDaemon() {
  const requests = [];
  return {
    requests,
    socketFactory() {
      const socket = new EventTarget();
      socket.readyState = WebSocket.OPEN;
      const top = message => queueMicrotask(() => {
        if (socket.readyState === WebSocket.OPEN) {
          socket.dispatchEvent(new MessageEvent('message', { data: JSON.stringify(message) }));
        }
      });
      socket.send = data => respond(JSON.parse(data), requests, (type, payload) => {
        top({ type: 'session', message: { type, payload } });
      }, top);
      socket.close = () => {
        socket.readyState = WebSocket.CLOSED;
        socket.dispatchEvent(new Event('close'));
      };
      queueMicrotask(() => socket.dispatchEvent(new Event('open')));
      return socket;
    },
    close() {},
  };
}

function inProcessRequest(server, path, body, token) {
  return new Promise(resolve => {
    const req = Object.assign(Readable.from(body === undefined ? [] : [Buffer.from(JSON.stringify(body))]), {
      url: '/v1/' + path, method: body === undefined ? 'GET' : 'POST',
      headers: token ? { authorization: 'Bearer ' + token } : {},
    });
    const headers = new Headers();
    const res = {
      writable: true, status: 0, headers,
      setHeader(name, value) { headers.set(name, value); },
      writeHead(status) { this.status = status; },
      end(data) { resolve({ status: this.status, headers, json: () => JSON.parse(data) }); },
    };
    server.emit('request', req, res);
  });
}

async function mockDaemon() {
  const sockets = new Set();
  const requests = [];
  const server = createServer();
  server.on('upgrade', (req, socket) => {
    sockets.add(socket);
    socket.on('close', () => sockets.delete(socket));
    const accept = createHash('sha1').update(req.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
    socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ' + accept + '\r\n\r\n');
    let buffer = Buffer.alloc(0);
    const send = (type, payload) => socket.write(frame({ type: 'session', message: { type, payload } }));
    socket.on('data', chunk => {
      buffer = Buffer.concat([buffer, chunk]);
      while (buffer.length >= 2) {
        const opcode = buffer[0] & 15;
        let length = buffer[1] & 127;
        let offset = 2;
        if (length === 126) {
          if (buffer.length < 4) return;
          length = buffer.readUInt16BE(2);
          offset = 4;
        }
        if (buffer.length < offset + 4 + length) return;
        const mask = buffer.subarray(offset, offset + 4);
        const payload = Buffer.from(buffer.subarray(offset + 4, offset + 4 + length));
        buffer = buffer.subarray(offset + 4 + length);
        for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i % 4];
        if (opcode === 8) { socket.end(); return; }
        if (opcode !== 1) continue;
        const packet = JSON.parse(payload);
        respond(packet, requests, send, message => socket.write(frame(message)));
      }
    });
  });
  const port = await listen(server);
  return { port, requests, close() { for (const socket of sockets) socket.destroy(); server.close(); } };
}

test('rejects missing or weak startup tokens', () => {
  assert.throws(() => createGateway({ token: '' }), /openssl rand -hex 32/);
});

test('authenticated gateway routes with a mock WebSocket daemon', async t => {
  let mock;
  try { mock = await mockDaemon(); }
  catch (error) {
    if (error.code !== 'EPERM' && error.code !== 'EACCES') throw error;
    t.diagnostic('Loopback bind is blocked. Using in-process HTTP requests and mock WebSocket frames.');
    mock = inProcessDaemon();
  }
  const gateway = createGateway({
    token: TOKEN, daemonURL: mock.port ? 'ws://127.0.0.1:' + mock.port + '/ws' : undefined,
    auth: { kind: 'localCredential', token: 'mock' }, webSocketFactory: mock.socketFactory,
  });
  t.after(() => {
    if (gateway.listening) gateway.close();
    else gateway.emit('close');
    mock.close();
  });
  const port = mock.port ? await listen(gateway) : undefined;
  async function call(path, { body, token = TOKEN, status = 200 } = {}) {
    const response = port ? await fetch('http://127.0.0.1:' + port + '/v1/' + path, {
      method: body === undefined ? 'GET' : 'POST',
      headers: token ? { Authorization: 'Bearer ' + token } : {},
      body: body === undefined ? undefined : JSON.stringify(body),
    }) : await inProcessRequest(gateway, path, body, token);
    assert.equal(response.status, status);
    assert.equal(response.headers.get('cache-control'), 'no-store');
    return response.json();
  }
  await t.test('401 for missing and incorrect tokens', async () => {
    for (const token of ['', 'incorrect']) assert.deepEqual(await call('snapshot', { token, status: 401 }), { error: 'Unauthorized.' });
  });
  await t.test('snapshot and live update with pending permission priority', async () => {
    let snapshot;
    for (let attempt = 0; attempt < 50; attempt++) {
      snapshot = await call('snapshot');
      if (snapshot.agents.length === 3) break;
      await new Promise(resolve => setTimeout(resolve, 20));
    }
    assert.equal(snapshot.connected, true);
    assert.equal(snapshot.serverId, 'mini');
    assert.deepEqual(snapshot.agents.map(entry => entry.agent.id), ['a', 'c', 'b']);
    assert.equal(snapshot.permissions[0].request.id, 'p1');
    assert.equal(mock.requests[0].clientType, 'cli');
    assert.equal(mock.requests[0].auth.kind, 'localCredential');
    assert.equal(mock.requests[0].capabilities.all_providers, true);
    assert.deepEqual(mock.requests[1].subscribe, {});
    assert.equal(mock.requests[1].page.limit, 100);
  });
  await t.test('workspaces', async () => {
    assert.equal((await call('workspaces')).workspaces[0].id, 'w');
    assert.equal(mock.requests.at(-1).page.limit, 20);
  });
  await t.test('create agent and reject failed creation', async () => {
    const body = { workspaceId: 'w', cwd: '/tmp/work', provider: 'codex', initialPrompt: 'hello' };
    assert.equal((await call('agents', { body, status: 201 })).agent.id, 'new');
    assert.deepEqual(mock.requests.at(-1).config, { cwd: '/tmp/work', provider: 'codex' });
    await call('agents', { body: { ...body, initialPrompt: 'reject' }, status: 422 });
  });
  await t.test('projected timeline', async () => {
    assert.equal((await call('agents/a/timeline?limit=60')).entries[0].seqEnd, 4);
    assert.equal(mock.requests.at(-1).wholeTurns, true);
    assert.equal(mock.requests.at(-1).projection, 'projected');
  });
  await t.test('message', async () => {
    assert.deepEqual(await call('agents/a/messages', { body: { text: 'hello', messageId: 'm' } }), { accepted: true });
    assert.equal(mock.requests.at(-1).messageId, 'm');
  });
  await t.test('cancel', async () => {
    assert.deepEqual(await call('agents/a/cancel', { body: {} }), { stopped: true });
  });
  await t.test('permission resolves and leaves snapshot', async () => {
    assert.deepEqual(await call('permissions/p1', { body: { agentId: 'a', behavior: 'allow' } }), { resolved: true });
    assert.deepEqual((await call('snapshot')).permissions, []);
  });
  await t.test('oversize body gets 413', async () => {
    await call('agents/a/messages', { body: { text: 'x'.repeat(256 * 1024), messageId: 'm' }, status: 413 });
  });
});
