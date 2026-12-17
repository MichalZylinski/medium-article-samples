#!/usr/bin/env bash
# Creates a local KinD cluster configured for Agent Substrate v1.0.0 + Kueue v0.20.6.
# Prerequisites: docker, go (matching Substrate's go.mod), kubectl, kind, git.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"

KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-agent-substrate-kueue}"
KUBECTL_CONTEXT="kind-${KIND_CLUSTER_NAME}"
SUBSTRATE_VERSION="${SUBSTRATE_VERSION:-v1.0.0}"
SUBSTRATE_DIR="${SUBSTRATE_DIR:-/tmp/agent-substrate-${SUBSTRATE_VERSION}}"
ATE_SYSTEM_CPU_RESERVE="${ATE_KIND_RESERVED_CPU:-1}"

if [[ ! -d "${SUBSTRATE_DIR}/.git" ]]; then
  echo "Cloning agent-substrate/substrate (${SUBSTRATE_VERSION}) into ${SUBSTRATE_DIR}..."
  git clone --depth 1 --branch "${SUBSTRATE_VERSION}" \
    https://github.com/agent-substrate/substrate.git "${SUBSTRATE_DIR}"
fi

echo "Provisioning KinD cluster '${KIND_CLUSTER_NAME}' (ClusterTrustBundle + PodCertificateRequest + gVisor)..."
(
  cd "${SUBSTRATE_DIR}"
  KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME}" \
  ATE_KIND_RESERVED_CPU="${ATE_SYSTEM_CPU_RESERVE}" \
    ./hack/create-kind-cluster.sh

  echo "Installing Agent Substrate ${SUBSTRATE_VERSION} onto ${KUBECTL_CONTEXT}..."
  ATE_INSTALL_KIND=true \
  NO_DEV_ENV=true \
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

  echo "Installing kubectl-ate plugin..."
  go install ./cmd/kubectl-ate
)

KUBECTL_CONTEXT="${KUBECTL_CONTEXT}" "${ROOT_DIR}/deploy/common/install-kueue.sh"

echo "KinD cluster '${KUBECTL_CONTEXT}' is ready."
echo "Next: apply single-cluster manifests:"
echo "  kubectl --context ${KUBECTL_CONTEXT} apply -f ${ROOT_DIR}/single-cluster/00-namespaces-and-priorities.yaml"
echo "  kubectl --context ${KUBECTL_CONTEXT} apply -f ${ROOT_DIR}/single-cluster/01-kueue-cohort.yaml"
echo "  kubectl --context ${KUBECTL_CONTEXT} apply -f ${ROOT_DIR}/single-cluster/02-workerpools.yaml"
