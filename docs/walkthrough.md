# Walkthrough

Read this top to bottom and you can explain the repository without opening it.

## 1. The application (`app/`)

Two processes, one database. The API accepts work; the worker does it. They scale for different reasons and they fail independently.

**`app/api/src/server.js`**
- `/healthz` returns 200 while the process is alive. That is the liveness probe: three failures and the kubelet restarts the container.
- `/readyz` runs `SELECT 1` against Postgres. That is the readiness probe: a failing pod leaves the Service endpoints but is not restarted. "This pod is broken" and "this pod cannot serve right now" are different problems and need different reactions.
- `/metrics` exposes Prometheus metrics from `prom-client`: request counts and latency by route and status, plus a database-up gauge.
- `POST /api/jobs` inserts a row with status `queued` and returns 202. `GET /api/jobs/:id` returns it.
- `/api/fib?n=32` is CPU-bound on purpose, so the load test creates real CPU pressure for the HPA instead of a made-up number.
- On `SIGTERM` the server stops accepting connections, the pool closes and the process exits. With `preStop: sleep 5` and a 30 second grace period, in-flight requests finish.

**`app/worker/src/worker.js`**
- Claims one job per tick:
  ```sql
  UPDATE jobs SET status='running' ...
   WHERE id = (SELECT id FROM jobs WHERE status='queued'
               ORDER BY created_at FOR UPDATE SKIP LOCKED LIMIT 1)
  RETURNING ...
  ```
  `SKIP LOCKED` makes two replicas polling at the same moment take different rows. No Redis, and the queue stays queryable with SQL.
- Exposes `/metrics` on 9090: jobs processed, job duration, queue depth.

## 2. The chart (`chart/orderflow`)

| Template | Why it exists |
|---|---|
| `templates/api.yaml` | RollingUpdate with `maxUnavailable: 0`, topology spread across nodes, probes, non-root, read-only rootfs. |
| `templates/redis.yaml` | Same hardening. Only the metrics port is exposed. |
| `templates/postgres.yaml` | StatefulSet because it needs a stable identity and its own volume. `PGDATA` points into the PVC; `pg_isready` drives both probes. |
| `templates/hpa.yaml` | CPU target 60% of request, fast scale up, 120 second scale-down window so it does not flap. |
| `templates/pdb.yaml` | `minAvailable: 1` stops a node drain taking every API replica at once. |
| `templates/security.yaml` | Default-deny ingress, then explicit allows. Without the default-deny the allows are decoration. |
| `templates/janitor.yaml` | Deletes finished pods every 15 minutes. The only workload that calls the Kubernetes API. |
| `templates/security.yaml` | Its ServiceAccount, a Role for pods and jobs only, and the binding. |
| `values.yaml` | Everything an environment changes: images, replicas, resources, autoscaling, backup schedule. |

Values are the only place environments differ: `values.yaml` for defaults, `values-kind.yaml` for the local cluster. The Secret is not a template; `scripts/create-secret.sh` creates it.

## 3. The cluster (`platform/`)

`platform/kind-config.yaml` creates one control plane and two workers. Two workers matter: the API spreads across nodes, so replacing a pod is a real scheduling event.

`platform/namespace.yaml` labels the namespace `pod-security.kubernetes.io/enforce: restricted`. A pod that runs as root, keeps capabilities or has no seccomp profile is rejected at admission.

## 4. The proof (`scripts/proof.sh`)

Builds the images, creates the cluster, installs metrics-server and ingress-nginx, installs the chart, then runs six checks. Each one asserts the outcome and exits non-zero if it did not happen: pod kill with zero failed requests, database rows surviving a pod replacement, NetworkPolicy allowing the API and refusing Postgres from another namespace, HPA scaling under CPU load, a stalled rollout and its rollback, and the janitor deleting a pod while being denied deployments and secrets.

## 5. The pipeline (`.github/workflows/ci.yml`)

1. **validate** - yamllint on the workflow, the values files and the rendered output; `helm lint --strict`; kubeconform on every rendered object; a check that no Secret is committed; the JavaScript and shell syntax.
2. **proof** - build the images, create the three-node cluster, install the chart with Helm and run the checks above. The transcript is uploaded as an artifact and printed in the job summary.
3. **scan** - builds both images and runs Trivy. The full HIGH/CRITICAL report is kept as an artifact and in the job summary; the gate fails only on a CRITICAL vulnerability that has a fix, because failing on unfixed base-image CVEs teaches a team to ignore the check.
4. **publish** - on `main` only, after proof and scan: build and push the images to GHCR tagged with the commit SHA, then commit the new tag into `chart/orderflow/values.yaml`.

## 6. How to check it yourself

```bash
make lint     # chart lints, renders and validates against the API schema
make up       # real cluster, real pods
make proof    # transcript lands in docs/proof/
```

Every claim in the README points at a line of that transcript.
