# orderflow

A small task app on Kubernetes, written as plain YAML. A frontend, an API, PostgreSQL and Redis, deployed on a three-node kind cluster.

I built it because my other Kubernetes repo was only manifests that I had never applied. Here I apply them, break things on purpose, and check the recovery. The CI job does the same thing on every push, and it fails if any of the checks below does not actually happen.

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
platform/namespace.yaml  the namespace, with Pod Security labels
gitops/application.yaml  the ArgoCD Application that deploys the chart from this repo
.yamllint.yaml           the YAML lint rules
.github/workflows/ci.yml validate, prove, scan, publish
```

The API keeps tasks in PostgreSQL and caches the list in Redis for 30 seconds. Every write clears the cache, so the second read comes from Redis and the first one does not.

## Running it

Needs Docker, kind and kubectl. No Helm.

```bash
make lint     # helm lint, then validate the rendered chart against the schema
make up       # build images, create the cluster, install add-ons, helm install
make proof    # the checks below, transcript in docs/proof/
make down
```

The database Secret is not in the repository. `make up` and `make proof` call `scripts/create-secret.sh`, which generates a random password and applies it with kubectl, so the cluster holds the only copy. To rotate it, run the script again. To bring your own: `POSTGRES_PASSWORD=... ./scripts/create-secret.sh`.

The kind port mapping from host port 80 does not answer in every environment, so after `make up` reach it through the controller:

```bash
kubectl -n ingress-nginx port-forward svc/ingress-nginx-controller 18080:80 &
curl -s -H 'Host: orderflow.local' http://localhost:18080/healthz
```

## What the proof run checks

Each step asserts the result and exits non-zero if it did not happen.

1. the frontend serves, the API writes to PostgreSQL, and the second read comes from Redis
2. kill an API pod while a request loop runs through the Ingress, and count the failures
3. delete the PostgreSQL pod and check the task rows are still there afterwards, on the same PVC
4. one test pod in another namespace: the API accepts the connection, PostgreSQL refuses it
5. CPU load, and the HPA scales the API past two replicas
6. deploy an image tag that does not exist, the rollout stalls, roll it back, the API is healthy
7. the janitor deletes a finished pod, and is denied deployments and secrets; the API identity has no permissions at all
8. run the backup CronJob, truncate the table, apply the restore Job, and check the row comes back
9. a pod that asks for no resources gets the LimitRange defaults, and a pod asking for 2 CPUs is refused

<!-- PROOF:START -->
Run: https://github.com/AhmedBahaa244/k8s-gitops-platform/actions/runs/50783237647 (21 December 2026, 10:44 UTC)

The job builds the images, creates a three-node kind cluster, installs metrics-server and ingress-nginx, installs the chart with Helm, then runs the checks. Each line below is a `[PASS]` from that run, with the numbers it printed:

```
[PASS] the frontend served, the API wrote to Postgres and the second read came from Redis
       first read: source=database, 3 tasks; second read: source=cache, 3 tasks

[PASS] the replacement pod became Ready and the API answered every request during the swap
       requests during replacement: ok=60 failed=0

[PASS] the StatefulSet pod came back on the same PVC with all 3 tasks still there
       tasks before: 3 / tasks after: 3, pvc data-postgres-0 Bound

[PASS] same pod, same moment: the API accepted the connection and PostgreSQL refused it
       api: ALLOWED / postgres: BLOCKED

[PASS] the HPA scaled the API deployment to 6 replicas
       cpu target 60% of a 100m request, maxReplicas 6

[PASS] the bad image stalled the rollout, the rollback restored the previous version and the API is healthy
       image tag does-not-exist, rollout status timed out, rollout undo, /healthz 200

[PASS] the janitor deleted a finished pod and is denied deployments and secrets; the API identity has no permissions
       janitor delete pods: yes / delete deployments: no / get secrets: no / api list pods: no

[PASS] the CronJob wrote a dump, the table was wiped, and the restore Job brought the rows back
       latest.dump 2859 bytes, TRUNCATE TABLE, count 0, restore, count 4,
       rows named survives-a-restore after restore: 1

[PASS] the LimitRange filled in 100m/300m for a pod that asked for nothing, and a 2 CPU pod was refused
       resources on a pod that asked for none: 100m/300m
       Error from server (Forbidden): maximum cpu usage per Container is 1, but limit is 2
```

The same run also lints the YAML and scans both images with Trivy. The scan gate found three CRITICAL vulnerabilities with fixes in the frontend image (alpine 3.21: brotli and openssl), the base was moved to nginx 1.31 on alpine 3.24, and the next run reported `CRITICAL: 0` for both images - api 3 HIGH, frontend 9 HIGH, none of them fixable upstream yet.

The full transcript is the `proof-transcript` artifact on that run, and it is printed in the job summary. It is also in the repository under `docs/proof/` when you run `make proof` yourself.

What the run does not prove: anything on a managed cluster, anything about TLS or external DNS, and anything about running more than one PostgreSQL instance. Those are in the list below.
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

**The restore Job is not installed.** It lives in the chart behind `restore.enabled: false`, so a normal install never puts a restore in the cluster. You render that one file when you need it, which is also what the proof does after wiping the table. A suspended Job would have worked too, except ArgoCD reads a suspended resource as the health of the whole Application.

## What it does not do

- No EKS or any managed control plane. kind is a real API server and real kubelets, but it is one machine pretending to be three.
- No TLS, no external DNS, no cloud load balancer.
- The database Secret is created by a script and lives only in the cluster. That is better than committing it, but it is still a plain Kubernetes Secret in etcd: no external secret manager, no rotation policy.
- One PostgreSQL instance. No replication, no point-in-time recovery.
- No monitoring stack yet. Prometheus and Grafana are the next phase.
- ArgoCD is installed into a kind cluster in CI. Nothing here runs against a real cluster with a real Git remote you control, and there is no multi-environment promotion.
- Redis is a cache with no persistence. Losing it costs one extra database read.

MIT
