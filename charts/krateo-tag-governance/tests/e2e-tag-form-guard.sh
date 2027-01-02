#!/usr/bin/env bash
# The tag form's guard (templates/policy.tag-form-guard.yaml) on a disposable kind cluster with Kyverno chart 3.9.2 (v1.19.2), installed with the
# platform values (policies/kyverno/kyverno-values.yaml). The requests are merge patches on the address the form uses, sent through a proxy as the
# person. What is granted is the chart's own rendered RBAC; the tag policy is a stored one that names two keys.
#   A  the form works: a tag is set, changed and removed in an ordinary namespace
#   B  everything else is refused there, one row each: image, service account, replicas, a label of the pod template, another label,
#      app.kubernetes.io/managed-by even when a tag policy names it, an annotation, an owner reference, a finalizer, a tag together with an image
#   C  in the portal's namespace (krateo-system) the guard says nothing
#   D  who is not limited: a service account, somebody outside the group, and a member who may also `update` through another role; a member
#      whose other role gives `patch` alone stays limited, and a member with `update` in ANOTHER namespace too
#   E  an excepted API group: a target of composition.krateo.io is not guarded, the same kind under another group is
#   F  planted: without the guard the refused patches of B go through, so the refusals were the guard; with the guard back they are refused again
#   usage: KUBECONFIG=<disposable kind cluster> tests/e2e-tag-form-guard.sh        PLANT=open: the guard lets everything through. PLANT=turned: the question about `update` is turned round. Both must end red
set -uo pipefail
CHART="$(cd "$(dirname "$0")/.." && pwd)"; SAAS="$(cd "$CHART/../.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
S="$(mktemp -d)"; PIDS=""; N=0; FAILS=0
# shellcheck disable=SC2086
trap '[ -n "$PIDS" ] && kill $PIDS 2>/dev/null; rm -rf "${S:?}"' EXIT
export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
step() { echo; echo "== $* =="; }

helm install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 -n kyverno --create-namespace \
  -f "$SAAS/policies/kyverno/kyverno-values.yaml" --wait --timeout 10m > "$S/kyverno.log" 2>&1 || { tail -20 "$S/kyverno.log"; fail "Kyverno 3.9.2"; exit 1; }
pass "Kyverno 3.9.2 with the platform values"
# a kind of the excepted group and the same kind under another one
for g in composition.krateo.io example.test; do kubectl apply -f - >/dev/null <<Y
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: widgets.$g}
spec:
  group: $g
  scope: Namespaced
  names: {kind: Widget, plural: widgets, singular: widget}
  versions: [{name: v1, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}]
Y
done
cat > "$S/values.yaml" <<'Y'
governance:
  kinds:
    - {apiVersion: apps/v1, kind: Deployment, resource: deployments}
    - {apiVersion: composition.krateo.io/v1, kind: Widget, resource: widgets}
    - {apiVersion: example.test/v1, kind: Widget, resource: widgets}
  remediation:
    targets:
      - {group: apps, kind: Deployment, resource: deployments}
      - {group: composition.krateo.io, kind: Widget, resource: widgets}
      - {group: example.test, kind: Widget, resource: widgets}
Y
helm template tg "$CHART" -n krateo-system -f "$S/values.yaml" --show-only templates/rbac.admin.yaml > "$S/rbac.yaml" && helm template tg "$CHART" -n krateo-system -f "$S/values.yaml" \
  --show-only templates/policy.tag-form-guard.yaml > "$S/guard.yaml" || { fail "render"; exit 1; }
if [ "${PLANT:-}" = open ]; then sed "s/- expression: variables.onlyTags || variables.mayUpdate/- expression: 'true'/" "$S/guard.yaml" > "$S/open.yaml"; cmp -s "$S/guard.yaml" "$S/open.yaml" && { fail "the plant did not change the guard"; exit 1; }; cp "$S/open.yaml" "$S/guard.yaml"; echo "PLANTED: the guard lets everything through"; fi
if [ "${PLANT:-}" = turned ]; then sed "s/variables.onlyTags || variables.mayUpdate/variables.onlyTags || !variables.mayUpdate/" "$S/guard.yaml" > "$S/turned.yaml"; cmp -s "$S/guard.yaml" "$S/turned.yaml" && { fail "the plant did not change the guard"; exit 1; }; cp "$S/turned.yaml" "$S/guard.yaml"; echo "PLANTED: the question about update is turned round"; fi
for n in area-one area-two krateo-system; do kubectl create namespace "$n" >/dev/null 2>&1; kubectl -n "$n" create deployment web --image=registry.example.test/web:1 --replicas=0 >/dev/null; done
for g in composition.krateo.io example.test; do printf 'apiVersion: %s/v1\nkind: Widget\nmetadata: {name: web, namespace: area-one}\nspec: {size: 1}\n' "$g" > "$S/w.yaml"; for _ in 1 2 3 4 5 6; do kubectl apply -f "$S/w.yaml" >/dev/null 2>&1 && break; sleep 3; done; done
kubectl apply -f "$S/rbac.yaml" >/dev/null || fail "the chart's grants"
kubectl apply -f - >/dev/null <<'Y' || fail "the tag policy"
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata:
  name: tag-policy-example
  labels: {krateo.io/tag-policy: "true"}
  annotations: {krateo.io/tag-keys: "cost-center,owner,app.kubernetes.io/managed-by"}
spec:
  validationActions: [Audit]
  matchConstraints: {resourceRules: [{apiGroups: [apps], apiVersions: [v1], operations: [CREATE, UPDATE], resources: [deployments]}]}
  validations: [{expression: "object.metadata.?labels['cost-center'].orValue('') != ''", message: cost-center is missing}]
Y
# carl: outside the group, with the same grant. robot: a service account with it. ula: a member who may also update, in area-one. pat: a member with another role of patch alone
kubectl create clusterrolebinding g-carl --clusterrole=tg-tag-remediator --user=carl >/dev/null
kubectl -n area-one create serviceaccount robot >/dev/null; kubectl create clusterrolebinding g-robot --clusterrole=tg-tag-remediator --serviceaccount=area-one:robot >/dev/null
kubectl -n area-one create role editor --verb=get,update,patch --resource=deployments.apps >/dev/null; kubectl -n area-one create rolebinding editor --role=editor --user=ula >/dev/null
kubectl -n area-one create role patcher --verb=patch --resource=deployments.apps >/dev/null; kubectl -n area-one create rolebinding patcher --role=patcher --user=pat >/dev/null
port=18090; declare -A PORT
person() { local who=$1; shift; port=$((port+1)); PORT[$who]=$port; kubectl proxy --port=$port "$@" >/dev/null 2>&1 & PIDS="$PIDS $!"; }
person ann --as ann --as-group admins; person carl --as carl; person robot --as system:serviceaccount:area-one:robot --as-group system:serviceaccounts --as-group admins
person ula --as ula --as-group admins; person pat --as pat --as-group admins
sleep 3
send() { # send <person> <namespace> <body> <path>: the HTTP status of the merge patch; the answer in $S/out
  curl -s -o "$S/out" -w '%{http_code}' -X PATCH -H 'Content-Type: application/merge-patch+json' -d "$3" "http://127.0.0.1:${PORT[$1]}/apis/$4" 2>/dev/null; }
path() { echo "${1%/*}/namespaces/$2/${1##*/}/web"; }   # apps/v1/deployments area-one -> apps/v1/namespaces/area-one/deployments/web
try() { # try <person> <namespace> <body> [kind]: done | refused (by this guard, with its own text) | the status
  local c; c=$(send "$1" "$2" "$3" "$(path "${4:-apps/v1/deployments}" "$2")")
  if [ "$c" = 200 ]; then echo "done"; elif [ "$c" = 400 ] && grep -q "The tag form changes tags only" "$S/out"; then echo refused; else echo "$c $(head -c 200 "$S/out" | tr -d '\n')"; fi; }
TAG='{"metadata":{"name":"web","labels":{"cost-center":"cc-1"}}}'
IMAGE='{"spec":{"template":{"spec":{"containers":[{"name":"web","image":"registry.example.test/web:2"}]}}}}'
ACCOUNT='{"spec":{"template":{"spec":{"serviceAccountName":"robot"}}}}'
REPLICAS='{"spec":{"replicas":1}}'
guard() { # guard: applied, and seen to refuse (or, planted open, just applied)
  kubectl apply -f "$S/guard.yaml" >/dev/null || { fail "the guard is not accepted"; exit 1; }
  for _ in $(seq 1 60); do [ "$(try ann area-one "{\"metadata\":{\"annotations\":{\"probe\":\"$RANDOM\"}}}")" = refused ] && return 0; [ -n "${PLANT:-}" ] && { sleep 20; return 0; }; sleep 3; done
  fail "the guard never refused anything: $(kubectl get validatingpolicy tg-tag-form-guard -o json | jq -c .status)"; exit 1; }
expect "$(kubectl auth can-i patch deployments.apps -n area-one --as ann --as-group admins)" yes "the chart's grant lets a member patch a Deployment"
expect "$(kubectl auth can-i update deployments.apps -n area-one --as ann --as-group admins)" no "and not update it"
guard

step "A. The tag form works in an ordinary namespace"
spec() { kubectl -n area-one get deployment web -o json | jq -cS .spec; }; SPEC0=$(spec)
expect "$(try ann area-one "$TAG")" "done" "A: a tag is set"
expect "$(kubectl -n area-one get deployment web -o jsonpath='{.metadata.labels.cost-center}')" cc-1 "A: it is on the Deployment"
expect "$(try ann area-one '{"metadata":{"labels":{"cost-center":"cc-2"}}}')" "done" "A: it is changed"
expect "$(try ann area-one '{"metadata":{"labels":{"cost-center":null}}}')" "done" "A: it is removed"
if [ -n "$SPEC0" ] && [ "$(spec)" = "$SPEC0" ]; then pass "A: the spec was never touched"; else fail "A: the spec is not what it was"; fi

step "B. Everything else is refused there"
rows() { # rows <step> <wanted answer>
  while IFS='|' read -r what body; do expect "$(try ann area-one "$body")" "$2" "$1: $what"; done <<T
the image|$IMAGE
the service account|$ACCOUNT
the replicas|$REPLICAS
a label of the pod template|{"spec":{"template":{"metadata":{"labels":{"cost-center":"cc-1"}}}}}
a label no tag policy names|{"metadata":{"labels":{"team":"x"}}}
app.kubernetes.io/managed-by, although a tag policy names it|{"metadata":{"labels":{"app.kubernetes.io/managed-by":"x"}}}
an annotation|{"metadata":{"annotations":{"example.test/a":"x"}}}
an owner reference|{"metadata":{"ownerReferences":[{"apiVersion":"v1","kind":"ConfigMap","name":"x","uid":"00000000-0000-0000-0000-000000000000"}]}}
a finalizer|{"metadata":{"finalizers":["example.test/f"]}}
a tag together with an image|{"metadata":{"labels":{"cost-center":"cc-9"}},"spec":{"template":{"spec":{"containers":[{"name":"web","image":"registry.example.test/web:3"}]}}}}
T
}
rows B refused
expect "$(kubectl -n area-one get deployment web -o json | jq -c '[.metadata.labels["cost-center"], .spec.replicas, .spec.template.spec.containers[0].image]')" '[null,0,"registry.example.test/web:1"]' "B: nothing of it was applied"
try ann area-one "$REPLICAS" >/dev/null; if grep -q "Refused on web: spec" "$S/out"; then pass "B: the answer names what was refused"; else fail "B: the answer does not name it: $(head -c 300 "$S/out" | tr -d '\n')"; fi

step "C. In the portal's namespace the guard says nothing"
expect "$(try ann krateo-system "$REPLICAS")" "done" "C: the replicas"
expect "$(try ann krateo-system "$IMAGE")" "done" "C: the image"
expect "$(try ann area-two "$REPLICAS")" refused "C: control: a second ordinary namespace is guarded"

step "D. Who is not limited"
expect "$(try carl area-one "$REPLICAS")" "done" "D: somebody outside the group"
expect "$(try robot area-one "$IMAGE")" "done" "D: a service account"
expect "$(try ula area-one "$ACCOUNT")" "done" "D: a member who may also update, through another role"
expect "$(try ula area-two "$REPLICAS")" refused "D: the same member where the other role does not reach"
expect "$(try pat area-one '{"spec":{"replicas":3}}')" refused "D: a member whose other role gives patch alone"
kubectl -n area-one delete deployment web >/dev/null; kubectl -n area-one create deployment web --image=registry.example.test/web:1 --replicas=0 >/dev/null

step "E. An excepted API group"
expect "$(try ann area-one '{"spec":{"size":2}}' composition.krateo.io/v1/widgets)" "done" "E: an object of composition.krateo.io is not guarded"
expect "$(try ann area-one '{"spec":{"size":2}}' example.test/v1/widgets)" refused "E: the same kind under another group is"
expect "$(try ann area-one '{"metadata":{"labels":{"owner":"x"}}}' example.test/v1/widgets)" "done" "E: and takes a tag"

step "F. Planted: without the guard the same patches go through"
kubectl delete validatingpolicy tg-tag-form-guard >/dev/null
for _ in $(seq 1 60); do [ "$(try ann area-one '{"metadata":{"annotations":{"probe":"x"}}}')" = "done" ] && break; sleep 3; done
for r in "the image|$IMAGE" "the service account|$ACCOUNT" "the replicas|$REPLICAS"; do expect "$(try ann area-one "${r#*|}")" "done" "F: without the guard: ${r%%|*}"; done
guard
expect "$(try ann area-one '{"spec":{"replicas":5}}')" refused "F: the guard is back: refused again"

echo; echo "$N checks, $FAILS failed"; [ "$FAILS" = 0 ]
