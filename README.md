# orderflow

A small task app on Kubernetes. A frontend, an API, PostgreSQL and Redis on a three-node kind cluster, deployed by Helm, kept in sync by ArgoCD, watched by Prometheus, served over TLS, and backed up outside the cluster.

I built it because my other Kubernetes repo was only manifests that I had never applied. Here I apply them, break things on purpose, and check the recovery. The CI does the same thing on every push: six check jobs, and each one fails if the thing it claims to prove did not happen. A seventh job builds the images and publishes them, but only after the six are green.

The Arabic walkthrough is in [docs/guide-ar.md](docs/guide-ar.md): phase by phase, why each resource exists, what happens underneath, and the interview questions it invites.

## What is in it

```
chart/orderflow/
  Chart.yaml             chart metadata
  values.yaml            defaults: images, replicas, resources, autoscaling, backup
  values-kind.yaml       the local kind overrides
  templates/
    configmap.yaml       app settings (the Secret is not here, see below)
    postgres.yaml        headless Service, StatefulSet, volumeClaimTemplate
    redis.yaml           Service and Deployment (cache, not a source of truth)
    api.yaml             Service and Deployment, 2 replicas, probes, resources
    frontend.yaml        Service and Deployment, nginx serving one page
    ingress.yaml         /api to the API, / to the frontend
    security.yaml        ServiceAccounts, Role, RoleBinding, NetworkPolicies
    hpa.yaml             HorizontalPodAutoscaler on CPU
    pdb.yaml             PodDisruptionBudgets
    janitor.yaml         CronJob that deletes finished pods
    backup.yaml          backup PVC and the pg_dump CronJob
    restore-job.yaml     the restore Job, rendered on purpose, not installed
    policy.yaml          ResourceQuota and LimitRange
    metrics-service.yaml the Service Prometheus scrapes, readiness or not
platform/namespace.yaml  the namespace, with Pod Security labels
platform/monitoring/     kube-prometheus-stack values, ServiceMonitor, alert rules, dashboard
platform/cert-manager/   the ClusterIssuer that issues the ingress certificate
gitops/application.yaml  the ArgoCD Application that deploys the chart from this repo
scripts/                 up, proof, gitops-proof, monitoring-proof, durability-proof, backup-offsite
.yamllint.yaml           the YAML lint rules
.github/workflows/ci.yml validate, proof, scan, gitops, monitoring, durability, publish
```

The API keeps tasks in PostgreSQL and caches the list in Redis for 30 seconds. Every write clears the cache, so the second read comes from Redis and the first one does not.

## The Helm chart and its values

The chart is the source of truth: every object in the tree above is a template
plus a value, so `helm template` shows exactly what will be applied and a second
environment is a values file, not a copy of the YAML.

Values are layered, later wins: `chart/orderflow/values.yaml` (every key, the
defaults), then `chart/orderflow/values-kind.yaml` (what a local kind cluster
needs), then `--set` on the command line, which is how the CI job points at the
images it has just built.

| Value | What it changes |
| --- | --- |
| `images.api`, `images.frontend` | our two images: repository, tag, optional digest, pull policy |
| `images.postgres`, `images.redis`, `images.kubectl`, `images.busybox` | third-party images, pinned by digest |
| `api.replicas`, `api.port`, `api.resources`, `api.probe.*` | the API Deployment, its resources and its probe timings |
| `frontend.replicas`, `frontend.port`, `frontend.resources` | the nginx Deployment |
| `redis.replicas`, `redis.port`, `redis.resources` | the cache Deployment and its Service |
| `postgres.port`, `postgres.storage`, `postgres.storageClassName`, `postgres.resources` | the StatefulSet, the volume claim template and the storage class it asks for |
| `app.cacheTtlSeconds`, `app.database`, `app.user` | the ConfigMap the API reads |
| `ingress.enabled`, `ingress.className`, `ingress.host` | the Ingress and its host rule |
| `ingress.tls.enabled`, `ingress.tls.secretName`, `ingress.tls.clusterIssuer` | the cert-manager annotation and the Secret it fills |
| `autoscaling.enabled`, `autoscaling.minReplicas`, `autoscaling.maxReplicas`, `autoscaling.targetCPUUtilizationPercentage` | the HPA |
| `podDisruptionBudget.enabled`, `podDisruptionBudget.minAvailable` | the two PDBs |
| `networkPolicy.enabled` | the default-deny policies and the allow rules with them |
| `janitor.enabled`, `janitor.schedule` | the pod-janitor CronJob |
| `backup.enabled`, `backup.schedule`, `backup.storage` | the dump PVC and the `pg_dump` CronJob |
| `restore.enabled` | renders the restore Job; false in every normal install |
| `quota.enabled`, `quota.hard` | the ResourceQuota |
| `limits.enabled`, `limits.defaultRequest`, `limits.default`, `limits.max` | the LimitRange |
| `metrics.enabled` | the Service Prometheus scrapes |

Two things are deliberately outside the chart. The database Secret is created by
`scripts/create-secret.sh` and lives only in the cluster, so an install can never
write a password into git. The ServiceMonitor is in `platform/monitoring`,
because it needs the Prometheus Operator CRDs and the chart has to install on a
cluster that does not have them.

Reading the chart without a cluster:

```bash
make template      # helm template with the kind values, to stdout
helm lint chart/orderflow --strict
helm template orderflow chart/orderflow -f chart/orderflow/values-kind.yaml \
  --show-only templates/restore-job.yaml --set restore.enabled=true
```

`--show-only` renders one object at a time, which is also how the restore Job is
produced when you need it.

## Running it

Needs Docker, kind, kubectl and Helm.

```bash
make lint              # helm lint, then validate the rendered chart against the schema
make up                # build images, create the cluster, install add-ons, helm install
make proof             # the checks below, transcript in docs/proof/
make gitops-proof      # install ArgoCD, let it deploy, delete a Service by hand
make monitoring-proof  # Prometheus, Grafana, Alertmanager, and an alert that fires
make durability-proof  # cert-manager TLS and a backup that leaves the cluster
make down
```

The database Secret is not in the repository. `make up` and `make proof` call `scripts/create-secret.sh`, which generates a random password and applies it with kubectl, so the cluster holds the only copy. To rotate it, run the script again. To bring your own: `POSTGRES_PASSWORD=... ./scripts/create-secret.sh`.

The cluster does not publish host ports; on a shared machine they are often taken. Reach the ingress controller through a port-forward instead:

```bash
kubectl -n ingress-nginx port-forward svc/ingress-nginx-controller 18080:80 &
curl -s -H 'Host: orderflow.local' http://localhost:18080/healthz
```

## What the CI proves

Six check jobs. Each one asserts its result and exits non-zero if it did not happen. The seventh job builds and publishes the images once all six are green.

**Validate** lints the YAML, lints the chart, renders it, checks the rendered output against the Kubernetes schema, refuses a Secret manifest in git, and syntax-checks the scripts and the API.

**Real cluster proof** builds the images, creates a three-node kind cluster, installs metrics-server and ingress-nginx, installs the chart, then:

1. the frontend serves, the API writes to PostgreSQL, and the second read comes from Redis
2. kill an API pod while a request loop runs through the Ingress, and count the failures
3. delete the PostgreSQL pod and check the task rows are still there afterwards, on the same PVC
4. one test pod in another namespace: the API accepts the connection, PostgreSQL refuses it
5. CPU load, and the HPA scales the API past two replicas
6. deploy an image tag that does not exist, the rollout stalls, roll it back, the API is healthy
7. the janitor deletes a finished pod, and is denied deployments and secrets; the API identity has no permissions at all
8. run the backup CronJob, truncate the table, apply the restore Job, and check the row comes back
9. a pod that asks for no resources gets the LimitRange defaults, and a pod asking for 2 CPUs is refused

**Image scan** builds both images and runs Trivy against them, and fails on a CRITICAL vulnerability that has a fix available.

**GitOps proof** installs ArgoCD, hands it `gitops/application.yaml`, waits for it to report the application Synced and Healthy, checks the API ArgoCD deployed answers, then deletes the `api` Service by hand and waits for ArgoCD to put it back.

**Monitoring proof** installs kube-prometheus-stack, applies the ServiceMonitor, the alert rules and the dashboard, checks Prometheus scrapes both API pods and Grafana serves the dashboard from the ConfigMap, then stops PostgreSQL, sends failing writes at an API pod, waits for `OrderflowApiHighErrorRate` to fire and reach Alertmanager, and waits for it to resolve once the database is back.

**TLS and backup proof** installs cert-manager, applies the ClusterIssuer, turns TLS on for the Ingress, waits for the Certificate, and validates the served certificate with `curl --cacert`. Then it takes four dumps out of the cluster, prunes to three, and restores the newest into a database that did not exist, looking for the row it wrote before the dump.

<!-- PROOF:START -->
Run: https://github.com/AhmedBahaa244/k8s-gitops-platform/actions/runs/50855359238 (21 December 2026, 17:22 UTC). Seven jobs, all green. Each block below is the `[PASS]` output of that job, with the numbers it printed.

Real cluster proof:

```
[PASS] the frontend served, the API wrote to Postgres and the second read came from Redis
[PASS] the replacement pod became Ready and the API answered every request during the swap
       requests during replacement: ok=60 failed=0
[PASS] the StatefulSet pod came back on the same PVC with all 3 tasks still there
       tasks before: 3 / tasks after: 3
[PASS] same pod, same moment: the API accepted the connection and PostgreSQL refused it
       api: ALLOWED / postgres: BLOCKED
[PASS] the HPA scaled the API deployment to 6 replicas
[PASS] the bad image stalled the rollout, the rollback restored the previous version and the API is healthy
[PASS] the janitor deleted a finished pod and is denied deployments and secrets; the API identity has no permissions
       janitor delete pods: yes / delete deployments: no / get secrets: no
[PASS] the CronJob wrote a dump, the table was wiped, and the restore Job brought the rows back
       latest.dump 2860 bytes, TRUNCATE TABLE, count 0, restore, rows named survives-a-restore: 1
[PASS] the LimitRange filled in 100m/300m for a pod that asked for nothing, and a 2 CPU pod was refused
       Error from server (Forbidden): maximum cpu usage per Container is 1, but limit is 2
```

GitOps proof:

```
[PASS] ArgoCD synced the chart from git and reports the application Healthy
       t+75s sync=Synced health=Healthy
[PASS] the HPA reads CPU at 1% of target, so the metrics API works
[PASS] the API that ArgoCD deployed served a request
       {"id":"1","title":"deployed-by-argocd"}
[PASS] ArgoCD recreated a resource that was deleted by hand
       service "api" deleted -> NotFound -> t+15s: recreated
```

Monitoring proof:

```
[PASS] Prometheus, Alertmanager and Grafana are running
[PASS] Prometheus scrapes 2 API pods and holds the API's own metrics
[PASS] Grafana renders the dashboard and its datasource answers with live data
       dashboard: orderflow API, panels: 4, datasource: prometheus, series through Grafana: 2
[PASS] the alert fired and reached Alertmanager while the database was down
       t+110s rule state: firing, 1 active alert in Alertmanager
[PASS] the alert resolved once the database was back
```

TLS and backup proof:

```
[PASS] cert-manager is running
[PASS] cert-manager issued the certificate from a ClusterIssuer and wrote it to the ingress Secret
       DNS:orderflow.local
[PASS] HTTPS validates against the CA cert-manager issued, and plain HTTP redirects to it
       plain HTTP on the same ingress: 308 -> https://orderflow.local/healthz
[PASS] four dumps left the cluster and retention kept the newest three
       2818 bytes each, 22 TOC entries, 298 to 321 ms per dump, kept the newest 3 of 4
[PASS] the off-cluster dump restored into a scratch database, with the time it took printed above
       restored 1 rows, 1 of them written before the dump, in 161 ms
```

Image scan: `orderflow/api:scan` 22 HIGH, 0 CRITICAL; `orderflow/frontend:scan` 9 HIGH, 0 CRITICAL. The job fails on a CRITICAL that has a fix.

Every transcript is an artifact on that run (`proof-transcript`, `gitops-transcript`, `monitoring-transcript`, `durability-transcript`) and is printed in the job summary. The `make` targets write the same files under `docs/proof/` when you run them yourself.

What the run does not prove: anything on a managed cluster, a certificate from a public CA, a backup that reaches object storage, or a restore that meets a real RTO. Those are in the list below.
<!-- PROOF:END -->

## Things worth knowing

**StatefulSet for PostgreSQL, Deployment for everything else.** The database needs a stable name and its own volume that survives rescheduling. `volumeClaimTemplates` creates `data-postgres-0` and the pod comes back attached to it.

**Liveness is not readiness.** `/healthz` says the process is alive. `/readyz` says PostgreSQL and Redis answer. When a dependency goes away the pods leave the Service endpoints instead of all restarting, because a restart does not fix someone else's outage.

**`preStop: sleep 5` plus a 30 second grace period.** The endpoint is removed from the Service before the process stops listening, so a killed pod does not drop requests. The proof counts the failures instead of assuming.

**NetworkPolicy needs the default deny.** Without a deny-all policy in the namespace, the allow rules are decoration. With it, the API is reachable only from the ingress controller and PostgreSQL only from the API pods.

**The janitor is the only thing with API permissions.** A dedicated ServiceAccount and a Role for pods and jobs in one namespace. The app pods mount no token at all. The proof checks the denials with `kubectl auth can-i`.

**ArgoCD ignores `spec.replicas`.** The HPA owns that field. Without `ignoreDifferences` on `/spec/replicas`, self-heal drags the Deployment back to the git value and the autoscaler pushes it up again, forever. The GitOps job proves the other half: delete a Service by hand and ArgoCD recreates it.

**The chart is the source, not the cluster.** Every object comes from a template plus values, so `helm template` shows exactly what will be applied and a second environment is a values file, not a copy of the YAML.

**Every pod has a ceiling.** A ResourceQuota caps the namespace and a LimitRange fills in defaults and a per-container maximum, so a pod that asks for nothing still gets measurable requests and one that asks for 2 CPUs is refused.

**Third-party images are pinned by digest.** Tags move; digests do not. Our own images stay on a tag because CI builds them and bumps the tag in the same commit.

**The HPA reads requests.** CPU utilisation is a percentage of the request (100m), so the 60% target reacts at about 60m. Padding the requests would make the autoscaler blind.

**The metrics Service ignores readiness.** The `api` Service drops pods that are not Ready, which is right for traffic and wrong for monitoring: a pod whose database is down stops being scraped exactly when its numbers matter. `api-metrics` sets `publishNotReadyAddresses: true`, so Prometheus keeps scraping a sick pod and the alert has something to fire on.

**Two alerts, one symptom and one cause.** `OrderflowApiHighErrorRate` fires when more than a fifth of requests are 5xx. `OrderflowApiDown` fires when the scrape target itself is gone. The first is what users feel, the second is what an operator fixes. Neither filters on the `job` label the Prometheus Operator invents, because that is the usual reason a rule silently never fires.

**The certificate is issued, not pasted.** The Ingress carries `cert-manager.io/cluster-issuer`, so cert-manager creates the Certificate and writes the Secret; nothing is copied by hand and renewal is not a calendar entry. The issuer is self-signed because this cluster has no public DNS to pass an ACME challenge, and the proof validates the served certificate with `--cacert` rather than trusting that a file exists.

**Plain HTTP redirects.** Turning on TLS makes ingress-nginx answer HTTP with a 308 to HTTPS. The proof asserts the redirect and where it points, instead of expecting a 200 that would mean the traffic is still unencrypted.

**The off-cluster dump is the one that survives.** The PVC backup protects against losing a pod. `scripts/backup-offsite.sh` protects against losing the cluster: it streams `pg_dump` out over the API server, checks the file with `pg_restore --list`, keeps the newest three, and restores the newest into a scratch database while timing it. A backup nobody restored is a hypothesis.

**The restore Job is not installed.** It lives in the chart behind `restore.enabled: false`, so a normal install never puts a restore in the cluster. You render that one file when you need it, which is also what the proof does after wiping the table. A suspended Job would have worked too, except ArgoCD reads a suspended resource as the health of the whole Application.

## Backup and restore

Two layers, because they fail differently: the in-cluster dump covers losing a
pod or a table, and the off-cluster dump covers losing the cluster.

### The in-cluster dump

`templates/backup.yaml` installs a 1Gi PVC called `backups` and a CronJob called
`db-backup` that runs `pg_dump --format=custom` into `/backup/latest.dump` on
`backup.schedule` (default `0 2 * * *`), with `concurrencyPolicy: Forbid` so a
slow dump is not overlapped by the next one.

Run it now instead of waiting for 02:00, then check the dump is complete rather
than truncated:

```bash
kubectl -n orderflow create job --from=cronjob/db-backup db-backup-manual
kubectl -n orderflow wait --for=condition=complete job/db-backup-manual --timeout=180s
kubectl -n orderflow logs job/db-backup-manual

kubectl -n orderflow exec statefulset/postgres -- cat /backup/latest.dump > latest.dump
pg_restore --list latest.dump | head
```

### Restoring from it

The restore Job is in the chart behind `restore.enabled: false`, so a normal
install never puts one in the cluster and nothing can restore anything by
accident. Render it, apply it, read what it printed:

```bash
helm template orderflow chart/orderflow -f chart/orderflow/values-kind.yaml \
  --set restore.enabled=true --show-only templates/restore-job.yaml \
  | kubectl apply -f -

kubectl -n orderflow logs -f job/db-restore
kubectl -n orderflow delete job db-restore
```

It truncates `tasks`, restores the data from `/backup/latest.dump` and prints the
row count. It is the same Job the proof job applies after wiping the table, which
is where the line `[PASS] the CronJob wrote a dump, the table was wiped, and the
restore Job brought the rows back` comes from.

### The dump that leaves the cluster

The PVC does not survive the cluster being deleted, so
`scripts/backup-offsite.sh` streams a dump out through the API server:

```bash
scripts/backup-offsite.sh backup           # writes ./backups/orderflow-<timestamp>.dump and reads it back with pg_restore --list
scripts/backup-offsite.sh list             # what is on disk
scripts/backup-offsite.sh prune            # keep the newest KEEP=3
scripts/backup-offsite.sh verify-restore   # restore the newest into a scratch database and time it
```

`OUT_DIR` and `KEEP` are environment variables. `verify-restore` drops and
recreates a database called `orderflow_verify`, restores into it, prints the row
count and the elapsed time, then drops it: a backup nobody restored is a
hypothesis.

In the terms an interview will use, the dump time is the RPO you get if you run
it on a schedule and the restore time is the RTO you can claim for a database this
size. Both are printed by the script rather than estimated, and both belong to
this dump on this cluster.

What this does not do: object storage, encryption at rest, point-in-time
recovery, or a lifecycle policy. Retention is three files in a directory on the
machine that ran the script.

## What it does not do

- No EKS or any managed control plane. kind is a real API server and real kubelets, but it is one machine pretending to be three.
- The certificate is self-signed. There is no public DNS name and no ACME challenge here, so no browser will trust it without the CA file. Swapping the issuer for Let's Encrypt is a two-line change, but it is not proven here.
- No external DNS and no cloud load balancer.
- The off-cluster dump lands on the machine that runs the script, not in object storage. There is no encryption at rest, no off-site copy, and the retention is three files in a directory, not a lifecycle policy.
- The database Secret is created by a script and lives only in the cluster. That is better than committing it, but it is still a plain Kubernetes Secret in etcd: no external secret manager, no rotation policy.
- One PostgreSQL instance. No replication, no point-in-time recovery.
- One Prometheus, one Alertmanager, no long-term metric storage. Losing that pod loses the history. Alertmanager has no receiver configured: the proof reads its API, so in a real cluster this is where Slack or PagerDuty would go.
- ArgoCD is installed into a kind cluster in CI. Nothing here runs against a real cluster with a real Git remote you control, and there is no multi-environment promotion.
- Redis is a cache with no persistence. Losing it costs one extra database read.

MIT
