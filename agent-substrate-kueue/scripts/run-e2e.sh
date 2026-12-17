#!/usr/bin/env bash
# End-to-end verification suite for single-cluster Agent Substrate + Kueue Cohort governance.
# Exercises:
#   1. Two team WorkerPools (checkout 4x 1 CPU/2Gi, catalog 2x 1 CPU/2Gi), SSA stability,
#      Cohort lending floor protection, and SchedulingGated cap on scale-out overflow.
#   2. Low-priority batch eval Jobs (and CronJob validation) borrowing idle Checkout headroom
#      and preempting cleanly on Checkout launch surge without disturbing catalog-actor-live.
#   3. Reclaiming borrowed catalog-agents-pool Pods carrying active stateful actors:
#      WORKER_STATE_DRAINING -> SIGTERM trap -> synchronous SuspendActor -> sub-second ResumeActor.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if command -v go >/dev/null 2>&1; then
  GO_BIN="$(go env GOPATH 2>/dev/null || echo "${HOME}/go")/bin"
  if [[ -d "${GO_BIN}" && ":${PATH}:" != *":${GO_BIN}:"* ]]; then
    export PATH="${PATH}:${GO_BIN}"
  fi
fi

KUBECTL_CONTEXT="${KUBECTL_CONTEXT:-$(kubectl config current-context)}"
KUBECTL_ATE="${KUBECTL_ATE:-$(command -v kubectl-ate || echo kubectl ate)}"
PYTHON_BIN="${PYTHON_BIN:-python3}"

log() {
  printf '[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*"
}

now_ts() {
  "${PYTHON_BIN}" -c 'import time; print(time.time())'
}

ate() {
  if [[ "${KUBECTL_ATE}" == *" "* ]]; then
    ${KUBECTL_ATE} --context "${KUBECTL_CONTEXT}" "$@"
  else
    "${KUBECTL_ATE}" --context "${KUBECTL_CONTEXT}" "$@"
  fi
}

cleanup() {
  log "Cleaning up E2E workload and Actor objects (keeping kueue-system and ate-system intact)..."
  kubectl --context "${KUBECTL_CONTEXT}" delete job background-eval-sample eval-1 eval-2 eval-3 -n team-checkout --ignore-not-found >/dev/null 2>&1 || true
  kubectl --context "${KUBECTL_CONTEXT}" delete cronjob background-eval-nightly -n team-checkout --ignore-not-found >/dev/null 2>&1 || true
  kubectl --context "${KUBECTL_CONTEXT}" delete workerpool checkout-agents-pool -n team-checkout --ignore-not-found >/dev/null 2>&1 || true
  kubectl --context "${KUBECTL_CONTEXT}" delete workerpool catalog-agents-pool -n team-catalog --ignore-not-found >/dev/null 2>&1 || true
  for actor in catalog-actor-live catalog-actor-1 catalog-actor-2 catalog-actor-3 catalog-actor-4 catalog-actor-5 catalog-actor-6 catalog-actor-7 catalog-actor-8 catalog-actor-9; do
    ate delete actor "${actor}" -a team-catalog >/dev/null 2>&1 || true
  done
  for ns in team-checkout team-catalog; do
    kubectl --context "${KUBECTL_CONTEXT}" wait --for=delete pods --all -n "${ns}" --timeout=90s >/dev/null 2>&1 || true
    kubectl --context "${KUBECTL_CONTEXT}" wait --for=delete workloads --all -n "${ns}" --timeout=90s >/dev/null 2>&1 || true
  done
}

proxy_call() {
  local actor="$1"
  local method="$2"
  local path="$3"
  local port="$4"
  local proxy_pid=""

  ate proxy actor "${actor}" "${port}:80" -a team-catalog >/tmp/"${actor}"-proxy.log 2>&1 &
  proxy_pid=$!

  local out=""
  for _ in $(seq 1 45); do
    if out="$(curl -fsS -X "${method}" "http://127.0.0.1:${port}${path}" 2>/dev/null)"; then
      break
    fi
    sleep 1
  done
  kill "${proxy_pid}" >/dev/null 2>&1 || true
  wait "${proxy_pid}" >/dev/null 2>&1 || true
  if [[ -z "${out}" ]]; then
    echo "ERROR: proxy request ${method} ${path} to actor ${actor} failed" >&2
    cat /tmp/"${actor}"-proxy.log >&2 || true
    return 1
  fi
  printf '%s\n' "${out}"
}

trap cleanup EXIT

log "=== Phase 0: Preflight checks on context '${KUBECTL_CONTEXT}' ==="
ate --version >/dev/null
kubectl --context "${KUBECTL_CONTEXT}" wait --for=condition=available deployment/kueue-controller-manager -n kueue-system --timeout=120s
kubectl --context "${KUBECTL_CONTEXT}" get crd workerpools.ate.dev >/dev/null
kubectl --context "${KUBECTL_CONTEXT}" wait --for=condition=available deployment/ate-controller -n ate-system --timeout=120s
kubectl --context "${KUBECTL_CONTEXT}" wait --for=condition=available deployment/ate-api-server -n ate-system --timeout=120s
kubectl --context "${KUBECTL_CONTEXT}" wait --for=condition=available deployment/atenet-router -n ate-system --timeout=120s

cleanup

log "=== Applying single-cluster Cohort and WorkerPool manifests ==="
kubectl --context "${KUBECTL_CONTEXT}" apply -f "${ROOT_DIR}/single-cluster/00-namespaces-and-priorities.yaml"
kubectl --context "${KUBECTL_CONTEXT}" apply -f "${ROOT_DIR}/single-cluster/01-kueue-cohort.yaml"
kubectl --context "${KUBECTL_CONTEXT}" apply -f "${ROOT_DIR}/single-cluster/02-workerpools.yaml"

kubectl --context "${KUBECTL_CONTEXT}" wait --for=create --for=condition=Available deployment/checkout-agents-pool -n team-checkout --timeout=180s
kubectl --context "${KUBECTL_CONTEXT}" wait --for=create --for=condition=Available deployment/catalog-agents-pool -n team-catalog --timeout=180s

gen_co_before="$(kubectl --context "${KUBECTL_CONTEXT}" get deploy/checkout-agents-pool -n team-checkout -o jsonpath='{.metadata.generation}')"
gen_ca_before="$(kubectl --context "${KUBECTL_CONTEXT}" get deploy/catalog-agents-pool -n team-catalog -o jsonpath='{.metadata.generation}')"
sleep 15
gen_co_after="$(kubectl --context "${KUBECTL_CONTEXT}" get deploy/checkout-agents-pool -n team-checkout -o jsonpath='{.metadata.generation}')"
gen_ca_after="$(kubectl --context "${KUBECTL_CONTEXT}" get deploy/catalog-agents-pool -n team-catalog -o jsonpath='{.metadata.generation}')"
if [[ "${gen_co_before}" != "${gen_co_after}" || "${gen_ca_before}" != "${gen_ca_after}" ]]; then
  echo "ERROR: Deployment generation drifted (checkout ${gen_co_before}->${gen_co_after}, catalog ${gen_ca_before}->${gen_ca_after})" >&2
  exit 1
fi
log "Verified atecontroller SSA + Kueue stability (checkout gen=${gen_co_after}, catalog gen=${gen_ca_after})."

log "=== Scenario 1: Checkout scales down to 2 standby Pods; Catalog bursts to 6 against 4-Pod ceiling ==="
kubectl --context "${KUBECTL_CONTEXT}" patch workerpool/checkout-agents-pool -n team-checkout --type=merge -p '{"spec":{"replicas":2}}'
co_cnt=0
for _ in $(seq 1 45); do
  co_cnt="$(kubectl --context "${KUBECTL_CONTEXT}" get pods -n team-checkout -l ate.dev/worker-pool=checkout-agents-pool --no-headers | wc -l | tr -d ' ')"
  if [[ "${co_cnt}" -eq 2 ]]; then
    break
  fi
  sleep 2
done
if [[ "${co_cnt}" -ne 2 ]]; then
  echo "ERROR: Expected checkout-agents-pool to scale down to 2 Pods, got ${co_cnt}" >&2
  exit 1
fi

kubectl --context "${KUBECTL_CONTEXT}" patch workerpool/catalog-agents-pool -n team-catalog --type=merge -p '{"spec":{"replicas":6}}'
running_cnt=0
ready_cnt=0
gated_cnt=0
for _ in $(seq 1 45); do
  running_cnt="$(kubectl --context "${KUBECTL_CONTEXT}" get pods -n team-catalog -l ate.dev/worker-pool=catalog-agents-pool -o jsonpath='{range .items[*]}{.status.phase}{"\n"}{end}' | grep -c '^Running$' || true)"
  ready_cnt="$(kubectl --context "${KUBECTL_CONTEXT}" get pods -n team-catalog -l ate.dev/worker-pool=catalog-agents-pool -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -c '^True$' || true)"
  gated_cnt="$(kubectl --context "${KUBECTL_CONTEXT}" get pods -n team-catalog -l ate.dev/worker-pool=catalog-agents-pool -o jsonpath='{range .items[*]}{.status.conditions[?(@.reason=="SchedulingGated")].reason}{"\n"}{end}' | grep -c 'SchedulingGated' || true)"
  if [[ "${running_cnt}" -eq 4 && "${ready_cnt}" -eq 4 && "${gated_cnt}" -eq 2 ]]; then
    break
  fi
  sleep 2
done
log "Scenario 1 result: Running=${running_cnt}, Ready=${ready_cnt}, SchedulingGated=${gated_cnt}"
kubectl --context "${KUBECTL_CONTEXT}" get pods -n team-catalog -l ate.dev/worker-pool=catalog-agents-pool
if [[ "${running_cnt}" -ne 4 || "${gated_cnt}" -ne 2 ]]; then
  echo "ERROR: Expected Running=4 SchedulingGated=2, got Running=${running_cnt} SchedulingGated=${gated_cnt}" >&2
  exit 1
fi

log "Resetting catalog-agents-pool back to 2 nominal replicas for Scenario 2..."
kubectl --context "${KUBECTL_CONTEXT}" patch workerpool/catalog-agents-pool -n team-catalog --type=merge -p '{"spec":{"replicas":2}}'
ca_cnt=0
for _ in $(seq 1 45); do
  ca_cnt="$(kubectl --context "${KUBECTL_CONTEXT}" get pods -n team-catalog -l ate.dev/worker-pool=catalog-agents-pool --no-headers | wc -l | tr -d ' ')"
  if [[ "${ca_cnt}" -eq 2 ]]; then
    break
  fi
  sleep 2
done
if [[ "${ca_cnt}" -ne 2 ]]; then
  echo "ERROR: Expected catalog-agents-pool to reset to 2 Pods, got ${ca_cnt}" >&2
  exit 1
fi

log "=== Scenario 2: Batch eval borrowing & reclamation while catalog-actor-live handles turns untouched ==="
ate create atespace team-catalog >/dev/null 2>&1 || true
ate delete actor-template catalog-agent -a team-catalog >/dev/null 2>&1 || true
ate create actor-template -f "${ROOT_DIR}/workloads/catalog-actor-template.yaml"
golden=""
for _ in $(seq 1 60); do
  tpl_json="$(ate get actor-template catalog-agent -a team-catalog -o json 2>/dev/null || true)"
  golden="$("${PYTHON_BIN}" - "${tpl_json}" <<'PY'
import json, sys
raw = sys.argv[1]
idx = raw.find("{")
if idx < 0:
    sys.exit(0)
try:
    obj = json.loads(raw[idx:])
except json.JSONDecodeError:
    sys.exit(0)
gss = obj.get("status", {}).get("goldenSnapshotStatus", {})
if gss.get("errorMessage"):
    sys.stderr.write(f"ERROR: ActorTemplate golden snapshot failed: {gss['errorMessage']}\n")
    sys.exit(2)
print(gss.get("goldenTag", {}).get("name", ""))
PY
)" || exit 1
  if [[ -n "${golden}" ]]; then
    log "ActorTemplate golden snapshot ready: ${golden}"
    break
  fi
  sleep 2
done
if [[ -z "${golden}" ]]; then
  echo "ERROR: Timed out waiting for catalog-agent ActorTemplate golden snapshot" >&2
  exit 1
fi
ate create actor catalog-actor-live -a team-catalog --template catalog-agent
turn1="$(proxy_call catalog-actor-live POST /turn 18081)"
log "catalog-actor-live Turn 1 response: ${turn1}"

# Verify CronJob manifest applies cleanly (paused during active E2E step).
kubectl --context "${KUBECTL_CONTEXT}" apply -f "${ROOT_DIR}/single-cluster/04-background-eval-cronjob.yaml"
kubectl --context "${KUBECTL_CONTEXT}" patch cronjob/background-eval-nightly -n team-checkout --type=merge -p '{"spec":{"suspend":true}}'

for i in 1 2 3; do
  JOB_ID="${i}" SLEEP_SECONDS=300 envsubst '${JOB_ID} ${SLEEP_SECONDS}' < "${ROOT_DIR}/workloads/batch-eval-job-template.yaml" \
    | kubectl --context "${KUBECTL_CONTEXT}" apply -f -
done

eval1_ready=0
eval2_ready=0
for _ in $(seq 1 45); do
  eval1_ready="$(kubectl --context "${KUBECTL_CONTEXT}" get job eval-1 -n team-checkout -o jsonpath='{.status.active}' 2>/dev/null || echo 0)"
  eval2_ready="$(kubectl --context "${KUBECTL_CONTEXT}" get job eval-2 -n team-checkout -o jsonpath='{.status.active}' 2>/dev/null || echo 0)"
  if [[ "${eval1_ready:-0}" -eq 1 && "${eval2_ready:-0}" -eq 1 ]]; then
    break
  fi
  sleep 2
done
if [[ "${eval1_ready:-0}" -ne 1 || "${eval2_ready:-0}" -ne 1 ]]; then
  echo "ERROR: Expected eval-1 and eval-2 to become active (eval-1=${eval1_ready:-0}, eval-2=${eval2_ready:-0})" >&2
  kubectl --context "${KUBECTL_CONTEXT}" get workloads,jobs -n team-checkout >&2 || true
  exit 1
fi
log "Workloads during quiet window (eval-1 & eval-2 borrowing 2 spare CPUs, eval-3 queued):"
kubectl --context "${KUBECTL_CONTEXT}" get workloads -n team-checkout
kubectl --context "${KUBECTL_CONTEXT}" get jobs -n team-checkout

log "Triggering Checkout launch surge (2 -> 4 Pods)..."
kubectl --context "${KUBECTL_CONTEXT}" patch workerpool/checkout-agents-pool -n team-checkout --type=merge -p '{"spec":{"replicas":4}}'
kubectl --context "${KUBECTL_CONTEXT}" wait --for=jsonpath='{.status.readyReplicas}'=4 deployment/checkout-agents-pool -n team-checkout --timeout=180s

turn2="$(proxy_call catalog-actor-live POST /turn 18082)"
log "catalog-actor-live Turn 2 after batch preemption: ${turn2}"
"${PYTHON_BIN}" - "${turn1}" "${turn2}" <<'PY'
import json, sys
t1, t2 = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert t1["turns"] == 1 and t2["turns"] == 2, (t1, t2)
assert t1["session_id"] == t2["session_id"], (t1, t2)
assert t2["sigterm_received"] is False, t2
print(f"Verified catalog-actor-live preserved session={t2['session_id']} turns=1->2 sigterm_received={t2['sigterm_received']}")
PY

kubectl --context "${KUBECTL_CONTEXT}" delete job eval-1 eval-2 eval-3 -n team-checkout --ignore-not-found >/dev/null
kubectl --context "${KUBECTL_CONTEXT}" wait --for=delete pods -l app=background-eval -n team-checkout --timeout=60s || true

log "=== Scenario 3: Direct reclamation of borrowed catalog-agents-pool Pod hosting active stateful actors ==="
kubectl --context "${KUBECTL_CONTEXT}" patch workerpool/checkout-agents-pool -n team-checkout --type=merge -p '{"spec":{"replicas":2}}'
co_cnt=0
for _ in $(seq 1 45); do
  co_cnt="$(kubectl --context "${KUBECTL_CONTEXT}" get pods -n team-checkout -l ate.dev/worker-pool=checkout-agents-pool --no-headers | wc -l | tr -d ' ')"
  if [[ "${co_cnt}" -eq 2 ]]; then
    break
  fi
  sleep 2
done
if [[ "${co_cnt}" -ne 2 ]]; then
  echo "ERROR: Expected checkout-agents-pool to scale down to 2 Pods before Scenario 3 burst, got ${co_cnt}" >&2
  exit 1
fi

kubectl --context "${KUBECTL_CONTEXT}" patch workerpool/catalog-agents-pool -n team-catalog --type=merge -p '{"spec":{"replicas":4}}'
kubectl --context "${KUBECTL_CONTEXT}" wait --for=jsonpath='{.status.readyReplicas}'=4 deployment/catalog-agents-pool -n team-catalog --timeout=180s

# Create 8 more 250m actors alongside catalog-actor-live (9 total = 2.25 CPUs > 2-Pod 2 CPU floor),
# guaranteeing at least one actor spills onto the newly borrowed catalog Pods.
for i in 1 2 3 4 5 6 7 8; do
  ate create actor "catalog-actor-${i}" -a team-catalog --template catalog-agent
  proxy_call "catalog-actor-${i}" POST /turn "$((18090 + i))" >/dev/null
done
ate get actors -a team-catalog
ate get workers

log "Surging Checkout 2 -> 4 Pods to trigger Cohort preemption on borrowed catalog Pods..."
t_reclaim_start="$(now_ts)"
kubectl --context "${KUBECTL_CONTEXT}" patch workerpool/checkout-agents-pool -n team-checkout --type=merge -p '{"spec":{"replicas":4}}'

draining_actor=""
draining_pods=()
for _ in $(seq 1 45); do
  draining_pods=()
  while IFS= read -r pod_line; do
    [[ -n "${pod_line}" ]] && draining_pods+=("${pod_line}")
  done < <(ate get workers 2>/dev/null | awk '$2=="catalog-agents-pool" && $3=="WORKER_STATE_DRAINING" {print $7}')
  if [[ "${#draining_pods[@]}" -gt 0 ]]; then
    break
  fi
  sleep 2
done

if [[ "${#draining_pods[@]}" -eq 0 ]]; then
  echo "ERROR: Expected at least one catalog-agents-pool Pod to enter WORKER_STATE_DRAINING" >&2
  ate get workers >&2 || true
  exit 1
fi

log "Worker table once Cohort reclamation starts draining:"
ate get workers

next_port=18110
for p in "${draining_pods[@]}"; do
  while read -r actor_name; do
    [[ -z "${actor_name}" ]] && continue
    if [[ -z "${draining_actor}" ]]; then
      draining_actor="${actor_name}"
      state_json="$(proxy_call "${actor_name}" GET /state "${next_port}")"
      next_port=$((next_port + 1))
      log "Draining actor ${actor_name} on ${p} before SuspendActor: ${state_json}"
      t_sus_start="$(now_ts)"
      ate suspend actor "${actor_name}" -a team-catalog --mode=sync
      t_sus_end="$(now_ts)"
      sus_elapsed="$("${PYTHON_BIN}" -c "print(f'{float(${t_sus_end})-float(${t_sus_start}):.2f}')")"
      log "Synchronous SuspendActor for ${actor_name} completed in ${sus_elapsed}s"
    else
      ate suspend actor "${actor_name}" -a team-catalog --mode=sync
    fi
  done < <(ate get actors -a team-catalog 2>/dev/null | awk -v pod="${p}" '$4=="ACTOR_STATE_RUNNING" && $5==pod {print $2}')
done

if [[ -z "${draining_actor}" ]]; then
  echo "ERROR: Expected at least one running actor on draining Pods (${draining_pods[*]})" >&2
  ate get actors -a team-catalog >&2 || true
  exit 1
fi

kubectl --context "${KUBECTL_CONTEXT}" wait --for=jsonpath='{.status.readyReplicas}'=4 deployment/checkout-agents-pool -n team-checkout --timeout=180s
t_reclaim_end="$(now_ts)"
elapsed="$("${PYTHON_BIN}" -c "print(f'{float(${t_reclaim_end})-float(${t_reclaim_start}):.2f}')")"
log "Cohort reclamation converged in ${elapsed}s:"
kubectl --context "${KUBECTL_CONTEXT}" get pods -n team-catalog -l ate.dev/worker-pool=catalog-agents-pool

# Suspend an idle floor actor (`catalog-actor-2` in this run) to demonstrate freeing
# a 250m floor slot before resuming the drained actor onto the surviving baseline.
floor_actor="$(ate get actors -a team-catalog 2>/dev/null | awk '$4=="ACTOR_STATE_RUNNING" {print $2}' | head -n 1)"
if [[ -z "${floor_actor}" ]]; then
  echo "ERROR: Expected running actors on surviving floor Pods" >&2
  exit 1
fi
log "Suspending idle floor actor '${floor_actor}' to open a 250m slot on the 2-Pod baseline..."
ate suspend actor "${floor_actor}" -a team-catalog --mode=sync

log "Resuming suspended actor '${draining_actor}' onto a surviving floor Pod..."
t_res_start="$(now_ts)"
ate resume actor "${draining_actor}" -a team-catalog
t_res_end="$(now_ts)"
res_elapsed="$("${PYTHON_BIN}" -c "print(f'{float(${t_res_end})-float(${t_res_start}):.2f}')")"
log "ResumeActor CLI wall-clock for ${draining_actor}: ${res_elapsed}s"
ate get actors -a team-catalog | grep "${draining_actor}"
resumed_turn="$(proxy_call "${draining_actor}" POST /turn "${next_port}")"
log "Post-resume turn on ${draining_actor}: ${resumed_turn}"
resumed_pod="$(ate get actors -a team-catalog 2>/dev/null | awk -v a="${draining_actor}" '$2==a {print $5}')"
resumed_pod_name="${resumed_pod#team-catalog/}"
if [[ -n "${resumed_pod_name}" && "${resumed_pod_name}" != "<none>" ]]; then
  log "Tail of RestoreWorkload / runsc restore on ${resumed_pod_name}:"
  kubectl --context "${KUBECTL_CONTEXT}" logs -n team-catalog "${resumed_pod_name}" -c worker --tail=30 2>/dev/null | grep -E "runsc restore|RestoreWorkload" || true
fi
log "Tail of ResumeActor RPC on ate-api-server:"
kubectl --context "${KUBECTL_CONTEXT}" logs -n ate-system -l app=ate-api-server --tail=50 --prefix=true 2>/dev/null | grep -E "ResumeActor.*${draining_actor}" | tail -n 2 || true
"${PYTHON_BIN}" - "${state_json}" "${resumed_turn}" <<'PY'
import json, sys
pre, r = json.loads(sys.argv[1]), json.loads(sys.argv[2])
assert r["session_id"] == pre["session_id"], (pre, r)
assert r["sigterm_received"] is True, r
assert r["turns"] >= 2, r
assert r["pid"] == 1, r
print(f"Verified drain-safe resume: session={r['session_id']} turns={r['turns']} sigterm_received={r['sigterm_received']} pid={r['pid']}")
PY

log "ALL E2E SCENARIOS PASSED!"
