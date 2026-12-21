# Interview notes

The questions this project invites, answered the way I would answer them out loud.

**Why a StatefulSet for Postgres and a Deployment for the API?**
The API is stateless, so any replica can serve any request and a rolling update is enough. Postgres needs a stable identity and its own volume that survives rescheduling, which is what a StatefulSet with `volumeClaimTemplates` gives.

**Liveness vs readiness?**
Liveness answers "should this container be restarted". Readiness answers "should this pod receive traffic". My `/readyz` checks the database, so when Postgres goes away the pods leave the endpoints and come back when it returns, instead of all restarting at once. Restarting does not fix a database outage.

**What does the HPA actually measure?**
CPU utilisation as a percentage of the container request, not the limit. Requests are 100m and the target is 60%, so a replica scales when it is using about 60m. Limits are for throttling and eviction.

**Why `maxUnavailable: 0` on the rolling update?**
Availability over speed. A new pod must pass readiness before an old one is removed, so the Service never drops below the current replica count.

**How does killing a pod not drop requests?**
Three things together: more than one replica, readiness gating, and a `preStop` sleep so the endpoint is removed before the process stops listening. `SIGTERM` then drains what is in flight. I measured it: a request loop runs through the ingress while a pod is deleted and the failure count stays at zero.

**What does `FOR UPDATE SKIP LOCKED` solve?**
Two workers polling the same table would otherwise claim the same row. `SKIP LOCKED` skips rows another transaction has locked, so each worker takes a different job without an extra queue system.

**Why does the janitor have its own ServiceAccount?**
Because it is the only thing that calls the Kubernetes API. It gets a Role for pods and jobs in one namespace and nothing else, and the app pods get no token at all. The proof run checks the denials with `kubectl auth can-i` so it is verified, not assumed.

**How do you know the manifests are valid before they reach a cluster?**
`helm lint --strict` plus `helm template` piped into kubeconform, which validates each object against the Kubernetes OpenAPI schema for a specific version.

**What is not covered here?**
Managed Kubernetes (EKS), TLS, external secret management, database backups and replication, GitOps, and a monitoring stack. The README lists them as limits instead of pretending otherwise.

**Helm or plain YAML?**
Plain YAML is what I learned the objects with, and the chart is the same objects with the environment-specific values pulled out. `helm template` renders exactly what gets applied, and the release history is what makes `helm rollback` possible.

**Why is the image tag a commit SHA?**
So the running image maps to an exact commit. `latest` makes rollbacks and audits guesswork.
