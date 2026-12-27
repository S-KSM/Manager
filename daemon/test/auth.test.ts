// The Dispatch daemon is reachable only from this Mac and only by callers that
// hold its token.
import { execFile } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { createServer, request as httpRequest } from 'node:http';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { InMemoryTransport } from '@modelcontextprotocol/sdk/inMemory.js';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';
import WebSocket from 'ws';
import { loadOrCreateToken, readToken, tokenPath } from '../src/auth.js';
import { EventStore } from '../src/event-store.js';
import { HandbookStore } from '../src/handbook-store.js';
import { buildHttpServer, type HttpServerHandle } from '../src/http-server.js';
import { InterventionQueue } from '../src/intervention-queue.js';
import { buildMcpServer } from '../src/mcp-server.js';
import { MemoryStore } from '../src/memory-store.js';
import { SkillProposalsStore } from '../src/skill-proposals.js';
import { MockTracker } from '../src/trackers/mock.js';
import { WorkstreamRegistry } from '../src/workstream.js';

const HOOKS = resolve(fileURLToPath(new URL('.', import.meta.url)), '../../hooks');

let home: string;
let token: string;
let port: number;
let server: HttpServerHandle;
let registry: WorkstreamRegistry;
let queue: InterventionQueue;
let proposals: SkillProposalsStore;
let events: EventStore;
let tracker: MockTracker;

beforeEach(async () => {
  home = mkdtempSync(join(tmpdir(), 'dispatch-auth-'));
  token = loadOrCreateToken(home);
  events = new EventStore(join(home, 'events'));
  registry = new WorkstreamRegistry(join(home, 'db.sqlite'));
  queue = new InterventionQueue(join(home, 'db.sqlite'));
  proposals = new SkillProposalsStore(join(home, 'db.sqlite'));
  tracker = new MockTracker({ issues: [] });
  server = buildHttpServer({
    tracker,
    authToken: token,
    eventStore: events,
    memoryStore: new MemoryStore(join(home, 'memory')),
    registry,
    interventionQueue: queue,
    handbookStore: new HandbookStore(join(home, 'handbook.md')),
    skillProposalsStore: proposals,
  });
  port = await server.listen(0);
  registry.create('demo', 'Demo');
});

afterEach(async () => {
  await server.close();
  proposals.close();
  queue.close();
  registry.close();
  rmSync(home, { recursive: true, force: true });
});

/** Raw request, so Host can be forged the way a rebound DNS name would. */
function status(
  path: string,
  headers: Record<string, string> = {},
  method = 'GET',
): Promise<number> {
  return new Promise((resolveStatus, reject) => {
    const req = httpRequest({ host: '127.0.0.1', port, path, method, headers }, (res) => {
      res.resume();
      resolveStatus(res.statusCode ?? 0);
    });
    req.on('error', reject);
    req.end();
  });
}

const bearer = () => ({ authorization: `Bearer ${token}` });

/** 101 when the upgrade is accepted, otherwise the refusing status. */
function upgrade(
  headers: Record<string, string>,
  path = '/workstreams/demo/events/stream',
): Promise<number> {
  return new Promise((resolveStatus, reject) => {
    const ws = new WebSocket(`ws://127.0.0.1:${port}${path}`, { headers });
    ws.on('open', () => {
      ws.close();
      resolveStatus(101);
    });
    ws.on('unexpected-response', (_req, res) => resolveStatus(res.statusCode ?? 0));
    ws.on('error', reject);
  });
}

describe('daemon reachability', () => {
  it('listens on the loopback address only', () => {
    const address = server.httpServer.address();
    expect(address).toMatchObject({ address: '127.0.0.1', family: 'IPv4' });
  });

  it('answers /health without a token and nothing else', async () => {
    expect(await status('/health')).toBe(200);
    expect(await status('/workstreams')).toBe(401);
    expect(await status('/settings', {}, 'PATCH')).toBe(401);
    expect(await status('/admin/llm/restart', {}, 'POST')).toBe(401);
    expect(await status('/hooks/session-start', {}, 'POST')).toBe(401);
    expect(await status('/health', {}, 'POST')).toBe(401);
    expect(await status('/nope')).toBe(401);
  });

  it('accepts the token and refuses a wrong one', async () => {
    expect(await status('/workstreams', bearer())).toBe(200);
    expect(await status('/workstreams', { authorization: `Bearer ${'0'.repeat(64)}` })).toBe(401);
    expect(await status('/workstreams', { authorization: token })).toBe(401);
  });

  it('refuses a foreign Host or Origin even with the token', async () => {
    expect(await status('/workstreams', { ...bearer(), host: 'evil.example' })).toBe(403);
    expect(await status('/workstreams', { ...bearer(), host: '127.0.0.1.evil.example' })).toBe(403);
    expect(await status('/health', { host: 'evil.example' })).toBe(403);
    expect(await status('/workstreams', { ...bearer(), origin: 'https://evil.example' })).toBe(403);
    expect(await status('/workstreams', { ...bearer(), origin: 'null' })).toBe(403);
    expect(await status('/workstreams', { ...bearer(), host: `localhost:${port}` })).toBe(200);
    expect(await status('/workstreams', { ...bearer(), origin: 'http://localhost:3000' })).toBe(
      200,
    );
  });

  it.each([
    '/workstreams/demo/events/stream',
    '/events/stream',
  ])('holds the event stream %s to the same rules', async (path) => {
    expect(await upgrade({}, path)).toBe(401);
    expect(await upgrade({ ...bearer(), origin: 'https://evil.example' }, path)).toBe(403);
    expect(await upgrade({ ...bearer(), host: 'evil.example' }, path)).toBe(403);
    expect(await upgrade(bearer(), path)).toBe(101);
  });
});

describe('daemon token file', () => {
  it('is readable by its owner only and survives a restart', () => {
    expect(statSync(tokenPath(home)).mode & 0o777).toBe(0o600);
    expect(readFileSync(tokenPath(home), 'utf8').trim()).toMatch(/^[0-9a-f]{64}$/);
    expect(loadOrCreateToken(home)).toBe(token);
  });

  it('replaces a damaged token', () => {
    writeFileSync(tokenPath(home), 'short\n');
    expect(readToken(home)).toBeNull();
    const fresh = loadOrCreateToken(home);
    expect(fresh).not.toBe(token);
    expect(readToken(home)).toBe(fresh);
  });
});

describe('hook scripts', () => {
  const run = (script: string, dispatchHome: string, env: Record<string, string> = {}) => {
    const child = promisify(execFile)('sh', [join(HOOKS, script)], {
      env: {
        PATH: process.env['PATH'],
        DISPATCH_HOME: dispatchHome,
        DISPATCH_PORT: String(port),
        DISPATCH_WORKSTREAM: 'demo',
        ...env,
      },
    });
    child.child.stdin?.end('{"session_id":"s1"}');
    return child;
  };

  it('record events with the token from the state folder', async () => {
    await run('session-start.sh', home);
    const { events: recorded } = await events.readEvents('demo');
    expect(recorded.map((e) => e.type)).toContain('session_start');
  });

  it('never hand the token to a configured web proxy', async () => {
    const seenByProxy: string[] = [];
    const proxy = createServer((req, res) => {
      seenByProxy.push(req.headers.authorization ?? req.url ?? '');
      res.end();
    });
    await new Promise<void>((done) => proxy.listen(0, '127.0.0.1', done));
    const url = `http://127.0.0.1:${(proxy.address() as { port: number }).port}`;
    try {
      await run('session-start.sh', home, { http_proxy: url, ALL_PROXY: url });
    } finally {
      proxy.close();
    }
    expect(seenByProxy).toEqual([]);
    const { events: recorded } = await events.readEvents('demo');
    expect(recorded.map((e) => e.type)).toContain('session_start');
  });

  it('record nothing without it, say so, and still exit 0', async () => {
    const { stderr } = await run('stop.sh', join(home, 'elsewhere'));
    expect(stderr).toContain('unreachable or refused');
    expect((await events.readEvents('demo')).events).toEqual([]);
  });
});

describe('MCP process', () => {
  const saved = { home: process.env['DISPATCH_HOME'], port: process.env['DISPATCH_PORT'] };

  afterEach(() => {
    for (const [name, value] of Object.entries({
      DISPATCH_HOME: saved.home,
      DISPATCH_PORT: saved.port,
    })) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
  });

  async function fileTicket(fetchImpl?: typeof fetch) {
    const mcp = buildMcpServer({
      eventStore: events,
      memoryStore: new MemoryStore(join(home, 'memory')),
      registry,
      skillProposalsStore: proposals,
      interventionQueue: queue,
      ...(fetchImpl ? { fetchImpl } : {}),
    });
    const client = new Client({ name: 'test', version: '0' }, { capabilities: {} });
    const [a, b] = InMemoryTransport.createLinkedPair();
    await Promise.all([client.connect(a), mcp.connect(b)]);
    const result = await client.callTool({ name: 'file_ticket', arguments: { title: 'T' } });
    await client.close();
    return result;
  }

  it('gets through with the token it finds in the state folder', async () => {
    process.env['DISPATCH_HOME'] = home;
    process.env['DISPATCH_PORT'] = String(port);
    const result = await fileTicket();
    expect(result.isError).not.toBe(true);
    expect(tracker.createdIssues().map((i) => i.title)).toEqual(['T']);
  });

  it('calls the port the daemon listens on when none is set', async () => {
    process.env['DISPATCH_HOME'] = home;
    delete process.env['DISPATCH_PORT'];
    const urls: string[] = [];
    await fileTicket((async (url: string | URL) => {
      urls.push(String(url));
      return new Response('{}', { status: 201 });
    }) as typeof fetch);
    expect(urls).toEqual(['http://127.0.0.1:9876/trackers/issues']);
  });
});
