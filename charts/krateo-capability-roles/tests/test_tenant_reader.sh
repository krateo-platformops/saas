#!/usr/bin/env bash
# Regression test for the tenant reader.
#
# 1. The chart never renders a ClusterRoleBinding: tenants get only namespaced grants.
# 2. The binding policy evaluates admission requests from Kyverno's background
#    controller (evaluation.skipBackgroundRequests: false). Tenant onboarding creates the
#    tenant namespace through that controller, and Kyverno v1.19.2 skips its requests by
#    default, so a tenant onboarded by Kyverno got no binding. `kyverno test` cannot show
#    this (it has no background controller); tests/e2e-kind.sh proves it on a cluster.
# 3. `kyverno test` runs the guard and binding policies exactly as the chart renders
#    them against tests/tenant-reader fixtures. The guard must accept a read-only role
#    and reject Secrets, wildcards, write verbs, nonResourceURLs and nested aggregation.
#    The binding must generate RoleBinding/krateo-tenant-reader for User:<tenant-user>
#    in a tenant namespace, and skip namespaces without the tenant or user label.
#
# Requires: helm, kyverno CLI (>= 1.13). Run from anywhere.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CHART="$(dirname "$HERE")"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

crbs=$(helm template cr "$CHART" | grep -c '^kind: ClusterRoleBinding' || true)
if [ "$crbs" != "0" ]; then
  echo "FAIL  chart renders $crbs ClusterRoleBinding(s); tenant grants must be namespaced"
  exit 1
fi
echo "PASS  chart renders no ClusterRoleBinding"

cp "$HERE"/tenant-reader/* "$WORK"/
helm template cr "$CHART" --show-only templates/tenant-reader-policies.yaml > "$WORK/policies.yaml"

python3 -I - "$WORK/policies.yaml" <<'PY'
import sys, yaml
gpols = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == "GeneratingPolicy"]
assert gpols, "FAIL  no GeneratingPolicy rendered"
for p in gpols:
    skip = (p["spec"].get("evaluation") or {}).get("skipBackgroundRequests")
    if skip is not False:
        sys.exit("FAIL  GeneratingPolicy %s: evaluation.skipBackgroundRequests is %r, want false "
                 "(tenant onboarding creates the namespace through Kyverno's background controller)"
                 % (p["metadata"]["name"], skip))
    print("PASS  GeneratingPolicy %s evaluates the background controller's requests" % p["metadata"]["name"])
PY
kyverno test "$WORK"
