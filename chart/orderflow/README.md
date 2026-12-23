# orderflow chart

The chart that runs OrderFlow: a frontend, an API, PostgreSQL and Redis. It is
the only way anything gets into the cluster; `helm template` is therefore the
list of objects the cluster will hold.

## What it installs

| Template | Objects it renders |
| --- | --- |
| `configmap.yaml` | ConfigMap with the API's settings (database, user, cache TTL) |
| `postgres.yaml` | headless Service, StatefulSet, `volumeClaimTemplates` for the data volume |
| `redis.yaml` | Service and Deployment for the cache |
| `api.yaml` | Service and Deployment for the API: 2 replicas, startup/readiness/liveness probes, resources, `preStop` |
| `frontend.yaml` | Service and Deployment running nginx with the built page |
| `ingress.yaml` | Ingress: `/api` to the API, `/` to the frontend, optional TLS via cert-manager |
| `security.yaml` | ServiceAccounts, the janitor's Role and RoleBinding, NetworkPolicies |
| `hpa.yaml` | HorizontalPodAutoscaler on CPU |
| `pdb.yaml` | PodDisruptionBudgets for the API and the frontend |
| `janitor.yaml` | CronJob that deletes finished pods, and the only identity with API permissions |
| `backup.yaml` | the `backups` PVC and the `pg_dump` CronJob |
| `restore-job.yaml` | the restore Job, rendered only when `restore.enabled` is true |
| `policy.yaml` | ResourceQuota and LimitRange for the namespace |
| `metrics-service.yaml` | the `api-metrics` Service Prometheus scrapes, with `publishNotReadyAddresses` |

## What it expects to find

- Kubernetes 1.29 or newer (`kubeVersion` in `Chart.yaml`)
- an ingress controller when `ingress.enabled` is true, which is the default
- cert-manager and a ClusterIssuer when `ingress.tls.enabled` is true
- metrics-server for the HPA
- the `db-credentials` Secret with a `DATABASE_URL` key, created by
  `scripts/create-secret.sh`. The chart does not create it: a password does not
  belong in a values file or in git.

## Install

```bash
helm upgrade --install orderflow . \
  --namespace orderflow --create-namespace \
  -f values-kind.yaml
```

`make apply` from the repository root does the same thing plus the namespace and
the Secret. To see what would be applied first:

```bash
helm template orderflow . -f values-kind.yaml | less
helm lint . --strict
```

## Uninstall

```bash
helm uninstall orderflow -n orderflow
```

Two things outlive `helm uninstall` on purpose: the PersistentVolumeClaim that
the StatefulSet's `volumeClaimTemplates` created (Kubernetes keeps claims when the
StatefulSet goes, so a reinstall finds the data again), and the `db-credentials`
Secret. Delete them by hand when you want the data gone:

```bash
kubectl -n orderflow delete pvc data-postgres-0 backups
kubectl -n orderflow delete secret db-credentials
```

## The values

`values.yaml` holds every key and is the only file you need to read; the
repository README explains what each one changes and why. `values-kind.yaml` is
the local override. Values are layered in this order, later wins:

1. `values.yaml`
2. a values file such as `values-kind.yaml`
3. `--set` on the command line, which is how CI points at the images it built

Third-party images are pinned by digest. The `orderflow.image` helper prints
`repository:tag@digest` when a digest is set, so a tag that moves upstream cannot
change what this cluster runs.
