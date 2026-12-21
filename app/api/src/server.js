'use strict';

const express = require('express');
const { Pool } = require('pg');
const client = require('prom-client');

const PORT = parseInt(process.env.PORT || '8080', 10);
const STARTED_AT = Date.now();

const register = new client.Registry();
client.collectDefaultMetrics({ register, prefix: 'orderflow_' });

const httpRequests = new client.Counter({
  name: 'orderflow_http_requests_total',
  help: 'HTTP requests handled, by method, route and status code',
  labelNames: ['method', 'route', 'status'],
  registers: [register],
});

const httpDuration = new client.Histogram({
  name: 'orderflow_http_request_duration_seconds',
  help: 'HTTP request latency in seconds',
  labelNames: ['method', 'route', 'status'],
  buckets: [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5],
  registers: [register],
});

const jobsSubmitted = new client.Counter({
  name: 'orderflow_jobs_submitted_total',
  help: 'Jobs accepted by the API',
  registers: [register],
});

const dbUp = new client.Gauge({
  name: 'orderflow_db_up',
  help: '1 when the database answered the last health check, 0 otherwise',
  registers: [register],
});

const pool = new Pool({
  connectionString: process.env.DATABASE_URL,
  max: parseInt(process.env.PG_POOL_MAX || '5', 10),
  idleTimeoutMillis: 10000,
  connectionTimeoutMillis: 3000,
});

pool.on('error', (err) => {
  console.error(JSON.stringify({ level: 'error', msg: 'idle pg client error', error: err.message }));
});

async function migrate() {
  await pool.query(`
    CREATE TABLE IF NOT EXISTS jobs (
      id          bigserial PRIMARY KEY,
      payload     text        NOT NULL,
      iterations  integer     NOT NULL,
      status      text        NOT NULL DEFAULT 'queued',
      result      text,
      worker      text,
      attempts    integer     NOT NULL DEFAULT 0,
      created_at  timestamptz NOT NULL DEFAULT now(),
      started_at  timestamptz,
      finished_at timestamptz
    )
  `);
  await pool.query(`CREATE INDEX IF NOT EXISTS jobs_status_created_idx ON jobs (status, created_at)`);
}

async function waitForDb(attempts = 60, delayMs = 2000) {
  for (let i = 1; i <= attempts; i += 1) {
    try {
      await pool.query('SELECT 1');
      dbUp.set(1);
      return;
    } catch (err) {
      dbUp.set(0);
      console.log(JSON.stringify({ level: 'warn', msg: 'database not ready yet', attempt: i, error: err.message }));
      await new Promise((r) => setTimeout(r, delayMs));
    }
  }
  throw new Error('database did not become reachable in time');
}

const app = express();
app.disable('x-powered-by');
app.use(express.json({ limit: '64kb' }));

app.use((req, res, next) => {
  const end = httpDuration.startTimer();
  res.on('finish', () => {
    const labels = {
      method: req.method,
      route: req.route ? req.route.path : req.path,
      status: String(res.statusCode),
    };
    httpRequests.inc(labels);
    end(labels);
  });
  next();
});

app.get('/healthz', (req, res) => {
  res.json({ status: 'ok', uptimeSeconds: Math.round((Date.now() - STARTED_AT) / 1000) });
});

app.get('/readyz', async (req, res) => {
  try {
    await pool.query('SELECT 1');
    dbUp.set(1);
    res.json({ status: 'ready' });
  } catch (err) {
    dbUp.set(0);
    res.status(503).json({ status: 'not-ready', error: 'database unreachable' });
  }
});

app.get('/metrics', async (req, res) => {
  res.set('Content-Type', register.contentType);
  res.end(await register.metrics());
});

app.post('/api/jobs', async (req, res, next) => {
  try {
    const body = req.body || {};
    if (typeof body.payload !== 'string' || body.payload.length === 0) {
      return res.status(400).json({ error: 'payload (non-empty string) is required' });
    }
    const iterations = Math.min(Math.max(parseInt(body.iterations, 10) || 20000, 1000), 500000);
    const out = await pool.query(
      'INSERT INTO jobs (payload, iterations) VALUES ($1, $2) RETURNING id, status, created_at',
      [body.payload, iterations],
    );
    jobsSubmitted.inc();
    return res.status(202).json(out.rows[0]);
  } catch (err) {
    return next(err);
  }
});

app.get('/api/jobs', async (req, res, next) => {
  try {
    const limit = Math.min(parseInt(req.query.limit, 10) || 20, 100);
    const out = await pool.query(
      'SELECT id, status, iterations, worker, created_at, finished_at FROM jobs ORDER BY id DESC LIMIT $1',
      [limit],
    );
    return res.json({ count: out.rowCount, jobs: out.rows });
  } catch (err) {
    return next(err);
  }
});

app.get('/api/jobs/:id', async (req, res, next) => {
  try {
    const out = await pool.query('SELECT * FROM jobs WHERE id = $1', [req.params.id]);
    if (out.rowCount === 0) return res.status(404).json({ error: 'job not found' });
    return res.json(out.rows[0]);
  } catch (err) {
    return next(err);
  }
});

app.get('/api/stats', async (req, res, next) => {
  try {
    const out = await pool.query('SELECT status, count(*)::int AS count FROM jobs GROUP BY status ORDER BY status');
    const total = out.rows.reduce((acc, r) => acc + r.count, 0);
    return res.json({ total, byStatus: out.rows });
  } catch (err) {
    return next(err);
  }
});

// CPU-bound endpoint. Deliberately synchronous so the load test drives CPU
// usage up and the HorizontalPodAutoscaler has something to react to.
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

// Deliberate fault endpoint. It exists so the alerting path can be exercised
// for real (the OrderflowHighErrorRate rule) instead of being taken on faith.
app.get('/api/boom', (req, res) => {
  res.status(500).json({ error: 'deliberate failure for alert testing' });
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
    try {
      await pool.end();
    } catch (err) {
      console.error(JSON.stringify({ level: 'error', msg: 'pool close failed', error: err.message }));
    }
    process.exit(0);
  });
  setTimeout(() => process.exit(1), 15000).unref();
}

process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));

(async () => {
  try {
    await waitForDb();
    await migrate();
    console.log(JSON.stringify({ level: 'info', msg: 'schema ready' }));
  } catch (err) {
    console.error(JSON.stringify({ level: 'error', msg: 'startup failed', error: err.message }));
    process.exit(1);
  }
})();
