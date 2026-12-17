#!/usr/bin/env bash
# Deletes the local KinD cluster and local registry provisioned by setup-kind.sh.
set -euo pipefail

KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-agent-substrate-kueue}"
SUBSTRATE_VERSION="${SUBSTRATE_VERSION:-v1.0.0}"
SUBSTRATE_DIR="${SUBSTRATE_DIR:-/tmp/agent-substrate-${SUBSTRATE_VERSION}}"

if [[ -x "${SUBSTRATE_DIR}/hack/delete-kind-cluster.sh" ]]; then
  KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME}" "${SUBSTRATE_DIR}/hack/delete-kind-cluster.sh"
else
  kind delete cluster --name "${KIND_CLUSTER_NAME}" || true
fi
