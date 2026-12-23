#!/usr/bin/env bash
# Regression test for the tenant role policies (templates/tenant-admin-policies.yaml).
#
# 1. The rendered policies agree with the chart: the role list is exactly the catalog's roles
#    (aggregationRoles.roles plus tenantReader.roleName), every GeneratingPolicy evaluates the
#    background controller's requests (onboarding creates tenant namespaces through it), and the
#    chart renders no ClusterRoleBinding.
#    The binding is conditioned on the login not being a machine, read from the one annotation
#    of its clientconfig Secret; with no strategies listed, no Secret is looked up at all.
# 2. An invalid tenantAdmin.defaultRole fails the render.
# 3. `kyverno test` runs each case in tests/tenant-admin against the policies as rendered:
#    the guard accepts a valid roles ConfigMap, refuses an unknown role, a malformed user name
#    and binaryData, and ignores other ConfigMaps; the binding gives a tenant the default
#    RoleBinding when no roles ConfigMap exists.
# Role changes through the ConfigMap, the resync and the machine rule need a cluster (resource.Get,
# background controller): they are verified on a live install.
#
# Requires: helm, kyverno CLI (>= 1.19), python3 with PyYAML. Run from anywhere.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CHART="$(dirname "$HERE")"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

helm template cr "$CHART" --show-only templates/tenant-admin-policies.yaml > "$WORK/policies.yaml"
# catalog.enabled=false: the catalog admin grants are the only ClusterRoleBindings the chart renders, bound to
# platform admin groups (tests/test_catalog_admin.py); this check is about tenant grants.
helm template cr "$CHART" --set catalog.enabled=false > "$WORK/all.yaml"

python3 -I - "$WORK/policies.yaml" "$WORK/all.yaml" "$CHART/values.yaml" <<'PY'
import json, sys, yaml
pol = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
allk = [d.get("kind") for d in yaml.safe_load_all(open(sys.argv[2])) if d]
vals = yaml.safe_load(open(sys.argv[3]))
want = [r["name"] for r in vals["aggregationRoles"]["roles"]] + [vals["tenantReader"]["roleName"]]
byname = {p["metadata"]["name"]: p for p in pol}
assert set(byname) == {"tenant-admin-binding", "tenant-roles-guard", "tenant-roles-resync"}, \
    "FAIL  rendered policies: %s" % sorted(byname)
for name in ("tenant-admin-binding", "tenant-roles-guard"):
    roles = {v["name"]: v["expression"] for v in byname[name]["spec"]["variables"]}["roles"]
    assert json.loads(roles) == want, "FAIL  %s roles %s, want the catalog's %s" % (name, roles, want)
print("PASS  binding and guard list exactly the catalog's roles: %s" % want)
skip = (byname["tenant-admin-binding"]["spec"].get("evaluation") or {}).get("skipBackgroundRequests")
assert skip is False, "FAIL  tenant-admin-binding: evaluation.skipBackgroundRequests is %r, want false" % skip
print("PASS  tenant-admin-binding evaluates the background controller's requests")
orphan = ((byname["tenant-admin-binding"]["spec"].get("evaluation") or {}).get("orphanDownstreamOnPolicyDelete") or {}).get("enabled")
assert orphan is True, "FAIL  tenant-admin-binding: evaluation.orphanDownstreamOnPolicyDelete.enabled is %r, want true" % orphan
print("PASS  tenant-admin-binding orphans its RoleBindings on policy delete")
bvars = {v["name"]: v["expression"] for v in byname["tenant-admin-binding"]["spec"]["variables"]}
assert bvars["bindings"].lstrip().startswith("!variables.isMachine &&"), \
    "FAIL  tenant-admin-binding: the binding is not conditioned on the login not being a machine"
for s in vals["tenantAdmin"]["machineIdentities"]["strategies"]:
    assert json.dumps(s) in bvars["isMachine"], "FAIL  isMachine does not name strategy %r" % s
assert ".data" not in bvars["isMachine"] and "authn.krateo.io/strategy" in bvars["isMachine"], \
    "FAIL  isMachine must read the strategy annotation and never the Secret's data"
print("PASS  the binding skips machines, by the strategy annotation only")
# the access label is a mandatory part of the AND chain, next to the machine condition, and the match is exact (no case folding)
assert "&& !variables.blocked &&" in bvars["bindings"] and bvars["bindings"].lstrip().startswith("!variables.isMachine && !variables.blocked &&"), \
    "FAIL  tenant-admin-binding: the access label is not part of the AND chain after the machine condition"
assert bvars["blocked"].endswith('== "none"') and "lowerAscii" not in bvars["blocked"] and "upperAscii" not in bvars["blocked"], \
    "FAIL  tenant-admin-binding: the access label match must be exact, value none"
print("PASS  the admin binding reads the access label exactly (none)")
assert "ClusterRoleBinding" not in allk, "FAIL  the chart renders a ClusterRoleBinding; tenant grants must be namespaced"
print("PASS  chart renders no ClusterRoleBinding")
PY

if helm template cr "$CHART" --set tenantAdmin.defaultRole=emperor >/dev/null 2>&1; then
  echo "FAIL  an invalid tenantAdmin.defaultRole rendered"; exit 1
fi
echo "PASS  an invalid tenantAdmin.defaultRole fails the render"

if helm template cr "$CHART" --set-json 'tenantAdmin.machineIdentities.strategies=[]' \
     --show-only templates/tenant-admin-policies.yaml | grep -E 'isMachine|"secrets"' >/dev/null; then
  echo "FAIL  with no machine strategies the binding still looks a Secret up"; exit 1
fi
echo "PASS  with no machine strategies no Secret is looked up"

for c in "$HERE"/tenant-admin/*/; do
  name="$(basename "$c")"
  mkdir -p "$WORK/cases/$name"
  cp "$c"* "$WORK/cases/$name/"
  cp "$WORK/policies.yaml" "$WORK/cases/$name/"
done
kyverno test "$WORK/cases"

# 4. The refusal texts name the field and the reason, never a value. A roles ConfigMap with a planted user name and a planted
#    role is refused, and neither planted string is in what the guard says. Control: the previous texts (rendered back in) do
#    print them, so this check can fail.
cat > "$WORK/planted.yaml" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: tenant-roles
  namespace: krateo-system
data:
  Planted_User_4711: planted-role-4712
YAML
python3 -I - "$WORK/policies.yaml" "$WORK/policies-old.yaml" <<'PY'
import sys
s = open(sys.argv[1]).read()
new1 = [l for l in s.split("\n") if "an entry has a value that is not one of" in l]
new2 = [l for l in s.split("\n") if "an entry key is not a tenant user name" in l]
assert len(new1) == 1 and len(new2) == 1, "FAIL  the new refusal texts are not rendered once each"
ind = lambda l: l[:len(l) - len(l.lstrip())]
s = s.replace(new1[0], ind(new1[0]) + 'messageExpression: \'variables.badRoles.map(u, u + "=" + variables.data[u]).join(", ")\'')
s = s.replace(new2[0], ind(new2[0]) + 'messageExpression: \'variables.badUsers.join(", ")\'')
open(sys.argv[2], "w").write(s)
PY
refusal() { kyverno apply "$1" --resource "$WORK/planted.yaml" --detailed-results 2>&1 | grep -E '^[0-9]+ - ' || true; }
refusal "$WORK/policies.yaml" > "$WORK/said-new.txt"
refusal "$WORK/policies-old.yaml" > "$WORK/said-old.txt"
if grep -qiE 'planted_user_4711|planted-role-4712' "$WORK/said-new.txt"; then
  echo "FAIL  a planted value is in the refusal text"; cat "$WORK/said-new.txt"; exit 1
fi
grep -q 'tenant-roles' "$WORK/said-new.txt" && grep -qiE 'an entry has a value|an entry key is not' "$WORK/said-new.txt" \
  || { echo "FAIL  the refusal does not carry the new text"; cat "$WORK/said-new.txt"; exit 1; }
grep -qiE 'planted_user_4711|planted-role-4712' "$WORK/said-old.txt" \
  || { echo "FAIL  control: the previous texts did not print the planted values, so this check cannot fail"; cat "$WORK/said-old.txt"; exit 1; }
echo "PASS  refusal texts carry no planted value (control: the previous texts do)"
