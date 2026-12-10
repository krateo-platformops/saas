#!/usr/bin/env bash
# Tenant reader end-to-end proof on a disposable kind cluster: the tenant reader role,
# its separate binding policy and its guard, installed from the krateo-capability-roles
# chart in the given saas checkout, on Kyverno chart 3.9.2 (v1.19.2) installed with the
# platform values (policies/kyverno/kyverno-values.yaml). The policies are a
# GeneratingPolicy and a ValidatingPolicy (policies.kyverno.io/v1).
#
#   usage: KUBECONFIG=<disposable kind cluster> tests/e2e-kind.sh
#
# CI runs it on a kind cluster (the chart-e2e-kind job); it installs Kyverno and drives
# real RBAC. Run it after any change to the tenant policies, and before any Kyverno upgrade.
# Steps 9-11 prove orphanDownstreamOnPolicyDelete: deleting the GeneratingPolicies, or
# uninstalling the chart, leaves the generated RoleBindings (same UIDs); a control with the
# setting off shows the bindings go without it. Step 12 proves the catalog admin grants: a user
# in group admins lists the capability ClusterRoles and binds them, with the grants off as the
# control and cluster-admin staying unbindable. Step 13 proves the manage grants and their guard:
# a user in group admins lists, revokes and creates what the Capabilities page offers, and the
# ValidatingAdmissionPolicy narrows ClusterRole deletes to krateo-role-* custom roles; step 13 also proves
# that admins cannot create aggregationRule ClusterRoles without escalate.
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
adminbinding() { k -n "$1" get rolebinding krateo-tenant-admin -o jsonpath='{.roleRef.name}|{.subjects[0].kind}:{.subjects[0].name}' 2>/dev/null; }
uid() { k -n "$1" get rolebinding "$2" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
LONGUSER="very-long-user-name-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
binding() { k -n "$1" get rolebinding krateo-tenant-reader -o jsonpath='{.roleRef.name}|{.subjects[0].kind}:{.subjects[0].name}' 2>/dev/null; }

step "0. Reset test state"
helm uninstall cr >/dev/null 2>&1
k delete generatingpolicy tenant-onboarding --ignore-not-found >/dev/null 2>&1
k delete ns tenant-acme tenant-other tenant-nouser tenant-new tenant-longuser tenant-e2e-login --ignore-not-found --wait=true >/dev/null 2>&1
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
k annotate ns tenant-acme krateo.io/tenant-username=acme >/dev/null   # label and annotation, same user
k create ns tenant-nouser >/dev/null && k label ns tenant-nouser krateo.io/tenant=true >/dev/null
# A user name over 63 characters: onboarding sets the annotation only (label values stop at 63).
k create ns tenant-longuser >/dev/null && k label ns tenant-longuser krateo.io/tenant=true >/dev/null
k annotate ns tenant-longuser krateo.io/tenant-username="$LONGUSER" >/dev/null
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
waitFor 60 sh -c "kubectl -n tenant-longuser get rolebinding krateo-tenant-reader"
expect "$(binding tenant-longuser)" "krateo-role-tenant-reader|User:$LONGUSER" "annotation-only tenant (70-char user name) bound to its annotation"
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

step "9. Deleting the GeneratingPolicies orphans the generated RoleBindings"
# Kyverno v1.19.2 deletes a GeneratingPolicy's downstream resources with the policy unless
# evaluation.orphanDownstreamOnPolicyDelete.enabled is true (pkg/policy/policy_controller.go).
waitFor 90 sh -c "kubectl -n tenant-acme get rolebinding krateo-tenant-admin"
expect "$(adminbinding tenant-acme)" "krateo-role-tenant-admin|User:acme" "tenant-acme has its admin binding too"
R0=$(uid tenant-acme krateo-tenant-reader); A0=$(uid tenant-acme krateo-tenant-admin)
RL0=$(uid tenant-longuser krateo-tenant-reader)
echo "UIDs before: reader=$R0 admin=$A0 reader(longuser)=$RL0"
k delete generatingpolicy krateo-tenant-reader-binding tenant-admin-binding >/dev/null
sleep 90
expect "$(k get generatingpolicy -o name 2>/dev/null | grep -c -e krateo-tenant-reader-binding -e tenant-admin-binding)" "0" "both GeneratingPolicies are gone"
expect "$(uid tenant-acme krateo-tenant-reader)" "$R0" "reader binding survives policy deletion, same UID"
expect "$(uid tenant-acme krateo-tenant-admin)" "$A0" "admin binding survives policy deletion, same UID"
expect "$(uid tenant-longuser krateo-tenant-reader)" "$RL0" "annotation-only tenant's binding survives, same UID"

step "10. helm uninstall of the chart orphans them too"
# Re-install first: the policies come back and adopt the existing bindings.
helm upgrade --install cr "$CHART" -f "$S/values.e2e.yaml" --wait > "$S/reinstall.log" 2>&1 \
  && pass "chart re-installed" || { fail "re-install"; cat "$S/reinstall.log"; }
for p in generatingpolicy/krateo-tenant-reader-binding generatingpolicy/tenant-admin-binding; do
  waitFor 60 sh -c "kubectl get $p -o jsonpath='{.status.conditionStatus.ready}' | grep -qx true" \
    && pass "$p ready" || fail "$p not ready"
done
sleep 20
R1=$(uid tenant-acme krateo-tenant-reader); A1=$(uid tenant-acme krateo-tenant-admin)
echo "UIDs after re-install: reader=$R1 admin=$A1"
expect "$R1|$A1" "$R0|$A0" "re-installed policies adopt the bindings (same UIDs)"
helm uninstall cr --wait >/dev/null 2>&1
sleep 90
expect "$(k get generatingpolicy -o name 2>/dev/null | grep -c -e krateo-tenant-reader-binding -e tenant-admin-binding)" "0" "helm uninstall removed both GeneratingPolicies"
expect "$(uid tenant-acme krateo-tenant-reader)" "$R1" "reader binding survives helm uninstall, same UID"
expect "$(uid tenant-acme krateo-tenant-admin)" "$A1" "admin binding survives helm uninstall, same UID"
expect "$(k get ns tenant-acme tenant-other tenant-new -o name 2>/dev/null | wc -l | tr -d ' ')" "3" "tenant namespaces untouched"
expect "$(k -n tenant-acme get secret secret-acme -o name 2>/dev/null)" "secret/secret-acme" "tenant data untouched"

step "11. Control: tenantReader.orphanDownstreamOnPolicyDelete=false removes the reader bindings"
helm install cr "$CHART" -f "$S/values.e2e.yaml" --set tenantReader.orphanDownstreamOnPolicyDelete=false --wait \
  > "$S/control.log" 2>&1 && pass "control chart installed" || { fail "control install"; cat "$S/control.log"; }
for p in generatingpolicy/krateo-tenant-reader-binding generatingpolicy/tenant-admin-binding; do
  waitFor 60 sh -c "kubectl get $p -o jsonpath='{.status.conditionStatus.ready}' | grep -qx true" \
    && pass "$p ready" || fail "$p not ready"
done
expect "$(k get generatingpolicy krateo-tenant-reader-binding -o jsonpath='{.spec.evaluation.orphanDownstreamOnPolicyDelete.enabled}')" "false" \
  "control: the reader policy has orphanDownstreamOnPolicyDelete off"
sleep 20
A2=$(uid tenant-acme krateo-tenant-admin)
expect "$(binding tenant-acme)" "krateo-role-tenant-reader|User:acme" "control: reader binding present before the delete"
k delete generatingpolicy krateo-tenant-reader-binding >/dev/null
if waitFor 90 sh -c "! kubectl -n tenant-acme get rolebinding krateo-tenant-reader"; then
  pass "control: reader binding GONE after its policy was deleted (orphan off)"
else
  fail "control: reader binding still there after its policy was deleted; the orphan checks above prove nothing"
fi
expect "$(uid tenant-acme krateo-tenant-admin)" "$A2" "control: admin binding (orphan on) survives, same UID"
helm uninstall cr --wait >/dev/null 2>&1

step "12. Catalog admin grants: a user in group admins lists the capability roles and binds them"
# The catalog RESTAction and the role-grant form run as the signed-in user. The fixture gives
# group admins only what the platform's portal grants give them (write RoleBindings in a
# namespace), so the escalation check is the only thing between them and the role.
cat > "$S/values.catalog.yaml" <<'EOF2'
composer:
  enabled: false
tenantReader:
  enabled: false
tenantAdmin:
  enabled: false
capabilities:
  - id: e2e-services-read
    title: Read services
    aggregateTo: [tenant-admin]
    rules:
      - apiGroups: [""]
        resources: [services]
        verbs: [get, list, watch]
EOF2
k create ns e2e-catalog >/dev/null
k apply -f - >/dev/null <<'EOF2'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: e2e-admins-write-rolebindings}
rules:
  - {apiGroups: [rbac.authorization.k8s.io], resources: [rolebindings], verbs: [create, get, list, delete]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: e2e-admins-write-rolebindings, namespace: e2e-catalog}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: e2e-admins-write-rolebindings}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: Group, name: admins}]
EOF2
asadmin() { k --as probe --as-group admins "$@"; }
bindrole() { # bindrole <clusterrole> : the role-grant form's write, as a user in admins
  asadmin -n e2e-catalog create rolebinding "e2e-$1" --clusterrole "$1" --user someone 2>&1; }
caplist() { asadmin get clusterroles -l krateo.io/capability=true -o name 2>&1; }

# Control: grants off. The user can neither list the roles nor bind them.
helm install cr "$CHART" -f "$S/values.catalog.yaml" --set catalog.enabled=false --wait > "$S/catalog-off.log" 2>&1 \
  && pass "chart installed with catalog.enabled=false" || { fail "catalog-off install"; cat "$S/catalog-off.log"; }
expect "$(k get clusterrole cr-catalog-read cr-catalog-bind -o name 2>/dev/null | wc -l | tr -d ' ')" "0" "control: no catalog grant rendered"
out=$(caplist); echo "$out" | grep -q "forbidden" && pass "control: group admins cannot list clusterroles ($(echo "$out" | head -c 90))" \
  || fail "control: list was not forbidden :: $out"
out=$(bindrole krateo-role-tenant-admin); echo "$out" | grep -q "escalation\|attempting to grant RBAC permissions not currently held" \
  && pass "control: binding krateo-role-tenant-admin fails the escalation check" || fail "control: bind was not refused for escalation :: $out"

# Grants on.
helm upgrade cr "$CHART" -f "$S/values.catalog.yaml" --wait > "$S/catalog-on.log" 2>&1 \
  && pass "chart upgraded with the catalog grants" || { fail "catalog-on upgrade"; cat "$S/catalog-on.log"; }
waitFor 30 sh -c "kubectl --as probe --as-group admins get clusterroles -l krateo.io/capability=true -o name | grep -q e2e-services-read"
out=$(caplist)
expect "$out" "clusterrole.rbac.authorization.k8s.io/krateo-capability-e2e-services-read" "group admins lists the capability ClusterRoles by label"
expect "$(asadmin get clusterroles -l krateo.io/aggregated-role=true -o name 2>/dev/null | wc -l | tr -d ' ')" "5" "...and the five aggregating roles"
waitFor 30 sh -c "kubectl --as probe --as-group admins -n e2e-catalog create rolebinding e2e-probe --clusterrole krateo-role-tenant-admin --user someone"
expect "$(asadmin -n e2e-catalog get rolebinding e2e-probe -o name 2>/dev/null)" "rolebinding.rbac.authorization.k8s.io/e2e-probe" \
  "group admins creates a RoleBinding to krateo-role-tenant-admin (bind, no escalation)"
asadmin -n e2e-catalog delete rolebinding e2e-probe >/dev/null 2>&1
out=$(bindrole krateo-capability-e2e-services-read); expect "$(echo "$out" | grep -c 'created')" "1" "group admins binds a single capability ClusterRole"
out=$(bindrole cluster-admin)
echo "$out" | grep -q "forbidden" && pass "binding cluster-admin stays forbidden with the grants on" \
  || fail "cluster-admin bind was NOT refused :: $out"
expect "$(asadmin -n e2e-catalog get rolebinding e2e-cluster-admin -o name 2>/dev/null)" "" "...no RoleBinding to cluster-admin exists"
expect "$(canI escalate clusterroles --as probe --as-group admins)" "no" "group admins holds no escalate"
expect "$(canI create clusterroles --as probe --as-group admins)" "no" "group admins cannot create or edit ClusterRoles"
expect "$(canI list clusterroles --as probe --as-group tenants)" "no" "a tenant group gets no read"
expect "$(canI bind clusterroles/krateo-role-tenant-admin --as probe --as-group tenants)" "no" "a tenant group gets no bind"
helm uninstall cr --wait >/dev/null 2>&1
k delete ns e2e-catalog --ignore-not-found --wait=false >/dev/null 2>&1
k delete clusterrole e2e-admins-write-rolebindings --ignore-not-found >/dev/null 2>&1

step "13. Manage grants: list and revoke the grants the page made, create and delete custom roles, narrowed by the guard"
# catalog.manage.enabled renders three ClusterRoles for group admins (get/list/watch and delete on
# rolebindings, create and delete on clusterroles) and a ValidatingAdmissionPolicy. Kubernetes RBAC cannot
# scope a delete by label or name prefix, so the SubjectAccessReviews below prove the verbs and the real
# requests prove the narrowing, each with a control: manage off (nothing allowed), and the policy binding
# removed (the narrowing is the policy's).
minor=$(k version -o json 2>/dev/null | jq -r '.serverVersion.minor' | tr -d '+')
[ "${minor:-0}" -ge 30 ] && pass "the apiserver serves ValidatingAdmissionPolicy v1 (server minor $minor, GA in 1.30)" \
  || fail "apiserver minor '$minor' is older than 1.30: ValidatingAdmissionPolicy is not GA"
k delete ns e2e-manage --ignore-not-found --wait=true >/dev/null 2>&1
k create ns e2e-manage >/dev/null
k apply -f - >/dev/null <<'EOF2'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: e2e-admins-create-rolebindings}
rules:
  - {apiGroups: [rbac.authorization.k8s.io], resources: [rolebindings], verbs: [create, get]}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: e2e-admins-create-rolebindings, namespace: e2e-manage}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: e2e-admins-create-rolebindings}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: Group, name: admins}]
EOF2
asadmin() { k --as probe --as-group admins "$@"; }
mkbinding() { # mkbinding <name> [labelled] : a RoleBinding to a bindable capability role, as a user in admins
  local lbl=""; [ "${2:-}" = "labelled" ] && lbl=', labels: {krateo.io/capability-grant: "true"}'
  asadmin create -f - 2>&1 <<EOF2
{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"RoleBinding","metadata":{"name":"$1","namespace":"e2e-manage"$( [ -n "$lbl" ] && echo ',"labels":{"krateo.io/capability-grant":"true"}')},"roleRef":{"apiGroup":"rbac.authorization.k8s.io","kind":"ClusterRole","name":"krateo-capability-e2e-services-read"},"subjects":[{"apiGroup":"rbac.authorization.k8s.io","kind":"User","name":"someone"}]}
EOF2
}
mkrole() { # mkrole <name> <labels-json> <aggregationRule-json|none> : a ClusterRole, as a user in admins
  local agg=""; [ "$3" != "none" ] && agg=",\"aggregationRule\":$3"
  asadmin create -f - 2>&1 <<EOF2
{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"$1","labels":$2}$agg,"rules":[]}
EOF2
}
AGG='{"clusterRoleSelectors":[{"matchLabels":{"krateo.io/capability-id":"e2e-services-read"}}]}'
CUSTOM='{"krateo.io/aggregated-role":"true","krateo.io/custom-role":"true"}'

# Control: manage off. The admin can neither list the grants nor delete them, nor create a ClusterRole.
helm install cr "$CHART" -f "$S/values.catalog.yaml" --wait > "$S/manage-off.log" 2>&1 \
  && pass "chart installed with catalog.manage.enabled off" || { fail "manage-off install"; cat "$S/manage-off.log"; }
expect "$(k get clusterrole cr-grants-read cr-grants-revoke cr-custom-roles -o name 2>/dev/null | wc -l | tr -d ' ')" "0" "control: no manage ClusterRole rendered"
expect "$(k get validatingadmissionpolicy cr-manage-guard -o name 2>/dev/null)" "" "control: no guard rendered"
expect "$(canI list rolebindings -A --as probe --as-group admins)" "no" "control: admins cannot list RoleBindings"
expect "$(canI delete rolebindings -n e2e-manage --as probe --as-group admins)" "no" "control: admins cannot delete RoleBindings"
expect "$(canI create clusterroles --as probe --as-group admins)" "no" "control: admins cannot create ClusterRoles"
expect "$(canI delete clusterroles --as probe --as-group admins)" "no" "control: admins cannot delete ClusterRoles"

# On.
helm upgrade cr "$CHART" -f "$S/values.catalog.yaml" --set catalog.manage.enabled=true --wait > "$S/manage-on.log" 2>&1 \
  && pass "chart upgraded with catalog.manage.enabled" || { fail "manage-on upgrade"; cat "$S/manage-on.log"; }
expect "$(k get clusterrole cr-catalog-read cr-catalog-bind -o name 2>/dev/null | wc -l | tr -d ' ')" "2" "the catalog read and bind grants are still there"
admin() { canI "$@" --as probe --as-group admins; }
waitFor 30 sh -c "kubectl auth can-i list rolebindings -A --as probe --as-group admins | grep -qx yes"
expect "$(admin list rolebindings -A)" "yes" "admins list RoleBindings across namespaces"
expect "$(admin delete rolebindings -n e2e-manage)" "yes" "admins delete RoleBindings"
expect "$(admin create clusterroles)" "yes" "admins create ClusterRoles"
expect "$(admin delete clusterroles)" "yes" "admins delete ClusterRoles"
for v in update patch escalate; do expect "$(admin $v clusterroles)" "no" "admins cannot $v ClusterRoles"; done
for v in update patch; do expect "$(admin $v rolebindings -n e2e-manage)" "no" "admins cannot $v RoleBindings"; done
expect "$(admin deletecollection rolebindings -n e2e-manage)" "no" "admins cannot deletecollection RoleBindings"
expect "$(admin deletecollection clusterroles)" "no" "admins cannot deletecollection ClusterRoles"
for what in "list rolebindings -A" "delete rolebindings -n e2e-manage" "create clusterroles" "delete clusterroles"; do
  expect "$(canI $what --as probe --as-group tenants)" "no" "a tenant group cannot: $what"
done

# RoleBindings: no guard. Admins already hold delete on RoleBindings where the platform grants it, so a guard
# would add nothing; Revoke is a plain delete of a grant the page listed by its label.
out=$(mkbinding e2e-grant labelled); echo "$out" | grep -q created && pass "admins create a labelled grant (bind on the capability role, no escalation)" || fail "labelled grant not created :: $out"
out=$(mkbinding e2e-plain 2>&1)
out=$(asadmin -n e2e-manage get rolebindings -l krateo.io/capability-grant=true -o name 2>&1)
expect "$(echo "$out" | grep -c e2e-grant)|$(echo "$out" | grep -c e2e-plain)" "1|0" "the label selector the page lists by returns the grant and not the unlabelled binding"
out=$(asadmin -n e2e-manage delete rolebinding e2e-grant 2>&1); echo "$out" | grep -q deleted \
  && pass "a labelled grant is deleted by admins (Revoke)" || fail "labelled grant not deleted :: $out"
expect "$(asadmin -n e2e-manage get rolebinding e2e-grant -o name 2>/dev/null)" "" "...and it is gone"
asadmin -n e2e-manage delete rolebinding e2e-plain >/dev/null 2>&1

# ClusterRoles. Blocker proof: without escalate the apiserver refuses any create that sets an aggregationRule,
# and any create of rules the caller does not hold, whatever this chart grants (create on clusterroles).
out=$(mkrole krateo-role-e2e-custom "$CUSTOM" "$AGG"); echo "$out" | grep -q "must have cluster-admin privileges to use the aggregationRule" \
  && pass "admins cannot create an aggregationRule ClusterRole without escalate (the apiserver's own refusal)" || fail "aggregationRule create was not refused as expected :: $out"
out=$(asadmin create -f - 2>&1 <<'EOF2'
{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"krateo-role-e2e-rules","labels":{"krateo.io/custom-role":"true"}},"rules":[{"apiGroups":[""],"resources":["services"],"verbs":["get"]}]}
EOF2
); echo "$out" | grep -q "attempting to grant RBAC permissions not currently held" \
  && pass "admins cannot create a ClusterRole with rules they do not hold (escalation check)" || fail "rules create was not refused as expected :: $out"
# Deleting: the guard narrows it to custom roles. The role is made as cluster-admin (kind's default identity).
k apply -f - >/dev/null <<EOF2
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: krateo-role-e2e-custom, labels: {krateo.io/custom-role: "true"}}
rules: []
EOF2
for r in krateo-role-tenant-admin krateo-capability-e2e-services-read cluster-admin; do
  waitFor 60 sh -c "kubectl --as probe --as-group admins delete clusterrole $r --dry-run=server 2>&1 | grep -q 'krateo: only a custom role'"
  out=$(asadmin delete clusterrole "$r" 2>&1); echo "$out" | grep -q "krateo: only a custom role" \
    && pass "deleting $r is refused by the guard" || fail "$r delete was not refused by the guard :: $out"
done
expect "$(k get clusterrole krateo-role-tenant-admin cluster-admin -o name 2>/dev/null | wc -l | tr -d ' ')" "2" "...and both still exist"
out=$(asadmin delete clusterrole krateo-role-e2e-custom 2>&1); echo "$out" | grep -q deleted \
  && pass "a custom role (prefix and label) is deleted" || fail "custom role not deleted :: $out"
# Control: with the policy binding removed, a non-custom role goes. The refusals above were the policy's.
k create -f - >/dev/null <<EOF2
{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"e2e-not-custom"},"rules":[]}
EOF2
k delete validatingadmissionpolicybinding cr-manage-guard >/dev/null
unguarded() { asadmin delete clusterrole e2e-not-custom 2>&1 | grep -q deleted; }
waitFor 60 unguarded && pass "control: without the policy binding admins delete a ClusterRole that is not a custom role (the narrowing was the policy's)" \
  || fail "control: the delete was still refused without the policy binding"
helm uninstall cr --wait >/dev/null 2>&1
k delete ns e2e-manage --ignore-not-found --wait=false >/dev/null 2>&1
k delete clusterrole e2e-admins-create-rolebindings krateo-role-e2e-custom --ignore-not-found >/dev/null 2>&1

# Leave no cluster-scoped test object behind: the stray e2e-configmaps-read would keep
# feeding configmaps into any later tenant reader on this cluster.
k delete clusterrole e2e-configmaps-read e2e-unlabeled-secrets --ignore-not-found >/dev/null 2>&1
k delete ns tenant-acme tenant-other tenant-nouser tenant-new tenant-longuser --ignore-not-found --wait=false >/dev/null 2>&1

echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all tenant-reader checks passed"
