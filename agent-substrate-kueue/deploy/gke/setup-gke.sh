#!/usr/bin/env bash
# Creates a GKE Standard 1.37+ cluster on Rapid channel and deploys Agent Substrate v1.0.0 + Kueue v0.20.6.
# Note: For production GKE installs backed by GCS snapshot buckets + Cloud SQL + IAM, use
# https://github.com/ai-on-gke/substrate-gke (`make run`) for Substrate, then run deploy/common/install-kueue.sh.
# This script uses Substrate's self-contained sandbox mode (bundled Postgres + in-cluster rustfs S3)
# so readers can test end-to-end on GKE with a single script.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"

PROJECT_ID="${PROJECT_ID:?Set PROJECT_ID to your GCP project ID}"
ZONE="${ZONE:-us-central1-a}"
CLUSTER_NAME="${CLUSTER_NAME:-agent-substrate-kueue}"
MACHINE_TYPE="${MACHINE_TYPE:-n2-standard-4}"
MIN_CPU_PLATFORM="${MIN_CPU_PLATFORM:-Intel Ice Lake}"
NUM_NODES="${NUM_NODES:-3}"
GKE_VERSION="${GKE_VERSION:-1.37}"
SUBSTRATE_VERSION="${SUBSTRATE_VERSION:-v1.0.0}"
SUBSTRATE_DIR="${SUBSTRATE_DIR:-/tmp/agent-substrate-${SUBSTRATE_VERSION}}"

echo "Provisioning GKE Standard cluster '${CLUSTER_NAME}' (${NUM_NODES}x ${MACHINE_TYPE}, min CPU '${MIN_CPU_PLATFORM}') in ${ZONE}..."
if ! gcloud container clusters describe "${CLUSTER_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  cpu_flag=()
  if [[ -n "${MIN_CPU_PLATFORM}" ]]; then
    cpu_flag=(--min-cpu-platform="${MIN_CPU_PLATFORM}")
  fi
  gcloud container clusters create "${CLUSTER_NAME}" \
    --project="${PROJECT_ID}" \
    --zone="${ZONE}" \
    --release-channel=rapid \
    --cluster-version="${GKE_VERSION}" \
    --machine-type="${MACHINE_TYPE}" \
    "${cpu_flag[@]}" \
    --num-nodes="${NUM_NODES}"
fi

gcloud container clusters get-credentials "${CLUSTER_NAME}" \
  --zone="${ZONE}" --project="${PROJECT_ID}"

KUBECTL_CONTEXT="$(kubectl config current-context)"

if [[ ! -d "${SUBSTRATE_DIR}/.git" ]]; then
  echo "Cloning agent-substrate/substrate (${SUBSTRATE_VERSION}) into ${SUBSTRATE_DIR}..."
  git clone --depth 1 --branch "${SUBSTRATE_VERSION}" \
    https://github.com/agent-substrate/substrate.git "${SUBSTRATE_DIR}"
fi

echo "Installing Agent Substrate ${SUBSTRATE_VERSION} (gVisor sandbox mode) onto '${KUBECTL_CONTEXT}'..."
# Note: ate-setup --kind deploys in-cluster Postgres and rustfs S3 (no GCS/Cloud SQL required),
# and its preflight checks `docker info` locally even when targeting a GKE --context.
# Use https://github.com/ai-on-gke/substrate-gke (`make run`) instead if you do not have Docker
# locally or want Cloud SQL + GCS snapshot storage.
if ! docker info >/dev/null 2>&1; then
  echo "ERROR: Local Docker daemon is required by 'ate-setup --kind' preflight." >&2
  echo "Start Docker or install Substrate via https://github.com/ai-on-gke/substrate-gke, then run deploy/common/install-kueue.sh." >&2
  exit 1
fi
(
  cd "${SUBSTRATE_DIR}"
  go run ./cmd/ate-setup \
    --kind \
    --no-dev-env \
    --context="${KUBECTL_CONTEXT}" \
    --image-repo=ghcr.io/agent-substrate/substrate \
    --image-tag="${SUBSTRATE_VERSION}" \
    --credential-provider='{"name":"k8s.io"}' \
    --ingress-allowed-spiffe-ids=spiffe://cluster.local/ns/ate-system/sa/atenet-client \
    --rollout-timeout=5m \
    deploy ate-system --sandbox-classes=gvisor

  go install ./cmd/kubectl-ate
)

KUBECTL_CONTEXT="${KUBECTL_CONTEXT}" "${ROOT_DIR}/deploy/common/install-kueue.sh"

echo "GKE cluster '${KUBECTL_CONTEXT}' is ready."
echo "Next: apply single-cluster manifests:"
echo "  kubectl --context ${KUBECTL_CONTEXT} apply -f ${ROOT_DIR}/single-cluster/00-namespaces-and-priorities.yaml"
echo "  kubectl --context ${KUBECTL_CONTEXT} apply -f ${ROOT_DIR}/single-cluster/01-kueue-cohort.yaml"
echo "  kubectl --context ${KUBECTL_CONTEXT} apply -f ${ROOT_DIR}/single-cluster/02-workerpools.yaml"
