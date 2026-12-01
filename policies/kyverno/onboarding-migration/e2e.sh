#!/usr/bin/env bash
# Tenant onboarding migration proof on a disposable kind cluster:
#   legacy ClusterPolicy tenant-namespace-on-login (kyverno.io/v1, deprecated in 1.19)
#     -> GeneratingPolicy tenant-onboarding (policies.kyverno.io/v1)
# with no tenant lost or recreated.
#
#   usage: KUBECONFIG=<kind> e2e.sh <legacy-policy.json> <tenant-onboarding.yaml> <kyverno-values.yaml>
#
# authn is simulated by its contract: every <user>-clientconfig carries
# authn.krateo.io/groups (the certificate groups, one per line) and
# authn.krateo.io/strategy; at startup authn 0.28.0 stamps clientconfigs written before it.
#
# The legacy policy is the live one exported from the platform. Kyverno is installed
# (or upgraded) to chart 3.9.2 with the platform values ONLY: no hand-applied controller
# roles, so the run proves the values file carries every grant both policies need.
set -uo pipefail
LEGACY="${1:?legacy policy}"; NEW="${2:?new policy}"; VALUES="${3:?kyverno values}"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export HELM_CONFIG_HOME="$W/helm/config" HELM_CACHE_HOME="$W/helm/cache" HELM_DATA_HOME="$W/helm/data"
k() { kubectl "$@" 2> >(grep -v '^Warning: kyverno.io/v1 ClusterPolicy is deprecated' >&2); }
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
step() { echo; echo "== $* =="; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
snap() { { echo "Namespace/$1 $(kubectl get ns "$1" -o jsonpath='{.metadata.uid}' 2>/dev/null)"
           kubectl -n "$1" get role,rolebinding,limitrange,resourcequota -o json 2>/dev/null \
             | jq -r '.items[] | "\(.kind)/\(.metadata.name) \(.metadata.uid)"'; } | sort; }
complete() { [ "$(kubectl -n "$1" get role,rolebinding,limitrange,resourcequota -o name 2>/dev/null | wc -l | tr -d ' ')" = 4 ]; }
# login <user> [groups] [strategy]: what authn writes on a login. Groups are one per line;
# with no groups the Secret has no annotations (written before authn 0.28.0).
login() {
  kubectl -n krateo-system create secret generic "$1-clientconfig" --from-literal=k=v >/dev/null
  [ $# -ge 2 ] && stamp "$1" "$2" "${3:-oauth}"; return 0; }
# stamp <user> <groups> <strategy>: authn's annotations (the 0.28.0 backfill does this
# to existing clientconfigs).
stamp() {
  kubectl -n krateo-system annotate secret "$1-clientconfig" --overwrite \
    "authn.krateo.io/groups=$2" "authn.krateo.io/strategy=$3" >/dev/null; }
NL=$'\n'

step "0. Reset"
k delete gpol tenant-onboarding --ignore-not-found >/dev/null
k delete clusterpolicy tenant-namespace-on-login --ignore-not-found >/dev/null
k delete ns tenant-alice tenant-bob tenant-carol tenant-dave tenant-erin tenant-frank tenant-dora tenant-svc-export \
  tenant-admin tenant-authn tenant-seed tenant-old tenant-multi tenant-mixed tenant-nogroups --ignore-not-found --wait=true >/dev/null 2>&1
k delete ns krateo-system --ignore-not-found --wait=true >/dev/null 2>&1
k delete clusterrole kyverno:tenant-isolation:admission-controller kyverno:tenant-isolation:background-controller --ignore-not-found >/dev/null
k create ns krateo-system >/dev/null
# Logins that predate the legacy policy, as admin and authn do on krateo-demo: the
# legacy policy (generateExisting: false) never onboarded them.
login admin; login authn; login old
echo clean

step "1. Kyverno 3.9.2 with the platform values only"
helm upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 -n kyverno \
  --create-namespace -f "$VALUES" --wait --timeout 15m > "$W/kyverno.log" 2>&1 \
  && pass "kyverno 3.9.2 with $(basename "$VALUES")" || { fail "kyverno install/upgrade"; tail -20 "$W/kyverno.log"; exit 1; }
sar() { kubectl create -o jsonpath='{.status.allowed}' -f - <<EOF
{"apiVersion":"authorization.k8s.io/v1","kind":"SubjectAccessReview","spec":{"user":"system:serviceaccount:kyverno:kyverno-$1","resourceAttributes":{"verb":"$2","group":"$3","resource":"$4","namespace":"$5"}}}
EOF
}
waitFor 60 sh -c "[ \"\$(kubectl auth can-i create namespaces --as system:serviceaccount:kyverno:kyverno-background-controller)\" = yes ]"
expect "$(sar background-controller create '' namespaces '')" "true" "background controller creates tenant namespaces"

step "2. Legacy onboarding policy and tenants created by it"
waitFor 90 sh -c "kubectl apply -f '$LEGACY' >/dev/null 2>&1"
waitFor 120 sh -c "[ \"\$(kubectl get clusterpolicy tenant-namespace-on-login -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' 2>/dev/null)\" = True ]" \
  && pass "legacy policy Ready" || fail "legacy policy not Ready"
login alice; login bob
for u in alice bob; do waitFor 180 complete "tenant-$u" || fail "legacy did not onboard $u"; done
snap tenant-alice > "$W/alice.before"; snap tenant-bob > "$W/bob.before"
expect "$(wc -l < "$W/alice.before" | tr -d ' ')" "5" "legacy onboarded tenant-alice (namespace + 4 objects)"
expect "$(kubectl get ns tenant-admin tenant-authn -o name 2>/dev/null)" "" "logins older than the legacy policy have no tenant (admin, authn)"

step "2b. Why authn is upgraded only after the legacy policy is gone"
# The legacy policy fires on UPDATE of a clientconfig, and authn 0.28.0's backfill
# annotates every existing one. Stamping a pre-policy login while the legacy policy is
# live mints a tenant for it, whatever its groups.
stamp old "admins" unknown
waitFor 120 sh -c "kubectl get ns tenant-old" \
  && pass "hazard reproduced: legacy policy onboarded a pre-policy login on its annotation UPDATE" \
  || fail "annotation UPDATE did not fire the legacy policy (runbook order assumption wrong)"

step "3. Handover: orphan flag on every legacy rule, then delete the legacy policy"
n=$(kubectl get clusterpolicy tenant-namespace-on-login -o json | jq '.spec.rules|length')
ops=$(for i in $(seq 0 $((n-1))); do printf '{"op":"add","path":"/spec/rules/%d/generate/orphanDownstreamOnPolicyDelete","value":true},' "$i"; done | sed 's/,$//')
k patch clusterpolicy tenant-namespace-on-login --type=json -p "[$ops]" >/dev/null \
  && pass "orphanDownstreamOnPolicyDelete accepted on all $n legacy rules" || fail "orphan patch rejected"
k delete clusterpolicy tenant-namespace-on-login >/dev/null
sleep 45
[ "$(snap tenant-alice)" = "$(cat "$W/alice.before")" ] && [ "$(snap tenant-bob)" = "$(cat "$W/bob.before")" ] \
  && pass "legacy policy deleted: tenants intact, same UIDs" || fail "a tenant changed when the legacy policy was deleted"

step "3a. authn 0.28.0 backfill: every existing clientconfig stamped, with no policy live"
stamp alice "tenants" unknown; stamp bob "tenants" unknown
stamp admin "admins" unknown; stamp authn "authn" self
sleep 20
expect "$(kubectl get ns tenant-admin tenant-authn -o name 2>/dev/null)" "" "backfill with no policy live creates nothing"

step "3b. Regenerate the legacy tenants' objects under the new policy (namespace and data untouched)"
# Kyverno v1.19.2 supports no in-place ownership transfer. A GeneratingPolicy skips an
# existing object it did not generate (pkg/cel/libs/context.go isManagedByPolicy), and the
# protect-generation-labels webhook rejects anyone else setting generate labels. So each
# legacy tenant's Role, RoleBinding, LimitRange and ResourceQuota are deleted here and
# recreated by the GeneratingPolicy's generateExisting (step 4). The tenant Namespace,
# and everything the tenant created in it, is never touched.
for u in alice bob; do kubectl get ns "tenant-$u" -o jsonpath='{.metadata.uid}' > "$W/$u.nsuid"; done
date +%s > "$W/gap.start"
for u in alice bob; do
  k -n "tenant-$u" delete role/tenant-composition-role rolebinding/tenant-composition-rolebinding \
    limitrange/tenant-default-requests resourcequota/tenant-quota --ignore-not-found >/dev/null
done
expect "$(kubectl -n tenant-alice get role,rolebinding,limitrange,resourcequota -o name 2>/dev/null | wc -l | tr -d ' ')" "0" "legacy tenant-alice's 4 objects removed"

step "4. GeneratingPolicy tenant-onboarding"
waitFor 90 sh -c "kubectl apply -f '$NEW' >/dev/null 2>&1" && pass "GeneratingPolicy accepted" || fail "GeneratingPolicy rejected"
waitFor 120 sh -c "kubectl get gpol tenant-onboarding -o jsonpath='{.status.conditionStatus.ready}' | grep -qx true" \
  && pass "GeneratingPolicy ready" || { fail "GeneratingPolicy not ready"; kubectl get gpol tenant-onboarding -o jsonpath='{.status.conditionStatus}'; echo; }

step "5. Legacy tenants regenerated and managed; namespaces and data untouched"
for u in alice bob; do
  waitFor 180 complete "tenant-$u" && pass "tenant-$u: 4 objects regenerated" || fail "tenant-$u not regenerated"
done
echo "INFO  access gap (delete -> all regenerated): $(( $(date +%s) - $(cat "$W/gap.start") ))s, upper bound incl. policy install"
for u in alice bob; do
  expect "$(kubectl get ns "tenant-$u" -o jsonpath='{.metadata.uid}')" "$(cat "$W/$u.nsuid")" "tenant-$u namespace kept (same UID)"
  expect "$(kubectl -n "tenant-$u" get role,rolebinding,limitrange,resourcequota -l generate.kyverno.io/policy-name=tenant-onboarding -o name | wc -l | tr -d ' ')" "4" \
    "tenant-$u objects now owned by tenant-onboarding"
done
expect "$(kubectl -n tenant-alice get rolebinding tenant-composition-rolebinding -o jsonpath='{.subjects[0].kind}:{.subjects[0].name}')" "User:alice" "tenant-alice binding still for User:alice"

expect "$(kubectl get ns tenant-admin tenant-authn -o name 2>/dev/null)" "" "generateExisting skips existing non-tenants (admin: admins, authn: self)"

step "6. A new login gets a full tenant"
login carol tenants
waitFor 180 complete tenant-carol && pass "tenant-carol: namespace + role, binding, limitrange, quota" || fail "tenant-carol incomplete"
expect "$(kubectl get ns tenant-carol -o jsonpath='{.metadata.labels.krateo\.io/tenant}/{.metadata.labels.krateo\.io/tenant-user}')" "true/carol" "namespace labels tenant=true, tenant-user=carol"
expect "$(kubectl -n tenant-carol get rolebinding tenant-composition-rolebinding -o jsonpath='{.subjects[0].kind}:{.subjects[0].name}')" "User:carol" "binding subject User:carol"
expect "$(kubectl -n tenant-carol get resourcequota tenant-quota -o jsonpath='{.spec.hard.requests\.cpu}/{.spec.hard.requests\.memory}/{.spec.hard.pods}')" "14/24Gi/100" "quota as on the live policy"

step "7. Only the tenants group is onboarded"
login svc-export "krateo:services" serviceaccount
login seed "krateo:snowplow-seed" serviceaccount
login mixed "admins${NL}krateo:services" basic
login nogroups
login multi "Sales, EMEA${NL}tenants" oidc
login dave tenants
waitFor 180 complete tenant-dave && pass "control: a tenants login at the same time is onboarded" || fail "control login dave not onboarded"
waitFor 180 complete tenant-multi && pass "groups split on newline: 'Sales, EMEA' + tenants is onboarded" || fail "multi-group tenant not onboarded"
for u in svc-export seed mixed nogroups; do
  expect "$(kubectl get ns "tenant-$u" -o name 2>/dev/null)" "" "no tenant for $u"
done

step "8. Self-healing, every time"
for n in 1 2 3; do
  k -n tenant-carol delete role tenant-composition-role >/dev/null
  waitFor 120 sh -c "kubectl -n tenant-carol get role tenant-composition-role" \
    && pass "deleted Role recreated (#$n)" || fail "deleted Role not recreated (#$n)"
done
k -n tenant-alice delete resourcequota tenant-quota >/dev/null
waitFor 120 sh -c "kubectl -n tenant-alice get resourcequota tenant-quota" \
  && pass "an adopted tenant's deleted quota is recreated" || fail "adopted tenant not self-healed"

step "9. Deleting the policy never deletes tenants"
for u in alice bob carol dave; do snap "tenant-$u" > "$W/$u.pre"; done
k delete gpol tenant-onboarding >/dev/null
sleep 60
ok=1; for u in alice bob carol dave; do [ "$(snap "tenant-$u")" = "$(cat "$W/$u.pre")" ] || ok=0; done
[ $ok = 1 ] && pass "policy deleted: all four tenants intact, same UIDs" || fail "a tenant changed after the policy was deleted"

echo
[ "$FAILS" -gt 0 ] && { echo "$FAILS check(s) failed"; exit 1; }
echo "all onboarding migration checks passed"
