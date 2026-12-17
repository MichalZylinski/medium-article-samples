# Governing AI Agent Clusters with Agent Substrate and Kueue

Companion code, cluster installers (**KinD** and **GKE**), Kubernetes manifests, stateful actor samples, Prometheus recording rules, and an end-to-end verification suite for the Medium article **"Sharing Kubernetes Clusters for AI Agents with Agent Substrate and Kueue"**.

This repository demonstrates how **Agent Substrate (`ate.dev/v1`)** and **Kueue** divide responsibilities on a shared cluster: Agent Substrate multiplexes stateful gVisor sandboxes inside warm `WorkerPool` Deployments using sub-second checkpoint and restore, while Kueue governs team CPU/memory baselines, cross-team `Cohort` borrowing, `SchedulingGated` burst control, and preemption around live agent sessions.

## Topology and Quota Model

Two e-commerce agent teams (`team-checkout` and `team-catalog`) share one `6` CPU / `12Gi` budget inside a single Kueue `Cohort` (`shared-agent-fleet`) alongside an asynchronous evaluation queue:

| Queue / Resource | Namespace | Role | Nominal Quota | Lending Limit | Borrow / Reclaim Behavior | Priority Tier |
| --- | --- | --- | --- | --- | --- | --- |
| `team-checkout-cq` (`team-checkout-lq`) | `team-checkout` | Primary checkout agent pool (`4` max baseline Pods, `1` CPU / `2Gi` each) | `4` CPUs, `8Gi` | `2` CPUs, `4Gi` | Keeps `2` CPUs as an unlendable standby floor; lends up to `2` idle CPUs and reclaims via `reclaimWithinCohort: Any` | `high` (`1000`) |
| `team-catalog-cq` (`team-catalog-lq`) | `team-catalog` | Secondary catalog agent pool (`2` baseline Pods, `1` CPU / `2Gi` each) | `2` CPUs, `4Gi` | Uncapped | Can burst up to `4` CPUs when Checkout holds its `2`-Pod floor; yields borrowed Pods when Checkout surges | `high` (`1000`) |
| `background-evals-cq` (`background-evals-lq`) | `team-checkout` | Asynchronous batch QA sweeps and nightly `CronJob` regressions | `0` CPUs, `0Gi` | `0` | Borrows only idle `Cohort` slack; preempted before any `high`-priority interactive worker pool | `low` (`100`) |

Two intentional scoping choices keep the sample manifests concise:

- The manifests define Kueue `WorkloadPriorityClass` (`high: 1000`, `low: 100`) rather than Kubernetes Pod `PriorityClass` objects. Production clusters should add matching `PriorityClass` objects and set `spec.template.priorityClassName` so `kube-scheduler` matches Kueue's priority order.
- Because `reclaimWithinCohort: Any` ignores borrower priority across queues, production clusters should enforce `kueue.x-k8s.io/priority-class` constraints (namespace boundaries, RBAC, or a `ValidatingAdmissionPolicy`) so batch jobs cannot target interactive queues, and enforce matching `WorkerPool.metadata.labels` so teams stay isolated via `ActorTemplate.workerSelector`.

## Repository Layout

- `deploy/kind/`: Local single-node KinD cluster setup (`setup-kind.sh`, `teardown-kind.sh`) with Kubernetes `PodCertificateRequest` and `ClusterTrustBundle` feature gates enabled, **Agent Substrate `v1.0.0`** (gVisor + bundled Postgres + in-cluster `rustfs`), `kubectl-ate`, and **Kueue `v0.20.6`**.
- `deploy/gke/`: GKE Standard `1.37+` cluster setup (`setup-gke.sh`, `teardown-gke.sh`) using homogeneous N2 Ice Lake nodes (`--min-cpu-platform="Intel Ice Lake"`) plus Kueue installation (`../common/install-kueue.sh`). For production GKE installs backed by GCS snapshot buckets, Cloud SQL, and IAM, install Substrate with [`ai-on-gke/substrate-gke`](https://github.com/ai-on-gke/substrate-gke) first and then run `deploy/common/install-kueue.sh`.
- `deploy/common/`: Shared Kueue `v0.20.6` installer (`install-kueue.sh`) that also enables `metrics.enableClusterQueueResources: true` in `kueue-manager-config` so `kueue_cluster_queue_resource_usage` and `kueue_cluster_queue_nominal_quota` emit cleanly.
- `single-cluster/`:
  - `00-namespaces-and-priorities.yaml`: Namespaces (`team-checkout`, `team-catalog`) and `WorkloadPriorityClass` tiers (`high: 1000`, `low: 100`).
  - `01-kueue-cohort.yaml`: `ResourceFlavor` (`default-flavor`), three `ClusterQueue`s (`team-checkout-cq`, `team-catalog-cq`, `background-evals-cq`) in Cohort `shared-agent-fleet`, and their `LocalQueue`s.
  - `02-workerpools.yaml`: `checkout-agents-pool` (`4` replicas, `1` CPU / `2Gi` per Pod) and `catalog-agents-pool` (`2` replicas, `1` CPU / `2Gi` per Pod).
  - `03-background-eval-job.yaml`: Standalone low-priority verification `Job` (`background-eval-sample`).
  - `04-background-eval-cronjob.yaml`: Scheduled `CronJob` regression suite (`background-eval-nightly`) managed by Kueue via labels on `jobTemplate.metadata`.
- `workloads/`:
  - `stateful-actor.py`: Standalone Python HTTP actor tracking an in-memory conversation counter (`turns`), `session_id`, `pid`, and `sigterm_received` across worker Pod drains.
  - `catalog-actor-template.yaml`: Substrate `ActorTemplate` (`atespace: team-catalog`, `workerSelector: { team: catalog }`) embedding `stateful-actor.py` with `SNAPSHOT_FIDELITY_MEMORY` (`250m` CPU, `256Mi` memory).
  - `batch-eval-job-template.yaml`: Parameterized evaluation `Job` template (`eval-${JOB_ID}`) used in Scenario 2.
- `monitoring/joint-value-recording-rules.yaml`: Combined Prometheus recording rules (`ConfigMap` in `monitoring`) pairing Kueue quota, wait, and preemption series with Agent Substrate OTel metrics.
- `scripts/run-e2e.sh`: Automated verification script covering Cohort floor enforcement, low-priority eval borrowing/preemption around a live actor, and `WORKER_STATE_DRAINING` suspend/resume.

## Quickstart: Local KinD Cluster

Prerequisites: `docker`, `go`, `kubectl`, `kind`, `git`, `envsubst` (`gettext`), `curl`, `python3`. Ensure your KinD Docker host has at least `10` vCPUs and `16Gi` memory available with default installer settings (`deploy/kind/setup-kind.sh` defaults `ATE_KIND_RESERVED_CPU=1`, which reserves `1` CPU for system daemons and `1` CPU for kubelet alongside the `6` CPUs of sample workloads and system components); on an `8`-vCPU Docker host, run `ATE_KIND_RESERVED_CPU=0 ./deploy/kind/setup-kind.sh`.

```bash
./deploy/kind/setup-kind.sh
export PATH="${PATH}:$(go env GOPATH)/bin"
kubectl config use-context kind-agent-substrate-kueue
```

`setup-kind.sh` creates cluster `agent-substrate-kueue` (override with `KIND_CLUSTER_NAME`), installs Substrate `v1.0.0`, compiles `kubectl-ate` into `$(go env GOPATH)/bin`, and installs Kueue `v0.20.6`. Teardown when finished:

```bash
./deploy/kind/teardown-kind.sh
```

## Quickstart: Google Kubernetes Engine

Prerequisites: `gcloud` authenticated to your project, `gke-gcloud-auth-plugin`, `kubectl`, `docker` (running locally because `ate-setup --kind` checks the local Docker daemon during deployment), `go`, `git`, `envsubst` (`gettext`), `curl`, `python3`.

```bash
PROJECT_ID=your-gcp-project ZONE=us-central1-a ./deploy/gke/setup-gke.sh
export PATH="${PATH}:$(go env GOPATH)/bin"
```

`setup-gke.sh` creates a `3 x n2-standard-4` GKE Standard `1.37` cluster (`12` vCPUs total) with `--min-cpu-platform="Intel Ice Lake"` so gVisor memory checkpoints restore across nodes without `cpu_features` mismatches. To delete the cluster later:

```bash
PROJECT_ID=your-gcp-project ZONE=us-central1-a ./deploy/gke/teardown-gke.sh
```

> Note: Production GKE clusters needing GCS snapshot storage and Cloud SQL should provision Agent Substrate via [`ai-on-gke/substrate-gke`](https://github.com/ai-on-gke/substrate-gke) and then run `./deploy/common/install-kueue.sh`.

## Running the Automated E2E Suite

Once your cluster has at least `6 CPUs / 12Gi` of free allocatable workload headroom on a homogeneous CPU architecture:

```bash
./scripts/run-e2e.sh
```

Pass `KUBECTL_CONTEXT=<your-context>` to target a non-active kubeconfig context. The script includes a `trap cleanup EXIT` hook that removes its test `WorkerPool`, `Actor`, `Job`, and `CronJob` objects on exit while leaving `kueue-system`, `ate-system`, namespaces, `WorkloadPriorityClass`, and `ClusterQueue` resources in place. If you want to keep both `WorkerPool` Deployments running for interactive exploration after `./scripts/run-e2e.sh` finishes, re-apply `single-cluster/02-workerpools.yaml`.

## Step-by-Step Walkthrough and Expected Behavior

Run each step interactively to inspect Kueue and Agent Substrate state transitions yourself instead of running the automated script. Ensure `kubectl-ate` is on your `PATH` (`export PATH="${PATH}:$(go env GOPATH)/bin"`) and your active context points at the target cluster (`kubectl config current-context`).

### Preflight: Verify Both Control Planes

Confirm that Kueue, the `workerpools.ate.dev` CRD, Agent Substrate's control plane, and `kubectl-ate` are healthy before applying any workloads:

```bash
kubectl wait --for=condition=available deployment/kueue-controller-manager -n kueue-system --timeout=120s
kubectl get crd workerpools.ate.dev
kubectl wait --for=condition=available deployment/ate-controller deployment/ate-api-server deployment/atenet-router -n ate-system --timeout=120s
kubectl get deploy -n kueue-system
kubectl get deploy -n ate-system
kubectl ate --version
```

Expected state:
- `kueue-controller-manager` (`1/1`), `ate-controller` (`1/1`), `atenet-router` (`1/1`), and `ate-api-server` (`2/2`) report Ready/Available (`kubectl get pods -n ate-system` shows `2/2` containers on `atenet-router` with its Envoy sidecar).
- `kubectl ate` commands print an expected warning when no `--token-file` is passed (`acting as the shared identity system:serviceaccount:ate-system:ate-client`); this is normal in this single-cluster walkthrough.

### Apply Baseline Queues and Worker Pools

Create the namespaces, priority classes, Cohort queues, and both `WorkerPool`s (hold off on `03-background-eval-job.yaml` and `04-background-eval-cronjob.yaml` until the quiet-window borrowing scenario below, because all `6` Cohort CPUs are busy at baseline):

```bash
kubectl apply -f single-cluster/00-namespaces-and-priorities.yaml
kubectl apply -f single-cluster/01-kueue-cohort.yaml
kubectl apply -f single-cluster/02-workerpools.yaml

kubectl wait --for=create --for=condition=Available deployment/checkout-agents-pool -n team-checkout --timeout=180s
kubectl wait --for=create --for=condition=Available deployment/catalog-agents-pool -n team-catalog --timeout=180s
```

Inspect both layers:

```bash
kubectl get clusterqueues
kubectl get workerpool,pods,workloads -n team-checkout
kubectl get workerpool,pods,workloads -n team-catalog
kubectl ate get workers
```

What to expect:
- Both `WorkerPool`s (`checkout-agents-pool` and `catalog-agents-pool`) report `RESOLVED: True` (`SANDBOXCONFIG: gvisor-default`).
- All `6` worker Pods reach `1/1 Running` (`4` in `team-checkout`, `2` in `team-catalog`), each backed by a Pod-level Kueue `Workload` with `ADMITTED: True`.
- `atecontroller` copies `spec.template.labels` onto each underlying `Deployment` via Server-Side Apply, and Kueue attaches Pod admission labels/annotations without conflict: re-checking `kubectl get deploy/checkout-agents-pool -n team-checkout -o jsonpath='{.metadata.generation}'` after 15 seconds remains steady at `1`.
- `kubectl ate get workers` lists `6` rows in `WORKER_STATE_ACTIVE` (`0/1000` millicores used, `0/1984Mi` memory used).

### Cohort Lending Floor and Burst Gating

Verify that `team-checkout-cq`'s `lendingLimit: 2` allows `team-catalog` to borrow idle slack while shielding Checkout's `2`-Pod standby floor. First scale Checkout down from `4` to `2` replicas, wait for `2` Pods, then scale Catalog from `2` to `6`:

```bash
kubectl patch workerpool/checkout-agents-pool -n team-checkout --type=merge -p '{"spec":{"replicas":2}}'
until [ "$(kubectl get pods -n team-checkout -l ate.dev/worker-pool=checkout-agents-pool --no-headers | wc -l)" -eq 2 ]; do sleep 2; done

kubectl patch workerpool/catalog-agents-pool -n team-catalog --type=merge -p '{"spec":{"replicas":6}}'
until [ "$(kubectl get pods -n team-catalog -l ate.dev/worker-pool=catalog-agents-pool -o jsonpath='{range .items[*]}{.status.phase}{"\n"}{end}' | grep -c '^Running$')" -eq 4 ] && \
      [ "$(kubectl get pods -n team-catalog -l ate.dev/worker-pool=catalog-agents-pool -o jsonpath='{range .items[*]}{.status.conditions[?(@.reason=="SchedulingGated")].reason}{"\n"}{end}' | grep -c 'SchedulingGated')" -eq 2 ]; do
  sleep 2
done
kubectl get pods -n team-catalog -l ate.dev/worker-pool=catalog-agents-pool
kubectl get workloads -n team-catalog
```

What to expect:
- `team-catalog` runs `4` `1/1 Running` Pods (`2` nominal + `2` borrowed from `team-checkout-cq`) and holds `2` Pods in `0/1 SchedulingGated`.

```text
NAME                                  READY   STATUS            RESTARTS   AGE
catalog-agents-pool-55db87bd7-9nhvc   1/1     Running           0          43s
catalog-agents-pool-55db87bd7-bcxc5   1/1     Running           0          11s
catalog-agents-pool-55db87bd7-fvs4g   1/1     Running           0          11s
catalog-agents-pool-55db87bd7-lltr9   0/1     SchedulingGated   0          11s
catalog-agents-pool-55db87bd7-qdlrf   0/1     SchedulingGated   0          11s
catalog-agents-pool-55db87bd7-v28zl   1/1     Running           0          43s
```

- Kueue holds the extra `2` Pod `Workload`s with `ADMITTED: False`, preventing `kube-scheduler` thrash while reserving `2` CPUs / `4Gi` for Checkout.

Reset `catalog-agents-pool` to its `2`-Pod nominal baseline before continuing (leaving `2` Checkout CPUs idle in `shared-agent-fleet`):

```bash
kubectl patch workerpool/catalog-agents-pool -n team-catalog --type=merge -p '{"spec":{"replicas":2}}'
until [ "$(kubectl get pods -n team-catalog -l ate.dev/worker-pool=catalog-agents-pool --no-headers | wc -l)" -eq 2 ]; do sleep 2; done
```

### Live Actor Continuity Across Batch Borrowing and Preemption

Create the `team-catalog` Atespace, upload `workloads/catalog-actor-template.yaml`, and wait until `GOLDEN TAG` populates (typically 20 to 30 seconds while Agent Substrate prepares the rootfs snapshot):

```bash
kubectl ate create atespace team-catalog
kubectl ate create actor-template -f workloads/catalog-actor-template.yaml
kubectl ate get actor-templates -a team-catalog
```

Once `GOLDEN TAG` shows a UUID (empty `ERROR` column), start `catalog-actor-live` and send Turn 1 (`POST /turn`) over `kubectl ate proxy`:

```bash
kubectl ate create actor catalog-actor-live -a team-catalog --template catalog-agent
kubectl ate proxy actor catalog-actor-live 18081:80 -a team-catalog >/tmp/actor-live-proxy.log 2>&1 &
PROXY_PID=$!
until curl -fsS -X POST http://127.0.0.1:18081/turn; do sleep 1; done
kill "${PROXY_PID}" && wait "${PROXY_PID}" 2>/dev/null || true
```

Expected response: `turns: 1`, `sigterm_received: false`, `pid: 1`, plus a generated `session_id` (keep this `session_id` to verify continuity after batch preemption).

Next, submit asynchronous evaluation Jobs during Checkout's quiet window (`2` spare CPUs / `4Gi` available in `shared-agent-fleet`). You can test either the single sample Job + CronJob or the `3`-Job saturation sweep from `scripts/run-e2e.sh`:

Option A (single standalone Job and optional CronJob dry run):

```bash
kubectl apply -f single-cluster/03-background-eval-job.yaml
kubectl get workloads,jobs -n team-checkout

# Optional: register the nightly CronJob and manually trigger one Job from it
kubectl apply -f single-cluster/04-background-eval-cronjob.yaml
kubectl patch cronjob/background-eval-nightly -n team-checkout --type=merge -p '{"spec":{"suspend":true}}'
kubectl create job background-eval-manual --from=cronjob/background-eval-nightly -n team-checkout
```

Option B (`3`-Job sweep matching `scripts/run-e2e.sh` to observe queueing at the `2`-CPU limit; if you tested Option A first, delete `background-eval-sample` and `background-eval-manual` before applying these so Option A does not hold the `2` spare CPUs):

```bash
kubectl delete job background-eval-sample background-eval-manual -n team-checkout --ignore-not-found
for i in 1 2 3; do
  JOB_ID="${i}" SLEEP_SECONDS=300 envsubst '${JOB_ID} ${SLEEP_SECONDS}' < workloads/batch-eval-job-template.yaml \
    | kubectl apply -f -
done
kubectl wait --for=jsonpath='{.status.active}'=1 job/eval-1 job/eval-2 -n team-checkout --timeout=90s
kubectl get workloads -n team-checkout
kubectl get jobs -n team-checkout
```

What to expect in Option B:
- `eval-1` and `eval-2` borrow Checkout's `2` spare CPUs (`ADMITTED: True`, `STATUS: Running`).
- `eval-3` stays `ADMITTED: False` / `STATUS: Suspended` waiting for quota:

```text
NAME                                              QUEUE                 RESERVED IN           ADMITTED   FINISHED   AGE
job-eval-1-fbc01                                  background-evals-lq   background-evals-cq   True                  8s
job-eval-2-de24e                                  background-evals-lq   background-evals-cq   True                  6s
job-eval-3-7a627                                  background-evals-lq                         False                 4s
...

NAME     STATUS      COMPLETIONS   DURATION   AGE
eval-1   Running     0/1           8s         9s
eval-2   Running     0/1           6s         7s
eval-3   Suspended   0/1                      5s
```

Now trigger a Checkout launch surge (`2 -> 4` Pods) and verify `catalog-actor-live` handles Turn 2 untouched:

```bash
kubectl patch workerpool/checkout-agents-pool -n team-checkout --type=merge -p '{"spec":{"replicas":4}}'
kubectl wait --for=jsonpath='{.status.readyReplicas}'=4 deployment/checkout-agents-pool -n team-checkout --timeout=180s

kubectl get jobs -n team-checkout
kubectl ate proxy actor catalog-actor-live 18082:80 -a team-catalog >/tmp/actor-live-proxy.log 2>&1 &
PROXY_PID=$!
until curl -fsS -X POST http://127.0.0.1:18082/turn; do sleep 1; done
kill "${PROXY_PID}" && wait "${PROXY_PID}" 2>/dev/null || true
```

What to expect:
- Kueue preempts `eval-1` and `eval-2` (`Suspended`) so `checkout-agents-pool` returns to `4/4 Ready`.
- `catalog-actor-live` stays `ACTOR_STATE_RUNNING` on `catalog-agents-pool` and returns the exact same `session_id` with `turns: 2`, `sigterm_received: false`, and `pid: 1`.

Delete the batch eval Jobs before starting the next scenario:

```bash
kubectl delete job background-eval-sample background-eval-manual eval-1 eval-2 eval-3 -n team-checkout --ignore-not-found
```

### Direct Reclamation Across Occupied Worker Pods

Each `1`-CPU worker Pod fits four `250m` actors (`8` slots across Catalog's `2`-Pod floor). This scenario scales Catalog to `4` Pods (`2` floor + `2` borrowed) while Checkout is at `2` Pods, spreads `9` active actors (`2.25` CPUs total) across the `4` Pods so at least one sits on a borrowed Pod, and then surges Checkout back to `4` Pods to force direct worker reclamation.

Scale Checkout down and Catalog up, then create `catalog-actor-1` through `catalog-actor-8` alongside `catalog-actor-live`:

```bash
kubectl patch workerpool/checkout-agents-pool -n team-checkout --type=merge -p '{"spec":{"replicas":2}}'
until [ "$(kubectl get pods -n team-checkout -l ate.dev/worker-pool=checkout-agents-pool --no-headers | wc -l)" -eq 2 ]; do sleep 2; done

kubectl patch workerpool/catalog-agents-pool -n team-catalog --type=merge -p '{"spec":{"replicas":4}}'
kubectl wait --for=jsonpath='{.status.readyReplicas}'=4 deployment/catalog-agents-pool -n team-catalog --timeout=180s

for i in $(seq 1 8); do
  kubectl ate create actor "catalog-actor-${i}" -a team-catalog --template catalog-agent
  kubectl ate proxy actor "catalog-actor-${i}" "$((18090 + i)):80" -a team-catalog >/tmp/actor-proxy.log 2>&1 &
  PROXY_PID=$!
  until curl -fsS -X POST "http://127.0.0.1:$((18090 + i))/turn" >/dev/null 2>&1; do sleep 1; done
  kill "${PROXY_PID}" && wait "${PROXY_PID}" 2>/dev/null || true
done

kubectl ate get actors -a team-catalog
kubectl ate get workers
```

Note how the `9` actors distribute across the `4` `catalog-agents-pool` Pods (`ACTORS` / `CPU(MILLICORES)` columns in `kubectl ate get workers`). Now surge Checkout (`2 -> 4`) to trigger Cohort preemption directly on Catalog's borrowed Pods:

```bash
kubectl patch workerpool/checkout-agents-pool -n team-checkout --type=merge -p '{"spec":{"replicas":4}}'
until kubectl ate get workers | grep -q WORKER_STATE_DRAINING; do sleep 2; done
kubectl ate get workers
kubectl ate get actors -a team-catalog
```

What to expect when preemption starts:
1. Reclaimed `catalog-agents-pool` Pods enter Kubernetes `Terminating`, and `atecontroller` flips those two workers to `WORKER_STATE_DRAINING` in `kubectl ate get workers` so no new actors schedule onto them.
2. Match the draining Pod names (`team-catalog/<pod>`) from `kubectl ate get workers` against the `WORKER POD` column in `kubectl ate get actors -a team-catalog` to identify which actors sit on draining Pods. Exact counts vary with initial actor placement (in our KinD verification run, `3` of the `9` actors landed on draining Pods; in a `3`-node GKE run, `5` landed on draining Pods).
3. Inside each draining Pod, `ateworker` sends `SIGTERM` to container `pid 1`, and `stateful-actor.py` traps the signal in RAM instead of exiting immediately. Inspect an affected actor (`AFFECTED_ACTOR`) with `GET /state`:

```bash
AFFECTED_ACTOR=<name-of-actor-on-draining-pod>
kubectl ate proxy actor "${AFFECTED_ACTOR}" 18110:80 -a team-catalog >/tmp/actor-drain-proxy.log 2>&1 &
PROXY_PID=$!
until curl -fsS http://127.0.0.1:18110/state; do sleep 1; done
kill "${PROXY_PID}" && wait "${PROXY_PID}" 2>/dev/null || true
```

Expected `/state` output: `"turns": 1` (or `2` if you chose `catalog-actor-live`), `"sigterm_received": true`, `"pid": 1`.

4. Act as the external drain controller and synchronously suspend every actor on the draining Pod(s):

```bash
# Run for each actor whose WORKER POD is in WORKER_STATE_DRAINING
kubectl ate suspend actor "${AFFECTED_ACTOR}" -a team-catalog --mode=sync
```

What to expect after suspending all draining actors:
- Memory and rootfs checkpoints flush to object storage and each actor enters `ACTOR_STATE_SUSPENDED` (~`0.5s` to `1.2s` on KinD, ~`2.4s` on GKE in our test runs).
- Once the last sandbox leaves each draining Pod, wait for `checkout-agents-pool` to reach `4/4 Ready`; `catalog-agents-pool` settles at `2 Running + 2 SchedulingGated`:

```bash
kubectl wait --for=jsonpath='{.status.readyReplicas}'=4 deployment/checkout-agents-pool -n team-checkout --timeout=180s
kubectl get pods -n team-catalog -l ate.dev/worker-pool=catalog-agents-pool
```

5. Restore an evicted actor onto a surviving floor Pod. First check `kubectl ate get workers` to see whether a `250m` slot is already open on the `2` remaining `catalog-agents-pool` Pods; to demonstrate freeing a slot on a saturated floor (or match `scripts/run-e2e.sh`), suspend one idle floor actor (`FLOOR_ACTOR`) first, then call `resume` on `${AFFECTED_ACTOR}` and send its follow-up `POST /turn`:

```bash
FLOOR_ACTOR=<name-of-running-actor-on-surviving-pod>
kubectl ate suspend actor "${FLOOR_ACTOR}" -a team-catalog --mode=sync
kubectl ate resume actor "${AFFECTED_ACTOR}" -a team-catalog

kubectl ate proxy actor "${AFFECTED_ACTOR}" 18111:80 -a team-catalog >/tmp/actor-resume-proxy.log 2>&1 &
PROXY_PID=$!
until curl -fsS -X POST http://127.0.0.1:18111/turn; do sleep 1; done
kill "${PROXY_PID}" && wait "${PROXY_PID}" 2>/dev/null || true
```

Check worker and API server logs to verify gVisor memory restore:

```bash
RESUMED_POD="$(kubectl ate get actors -a team-catalog | awk -v a="${AFFECTED_ACTOR}" '$2==a {print $5}' | sed 's#^team-catalog/##')"
kubectl logs -n team-catalog "${RESUMED_POD}" -c worker --tail=30 | grep -E "runsc restore|RestoreWorkload"
kubectl logs -n ate-system -l app=ate-api-server --tail=50 --prefix=true | grep -E "ResumeActor.*${AFFECTED_ACTOR}"
```

What to expect:
- `POST /turn` returns the **exact same** `session_id` captured before preemption, `sigterm_received: true`, `pid: 1`, and `turns: 2` (or `turns` incremented by `1`).
- Worker logs confirm `RestoreWorkload` / `runsc restore` restored memory state sub-second rather than cold-booting the Python process (`pid` remains `1`).

### Apply Joint Observability Rules

`deploy/common/install-kueue.sh` automatically sets `metrics.enableClusterQueueResources: true` in `kueue-manager-config`. If your cluster runs Prometheus or Google Cloud Managed Service for Prometheus (GMP), create the `monitoring` namespace and apply the combined recording rules:

```bash
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f monitoring/joint-value-recording-rules.yaml
kubectl get configmap kueue-agent-substrate-recording-rules -n monitoring
```

`monitoring/joint-value-recording-rules.yaml` defines `13` Prometheus recording rules combining both control planes:
- **Worker states and occupancy**: `ate_workerpool_workers` alongside `ate_actor_stats_memory_working_set_bytes`, `ate_actor_stats_sampled_actors`, and `kueue_cluster_queue_resource_usage{resource="memory"}`.
- **Cohort slack and reclamation**: `kueue_cluster_queue_resource_usage{resource="cpu"}` minus `kueue_cluster_queue_nominal_quota{resource="cpu"}`, paired with `ate_workerpool_workers{ate_worker_state="idle"}`.
- **Split wait latency**: Kueue admission waits (`kueue_admission_wait_time_seconds_bucket`) kept distinct from router request parking (`atenet_router_parking_wait_duration_seconds_bucket`, `atenet_router_parking_rejected_total{ate_router_outcome="no_capacity"}`) and sandbox restore latency (`ate_actor_restore_duration_seconds_bucket{ate_snapshot_phase="total"}`).
- **Preemption and checkpoint safety**: `kueue_preempted_workloads_total` (`InCohortReclamation`, `InCohortReclaimWhileBorrowing`) compared against `ate_actor_crashes_total`, `ate_actor_checkpoint_duration_seconds_bucket{ate_snapshot_phase="total"}`, and `atelet_snapshot_undurable_age_max_seconds`.

When writing ad-hoc queries outside the recording rules, remember two behaviors verified on this install:
- Agent Substrate runs `2` replicas of `ate-api-server`, and each replica exports pool-level gauges (`ate_workerpool_workers`): average across replicas (`avg by (ate_workerpool_namespace, ate_workerpool_name, ate_worker_state, ate_sandbox_class)`) and drop `ate_sandbox_class="unknown"`.
- Standard Prometheus translates OpenTelemetry metric dots into underscores (`ate_workerpool_workers`), whereas Google Cloud Managed Service for Prometheus (GMP) may store dotted OTel metric names (`ate.workerpool.workers`) unless translated.

## Troubleshooting and Operational Notes

- **`kubectl: unknown command "ate"` or `kubectl-ate: command not found`**: `setup-kind.sh` and `setup-gke.sh` install `kubectl-ate` into `$(go env GOPATH)/bin`. Run `export PATH="${PATH}:$(go env GOPATH)/bin"` in interactive shells (`scripts/run-e2e.sh` appends `$(go env GOPATH)/bin` automatically).
- **KinD Pod failures or CPU shortages**: If worker Pods stay `Pending` after Kueue admits them (`ADMITTED: True`), verify your Docker daemon allocates at least `10` vCPUs (or run `ATE_KIND_RESERVED_CPU=0 ./deploy/kind/setup-kind.sh` on an `8`-vCPU host) so all `6` workload CPUs plus system deployments fit without resource starvation.
- **Why manual `suspend` is needed during drains**: Agent Substrate prevents gVisor sandboxes from calling `ate-api-server` directly ([security model](https://github.com/agent-substrate/substrate/blob/main/docs/security/security.md)). In production, pair a `SIGTERM`-trapping actor harness with an external drain controller watching `WORKER_STATE_DRAINING` workers; otherwise `atecontroller` / kubelet will wait up to the Pod grace window (`workloadGracePeriod: 30m` inside `terminationGracePeriodSeconds: 3600`).
- **Cross-node memory snapshot downgrades on cloud VMs**: If `kubectl ate resume actor` restarts `pid 1` instead of preserving memory across nodes, check that all worker nodes share identical `cpu_features` (for example `--min-cpu-platform="Intel Ice Lake"` in `deploy/gke/setup-gke.sh`).

## Cleanup and Cluster Teardown

To delete only the interactive walkthrough workloads while keeping Kueue and Agent Substrate installed:

```bash
kubectl delete job background-eval-sample background-eval-manual eval-1 eval-2 eval-3 -n team-checkout --ignore-not-found
kubectl delete cronjob background-eval-nightly -n team-checkout --ignore-not-found
kubectl delete workerpool checkout-agents-pool -n team-checkout --ignore-not-found
kubectl delete workerpool catalog-agents-pool -n team-catalog --ignore-not-found
for actor in catalog-actor-live catalog-actor-{1..8}; do
  kubectl ate delete actor "${actor}" -a team-catalog >/dev/null 2>&1 || true
done
```

To delete the entire cluster instead:

```bash
# Local KinD
./deploy/kind/teardown-kind.sh

# GKE Standard
PROJECT_ID=your-gcp-project ZONE=us-central1-a ./deploy/gke/teardown-gke.sh
```
