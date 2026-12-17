#!/usr/bin/env bash
# Installs Kueue (default v0.20.6) on the active/specified kubectl context and
# enables metrics.enableClusterQueueResources: true in kueue-manager-config so
# kueue_cluster_queue_resource_usage and kueue_cluster_queue_nominal_quota emit cleanly.
set -euo pipefail

KUEUE_VERSION="${KUEUE_VERSION:-v0.20.6}"
KUBECTL_CONTEXT="${KUBECTL_CONTEXT:-$(kubectl config current-context)}"

echo "Installing Kueue ${KUEUE_VERSION} on context '${KUBECTL_CONTEXT}'..."
kubectl --context "${KUBECTL_CONTEXT}" apply --server-side \
  -f "https://github.com/kubernetes-sigs/kueue/releases/download/${KUEUE_VERSION}/manifests.yaml"

kubectl --context "${KUBECTL_CONTEXT}" wait \
  --for=condition=available deployment/kueue-controller-manager \
  -n kueue-system --timeout=300s

echo "Enabling metrics.enableClusterQueueResources in kueue-manager-config..."
python3 - "${KUBECTL_CONTEXT}" <<'PY'
import json, re, subprocess, sys

ctx = sys.argv[1]
cm_json = subprocess.check_output(
    ["kubectl", "--context", ctx, "get", "configmap", "kueue-manager-config", "-n", "kueue-system", "-o", "json"],
    text=True,
)
cm = json.loads(cm_json)
cfg = cm["data"]["controller_manager_config.yaml"]

if re.search(r"(?m)^[ \t]*enableClusterQueueResources:[ \t]*true\b", cfg):
    print("enableClusterQueueResources is already true.")
else:
    if re.search(r"(?m)^([ \t]*)enableClusterQueueResources:[ \t]*false\b", cfg):
        cfg = re.sub(
            r"(?m)^([ \t]*)enableClusterQueueResources:[ \t]*false\b",
            r"\1enableClusterQueueResources: true",
            cfg,
            count=1,
        )
    else:
        cfg = re.sub(r"(?m)^[ \t]*#[ \t]*enableClusterQueueResources:[^\n]*\n?", "", cfg)
        if re.search(r"(?m)^([ \t]*)metrics:[ \t]*\n([ \t]+)", cfg):
            cfg = re.sub(
                r"(?m)^([ \t]*)metrics:[ \t]*\n([ \t]+)",
                r"\1metrics:\n\2enableClusterQueueResources: true\n\2",
                cfg,
                count=1,
            )
        else:
            cfg += "\nmetrics:\n  bindAddress: :8443\n  enableClusterQueueResources: true\n"

    try:
        import yaml  # Optional sanity check when PyYAML is present
        yaml.safe_load(cfg)
    except ImportError:
        pass

    patch = json.dumps({"data": {"controller_manager_config.yaml": cfg}})
    subprocess.run(
        ["kubectl", "--context", ctx, "patch", "configmap", "kueue-manager-config", "-n", "kueue-system", "--type=merge", "-p", patch],
        check=True,
    )
    print("Patched kueue-manager-config; restarting controller...")
    subprocess.run(
        ["kubectl", "--context", ctx, "rollout", "restart", "deployment/kueue-controller-manager", "-n", "kueue-system"],
        check=True,
    )
PY

kubectl --context "${KUBECTL_CONTEXT}" rollout status \
  deployment/kueue-controller-manager -n kueue-system --timeout=180s
