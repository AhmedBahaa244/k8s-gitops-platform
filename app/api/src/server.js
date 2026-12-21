'use strict';

const express = require('express');
const { Pool } = require('pg');
const { createClient } = require('redis');

const PORT = parseInt(process.env.PORT || '8080', 10);
const CACHE_TTL_SECONDS = parseInt(process.env.CACHE_TTL_SECONDS || '30', 10);
const CACHE_KEY = 'tasks:list';

const pool = new Pool({
  connectionString: process.env.DATABASE_URL,
  max: 5,
  idleTimeoutMillis: 10000,
  connectionTimeoutMillis: 3000,
});

const redis = createClient({ url: process.env.REDIS_URL });
redis.on('error', (err) => {
  console.error(JSON.stringify({ level: 'error', msg: 'redis error', error: err.message }));
});

pool.on('error', (err) => {
  console.error(JSON.stringify({ level: 'error', msg: 'idle pg client error', error: err.message }));
});

async function migrate() {
  await pool.query(`
    CREATE TABLE IF NOT EXISTS tasks (
      id         bigserial PRIMARY KEY,
      title      text        NOT NULL,
      done       boolean     NOT NULL DEFAULT false,
      created_at timestamptz NOT NULL DEFAULT now()
    )
  `);
}

// Retries forever and stays unready while a dependency is down. Exiting would
// turn a database restart into a crash loop, and readiness is what should take
// this pod out of the Service, not a restart.
async function waitForDependencies(delayMs = 2000) {
  for (let attempt = 1; ; attempt += 1) {
    try {
      await pool.query('SELECT 1');
      if (!redis.isOpen) await redis.connect();
      await redis.ping();
      return;
    } catch (err) {
      if (attempt === 1 || attempt % 15 === 0) {
        console.log(JSON.stringify({ level: 'warn', msg: 'dependency not ready, still trying', attempt, error: err.message }));
      }
      await new Promise((r) => setTimeout(r, delayMs));
    }
  }
}

async function invalidateCache() {
  try {
    await redis.del(CACHE_KEY);
  } catch (err) {
    console.error(JSON.stringify({ level: 'warn', msg: 'cache invalidation failed', error: err.message }));
  }
}

const app = express();
app.disable('x-powered-by');
app.use(express.json({ limit: '32kb' }));

// Metrics without a client library. Prometheus scrapes the text format, so a
// counter per route and status plus a duration summary is enough to build the
// dashboard and the alert on. Route names are normalised, never the raw path:
// a label per task id would be one time series per row in the database.
const requestCounters = new Map();
const cacheLookups = { hit: 0, miss: 0 };
let durationSum = 0;
let durationCount = 0;

function routeLabel(req) {
  if (req.path === '/healthz' || req.path === '/readyz') return req.path;
  if (req.path === '/api/tasks') return '/api/tasks';
  if (req.path === '/api/fib') return '/api/fib';
  if (/^\/api\/tasks\/[^/]+$/.test(req.path)) return '/api/tasks/:id';
  return 'other';
}

app.use((req, res, next) => {
  if (req.path === '/metrics') return next();
  const started = process.hrtime.bigint();
  res.on('finish', () => {
    const key = `${req.method}|${routeLabel(req)}|${res.statusCode}`;
    requestCounters.set(key, (requestCounters.get(key) || 0) + 1);
    durationSum += Number(process.hrtime.bigint() - started) / 1e9;
    durationCount += 1;
  });
  return next();
});

app.get('/metrics', (req, res) => {
  const out = [
    '# HELP orderflow_http_requests_total Requests handled, by method, route and status.',
    '# TYPE orderflow_http_requests_total counter',
  ];
  for (const [key, value] of requestCounters) {
    const [method, route, status] = key.split('|');
    out.push(`orderflow_http_requests_total{method="${method}",route="${route}",status="${status}"} ${value}`);
  }
  out.push('# HELP orderflow_http_request_duration_seconds Time spent handling requests.');
  out.push('# TYPE orderflow_http_request_duration_seconds summary');
  out.push(`orderflow_http_request_duration_seconds_sum ${durationSum.toFixed(6)}`);
  out.push(`orderflow_http_request_duration_seconds_count ${durationCount}`);
  out.push('# HELP orderflow_cache_lookups_total Cache lookups on the task list.');
  out.push('# TYPE orderflow_cache_lookups_total counter');
  out.push(`orderflow_cache_lookups_total{result="hit"} ${cacheLookups.hit}`);
  out.push(`orderflow_cache_lookups_total{result="miss"} ${cacheLookups.miss}`);
  out.push('# HELP orderflow_up 1 while the process is answering scrapes.');
  out.push('# TYPE orderflow_up gauge');
  out.push('orderflow_up 1');
  res.set('content-type', 'text/plain; version=0.0.4; charset=utf-8').send(`${out.join('\n')}\n`);
});

app.get('/healthz', (req, res) => res.json({ status: 'ok' }));

// Readiness means "I can serve a request", so both dependencies are checked.
app.get('/readyz', async (req, res) => {
  const checks = { database: 'down', redis: 'down' };
  try {
    await pool.query('SELECT 1');
    checks.database = 'up';
  } catch (err) { /* left as down */ }
  try {
    if (!redis.isOpen) await redis.connect();
    await redis.ping();
    checks.redis = 'up';
  } catch (err) { /* left as down */ }
  const ready = checks.database === 'up' && checks.redis === 'up';
  res.status(ready ? 200 : 503).json({ status: ready ? 'ready' : 'not-ready', checks });
});

app.get('/api/tasks', async (req, res, next) => {
  try {
    const cached = await redis.get(CACHE_KEY).catch(() => null);
    if (cached) {
      cacheLookups.hit += 1;
      return res.json({ source: 'cache', tasks: JSON.parse(cached) });
    }
    cacheLookups.miss += 1;
    const out = await pool.query('SELECT id, title, done, created_at FROM tasks ORDER BY id DESC LIMIT 100');
    await redis.set(CACHE_KEY, JSON.stringify(out.rows), { EX: CACHE_TTL_SECONDS }).catch(() => {});
    return res.json({ source: 'database', tasks: out.rows });
  } catch (err) {
    return next(err);
  }
});

app.post('/api/tasks', async (req, res, next) => {
  try {
    const title = (req.body && req.body.title) || '';
    if (typeof title !== 'string' || title.trim().length === 0) {
      return res.status(400).json({ error: 'title is required' });
    }
    const out = await pool.query(
      'INSERT INTO tasks (title) VALUES ($1) RETURNING id, title, done, created_at',
      [title.trim().slice(0, 200)],
    );
    await invalidateCache();
    return res.status(201).json(out.rows[0]);
  } catch (err) {
    return next(err);
  }
});

app.patch('/api/tasks/:id', async (req, res, next) => {
  try {
    const done = Boolean(req.body && req.body.done);
    const out = await pool.query(
      'UPDATE tasks SET done = $2 WHERE id = $1 RETURNING id, title, done, created_at',
      [req.params.id, done],
    );
    if (out.rowCount === 0) return res.status(404).json({ error: 'task not found' });
    await invalidateCache();
    return res.json(out.rows[0]);
  } catch (err) {
    return next(err);
  }
});

app.delete('/api/tasks/:id', async (req, res, next) => {
  try {
    const out = await pool.query('DELETE FROM tasks WHERE id = $1 RETURNING id', [req.params.id]);
    if (out.rowCount === 0) return res.status(404).json({ error: 'task not found' });
    await invalidateCache();
    return res.status(204).end();
  } catch (err) {
    return next(err);
  }
});

// CPU-bound endpoint. The load test hits this so the HPA has real CPU to react to.
function fib(n) {
  if (n < 2) return n;
  return fib(n - 1) + fib(n - 2);
}

app.get('/api/fib', (req, res) => {
  const n = Math.min(Math.max(parseInt(req.query.n, 10) || 30, 1), 35);
  const started = process.hrtime.bigint();
  const value = fib(n);
  const ms = Number(process.hrtime.bigint() - started) / 1e6;
  res.json({ n, value, computeMs: Math.round(ms) });
});

app.use((req, res) => res.status(404).json({ error: 'not found' }));

app.use((err, req, res, next) => { // eslint-disable-line no-unused-vars
  console.error(JSON.stringify({ level: 'error', msg: 'request failed', path: req.path, error: err.message }));
  res.status(500).json({ error: 'internal error' });
});

let shuttingDown = false;
const server = app.listen(PORT, () => {
  console.log(JSON.stringify({ level: 'info', msg: 'api listening', port: PORT }));
});

async function shutdown(signal) {
  if (shuttingDown) return;
  shuttingDown = true;
  console.log(JSON.stringify({ level: 'info', msg: 'shutting down', signal }));
  server.close(async () => {
    try { await pool.end(); } catch (err) { /* ignore */ }
    try { if (redis.isOpen) await redis.quit(); } catch (err) { /* ignore */ }
    process.exit(0);
  });
  setTimeout(() => process.exit(1), 15000).unref();
}

process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));

(async () => {
  try {
    await waitForDependencies();
    await migrate();
    console.log(JSON.stringify({ level: 'info', msg: 'schema ready' }));
  } catch (err) {
    console.error(JSON.stringify({ level: 'error', msg: 'startup failed', error: err.message }));
    process.exit(1);
  }
})();
