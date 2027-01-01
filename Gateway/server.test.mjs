import assert from 'node:assert/strict';
import { once } from 'node:events';
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import test from 'node:test';
import { Readable } from 'node:stream';
import { gunzipSync } from 'node:zlib';
import { createGateway } from './server.mjs';

const TOKEN = 'local-test-token-0123456789';
const agent = (id, updatedAt, pendingPermissions = []) => ({
  id, title: id, workspaceId: 'w', requiresAttention: id === 'a', status: 'running', provider: 'codex', updatedAt, pendingPermissions,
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
    case 'hosts.list.request':
      send('rpc_error', { requestId, error: 'unsupported' });
      break;
    case 'fetch_agents_request':
      send('fetch_agents_response', { requestId, entries: [
        { agent: agent('a', '2026-01-01T00:00:00Z', [{ id: 'p1', name: 'Shell' }]),
          project: { projectName: 'Shared', checkout: { currentBranch: 'main' } } },
        { agent: agent('b', '2026-01-02T00:00:00Z'),
          project: { projectName: 'Other', checkout: { currentBranch: ' ' } } },
        { agent: { ...agent('nested-sub', '2026-01-04T00:00:00Z'), status: 'closed', labels: { 'paseo.parent-agent-id': 'a' } },
          project: { projectName: 'Shared' } },
      ] });
      send('agent_update', { kind: 'upsert', agent: { ...agent('c', '2026-01-03T00:00:00Z'), workspaceId: 'ws-handoff', status: 'closed', labels: { 'paseo.parent-agent-id': 'a' } } });
      break;
    case 'clear_agent_attention':
      send('clear_agent_attention_response', { requestId, agentId, agents: [] });
      break;
    case 'fetch_workspaces_request':
      send('fetch_workspaces_response', { requestId, entries: [{ id: 'w', name: 'Workspace',
        workspaceDirectory: '/tmp/work', status: 'attention', pinnedAt: '2026-01-01T00:00:00Z' }] });
      break;
    case 'create_agent_request':
      if (message.initialPrompt === 'reject') {
        send('status', { status: 'agent_create_failed', requestId, error: 'test failure' });
      } else {
        send('status', { status: 'agent_created', requestId, agentId: 'new', agent: agent('new', '2026-01-04T00:00:00Z', [{ id: 'p2', name: 'Shell' }]) });
      }
      break;
    case 'fetch_agent_timeline_request': {
      const epoch = 'test+epoch';
      const current = message.cursor?.seq;
      let entries;
      let startCursor;
      let hasOlder;
      if (agentId === 'gzip') {
        entries = [{ seqStart: 4, seqEnd: 4, item: { type: 'assistant_message', text: 'Compressible '.repeat(180) } }];
        hasOlder = false;
      } else if (current === undefined) {
        entries = [
          { seqStart: 18, seqEnd: 18, item: { type: 'reasoning', text: 'private thinking' } },
          { seqStart: 19, seqEnd: 19, item: { type: 'tool_call', status: 'completed', output: 'discarded' } },
          { seqStart: 20, seqEnd: 20, item: { type: 'tool_call', status: 'running', name: 'Shell', input: 'private', output: 'private' } },
          { seqStart: 21, seqEnd: 21, turnId: 'turn', item: { type: 'assistant_message', text: 'Done', messageId: 'message', input: 'discarded' } },
        ];
        startCursor = { epoch, seq: 18 };
        hasOlder = true;
      } else {
        entries = [{ seqStart: current - 1, seqEnd: current - 1, item: { type: 'user_message', text: 'Older' } }];
        startCursor = { epoch, seq: current - 1 };
        hasOlder = current > 2;
      }
      send('fetch_agent_timeline_response', { requestId, agentId, agent: { status: 'running' },
        epoch, entries, hasOlder, startCursor });
      break;
    }
    case 'send_agent_message_request':
      send('send_agent_message_response', { requestId, accepted: true });
      break;
    case 'archive_agent_request':
      if (agentId === 'missing') send('rpc_error', { requestId, error: 'missing' });
      else send('agent_archived', { requestId, agentId, archivedAt: '2026-01-05T00:00:00Z' });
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

function inProcessRequest(server, path, body, token, method, encoding, etag) {
  return new Promise(resolve => {
    const req = Object.assign(Readable.from(body === undefined ? [] : [Buffer.from(JSON.stringify(body))]), {
      url: '/v1/' + path, method,
      headers: { ...(token ? { authorization: 'Bearer ' + token } : {}), 'accept-encoding': encoding, ...(etag ? { 'if-none-match': etag } : {}) },
    });
    const headers = new Headers();
    const res = {
      writable: true, status: 0, headers,
      setHeader(name, value) { headers.set(name, value); },
      writeHead(status) { this.status = status; },
      end(data) { resolve({ status: this.status, headers, text: () => data?.toString() ?? '', json: () => JSON.parse(headers.get('content-encoding') === 'gzip' ? gunzipSync(data) : data) }); },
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
  async function call(path, { body, token = TOKEN, status = 200, method = body === undefined ? "GET" : "POST", encoding = "identity", withHeaders = false, etag } = {}) {
    const response = port ? await fetch('http://127.0.0.1:' + port + '/v1/' + path, {
      method,
      headers: { ...(token ? { Authorization: 'Bearer ' + token } : {}), 'Accept-Encoding': encoding, ...(etag ? { 'If-None-Match': etag } : {}) },
      body: body === undefined ? undefined : JSON.stringify(body),
    }) : await inProcessRequest(gateway, path, body, token, method, encoding, etag);
    assert.equal(response.status, status);
    assert.equal(response.headers.get('cache-control'), 'no-store');
    const data = status === 304 ? await response.text() : await response.json();
    return withHeaders ? { data, headers: response.headers } : data;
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
    assert.equal(mock.requests[1].page.limit, 200);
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
  await t.test('timeline is trimmed and a sparse tail backfills twice', async () => {
    const offset = mock.requests.length;
    const page = await call('agents/a/timeline');
    assert.deepEqual(page.entries.map(entry => entry.seqEnd), [16, 17, 20, 21]);
    assert.deepEqual(page.entries[2].item, { type: 'tool_call', status: 'running', name: 'Shell' });
    assert.deepEqual(page.entries[3].item, { type: 'assistant_message', text: 'Done', messageId: 'message', turnId: 'turn' });
    assert.deepEqual(page.oldestCursor, { epoch: 'test+epoch', seq: 16 });
    assert.equal(page.hasOlder, true);
    const requests = mock.requests.slice(offset);
    assert.deepEqual(requests.map(item => [item.direction, item.limit]), [['tail', 15], ['before', 25], ['before', 25]]);
    assert.ok(requests.every(item => item.wholeTurns === undefined && item.projection === 'projected'));
  });
  await t.test('before cursor forwards one bounded request and validates inputs', async () => {
    const offset = mock.requests.length;
    const page = await call('agents/a/timeline?limit=60&beforeEpoch=test%2Bepoch&beforeSeq=16');
    assert.equal(page.entries[0].seqEnd, 15);
    assert.equal(mock.requests.length, offset + 1);
    assert.equal(mock.requests.at(-1).direction, 'before');
    assert.deepEqual(mock.requests.at(-1).cursor, { epoch: 'test+epoch', seq: 16 });
    await call('agents/a/timeline?limit=61', { status: 400 });
    await call('agents/a/timeline?beforeSeq=16', { status: 400 });
  });
  await t.test('gzip is negotiated only for larger payloads when accepted', async () => {
    const zipped = await call('agents/gzip/timeline', { encoding: 'gzip, br', withHeaders: true });
    assert.equal(zipped.headers.get('content-encoding'), 'gzip');
    assert.equal(zipped.headers.get('vary'), 'Accept-Encoding');
    assert.equal(zipped.data.entries[0].item.text, 'Compressible '.repeat(180));
    const validator = zipped.headers.get('etag');
    assert.match(validator, /^"[a-f0-9]{32}-gzip"$/);
    const unchanged = await call('agents/gzip/timeline',
      { encoding: 'gzip', etag: validator, status: 304, withHeaders: true });
    assert.equal(unchanged.headers.get('etag'), validator);
    assert.equal(unchanged.data, '');
    const plain = await call('agents/gzip/timeline', { etag: validator, withHeaders: true });
    assert.notEqual(plain.headers.get('etag'), validator);
    const refused = await call('agents/gzip/timeline', { encoding: 'gzip;q=0', withHeaders: true });
    assert.equal(refused.headers.get('content-encoding'), null);
    const small = await call('agents/a/timeline', { encoding: 'gzip', withHeaders: true });
    assert.equal(small.headers.get('content-encoding'), null);
  });
  await t.test('message', async () => {
    assert.deepEqual(await call('agents/a/messages', { body: { text: 'hello', messageId: 'm' } }), { accepted: true });
    assert.equal(mock.requests.at(-1).messageId, 'm');
  });
  await t.test('cancel', async () => {
    assert.deepEqual(await call('agents/a/cancel', { body: {} }), { stopped: true });
  });
  await t.test('snapshot and timeline validators change when a permission resolves', async () => {
    const paths = ['snapshot', 'agents/a/timeline'];
    const before = [];
    for (const path of paths) {
      const first = await call(path, { withHeaders: true });
      const etag = first.headers.get('etag');
      assert.match(etag, /^"[a-f0-9]{32}"$/);
      assert.ok(first.data.permissions.some(item => item.request.id === 'p1'));
      const unchanged = await call(path, { etag, status: 304, withHeaders: true });
      assert.equal(unchanged.headers.get('etag'), etag);
      assert.equal(unchanged.data, '');
      before.push(etag);
    }
    assert.deepEqual(await call('permissions/p1', { body: { agentId: 'a', behavior: 'allow' } }), { resolved: true });
    for (const [i, path] of paths.entries()) {
      const changed = await call(path, { etag: before[i], withHeaders: true });
      assert.notEqual(changed.headers.get('etag'), before[i]);
      assert.deepEqual(changed.data.permissions.map(item => item.request.id), ['p2']);
    }
  });
  await t.test('DELETE archives the agent and discards its pending permissions', async () => {
    await call('agents/missing', { method: 'DELETE', status: 422 });
    assert.equal((await call('snapshot')).permissions[0].agentId, 'new');
    assert.deepEqual(await call('agents/new', { method: 'DELETE' }), { archived: true });
    assert.equal(mock.requests.at(-1).type, 'archive_agent_request');
    const snapshot = await call('snapshot');
    assert.equal(snapshot.agents.some(entry => entry.agent.id === 'new'), false);
    assert.deepEqual(snapshot.permissions, []);
  });
  await t.test('oversize body gets 413', async () => {
    await call('agents/a/messages', { body: { text: 'x'.repeat(256 * 1024), messageId: 'm' }, status: 413 });
  });
});

test('aggregates connected hosts and routes operations by server ID', async t => {
  const requests = [];
  let emit, routeId, openCount = 0;
  const directory = status => ({
    self: { serverId: 'mini', label: 'Mac mini' },
    hosts: [{ serverId: 'air', label: 'MacBook Air', enabled: true, status }],
  });
  const gateway = createGateway({
    token: TOKEN,
    webSocketFactory() {
      const socket = new EventTarget();
      socket.readyState = WebSocket.OPEN;
      function top(frame) {
        queueMicrotask(() => socket.dispatchEvent(new MessageEvent('message', { data: JSON.stringify(frame) })));
      }
      emit = (type, payload) => top({ type: 'session', message: { type, payload } });
      socket.send = data => {
        const frame = JSON.parse(data);
        const message = frame.message;
        const { requestId } = message ?? {};
        switch (message?.type) {
          case 'hosts.list.request':
            assert.equal(message.observe, true);
            emit('hosts.list.response', { requestId, directory: directory('online'), subscriptionId: 'directory' });
            break;
          case 'hosts.route.open.request':
            assert.equal(message.serverId, 'air');
            routeId = 'route-' + ++openCount;
            emit('hosts.route.open.response', { requestId, routeId });
            break;
          case 'hosts.route.frame.request': {
            assert.equal(message.routeId, routeId);
            assert.equal(message.binary, false);
            const inner = JSON.parse(message.data);
            const deliver = (type, payload) => emit('hosts.route.frame', {
              subscriptionId: routeId, binary: false,
              data: JSON.stringify({ type: 'session', message: { type, payload } }),
            });
            if (inner.type === 'hello') {
              assert.equal(inner.auth, undefined);
              assert.equal(inner.capabilities.all_providers, true);
              deliver('status', { status: 'server_info', serverId: 'air' });
            } else respond(inner, requests, deliver, () => {});
            break;
          }
          case 'hosts.route.close.request': break;
          default: respond(frame, [], emit, top);
        }
      };
      socket.close = () => { socket.readyState = WebSocket.CLOSED; };
      queueMicrotask(() => socket.dispatchEvent(new Event('open')));
      return socket;
    },
  });
  t.after(() => gateway.emit('close'));
  const call = async (path, method = 'GET', body, status = 200) => {
    const response = await inProcessRequest(gateway, path, body, TOKEN, method, 'identity');
    assert.equal(response.status, status);
    return response.json();
  };
  await new Promise(resolve => setImmediate(resolve));
  let snapshot = await call('snapshot');
  assert.deepEqual(snapshot.hosts.map(host => [host.label, host.online]), [['Mac mini', true], ['MacBook Air', true]]);
  assert.deepEqual(snapshot.agents.filter(row => row.agent.id === 'a').map(row => row.agent.workspaceId), ['w', 'w']);
  assert.equal(snapshot.agents.find(row => row.agent.id === 'a').project.branch, 'main');
  assert.equal('branch' in snapshot.agents.find(row => row.agent.id === 'b').project, false);
  assert.deepEqual(snapshot.permissions.map(row => row.serverId), ['mini', 'air']);
  assert.deepEqual((await call('workspaces')).workspaces.map(row => row.serverId), ['mini', 'air']);
  assert.deepEqual((await call('workspaces?serverId=air')).workspaces.map(row => row.serverId), ['air']);
  const timeline = await call('agents/a/timeline?serverId=air');
  assert.ok(timeline.entries.length);
  assert.equal(timeline.permissions.length, 2);
  assert.ok(requests.some(message => message.type === 'fetch_agent_timeline_request'));
  const remoteAgent = () => call('snapshot').then(result => result.agents.find(row =>
    row.agent.id === 'a' && row.serverId === 'air'));
  assert.equal((await remoteAgent()).agent.requiresAttention, true);
  assert.equal((await remoteAgent()).project.workspaceStatus, 'attention');
  assert.equal((await remoteAgent()).project.pinnedAt, '2026-01-01T00:00:00Z');
  emit('hosts.route.frame', { subscriptionId: routeId, binary: false, data: JSON.stringify({
    type: 'session', message: { type: 'workspace_update', payload: { kind: 'upsert', workspace: { id: 'w', pinnedAt: null, status: 'done' } } },
  }) });
  await new Promise(resolve => setImmediate(resolve));
  assert.equal((await remoteAgent()).project.pinnedAt, null);
  assert.equal((await remoteAgent()).project.workspaceStatus, 'done');
  assert.deepEqual(await call('agents/a/ack', 'POST', { serverId: 'air' }), { cleared: true });
  assert.equal(requests.at(-1).type, 'clear_agent_attention');
  assert.equal((await remoteAgent()).agent.requiresAttention, false);
  await call('agents/a/messages', 'POST', { text: 'Hello', messageId: 'm', serverId: 'air' });
  assert.equal(requests.at(-1).type, 'send_agent_message_request');
  await call('permissions/p1', 'POST', { serverId: 'air', agentId: 'a', behavior: 'allow' });
  assert.deepEqual((await call('snapshot')).permissions.map(row => row.serverId), ['mini']);
  await call('agents/a?serverId=air', 'DELETE');
  assert.deepEqual((await call('snapshot')).agents.filter(row => row.agent.id === 'a').map(row => row.serverId), ['mini']);
  emit('hosts.route.closed', { subscriptionId: routeId, code: 'offline' });
  await new Promise(resolve => setImmediate(resolve));
  snapshot = await call('snapshot');
  assert.equal(snapshot.hosts.find(host => host.serverId === 'air').online, false);
  assert.ok(snapshot.agents.every(row => row.serverId === 'mini'));
  await call('agents/a/timeline?serverId=air', 'GET', undefined, 503);
  emit('hosts.changed', { subscriptionId: 'directory', directory: directory('offline') });
  emit('hosts.changed', { subscriptionId: 'directory', directory: directory('online') });
  await new Promise(resolve => setImmediate(resolve));
  snapshot = await call('snapshot');
  assert.equal(openCount, 2);
  assert.ok(snapshot.agents.some(row => row.serverId === 'air'));
});
