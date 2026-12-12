import { createHash, randomUUID, timingSafeEqual } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { homedir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { gzipSync } from 'node:zlib';

const MAX_BODY = 256 * 1024;
const digest = value => createHash('sha256').update(value).digest();
const capabilities = {
  hello_rejection: true, evolvable_hello_rejection: true,
  selective_agent_timeline: true, all_providers: true,
};

class RequestError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

function daemonClient({ daemonURL, auth, requestTimeout, webSocketFactory }) {
  const agents = new Map();
  const permissions = new Map();
  const pending = new Map();
  const permissionKey = (agentId, requestId) => JSON.stringify([agentId, requestId]);
  let socket, reconnectTimer, heartbeat, bootstrapID, serverId;
  let connected = false, stopped = false, delay = 250, pongAt = 0;
  const clientId = randomUUID();

  function finish(key, error, value) {
    const waiter = pending.get(key);
    if (!waiter) return;
    pending.delete(key);
    clearTimeout(waiter.timer);
    if (error) waiter.reject(error);
    else waiter.resolve(value);
  }

  function request(message, expected, key = message.requestId) {
    if (!connected) return Promise.reject(new RequestError(503, 'Daemon is offline.'));
    if (pending.has(key)) return Promise.reject(new RequestError(409, 'Request is already pending.'));
    if (pending.size >= 64) return Promise.reject(new RequestError(503, 'Too many pending requests.'));
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => finish(key, new RequestError(504, 'Daemon reply timed out.')), requestTimeout);
      pending.set(key, { resolve, reject, timer, expected });
      try { send({ type: 'session', message }); }
      catch { finish(key, new RequestError(503, 'Could not send to daemon.')); }
    });
  }

  function send(message) {
    if (socket?.readyState !== WebSocket.OPEN) throw new Error('Socket is closed.');
    socket.send(JSON.stringify(message));
  }

  function rememberPermission(agentId, item) {
    if (typeof agentId !== 'string' || typeof item?.id !== 'string') return;
    const { id, name, title, description } = item;
    permissions.set(permissionKey(agentId, id), { agentId, request: { id, name, title, description } });
  }

  function forgetPermissions(agentId) {
    for (const [key, permission] of permissions) {
      if (permission.agentId === agentId) permissions.delete(key);
    }
  }

  function upsert(agent, project) {
    if (typeof agent?.id !== 'string') return;
    if (agent.archivedAt) {
      agents.delete(agent.id);
      forgetPermissions(agent.id);
      return;
    }
    const { id, title, provider, status, cwd, updatedAt, createdAt, lastUserMessageAt } = agent;
    const previous = agents.get(id);
    agents.set(id, {
      agent: { id, title, provider, status, cwd, updatedAt, createdAt, lastUserMessageAt },
      project: project ? { projectName: project.projectName, workspaceName: project.workspaceName } : previous?.project,
    });
    if (Array.isArray(agent.pendingPermissions)) {
      forgetPermissions(id);
      for (const item of agent.pendingPermissions) rememberPermission(id, item);
    }
  }

  function handle(frame) {
    const { type, message } = frame;
    if (type === 'pong') { pongAt = Date.now(); return; }
    if (type === 'hello.rejected') { socket.close(); return; }
    if (type !== 'session' || !message?.payload) return;
    const payload = message.payload;
    const kind = message.type === 'status' ? payload.status : message.type;
    const id = payload.requestId;

    switch (kind) {
      case 'server_info':
        if (!bootstrapID) {
          serverId = payload.serverId;
          bootstrapID = randomUUID();
          send({ type: 'session', message: {
            type: 'fetch_agents_request', requestId: bootstrapID, scope: 'active',
            order: 'updated_at', page: { limit: 100 }, subscribe: {},
          } });
        }
        return;
      case 'fetch_agents_response':
        if (id !== bootstrapID) return;
        for (const entry of payload.entries ?? []) upsert(entry.agent, entry.project);
        connected = true;
        delay = 250;
        return;
      case 'agent_update':
        if (payload.kind === 'upsert') upsert(payload.agent, payload.project);
        if (payload.kind === 'remove') {
          agents.delete(payload.agentId);
          forgetPermissions(payload.agentId);
        }
        return;
      case 'agent_permission_request':
        rememberPermission(payload.agentId, payload.request);
        return;
      case 'agent_permission_resolved': {
        const key = permissionKey(payload.agentId, id);
        permissions.delete(key);
        finish(key, null, payload);
        return;
      }
      case 'agent_created':
        if (!agents.has(payload.agentId)) upsert(payload.agent);
        break;
      case 'rpc_error':
        if (id === bootstrapID) { socket.close(); return; }
        break;
      case 'agent_archived':
        agents.delete(payload.agentId);
        forgetPermissions(payload.agentId);
        break;
      case 'cancel_agent_response':
        if (payload.agent) upsert(payload.agent);
        break;
    }
    const waiter = pending.get(id);
    if (!waiter || (kind !== 'rpc_error' && !waiter.expected.includes(kind))) return;
    if (kind === 'rpc_error') finish(id, new RequestError(502, 'Daemon rejected the request.'));
    else finish(id, null, { kind, payload });
  }

  function disconnected(current) {
    if (socket !== current) return;
    socket = undefined;
    connected = false;
    bootstrapID = undefined;
    serverId = undefined;
    agents.clear();
    permissions.clear();
    clearInterval(heartbeat);
    for (const key of pending.keys()) finish(key, new RequestError(503, 'Daemon disconnected.'));
    if (!stopped) {
      reconnectTimer = setTimeout(connect, delay);
      delay = Math.min(delay * 2, 15000);
    }
  }

  function connect() {
    if (stopped) return;
    const current = webSocketFactory(daemonURL);
    socket = current;
    pongAt = Date.now();
    heartbeat = setInterval(() => {
      if (Date.now() - pongAt > (connected ? 45000 : 25000)) {
        disconnected(current);
        current.close();
        return;
      }
      if (connected && current.readyState === WebSocket.OPEN) {
        try { send({ type: 'ping' }); }
        catch { disconnected(current); current.close(); }
      }
    }, 10000);
    current.addEventListener('open', () => {
      if (socket === current) send({ type: 'hello', clientId, clientType: 'cli', protocolVersion: 1, auth, capabilities });
    });
    current.addEventListener('message', event => {
      if (socket !== current || typeof event.data !== 'string') return;
      try { handle(JSON.parse(event.data)); } catch { /* Ignore malformed frames. */ }
    });
    current.addEventListener('error', () => {
      disconnected(current);
      current.close();
    });
    current.addEventListener('close', () => disconnected(current));
  }

  connect();
  return {
    snapshot() {
      const waiting = new Set([...permissions.values()].map(item => item.agentId));
      const activity = agent => Math.max(0, ...[agent.updatedAt, agent.createdAt, agent.lastUserMessageAt]
        .map(value => Date.parse(value)).filter(Number.isFinite));
      const sorted = [...agents.values()].sort((a, b) =>
        Number(waiting.has(b.agent.id)) - Number(waiting.has(a.agent.id)) || activity(b.agent) - activity(a.agent));
      return { serverId: serverId ?? null, connected, agents: sorted, permissions: [...permissions.values()] };
    },
    pendingPermissions: () => [...permissions.values()],
    request,
    async respond(agentId, requestId, behavior) {
      const key = permissionKey(agentId, requestId);
      if (!connected) throw new RequestError(503, 'Daemon is offline.');
      if (!permissions.has(key)) throw new RequestError(404, 'Permission request is no longer pending.');
      await request({ type: 'agent_permission_response', agentId, requestId, response: { behavior } },
        ['agent_permission_resolved'], key);
    },
    stop() {
      stopped = true;
      clearTimeout(reconnectTimer);
      if (socket) {
        const current = socket;
        disconnected(current);
        current.close();
      }
    },
  };
}

async function readBody(req, optional = false) {
  const chunks = [];
  let size = 0;
  // Keep the response socket open long enough to send 413.
  for await (const chunk of req.iterator({ destroyOnReturn: false })) {
    size += chunk.length;
    if (size > MAX_BODY) {
      req.resume();
      throw new RequestError(413, 'Request body is too large.');
    }
    chunks.push(chunk);
  }
  if (optional && size === 0) return {};
  try {
    const body = JSON.parse(Buffer.concat(chunks));
    if (body && typeof body === 'object' && !Array.isArray(body)) return body;
  } catch { /* Report invalid JSON below. */ }
  throw new RequestError(400, 'Invalid JSON object.');
}

function required(value) {
  if (typeof value !== 'string' || !value.trim()) throw new RequestError(400, 'Missing or invalid field.');
  return value;
}

function timelineEntries(entries) {
  const visible = [];
  for (const { seqStart, seqEnd, turnId, item } of entries ?? []) {
    if (!item) continue;
    const { type, text, messageId, message, name, status } = item;
    let display;
    if (type === 'user_message' || type === 'assistant_message') {
      if (typeof text !== 'string' || !text.length) continue;
      display = { type, text, messageId, turnId: item.turnId ?? turnId };
    } else if (type === 'error') {
      display = { type, message };
    } else if (type === 'tool_call' && status === 'running') {
      display = { type, name, status };
    } else {
      continue;
    }
    visible.push({ seqStart, seqEnd, item: display });
  }
  return visible;
}

function acceptsGzip(header) {
  return (header ?? '').split(',').some(value => {
    const [encoding, ...parameters] = value.trim().toLowerCase().split(';');
    const quality = parameters.map(part => part.trim()).find(part => part.startsWith('q='));
    return encoding.trim() === 'gzip' && (quality === undefined || Number(quality.slice(2)) > 0);
  });
}

async function fetchTimeline(rpc, agentId, query) {
  const limit = Number(query.get('limit') ?? 15);
  if (!Number.isInteger(limit) || limit < 1 || limit > 60) {
    throw new RequestError(400, 'Invalid timeline limit.');
  }
  const epoch = query.get('beforeEpoch');
  const seq = query.get('beforeSeq');
  if ((epoch !== null || seq !== null) &&
      (!epoch?.trim() || seq === null || !/^\d+$/.test(seq) || !Number.isSafeInteger(Number(seq)))) {
    throw new RequestError(400, 'Invalid timeline cursor.');
  }
  const cursor = epoch === null ? null : { epoch, seq: Number(seq) };
  async function load(count, before) {
    const { payload } = await rpc('fetch_agent_timeline_request', {
      agentId, limit: count, direction: before ? 'before' : 'tail', projection: 'projected',
      ...(before ? { cursor: before } : {}),
    }, ['fetch_agent_timeline_response']);
    if (payload.error) throw new RequestError(422, 'Daemon could not load the timeline.');
    return payload;
  }

  let page = await load(limit, cursor);
  if (cursor && page.epoch && page.epoch !== cursor.epoch) {
    throw new RequestError(409, 'Timeline changed. Refresh the latest messages.');
  }
  const status = page.agent?.status ?? null;
  let entries = timelineEntries(page.entries);
  for (let i = 0; i < 2 && entries.length < 6 && page.hasOlder && page.startCursor; i++) {
    if (cursor) break; // Only the initial screen needs automatic backfill.
    const older = await load(25, page.startCursor);
    // Stop if the daemon cannot advance the cursor, or if the timeline was rebuilt.
    if (older.epoch && page.epoch && older.epoch !== page.epoch) break;
    if (older.startCursor?.epoch === page.startCursor.epoch &&
        older.startCursor?.seq >= page.startCursor.seq) break;
    entries = [...timelineEntries(older.entries), ...entries];
    page = older;
  }
  const unique = new Map(entries.map((entry, index) => [entry.seqEnd ?? `row-${index}`, entry]));
  return { agentId, status, entries: [...unique.values()], hasOlder: Boolean(page.hasOlder && page.startCursor),
    oldestCursor: page.startCursor ?? null };
}

export function createGateway({
  token, daemonURL = 'ws://127.0.0.1:6767/ws', auth, requestTimeout = 45000,
  webSocketFactory = url => new WebSocket(url),
}) {
  if (typeof token !== 'string' || token.length < 16 || !/^[\x21-\x7e]+$/.test(token)) {
    throw new Error('Set PASEO_GATEWAY_TOKEN to at least 16 printable non-space characters. Generate it with openssl rand -hex 32.');
  }
  const peer = new URL(daemonURL);
  if (!['ws:', 'wss:'].includes(peer.protocol)) throw new Error('Invalid daemon WebSocket URL.');
  const expectedToken = digest(token);
  const daemon = daemonClient({ daemonURL, auth, requestTimeout, webSocketFactory });

  const rpc = (type, fields, expected) => daemon.request({ type, requestId: randomUUID(), ...fields }, expected);
  const server = createServer({ requestTimeout: 60000, headersTimeout: 10000 }, async (req, res) => {
    res.setHeader('Cache-Control', 'no-store');
    res.setHeader('Content-Type', 'application/json; charset=utf-8');
    const reply = (status, value, conditional = false) => {
      const json = Buffer.from(JSON.stringify(value));
      const gzip = json.length > 1024 && acceptsGzip(req.headers['accept-encoding']);
      if (json.length > 1024 || conditional) res.setHeader('Vary', 'Accept-Encoding');
      if (conditional) {
        const etag = `"${digest(json).subarray(0, 16).toString('hex')}${gzip ? '-gzip' : ''}"`;
        res.setHeader('ETag', etag);
        const validators = req.headers['if-none-match']?.split(',') ?? [];
        if (validators.some(value => ['*', etag].includes(value.trim().replace(/^W\//, '')))) {
          res.writeHead(304);
          res.end();
          return;
        }
      }
      if (gzip) res.setHeader('Content-Encoding', 'gzip');
      res.writeHead(status);
      res.end(gzip ? gzipSync(json) : json);
    };
    try {
      const url = new URL(req.url, 'http://localhost');
      const path = url.pathname;
      if (!path.startsWith('/v1/')) return reply(404, { error: 'Not found.' });
      const bearer = /^Bearer ([^ ]+)$/.exec(req.headers.authorization ?? '')?.[1];
      if (!timingSafeEqual(digest(bearer ?? ''), expectedToken)) return reply(401, { error: 'Unauthorized.' });
      if (req.method === 'GET' && path === '/v1/snapshot') return reply(200, daemon.snapshot(), true);
      if (req.method === 'GET' && path === '/v1/workspaces') {
        const { payload } = await rpc('fetch_workspaces_request', { page: { limit: 20 } }, ['fetch_workspaces_response']);
        const workspaces = (payload.entries ?? []).map(({ id, name, projectDisplayName, projectRootPath, workspaceDirectory, branch }) =>
          ({ id, name, projectDisplayName, projectRootPath, workspaceDirectory, branch }));
        return reply(200, { workspaces });
      }
      if (req.method === 'POST' && path === '/v1/agents') {
        const body = await readBody(req);
        const { kind, payload } = await rpc('create_agent_request', {
          workspaceId: required(body.workspaceId), initialPrompt: required(body.initialPrompt),
          config: { cwd: required(body.cwd), provider: required(body.provider) },
        }, ['agent_created', 'agent_create_failed']);
        if (kind === 'agent_create_failed') throw new RequestError(422, 'Daemon could not create the agent.');
        const agent = daemon.snapshot().agents.find(entry => entry.agent.id === payload.agentId)?.agent;
        return reply(201, { agentId: payload.agentId, agent });
      }
      const archive = /^\/v1\/agents\/([^/]+)$/.exec(path);
      if (req.method === 'DELETE' && archive) {
        const agentId = required(decodeURIComponent(archive[1]));
        try {
          const { payload } = await rpc('archive_agent_request', { agentId }, ['agent_archived']);
          if (payload.agentId !== agentId) throw new RequestError(422, 'Daemon did not confirm archive.');
        } catch (error) {
          if (error instanceof RequestError && error.status === 502) {
            throw new RequestError(422, 'Daemon could not archive the agent.');
          }
          throw error;
        }
        return reply(200, { archived: true });
      }
      const route = /^\/v1\/agents\/([^/]+)\/(timeline|messages|cancel)$/.exec(path);
      if (route) {
        const agentId = required(decodeURIComponent(route[1]));
        if (req.method === 'GET' && route[2] === 'timeline') {
          const timeline = await fetchTimeline(rpc, agentId, url.searchParams);
          return reply(200, { ...timeline, permissions: daemon.pendingPermissions() }, true);
        }
        if (req.method === 'POST' && route[2] === 'messages') {
          const body = await readBody(req);
          const { payload } = await rpc('send_agent_message_request', {
            agentId, text: required(body.text), messageId: required(body.messageId),
          }, ['send_agent_message_response']);
          if (!payload.accepted || payload.error) throw new RequestError(422, 'Daemon could not send the message.');
          return reply(200, { accepted: true });
        }
        if (req.method === 'POST' && route[2] === 'cancel') {
          await readBody(req, true);
          const { payload } = await rpc('cancel_agent_request', { agentId }, ['cancel_agent_response']);
          if (payload.error) throw new RequestError(422, 'Daemon could not stop the agent.');
          return reply(200, { stopped: true });
        }
      }
      const permission = /^\/v1\/permissions\/([^/]+)$/.exec(path);
      if (req.method === 'POST' && permission) {
        const { agentId, behavior } = await readBody(req);
        if (!['allow', 'deny'].includes(behavior)) throw new RequestError(400, 'Invalid permission behavior.');
        await daemon.respond(required(agentId), required(decodeURIComponent(permission[1])), behavior);
        return reply(200, { resolved: true });
      }
      return reply(404, { error: 'Not found.' });
    } catch (error) {
      if (req.destroyed && !res.writable) return;
      if (error instanceof RequestError) return reply(error.status, { error: error.message });
      if (error instanceof URIError) return reply(400, { error: 'Invalid resource ID.' });
      return reply(500, { error: 'Gateway request failed.' });
    }
  });
  server.on('close', () => daemon.stop());
  return server;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    const token = process.env.PASEO_GATEWAY_TOKEN;
    if (!token || token.length < 16) throw new Error('Set PASEO_GATEWAY_TOKEN. Generate it with openssl rand -hex 32.');
    let auth;
    if (process.env.PASEO_DAEMON_PASSWORD) {
      auth = { kind: 'password', password: process.env.PASEO_DAEMON_PASSWORD };
    } else {
      try {
        const credential = readFileSync(join(homedir(), '.paseo', 'local-credential'), 'utf8').trim();
        if (credential) auth = { kind: 'localCredential', token: credential };
      } catch { /* Report missing credentials below. */ }
      if (!auth) throw new Error('Set PASEO_DAEMON_PASSWORD or provide ~/.paseo/local-credential.');
    }
    const port = Number(process.env.PASEO_GATEWAY_PORT ?? 6789);
    if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('Invalid PASEO_GATEWAY_PORT.');
    const server = createGateway({ token, auth, daemonURL: process.env.PASEO_DAEMON_URL });
    server.on('error', () => {
      console.error('Could not listen on the gateway address.');
      process.exit(1);
    });
    server.listen(port, process.env.PASEO_GATEWAY_HOST ?? '127.0.0.1', () => {
      console.log('Paseo Gateway is listening for authenticated requests.');
    });
  } catch (error) {
    console.error(error instanceof TypeError ? 'Invalid gateway configuration.' : error.message);
    process.exitCode = 1;
  }
}
