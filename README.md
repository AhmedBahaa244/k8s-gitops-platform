# orderflow

A small job platform on Kubernetes. You post a job to an HTTP API, a worker picks it up and hashes it, and the result goes back into Postgres. It runs on a three-node kind cluster and is installed with Helm.

I built it because my other Kubernetes repo was only manifests and I had never actually run them. This one I run, break and fix, and the CI job does the same thing on every push.

## What it does

- `api` - Express service. Accepts jobs, serves results, exposes `/healthz`, `/readyz` and Prometheus metrics.
- `worker` - polls Postgres for queued jobs with `FOR UPDATE SKIP LOCKED`, hashes them, writes the result back.
- `postgres` - StatefulSet with a PersistentVolumeClaim.
- `chart/orderflow` - the Helm chart: two Deployments, the StatefulSet, Services, Ingress, HPA, PodDisruptionBudget, NetworkPolicies, and a janitor CronJob with its own ServiceAccount and Role.
- `platform/` - the kind cluster definition and the namespace, with Pod Security `restricted` enforced.
- `scripts/` - `up.sh`, `proof.sh`, `down.sh`.

## Running it

Needs Docker, kind, kubectl and helm.

```
make up       # build images, create the cluster, install metrics-server and ingress-nginx, then the chart
curl -s -H 'Host: orderflow.local' http://localhost/healthz
make proof    # the run that produces docs/proof/*.log
make down
```

It costs nothing. kind runs on your machine, and in CI it runs on a free GitHub runner.

## What I tested

The proof run is not a list of commands that should work. Each step checks the result and fails the job if it did not happen:

1. kill an API pod while a loop of requests runs through the ingress, and count failures
2. delete the Postgres pod and check the job rows are still there afterwards
3. run a pod in another namespace and check it can reach the API but not Postgres
4. drive CPU load and check the HPA scales the API past two replicas
5. deploy an image tag that does not exist, check the rollout stalls, roll back, check the API is healthy
6. run the janitor and check it deletes a finished pod, then check it is denied deployments and secrets

<!-- PROOF:START -->
The proof run has not finished yet. When it does, the transcript and the link to the run go here.
<!-- PROOF:END -->

## Things worth knowing

**The HPA reads requests, not limits.** CPU utilisation is a percentage of the container request (100m), so a target of 60% means a replica scales when it is using about 60m. If the requests were padded the autoscaler would never react.

**`maxUnavailable: 0` on the API rollout.** A new pod has to pass readiness before an old one is removed. Slower rollouts, no dropped requests.

**`preStop: sleep 5` plus `terminationGracePeriodSeconds: 30`.** The endpoint is removed from the Service before the process stops accepting connections, and in-flight requests finish. That is why the pod-kill test sees zero failed requests.

**Pod Security `restricted` on the namespace.** Both workloads run as uid 10001, read-only root filesystem, all capabilities dropped, seccomp `RuntimeDefault`. If I break that, the pod is rejected at admission instead of failing quietly later.

**The janitor is the only thing with API permissions.** It deletes finished pods. Its Role covers pods and jobs only, and the app pods have no permissions at all (`automountServiceAccountToken: false`). The proof run checks the denials with `kubectl auth can-i`, not by reading the YAML.

**The image tag is a commit SHA.** CI builds both images, pushes them to GHCR and commits the new tag into `values.yaml`. That commit is the deployment.

## What it does not do

- No EKS or any managed control plane. kind is a real API server and real kubelets, but it is one machine pretending to be three.
- No TLS, no external DNS, no cloud load balancer.
- The Postgres password is a Kubernetes Secret built from a Helm value. Fine for a lab, wrong for production.
- One Postgres instance. No replication, no backups.
- No GitOps and no monitoring stack. I have not studied ArgoCD or Prometheus yet, so they are not here rather than half-done.
- The worker does not autoscale. Replicas are set by hand, not by queue depth.

## Layout

```
app/api, app/worker      the two workloads
chart/orderflow          Helm chart
platform/                kind config and the namespace with Pod Security labels
scripts/                 up, proof, down
docs/walkthrough.md      what each file does and why
docs/interview-notes.md  questions this project invites
```

MIT
