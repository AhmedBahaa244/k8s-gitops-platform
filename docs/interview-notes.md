# Interview notes

The questions this project invites, answered the way I would answer them out loud.

**Why a StatefulSet for Postgres and a Deployment for the API?**
The API is stateless: any replica can serve any request, so a Deployment with a rolling update is
enough. Postgres needs a stable network identity and its own persistent volume that survives
rescheduling, which is what a StatefulSet with a `volumeClaimTemplates` gives.

**Liveness vs readiness?**
Liveness answers "should this container be restarted". Readiness answers "should this pod receive
traffic". My `/readyz` checks the database; if Postgres blips, pods leave the endpoints and come back
when it recovers, instead of all restarting at once. Restarting does not fix a database outage; it
just adds a cold start to it.

**What does the HPA actually measure?**
CPU utilisation as a percentage of the container's *request*, not its limit. Requests are 100m, target
is 60%, so a replica scales when it is using about 60m. Limits are for throttling and eviction, not
for autoscaling. That is why the requests are set honestly rather than padded.

**Why does the HPA and ArgoCD conflict, and how did you fix it?**
ArgoCD compares live state with Git. Git says `replicas: 2`; the HPA has scaled to 6; ArgoCD
self-heal drags it back to 2, the HPA scales it up again, forever. The fix is
`ignoreDifferences: /spec/replicas` on the Application, which tells ArgoCD that field belongs to
another controller.

**Why `maxUnavailable: 0` on the rolling update?**
Availability over speed. A new pod must pass readiness before an old one is removed, so the Service
never drops below the current replica count. It costs capacity during a rollout and that is the right
trade for an API.

**How does a pod being killed not drop requests?**
Three things together: more than one replica, readiness gating, and a `preStop` sleep of 5 seconds so
the endpoint removal propagates before the process stops listening. `SIGTERM` then drains in-flight
requests. I measured it: a curl loop runs through the ingress while a pod is deleted, and the failure
count stays at zero.

**What does `FOR UPDATE SKIP LOCKED` solve?**
Two workers polling the same table would otherwise claim the same row. `SKIP LOCKED` makes each
transaction skip rows another transaction has locked, so each worker takes a different job, with no
extra queue system.

**How do you know the manifests are valid before they hit a cluster?**
`helm lint --strict` plus `helm template` piped into kubeconform, which validates each object against
the Kubernetes OpenAPI schema for a specific version. CRDs (ServiceMonitor, PrometheusRule) are
skipped because their schemas live with the operator, not upstream.

**What is not covered here?**
Managed Kubernetes (EKS), TLS, external secrets, database backups and replication, and a monitoring
stack wired into the automated proof. The README lists them as limits rather than pretending
otherwise.

**Why is the image tag a commit SHA?**
So the running image maps to an exact commit. `latest` makes rollbacks and audits guesswork. CI writes
the SHA into `values.yaml`, which means the deployment is a Git commit, which means every rollout is
reviewable and revertible.
