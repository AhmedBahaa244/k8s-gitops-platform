# Walkthrough: what every piece does and why

Read this top to bottom and you can explain the repository without opening it.

## 1. The application (`app/`)

Two processes, one database. The API accepts work; the worker does it. Splitting them is the whole
point: they scale for different reasons and fail independently.

**`app/api/src/server.js`**
- `/healthz` returns 200 whenever the process is alive. Kubernetes uses it as a liveness probe: if it
  fails three times, the kubelet restarts the container.
- `/readyz` runs `SELECT 1` against Postgres. Readiness probe: a failing pod is removed from the
  Service endpoints but is not restarted. That is the difference between "this pod is broken" and
  "this pod cannot serve right now".
- `/metrics` exposes Prometheus metrics from `prom-client`: request counts and latency histograms
  labelled by route and status, plus a `orderflow_db_up` gauge.
- `POST /api/jobs` inserts a row with status `queued` and returns 202. `GET /api/jobs/:id` returns it.
- `/api/fib?n=32` is intentionally CPU-bound. It exists so the load test creates real CPU pressure for
  the HPA instead of a fake metric.
- On `SIGTERM` the HTTP server stops accepting connections, the pool closes, and the process exits.
  Combined with `preStop: sleep 5` and `terminationGracePeriodSeconds: 30`, an in-flight request
  finishes instead of being cut off.

**`app/worker/src/worker.js`**
- Claims exactly one job per tick:
  ```sql
  UPDATE jobs SET status='running' ...
   WHERE id = (SELECT id FROM jobs WHERE status='queued'
               ORDER BY created_at FOR UPDATE SKIP LOCKED LIMIT 1)
  RETURNING ...
  ```
  `SKIP LOCKED` means two replicas polling at the same instant take different rows. This is the
  standard Postgres queue pattern; it removes the need for Redis and keeps the queue queryable.
- Exposes its own `/metrics` on 9090: jobs processed, job duration histogram, queue depth gauge.

## 2. The chart (`chart/orderflow`)

| Template | Why it exists |
|---|---|
| `api-deployment.yaml` | RollingUpdate with `maxUnavailable: 0`: a new pod must be Ready before an old one goes. Topology spread across nodes so one node loss cannot take the whole API down. |
| `worker-deployment.yaml` | Same hardening, no Service exposure except metrics. |
| `postgres-statefulset.yaml` | StatefulSet because it needs a stable identity and its own volume. `PGDATA` points into the mounted PVC; `pg_isready` drives both probes. |
| `hpa.yaml` | CPU target 60% of request, scale up fast (0s stabilisation), scale down slowly (120s) so it does not flap. |
| `pdb.yaml` | `minAvailable: 1` blocks a node drain that would take every API replica at once. |
| `networkpolicy.yaml` | Default-deny ingress, then explicit allows. Without the default-deny the allows are decorative. |
| `servicemonitor.yaml` | Tells Prometheus Operator to scrape the API and worker. |
| `prometheusrule.yaml` | Three real alerts: API has no scrapeable endpoints, 5xx above 5%, queue depth above 50 for 5 minutes. |
| `secret.yaml` | Postgres password and the assembled `DATABASE_URL`. Lab-grade; see "what this is not" in the README. |

Values are the only place environments differ. Templates contain no environment logic.

## 3. The cluster (`platform/`)

`kind-config.yaml` creates one control plane and **two** workers. Two workers matter: the API spreads
across nodes, so killing a pod and replacing it is a real scheduling event, and the topology spread
constraint is actually satisfiable.

`namespace.yaml` labels the namespace `pod-security.kubernetes.io/enforce: restricted`. This is the
strictest built-in Pod Security profile: non-root, no privilege escalation, all capabilities dropped,
seccomp `RuntimeDefault`. Both workloads satisfy it, and the chart is written so they keep satisfying
it.

## 4. GitOps (`gitops/`)

`bootstrap/root-app.yaml` is the only object applied by hand. It points ArgoCD at `gitops/apps/`, so
every Application file added there becomes managed automatically (app-of-apps).

`apps/orderflow.yaml` points at the chart in the same repository. Two details that matter:

- `ignoreDifferences` on `/spec/replicas`: the HPA owns the replica count. Without it, self-heal and
  the HPA fight and the deployment flaps.
- `managedNamespaceMetadata`: ArgoCD creates the namespace with the Pod Security labels, so a fresh
  cluster cannot end up with an unlabelled namespace.

## 5. The pipeline (`.github/workflows/ci.yml`)

1. **validate** — `helm lint --strict`, render the chart, validate every object against the Kubernetes
   API schema with kubeconform, check the JavaScript and shell syntax.
2. **proof** — build the images, create the three-node kind cluster, install metrics-server and
   ingress-nginx, `helm install`, then run the failure scenarios in `scripts/proof.sh`. The script
   exits non-zero if a claim did not happen.
3. **gitops** — install ArgoCD, apply the root app, wait for `Synced/Healthy`, delete a Service by hand
   and prove ArgoCD recreates it.
4. **publish** — on `main` only: build and push images to GHCR tagged with the commit SHA, then commit
   the new tag into `chart/orderflow/values.yaml`. That commit is the deployment: ArgoCD sees the diff
   and rolls it out. No `kubectl apply` from CI.

## 6. How to verify any of it yourself

```bash
make lint     # chart lints, renders and validates against the API schema
make up       # real cluster, real pods
make proof    # the transcript is written to docs/proof/
```

Every claim in the README points at a line of that transcript.
