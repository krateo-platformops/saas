#!/usr/bin/env bash
# Kyverno 1.13 -> 1.19 upgrade proof on a disposable kind cluster. See README.md.
#
#   usage: e2e.sh <old-release-values.yaml> <onboarding-rbac.json> <onboarding-policy.json>
#
# Inputs are exported read-only from the platform being upgraded: the Kyverno
# release's values (helm get values), the onboarding Kyverno ClusterRoles (a JSON
# array) and the live tenant-namespace-on-login policy.
#
# Kyverno chart 3.3.7 is installed with the old values, the onboarding RBAC and policy
# are applied, and tenants are onboarded through the real trigger (a
# <user>-clientconfig Secret). Then `helm upgrade` to 3.9.2 with ../kyverno-values.yaml
# only (no carried hook pins). The run asserts that no tenant or generated object is
# lost or recreated, that onboarding still works, and that synchronize behaves as it
# did on 1.13.
#
# KUBECONFIG must point at a disposable kind cluster.
set -uo pipefail
S="$(cd "$(dirname "$0")" && pwd)"
OLD_VALUES="${1:?old release values}"; RBAC="${2:?onboarding rbac json}"; POLICY="${3:?onboarding policy}"
VALUES="$S/../kyverno-values.yaml"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
export HELM_CONFIG_HOME="$W/helm/config" HELM_CACHE_HOME="$W/helm/cache" HELM_DATA_HOME="$W/helm/data"
REPO=https://kyverno.github.io/kyverno/
k() { kubectl "$@"; }
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
step() { echo; echo "== $* =="; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
ready() { k get clusterpolicy "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null; }
# uid of every object the onboarding policy generates for a tenant
snapshot() {
  local ns=$1
  { echo "Namespace/$ns $(k get ns "$ns" -o jsonpath='{.metadata.uid}')"
    for kind in role rolebinding limitrange resourcequota; do
      k -n "$ns" get "$kind" -l app.kubernetes.io/managed-by=kyverno -o json \
        | jq -r --arg k "$kind" '.items[] | "\($k)/\(.metadata.name) \(.metadata.uid)"'
    done; } | sort
}
onboard() { k -n krateo-system create secret generic "$1-clientconfig" --from-literal=k=v >/dev/null; }

step "1. Kyverno 3.3.7 with the demo's release values"
helm install kyverno kyverno --repo $REPO --version 3.3.7 -n kyverno --create-namespace \
  -f "$OLD_VALUES" --wait --timeout 10m > "$W/install.log" 2>&1 \
  && pass "kyverno 3.3.7 installed" || { fail "kyverno 3.3.7 install"; cat "$W/install.log"; exit 1; }

step "2. The demo's onboarding RBAC and policy"
jq -c '.[]' "$RBAC" | while read -r cr; do echo "$cr" | k apply -f - >/dev/null; done
waitFor 60 sh -c "kubectl auth can-i create namespaces --as system:serviceaccount:kyverno:kyverno-background-controller | grep -qx yes"
waitFor 60 sh -c "kubectl auth can-i get roles -n x --as system:serviceaccount:kyverno:kyverno-admission-controller | grep -qx yes"
k create ns krateo-system >/dev/null
k apply -f "$POLICY" > "$W/policy.log" 2>&1 && pass "onboarding policy accepted" \
  || { fail "onboarding policy"; cat "$W/policy.log"; exit 1; }
waitFor 60 sh -c "[ \"\$(kubectl get clusterpolicy tenant-namespace-on-login -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}')\" = True ]"
expect "$(ready tenant-namespace-on-login)" "True" "onboarding policy Ready on 1.13"

step "3. Onboard two tenants through the real trigger"
onboard alice; onboard bob
for u in alice bob; do
  waitFor 120 sh -c "kubectl -n tenant-$u get resourcequota -l app.kubernetes.io/managed-by=kyverno -o name | grep -q ."
done
sleep 10
snapshot tenant-alice > "$W/before-alice.txt"; snapshot tenant-bob > "$W/before-bob.txt"
cat "$W/before-alice.txt"
expect "$(wc -l < "$W/before-alice.txt" | tr -d ' ')" "$(wc -l < "$W/before-bob.txt" | tr -d ' ')" "both tenants got the same generated set"
[ "$(wc -l < "$W/before-alice.txt")" -ge 5 ] && pass "tenant-alice has namespace + role + binding + limits + quota" || fail "tenant-alice incomplete"

step "3b. Baseline on 1.13: is a deleted generated Role regenerated?"
k -n tenant-bob delete role tenant-composition-role >/dev/null
if waitFor 120 sh -c "kubectl -n tenant-bob get role tenant-composition-role"; then
  BASELINE=regenerated; echo "INFO  1.13 regenerates a deleted generated Role"
else
  BASELINE=not-regenerated; echo "INFO  1.13 does NOT regenerate a deleted generated Role within 120s"
fi
snapshot tenant-bob > "$W/before-bob.txt"   # re-snapshot: the Role may be new now

step "4. Upgrade to chart 3.9.2 (v1.19.2) with the platform values, no carried hook pins"
if helm upgrade kyverno kyverno --repo $REPO --version 3.9.2 -n kyverno \
     -f "$VALUES" \
     --wait --timeout 15m > "$W/upgrade.log" 2>&1; then pass "helm upgrade 3.3.7 -> 3.9.2"
else fail "helm upgrade"; tail -20 "$W/upgrade.log"; fi
expect "$(helm status kyverno -n kyverno -o json | jq -r .info.status)" "deployed" "release deployed, not failed"
expect "$(k get deploy -n kyverno kyverno-admission-controller -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://')" "v1.19.2" "admission controller runs v1.19.2"
expect "$(k get deploy -n kyverno -o json | jq '[.items[] | select(.status.readyReplicas != .status.replicas)] | length')" "0" "every Kyverno deployment ready"

step "5. Nothing lost or recreated"
sleep 30
expect "$(ready tenant-namespace-on-login)" "True" "onboarding policy Ready on 1.19"
snapshot tenant-alice > "$W/after-alice.txt"; snapshot tenant-bob > "$W/after-bob.txt"
diff -q "$W/before-alice.txt" "$W/after-alice.txt" >/dev/null && pass "tenant-alice: same objects, same UIDs" \
  || { fail "tenant-alice changed"; diff "$W/before-alice.txt" "$W/after-alice.txt"; }
diff -q "$W/before-bob.txt" "$W/after-bob.txt" >/dev/null && pass "tenant-bob: same objects, same UIDs" \
  || { fail "tenant-bob changed"; diff "$W/before-bob.txt" "$W/after-bob.txt"; }

step "6. Onboarding and synchronize still work on 1.19"
onboard carol
waitFor 120 sh -c "kubectl -n tenant-carol get resourcequota -l app.kubernetes.io/managed-by=kyverno -o name | grep -q ." \
  && pass "a new login after the upgrade gets its tenant" || fail "no tenant for a login after the upgrade"
role=$(k -n tenant-alice get role -l app.kubernetes.io/managed-by=kyverno -o jsonpath='{.items[0].metadata.name}')
k -n tenant-alice delete role "$role" >/dev/null
if waitFor 120 sh -c "kubectl -n tenant-alice get role $role"; then AFTER=regenerated; else AFTER=not-regenerated; fi
expect "$AFTER" "$BASELINE" "deleting a generated Role behaves as on 1.13 ($BASELINE)"

echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all Kyverno upgrade checks passed"
