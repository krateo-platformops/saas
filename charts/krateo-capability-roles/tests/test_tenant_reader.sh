#!/usr/bin/env bash
# Regression test for the tenant reader.
#
# 1. The chart renders no ClusterRoleBinding for a tenant: tenants get only namespaced grants (the one it renders is Kyverno's).
# 2. The binding policy evaluates admission requests from Kyverno's background
#    controller (evaluation.skipBackgroundRequests: false). Tenant onboarding creates the
#    tenant namespace through that controller, and Kyverno v1.19.2 skips its requests by
#    default, so a tenant onboarded by Kyverno got no binding. `kyverno test` cannot show
#    this (it has no background controller); tests/e2e-kind.sh proves it on a cluster.
# 3. Every GeneratingPolicy orphans its RoleBindings when the policy is deleted or replaced.
# 4. `kyverno test` runs the guard and binding policies exactly as the chart renders
#    them against tests/tenant-reader fixtures. The guard must accept a read-only role
#    and reject Secrets, wildcards, write verbs, nonResourceURLs and nested aggregation.
#    The binding must generate RoleBinding/krateo-tenant-reader for User:<tenant-user>
#    in a tenant namespace, from the username annotation when set (a user name over 63
#    characters has no label) else the label, and skip namespaces without the tenant
#    label or without either user marker.
#
# Requires: helm, kyverno CLI (>= 1.13). Run from anywhere.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CHART="$(dirname "$HERE")"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# catalog.enabled=false: the catalog admin grants are the only ClusterRoleBindings the chart renders, bound to
# platform admin groups (tests/test_catalog_admin.py); this check is about tenant grants.
crbs=$(helm template cr "$CHART" --set catalog.enabled=false --set tenantAccessCleanup.enabled=false | grep -c '^kind: ClusterRoleBinding' || true)
if [ "$crbs" != "0" ]; then
  echo "FAIL  chart renders $crbs ClusterRoleBinding(s); tenant grants must be namespaced"
  exit 1
fi
echo "PASS  chart renders no ClusterRoleBinding (without the scheduled check's, see test_tenant_admin.sh)"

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
    orphan = ((p["spec"].get("evaluation") or {}).get("orphanDownstreamOnPolicyDelete") or {}).get("enabled")
    if orphan is not True:
        sys.exit("FAIL  GeneratingPolicy %s: evaluation.orphanDownstreamOnPolicyDelete.enabled is %r, want true "
                 "(deleting the policy must not delete the generated RoleBindings)" % (p["metadata"]["name"], orphan))
    print("PASS  GeneratingPolicy %s orphans its RoleBindings on policy delete" % p["metadata"]["name"])
    # the access label: read exactly (none), applied as an empty list
    bl = {v["name"]: v["expression"] for v in p["spec"]["variables"]}.get("blocked", "")
    if not bl.endswith('== "none"') or "lowerAscii" in bl or "upperAscii" in bl or "variables.blocked ? [] :" not in p["spec"]["generate"][0]["expression"]:
        sys.exit("FAIL  GeneratingPolicy %s: the access label is not read exactly (none) or not applied as an empty list" % p["metadata"]["name"])
    print("PASS  GeneratingPolicy %s reads the access label exactly (none)" % p["metadata"]["name"])
PY
# The orphan setting is a chart value: off renders false.
off=$(helm template cr "$CHART" --set tenantReader.orphanDownstreamOnPolicyDelete=false \
  --show-only templates/tenant-reader-policies.yaml | grep -A1 'orphanDownstreamOnPolicyDelete:' | grep -c 'enabled: false' || true)
if [ "$off" != "1" ]; then
  echo "FAIL  tenantReader.orphanDownstreamOnPolicyDelete=false does not render enabled: false"; exit 1
fi
echo "PASS  tenantReader.orphanDownstreamOnPolicyDelete=false renders enabled: false"
kyverno test "$WORK"
