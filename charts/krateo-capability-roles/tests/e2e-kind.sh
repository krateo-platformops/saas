#!/usr/bin/env bash
# Tenant reader end-to-end proof on a disposable kind cluster: the tenant reader role,
# its separate binding policy and its guard, installed from the krateo-capability-roles
# chart in the given saas checkout, on Kyverno chart 3.9.2 (v1.19.2) installed with the
# platform values (policies/kyverno/kyverno-values.yaml). The policies are a
# GeneratingPolicy and a ValidatingPolicy (policies.kyverno.io/v1).
#
#   usage: KUBECONFIG=<disposable kind cluster> tests/e2e-kind.sh
#
# Manual (not in CI): it installs Kyverno and drives real RBAC. Run it after any change
# to the tenant reader policies, and before any Kyverno upgrade.
#
# Step 4b onboards a tenant the way the platform does: a <user>-clientconfig Secret in
# krateo-system, and the tenant onboarding GeneratingPolicy (policies/kyverno/tenant-onboarding.yaml)
# creating the namespace through Kyverno's background controller. Namespaces labeled by hand
# (steps 2 and 4) do not show whether the binding policy sees that controller's requests.
set -uo pipefail
CHART="$(cd "$(dirname "$0")/.." && pwd)"
SAAS="$(cd "$CHART/../.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT
export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
k() { kubectl "$@"; }
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
step() { echo; echo "== $* =="; }
canI() { k auth can-i "$@" 2>/dev/null; }
waitFor() { # waitFor <seconds> <cmd...> : retry until the command succeeds
  local t=$1; shift
  for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
binding() { k -n "$1" get rolebinding krateo-tenant-reader -o jsonpath='{.roleRef.name}|{.subjects[0].kind}:{.subjects[0].name}' 2>/dev/null; }

step "0. Reset test state"
helm uninstall cr >/dev/null 2>&1
k delete generatingpolicy tenant-onboarding --ignore-not-found >/dev/null 2>&1
k delete ns tenant-acme tenant-other tenant-nouser tenant-new tenant-e2e-login --ignore-not-found --wait=true >/dev/null 2>&1
k -n krateo-system delete secret e2e-login-clientconfig --ignore-not-found >/dev/null 2>&1
k delete clusterrole e2e-configmaps-read e2e-bad-secrets e2e-bad-wildcard-res e2e-bad-wildcard-group \
  e2e-bad-write e2e-bad-nonresource e2e-bad-nested e2e-unlabeled-secrets --ignore-not-found >/dev/null 2>&1
echo clean

step "1. Kyverno 3.9.2 with the platform values"
if [ "$(helm status kyverno -n kyverno -o json 2>/dev/null | jq -r .info.status)" != "deployed" ]; then
  helm install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 -n kyverno --create-namespace \
    -f "$SAAS/policies/kyverno/kyverno-values.yaml" --wait --timeout 10m > "$S/kyverno-install.log" 2>&1 \
    || { echo "kyverno install failed"; tail -20 "$S/kyverno-install.log"; exit 2; }
fi
echo "kyverno image: $(k get deploy -n kyverno kyverno-admission-controller -o jsonpath='{.spec.template.spec.containers[0].image}')"
expect "$(canI get rolebindings -n default --as system:serviceaccount:kyverno:kyverno-admission-controller)" "yes" \
  "admission controller can read rolebindings"
expect "$(canI bind clusterroles/krateo-role-tenant-reader --as system:serviceaccount:kyverno:kyverno-background-controller)" "yes" \
  "background controller may bind the tenant reader role"
expect "$(canI bind clusterroles/cluster-admin --as system:serviceaccount:kyverno:kyverno-background-controller)" "no" \
  "...and no other role"

step "2. Tenants that exist BEFORE the chart (generateExisting)"
for spec in "tenant-acme acme" "tenant-other other"; do
  set -- $spec
  k create ns "$1" >/dev/null
  k label ns "$1" krateo.io/tenant=true krateo.io/tenant-user="$2" >/dev/null
  k -n "$1" create service clusterip "svc-$2" --tcp=80:80 >/dev/null
  k -n "$1" create secret generic "secret-$2" --from-literal=k=v >/dev/null
  k -n "$1" create configmap "cm-$2" --from-literal=k=v >/dev/null
done
k create ns tenant-nouser >/dev/null && k label ns tenant-nouser krateo.io/tenant=true >/dev/null
echo "tenant-acme, tenant-other (labeled + seeded), tenant-nouser (no user label)"

step "3. Install the chart (one capability: services read, aggregated into tenant-reader)"
cat > "$S/values.e2e.yaml" <<'EOF'
composer:
  enabled: false   # snowplow widgets need the Krateo CRDs; not under test here
capabilities:
  - id: e2e-services-read
    title: Read services
    aggregateTo: [tenant-reader]
    rules:
      - apiGroups: [""]
        resources: [services]
        verbs: [get, list, watch]
EOF
if helm install cr "$CHART" -f "$S/values.e2e.yaml" --wait > "$S/install.log" 2>&1; then
  pass "helm install: policies accepted in one release (grants already in the Kyverno install)"
else
  fail "helm install"; cat "$S/install.log"; exit 1
fi
for p in generatingpolicy/krateo-tenant-reader-binding validatingpolicy/krateo-tenant-reader-guard; do
  waitFor 60 sh -c "kubectl get $p -o jsonpath='{.status.conditionStatus.ready}' | grep -qx true" \
    && pass "$p ready" || { fail "$p not ready"; k get $p -o jsonpath='{.status.conditionStatus}'; echo; }
done

step "4. Bindings generated, namespaced, one per labeled tenant"
waitFor 90 sh -c "kubectl -n tenant-acme get rolebinding krateo-tenant-reader"
expect "$(binding tenant-acme)" "krateo-role-tenant-reader|User:acme" "existing tenant-acme bound to User:acme"
waitFor 60 sh -c "kubectl -n tenant-other get rolebinding krateo-tenant-reader"
expect "$(binding tenant-other)" "krateo-role-tenant-reader|User:other" "existing tenant-other bound to User:other"
sleep 10
expect "$(binding tenant-nouser)" "" "no binding where the tenant-user label is missing"
k create ns tenant-new >/dev/null && k label ns tenant-new krateo.io/tenant=true krateo.io/tenant-user=newbie >/dev/null
waitFor 60 sh -c "kubectl -n tenant-new get rolebinding krateo-tenant-reader"
expect "$(binding tenant-new)" "krateo-role-tenant-reader|User:newbie" "tenant created AFTER the chart gets its binding"
expect "$(k get clusterrolebinding -o json | jq '[.items[] | select(.roleRef.name=="krateo-role-tenant-reader")] | length')" "0" \
  "no ClusterRoleBinding to the tenant reader role"

step "4b. A tenant onboarded by Kyverno (tenant-onboarding), not labeled by hand"
# The namespace is created by Kyverno's background controller. The binding policy must see
# that request (skipBackgroundRequests: false): nothing else touches the namespace here.
k create ns krateo-system --dry-run=client -o yaml | k apply -f - >/dev/null
k apply -f "$SAAS/policies/kyverno/tenant-onboarding.yaml" >/dev/null
waitFor 90 sh -c "kubectl get generatingpolicy tenant-onboarding -o jsonpath='{.status.conditionStatus.ready}' | grep -qx true" \
  && pass "tenant-onboarding ready" || fail "tenant-onboarding not ready: $(k get generatingpolicy tenant-onboarding -o jsonpath='{.status.conditionStatus}')"
k -n krateo-system create secret generic e2e-login-clientconfig --from-literal=k=v >/dev/null
k -n krateo-system annotate secret e2e-login-clientconfig "authn.krateo.io/groups=tenants" >/dev/null
waitFor 90 sh -c "kubectl get ns tenant-e2e-login -o jsonpath='{.metadata.labels.krateo\.io/tenant-user}' | grep -qx e2e-login" \
  && pass "login e2e-login: tenant-onboarding created namespace tenant-e2e-login" || fail "no namespace tenant-e2e-login"
expect "$(k get ns tenant-e2e-login -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}')" "kyverno" \
  "...generated by Kyverno (background controller)"
waitFor 60 sh -c "kubectl -n tenant-e2e-login get rolebinding krateo-tenant-reader"
expect "$(binding tenant-e2e-login)" "krateo-role-tenant-reader|User:e2e-login" \
  "a tenant onboarded by Kyverno gets its binding with the namespace, no other namespace update"
k -n tenant-e2e-login delete rolebinding krateo-tenant-reader >/dev/null
waitFor 90 sh -c "kubectl -n tenant-e2e-login get rolebinding krateo-tenant-reader"
expect "$(binding tenant-e2e-login)" "krateo-role-tenant-reader|User:e2e-login" "...and it is regenerated after deletion"
# orphanDownstreamOnPolicyDelete: deleting tenant-onboarding leaves the namespace; remove it here.
k delete generatingpolicy tenant-onboarding >/dev/null
k -n krateo-system delete secret e2e-login-clientconfig >/dev/null
k delete ns tenant-e2e-login --wait=true >/dev/null 2>&1

step "5. Access boundary, as the tenant user"
expect "$(canI list services -n tenant-acme --as acme)" "yes" "acme lists services in its namespace"
expect "$(k get svc -n tenant-acme --as acme -o name 2>/dev/null)" "service/svc-acme" "acme actually reads its service"
expect "$(canI get secrets -n tenant-acme --as acme)" "no" "acme cannot read secrets in its namespace"
expect "$(canI create services -n tenant-acme --as acme)" "no" "acme cannot write services"
expect "$(canI list services -n tenant-other --as acme)" "no" "acme cannot list another tenant's services"
expect "$(canI list services --all-namespaces --as acme)" "no" "acme cannot list services cluster-wide"
expect "$(canI list configmaps -n tenant-acme --as acme)" "no" "configmaps not readable before a capability grants them"

step "6. A chart extends tenant visibility by aggregation alone (no policy change)"
k apply -f - >/dev/null <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: e2e-configmaps-read
  labels: {rbac.krateo.io/aggregate-to-tenant-reader: "true"}
rules:
  - apiGroups: [""]
    resources: [configmaps]
    verbs: [get, list, watch]
EOF
waitFor 30 sh -c "kubectl auth can-i list configmaps -n tenant-acme --as acme | grep -qx yes"
expect "$(canI list configmaps -n tenant-acme --as acme)" "yes" "configmaps readable after a read-only capability joins"
expect "$(canI list configmaps -n tenant-other --as acme)" "no" "...still only in acme's namespace"

step "7. Guard: aggregated roles must be read-only and Secret-free"
reject() { # reject <name> <rules-yaml-or-extra> <label>
  local out
  out=$(printf '%s\n' "apiVersion: rbac.authorization.k8s.io/v1" "kind: ClusterRole" "metadata:" \
    "  name: $1" "  labels: {rbac.krateo.io/aggregate-to-tenant-reader: \"true\"}" "$2" | k apply -f - 2>&1)
  if echo "$out" | grep -q "krateo-tenant-reader-guard"; then pass "rejected: $3"
  else fail "NOT rejected: $3 :: $out"; k delete clusterrole "$1" --ignore-not-found >/dev/null 2>&1; fi
}
reject e2e-bad-secrets       $'rules:\n- {apiGroups: [""], resources: [secrets], verbs: [get]}' "secrets"
reject e2e-bad-wildcard-res  $'rules:\n- {apiGroups: [""], resources: ["*"], verbs: [get]}' "wildcard resource"
reject e2e-bad-wildcard-group $'rules:\n- {apiGroups: ["*"], resources: [services], verbs: [get]}' "wildcard API group"
reject e2e-bad-write         $'rules:\n- {apiGroups: [""], resources: [services], verbs: [get, create]}' "write verb"
reject e2e-bad-nonresource   $'rules:\n- {nonResourceURLs: ["/metrics"], verbs: [get]}' "nonResourceURLs"
reject e2e-bad-nested        $'aggregationRule:\n  clusterRoleSelectors:\n  - matchLabels: {anything: "true"}\nrules: []' "nested aggregation"
out=$(k patch clusterrole e2e-configmaps-read --type=json \
  -p '[{"op":"add","path":"/rules/-","value":{"apiGroups":[""],"resources":["secrets"],"verbs":["get"]}}]' 2>&1)
echo "$out" | grep -q krateo-tenant-reader-guard && pass "rejected: UPDATE adding secrets to an aggregated role" \
  || fail "NOT rejected: UPDATE adding secrets :: $out"
expect "$(canI get secrets -n tenant-acme --as acme)" "no" "acme still cannot read secrets after the attempts"
k apply -f - >/dev/null 2>&1 <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: e2e-unlabeled-secrets}
rules:
  - {apiGroups: [""], resources: [secrets], verbs: [get]}
EOF
expect "$(k get clusterrole e2e-unlabeled-secrets -o name 2>/dev/null)" "clusterrole.rbac.authorization.k8s.io/e2e-unlabeled-secrets" \
  "guard is scoped: a ClusterRole NOT aggregated into tenant-reader is untouched"

step "8. Synchronize: a deleted binding comes back, every time"
# Deleted twice: kyverno#17453 (fixed after v1.19.2) left a GeneratingPolicy
# downstream absent after its SECOND deletion.
for n in 1 2 3; do
  k -n tenant-acme delete rolebinding krateo-tenant-reader >/dev/null
  waitFor 90 sh -c "kubectl -n tenant-acme get rolebinding krateo-tenant-reader"
  expect "$(binding tenant-acme)" "krateo-role-tenant-reader|User:acme" "binding regenerated after deletion #$n"
done

step "9. Uninstall removes only what it generated"
helm uninstall cr --wait >/dev/null 2>&1
waitFor 60 sh -c "! kubectl -n tenant-acme get rolebinding krateo-tenant-reader"
expect "$(binding tenant-acme)" "" "binding removed with the chart"
expect "$(k get ns tenant-acme tenant-other tenant-new -o name 2>/dev/null | wc -l | tr -d ' ')" "3" "tenant namespaces untouched"
expect "$(k -n tenant-acme get secret secret-acme -o name 2>/dev/null)" "secret/secret-acme" "tenant data untouched"

# Leave no cluster-scoped test object behind: the stray e2e-configmaps-read would keep
# feeding configmaps into any later tenant reader on this cluster.
k delete clusterrole e2e-configmaps-read e2e-unlabeled-secrets --ignore-not-found >/dev/null 2>&1
k delete ns tenant-acme tenant-other tenant-nouser tenant-new --ignore-not-found --wait=false >/dev/null 2>&1

echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all tenant-reader checks passed"
