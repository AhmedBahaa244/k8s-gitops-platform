'use strict';

const http = require('http');
const crypto = require('crypto');
const os = require('os');
const { Pool } = require('pg');
const client = require('prom-client');

const METRICS_PORT = parseInt(process.env.METRICS_PORT || '9090', 10);
const POLL_INTERVAL_MS = parseInt(process.env.POLL_INTERVAL_MS || '1000', 10);
const WORKER_ID = `${os.hostname()}`;

const register = new client.Registry();
client.collectDefaultMetrics({ register, prefix: 'orderflow_worker_' });

const jobsProcessed = new client.Counter({
  name: 'orderflow_worker_jobs_processed_total',
  help: 'Jobs processed by this worker',
  labelNames: ['status'],
  registers: [register],
});

const jobDuration = new client.Histogram({
  name: 'orderflow_worker_job_duration_seconds',
  help: 'Time spent processing a job',
  buckets: [0.01, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10],
  registers: [register],
});

const queueDepth = new client.Gauge({
  name: 'orderflow_worker_queue_depth',
  help: 'Jobs waiting in the queue as last observed by this worker',
  registers: [register],
});

const pool = new Pool({
  connectionString: process.env.DATABASE_URL,
  max: 3,
  idleTimeoutMillis: 10000,
  connectionTimeoutMillis: 3000,
});

let running = true;

function hashChain(payload, iterations) {
  let digest = payload;
  for (let i = 0; i < iterations; i += 1) {
    digest = crypto.createHash('sha256').update(digest).digest('hex');
  }
  return digest;
}

async function claimOne() {
  // FOR UPDATE SKIP LOCKED is what lets several worker replicas poll the same
  // table without ever handing the same job to two of them.
  const out = await pool.query(`
    UPDATE jobs
       SET status = 'running', started_at = now(), worker = $1, attempts = attempts + 1
     WHERE id = (
       SELECT id FROM jobs
        WHERE status = 'queued'
        ORDER BY created_at
        FOR UPDATE SKIP LOCKED
        LIMIT 1
     )
     RETURNING id, payload, iterations
  `, [WORKER_ID]);
  return out.rows[0] || null;
}

async function depth() {
  const out = await pool.query("SELECT count(*)::int AS queued FROM jobs WHERE status = 'queued'");
  return out.rows[0].queued;
}

async function tick() {
  const job = await claimOne();
  if (!job) {
    queueDepth.set(await depth());
    return;
  }
  const end = jobDuration.startTimer();
  try {
    const result = hashChain(job.payload, job.iterations);
    await pool.query(
      "UPDATE jobs SET status = 'done', result = $2, finished_at = now() WHERE id = $1",
      [job.id, result],
    );
    jobsProcessed.inc({ status: 'done' });
    console.log(JSON.stringify({ level: 'info', msg: 'job done', id: job.id, iterations: job.iterations }));
  } catch (err) {
    await pool.query(
      "UPDATE jobs SET status = 'failed', finished_at = now() WHERE id = $1",
      [job.id],
    ).catch(() => {});
    jobsProcessed.inc({ status: 'failed' });
    console.error(JSON.stringify({ level: 'error', msg: 'job failed', id: job.id, error: err.message }));
  } finally {
    end();
    queueDepth.set(await depth().catch(() => 0));
  }
}

async function loop() {
  while (running) {
    try {
      await tick();
    } catch (err) {
      console.error(JSON.stringify({ level: 'error', msg: 'poll failed', error: err.message }));
      await new Promise((r) => setTimeout(r, 3000));
    }
    await new Promise((r) => setTimeout(r, POLL_INTERVAL_MS));
  }
}

const metricsServer = http.createServer(async (req, res) => {
  if (req.url === '/metrics') {
    res.setHeader('Content-Type', register.contentType);
    res.end(await register.metrics());
    return;
  }
  if (req.url === '/healthz') {
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify({ status: 'ok', worker: WORKER_ID }));
    return;
  }
  res.statusCode = 404;
  res.end('not found');
});

metricsServer.listen(METRICS_PORT, () => {
  console.log(JSON.stringify({ level: 'info', msg: 'worker metrics listening', port: METRICS_PORT, worker: WORKER_ID }));
});

async function shutdown(signal) {
  if (!running) return;
  running = false;
  console.log(JSON.stringify({ level: 'info', msg: 'shutting down', signal, worker: WORKER_ID }));
  metricsServer.close();
  try {
    await pool.end();
  } catch (err) {
    console.error(JSON.stringify({ level: 'error', msg: 'pool close failed', error: err.message }));
  }
  process.exit(0);
}

process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));

loop().catch((err) => {
  console.error(JSON.stringify({ level: 'error', msg: 'worker loop crashed', error: err.message }));
  process.exit(1);
});
