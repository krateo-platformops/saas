#!/usr/bin/env bash
# The onboarding cutover runbook (README.md, "On a live cluster") on a disposable kind
# cluster, with the REAL authn instead of simulated annotations:
#   authn OLD (before the groups annotation) + the live legacy policy
#     -> orphan + delete legacy -> authn NEW (backfill) -> regenerate -> tenant-onboarding
# Logins go through authn's basic strategy, so every clientconfig, certificate and
# annotation is the one authn itself writes.
#
#   usage: KUBECONFIG=<kind> e2e-real-authn.sh <legacy-policy.json> <tenant-onboarding.yaml> <kyverno-values.yaml>
#   env:   AUTHN_OLD (default 0.27.3, krateo-demo's), AUTHN_NEW (default 0.28.1)
#
# Test passwords are random per run and live only in a Secret in the kind cluster.
# Login responses (they carry a client key) are discarded; only the HTTP status is read.
set -uo pipefail
LEGACY="${1:?legacy policy}"; NEW="${2:?new policy}"; VALUES="${3:?kyverno values}"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
AUTHN_OLD="${AUTHN_OLD:-0.27.3}"; AUTHN_NEW="${AUTHN_NEW:-0.28.1}"
CURL_IMAGE="quay.io/curl/curl:8.11.1@sha256:2db4e6a8fd6a0e4d0db5828b2722cf6db15c3005178a4c65588b903e4784ba11"
NS=krateo-system
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export HELM_CONFIG_HOME="$W/helm/config" HELM_CACHE_HOME="$W/helm/cache" HELM_DATA_HOME="$W/helm/data"
k() { kubectl "$@" 2> >(grep -v '^Warning: kyverno.io/v1 ClusterPolicy is deprecated' >&2); }
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
step() { echo; echo "== $* =="; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
complete() { [ "$(kubectl -n "$1" get role,rolebinding,limitrange,resourcequota -o name 2>/dev/null | wc -l | tr -d ' ')" = 4 ]; }
nsuid() { kubectl get ns "$1" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
ann() { kubectl -n $NS get secret "$1-clientconfig" -o json | jq -r --arg k "authn.krateo.io/$2" '.metadata.annotations[$k] // "<none>"'; }
authn() { # authn <version>: authn-crds + authn at the same version (authn's same-cluster rule)
  helm upgrade --install authn-crds oci://ghcr.io/krateo-platformops/charts/authn-crds --version "$1" -n $NS --wait >/dev/null 2>&1 &&
  helm upgrade --install authn oci://ghcr.io/krateo-platformops/charts/authn --version "$1" -n $NS --wait --timeout 10m >/dev/null 2>&1 &&
  kubectl -n $NS rollout status deploy/authn --timeout=300s >/dev/null 2>&1; }
user() { # user <name> <group>: a basic User whose password is in Secret test-passwords
  k apply -f - >/dev/null <<EOF
apiVersion: basic.authn.krateo.io/v1alpha1
kind: User
metadata: {name: $1, namespace: $NS}
spec:
  displayName: $1
  avatarURL: https://example.invalid/$1.png
  groups: [$2]
  passwordRef: {namespace: $NS, name: test-passwords, key: $1}
EOF
}
login() { # login <name>: a real basic login; prints the HTTP status only
  k -n $NS exec curlbox -- sh -c "curl -s -o /dev/null -w '%{http_code}' -u \"$1:\$(cat /pw/$1)\" http://authn.$NS.svc:8082/basic/login"; }

step "0. Reset"
k delete gpol tenant-onboarding --ignore-not-found >/dev/null
k delete clusterpolicy tenant-namespace-on-login --ignore-not-found >/dev/null
k delete ns tenant-admin tenant-authn tenant-alice tenant-bob tenant-carol tenant-dave --ignore-not-found --wait=true >/dev/null 2>&1
k delete ns $NS --ignore-not-found --wait=true >/dev/null 2>&1
k create ns $NS >/dev/null
openssl genrsa 2048 2>/dev/null | k -n $NS create secret generic authn-jwt-signing-key --from-file=private.pem=/dev/stdin >/dev/null
args=(); for u in admin alice bob carol dave; do args+=(--from-literal="$u=$(openssl rand -hex 12)"); done
k -n $NS create secret generic test-passwords "${args[@]}" >/dev/null
k -n $NS run curlbox --image="$CURL_IMAGE" --restart=Never \
  --overrides='{"spec":{"containers":[{"name":"curlbox","image":"'"$CURL_IMAGE"'","command":["sleep","7200"],"volumeMounts":[{"name":"pw","mountPath":"/pw","readOnly":true}]}],"volumes":[{"name":"pw","secret":{"secretName":"test-passwords"}}]}}' >/dev/null
echo clean

step "1. Kyverno 3.9.2 (platform values) and authn $AUTHN_OLD"
helm upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 -n kyverno \
  --create-namespace -f "$VALUES" --wait --timeout 15m > "$W/kyverno.log" 2>&1 \
  && pass "kyverno 3.9.2" || { fail "kyverno install"; tail -20 "$W/kyverno.log"; exit 1; }
authn "$AUTHN_OLD" && pass "authn $AUTHN_OLD" || { fail "authn $AUTHN_OLD install"; exit 1; }
kubectl -n $NS wait pod/curlbox --for=condition=Ready --timeout=180s >/dev/null
waitFor 60 kubectl -n $NS get secret authn-clientconfig && pass "authn minted its own identity (authn-clientconfig) at boot" \
  || fail "no authn-clientconfig"
expect "$(ann authn groups)" "<none>" "authn $AUTHN_OLD writes no groups annotation"
user admin admins; user alice tenants; user bob tenants; user carol tenants; user dave devs
expect "$(login admin)" "200" "admin logs in (before the legacy policy exists, as on krateo-demo)"

step "2. Live legacy policy; tenants onboard through it"
waitFor 90 sh -c "kubectl apply -f '$LEGACY' >/dev/null 2>&1"
waitFor 120 sh -c "[ \"\$(kubectl get clusterpolicy tenant-namespace-on-login -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' 2>/dev/null)\" = True ]" \
  && pass "legacy policy Ready" || fail "legacy policy not Ready"
expect "$(login alice)" "200" "alice logs in"; expect "$(login bob)" "200" "bob logs in"
for u in alice bob; do waitFor 180 complete "tenant-$u" && pass "legacy onboarded tenant-$u" || fail "legacy did not onboard $u"; done
expect "$(kubectl get ns tenant-admin tenant-authn -o name 2>/dev/null)" "" "pre-policy identities (admin, authn) have no tenant"
for u in alice bob; do nsuid "tenant-$u" > "$W/$u.uid"; done

step "3. Runbook 1-2: orphan the legacy downstreams, delete the legacy policy"
n=$(kubectl get clusterpolicy tenant-namespace-on-login -o json | jq '.spec.rules|length')
ops=$(for i in $(seq 0 $((n-1))); do printf '{"op":"add","path":"/spec/rules/%d/generate/orphanDownstreamOnPolicyDelete","value":true},' "$i"; done | sed 's/,$//')
k patch clusterpolicy tenant-namespace-on-login --type=json -p "[$ops]" >/dev/null && pass "orphan flag on all $n legacy rules" || fail "orphan patch rejected"
k delete clusterpolicy tenant-namespace-on-login >/dev/null
sleep 30
for u in alice bob; do
  [ "$(nsuid "tenant-$u")" = "$(cat "$W/$u.uid")" ] && complete "tenant-$u" && pass "tenant-$u intact after legacy deletion" || fail "tenant-$u changed"
done

step "4. Runbook 3: authn $AUTHN_NEW; its backfill stamps every existing clientconfig"
authn "$AUTHN_NEW" && pass "authn $AUTHN_NEW" || { fail "authn $AUTHN_NEW upgrade"; exit 1; }
waitFor 120 sh -c "[ \"\$(kubectl -n $NS get secret alice-clientconfig -o jsonpath='{.metadata.annotations.authn\.krateo\.io/groups}')\" = tenants ]" || true
expect "$(ann alice groups)/$(ann alice strategy)" "tenants/basic" "backfill: alice groups=tenants, strategy=basic"
expect "$(ann bob groups)" "tenants" "backfill: bob groups=tenants"
expect "$(ann admin groups)/$(ann admin strategy)" "admins/basic" "backfill: admin groups=admins, strategy=basic"
expect "$(ann authn strategy)" "self" "backfill: authn's own identity strategy=self"
expect "$(kubectl get ns tenant-admin tenant-authn -o name 2>/dev/null)" "" "backfill with no policy live creates no tenant"

step "5. Runbook 4-5: regenerate the tenants' objects, apply tenant-onboarding"
for u in alice bob; do
  k -n "tenant-$u" delete role/tenant-composition-role rolebinding/tenant-composition-rolebinding \
    limitrange/tenant-default-requests resourcequota/tenant-quota --ignore-not-found >/dev/null
done
waitFor 90 sh -c "kubectl apply -f '$NEW' >/dev/null 2>&1" && pass "GeneratingPolicy accepted" || fail "GeneratingPolicy rejected"
waitFor 120 sh -c "kubectl get gpol tenant-onboarding -o jsonpath='{.status.conditionStatus.ready}' | grep -qx true" \
  && pass "GeneratingPolicy ready" || fail "GeneratingPolicy not ready"
for u in alice bob; do
  waitFor 180 complete "tenant-$u" && pass "tenant-$u regenerated" || fail "tenant-$u not regenerated"
  expect "$(nsuid "tenant-$u")" "$(cat "$W/$u.uid")" "tenant-$u namespace kept (same UID)"
  expect "$(kubectl -n "tenant-$u" get role,rolebinding,limitrange,resourcequota -l generate.kyverno.io/policy-name=tenant-onboarding -o name | wc -l | tr -d ' ')" "4" \
    "tenant-$u objects owned by tenant-onboarding"
done
sleep 20
expect "$(kubectl get ns tenant-admin tenant-authn -o name 2>/dev/null)" "" "generateExisting onboards neither admin nor authn"

step "6. New real logins under authn $AUTHN_NEW"
expect "$(login carol)" "200" "carol (tenants) logs in"; expect "$(login dave)" "200" "dave (devs) logs in"
expect "$(login admin)" "200" "admin logs in again"
waitFor 180 complete tenant-carol && pass "carol (tenants) gets a full tenant" || fail "carol not onboarded"
expect "$(ann carol groups)/$(ann carol strategy)" "tenants/basic" "carol's clientconfig stamped at login"
sleep 20
expect "$(kubectl get ns tenant-dave -o name 2>/dev/null)" "" "dave (devs) gets no tenant"
expect "$(kubectl get ns tenant-admin -o name 2>/dev/null)" "" "admin logging in again gets no tenant"

echo
[ "$FAILS" -gt 0 ] && { echo "$FAILS check(s) failed"; exit 1; }
echo "all real-authn onboarding checks passed"
