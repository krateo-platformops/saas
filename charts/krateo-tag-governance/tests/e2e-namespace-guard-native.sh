#!/usr/bin/env bash
# The native Namespace guard end to end on a kind cluster WITHOUT Kyverno: a real `helm install`, the order (the policy and its
# binding first, the grant only once they exist), and what the policy refuses and admits, in every namespace, with controls.
#
#   - install 1 creates the ValidatingAdmissionPolicy and its binding and NOT the grant; its NOTES say to upgrade once more;
#   - install 2 adds the grant;
#   - control: without the policy's binding the same patches are accepted (so the refusals are the policy, not RBAC);
#   - the refusals: a pod-security label on kube-system and on another namespace, the tenant label, another annotation, a mixed patch,
#     a change to the owner references or the finalizers, the access label of identity-lifecycle;
#   - the admissions: the display-name annotation (set, change, removal, null), and a service account (the access label, set and removed)
#     and a user outside the guard groups holding the same grant;
#   - a renderer that may not read the policies fails (an error, no grant); a made-up person holding the group system:serviceaccounts is guarded;
#   - removal order, printed from helm's own output;
#   - the grant is dropped by the next render when the policy is gone (the limit first, then the grant).
# The CRDs of the portal kinds and of Kyverno's ValidatingPolicy are stubs: Kyverno is not installed, so only the native policy acts.
#
#   usage: KUBECONFIG=<disposable kind cluster> tests/e2e-namespace-guard-native.sh
set -uo pipefail
CHART="$(cd "$(dirname "$0")/.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
REL=nsg
NS=krateo-system
POL=$REL-namespace-guard-native
S="$(mktemp -d)"
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
VALUES=(--set governance.namespaceGuard.enabled=true --set governance.remediation.namespaces.enabled=true)
kill_proxies() { kill $(jobs -p) 2>/dev/null; }
trap 'kill_proxies; rm -rf "$S"' EXIT

helm uninstall "$REL" -n "$NS" >/dev/null 2>&1
kubectl create ns "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
helm template "$REL" "$CHART" -n "$NS" "${VALUES[@]}" > "$S/render.yaml" || { echo "render failed"; exit 2; }
python3 -I - "$S/render.yaml" "$S/crds.yaml" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
plural = lambda k: {"Listy": "listies"}.get(k) or k.lower() + ("es" if k.endswith("x") else "" if k.endswith("s") else "s")
crds, seen = [], set()
for d in docs:
    g, _, v = d["apiVersion"].rpartition("/")
    if g == "" or g.endswith(".k8s.io") or "." not in g or (g, d["kind"]) in seen:
        continue
    seen.add((g, d["kind"]))
    scope = "Cluster" if d["kind"] == "ValidatingPolicy" else "Namespaced"
    crds.append({"apiVersion": "apiextensions.k8s.io/v1", "kind": "CustomResourceDefinition",
        "metadata": {"name": f"{plural(d['kind'])}.{g}"},
        "spec": {"group": g, "scope": scope, "names": {"kind": d["kind"], "plural": plural(d["kind"])},
                 "versions": [{"name": v, "served": True, "storage": True,
                               "schema": {"openAPIV3Schema": {"type": "object", "x-kubernetes-preserve-unknown-fields": True}}}]}})
yaml.safe_dump_all(crds, open(sys.argv[2], "w"))
PY
kubectl apply -f "$S/crds.yaml" >/dev/null && kubectl wait --for=condition=Established --timeout=60s -f "$S/crds.yaml" >/dev/null \
  && pass "0: stub CRDs established (Kyverno is not installed)" || fail "0: stub CRDs"
kubectl create ns tenant-a >/dev/null 2>&1; kubectl label ns tenant-a krateo.io/tenant=true --overwrite >/dev/null
kubectl create ns plain-b >/dev/null 2>&1

step() { echo; echo "== $* =="; }

step "1. First install: the policy and its binding, not the grant"
helm install "$REL" "$CHART" -n "$NS" "${VALUES[@]}" > "$S/install1.txt" 2>&1 || { cat "$S/install1.txt"; fail "1: helm install failed"; }
kubectl get validatingadmissionpolicy "$POL" >/dev/null 2>&1 && pass "1: the native policy exists" || fail "1: no native policy"
kubectl get validatingadmissionpolicybinding "$POL" >/dev/null 2>&1 && pass "1: its binding exists" || fail "1: no binding"
kubectl get clusterrolebinding "$REL-tag-namespace-patcher" >/dev/null 2>&1 && fail "1: the grant exists before the policy was there" || pass "1: the grant is NOT rendered at the first install"
grep -q "run the upgrade once more" "$S/install1.txt" && pass "1: NOTES say to run the upgrade once more" || fail "1: NOTES do not say so"
expect "$(kubectl get validatingadmissionpolicy "$POL" -o jsonpath='{.spec.failurePolicy}')" "Fail" "1: failurePolicy is Fail"
expect "$(kubectl get validatingadmissionpolicybinding "$POL" -o jsonpath='{.spec.validationActions[0]}')" "Deny" "1: the binding denies"

step "2. Second render, after the binding is old enough (enforceAfterSeconds, default 10): the grant"
helm upgrade "$REL" "$CHART" -n "$NS" "${VALUES[@]}" > "$S/install1b.txt" 2>&1
kubectl get clusterrolebinding "$REL-tag-namespace-patcher" >/dev/null 2>&1 && fail "2: the grant was rendered while the binding was younger than the minimum age" || pass "2: an upgrade right away does not render the grant yet"
grep -q "run the upgrade once more" "$S/install1b.txt" && pass "2: and NOTES still say so" || fail "2: NOTES say nothing"
sleep 12
helm upgrade "$REL" "$CHART" -n "$NS" "${VALUES[@]}" > "$S/install2.txt" 2>&1 || { cat "$S/install2.txt"; fail "2: helm upgrade failed"; }
kubectl get clusterrolebinding "$REL-tag-namespace-patcher" >/dev/null 2>&1 && pass "2: the grant exists" || fail "2: no grant"
grep -q "run the upgrade once more" "$S/install2.txt" && fail "2: NOTES still say to upgrade" || pass "2: NOTES are silent once the policy exists"

# a renderer without the right to read the policies: the lookup is an error, so the render fails and no grant is made
helm upgrade "$REL" "$CHART" -n "$NS" "${VALUES[@]}" --dry-run=server --kube-as-user nobody > "$S/nobody.txt" 2>&1 && fail "2: a renderer that may not read the policies rendered anyway" || { grep -qi "forbidden" "$S/nobody.txt" && pass "2: a renderer that may not read the policies fails (forbidden), it does not render a grant" || fail "2: that render failed for another reason: $(tail -2 "$S/nobody.txt")"; }
alice=(--as alice --as-group admins); carol=(--as carol); sa=(--as system:serviceaccount:default:ns-editor)
kubectl proxy --port=18092 "${alice[@]}" >/dev/null 2>&1 &
kubectl create clusterrolebinding nsg-carol --clusterrole="$REL-tag-namespace-patcher" --user=carol >/dev/null
kubectl -n default create serviceaccount ns-editor >/dev/null
kubectl create clusterrolebinding nsg-sa --clusterrole="$REL-tag-namespace-patcher" --serviceaccount=default:ns-editor >/dev/null
kubectl proxy --port=18093 "${carol[@]}" >/dev/null 2>&1 &
kubectl proxy --port=18094 "${sa[@]}" >/dev/null 2>&1 &
kubectl proxy --port=18095 --as mallory --as-group admins --as-group system:serviceaccounts >/dev/null 2>&1 &
sleep 3
patchAs() { curl -s -o "$S/patch.out" -w '%{http_code}' -X PATCH -H 'Content-Type: application/merge-patch+json' -d "$2" "http://127.0.0.1:$1/api/v1/namespaces/$3"; }
revert() { kubectl label ns "$1" pod-security.kubernetes.io/enforce- cost-center- --overwrite >/dev/null 2>&1; kubectl annotate ns "$1" example/x- >/dev/null 2>&1; }
refused() { local c; c=$(patchAs "$@"); case "$c" in 400|403|422) grep -q "ValidatingAdmissionPolicy" "$S/patch.out" && { echo refused; return; };; 200) revert "$3";; esac; echo "code $c"; }
PS='{"metadata":{"labels":{"pod-security.kubernetes.io/enforce":"privileged"}}}'
TN='{"metadata":{"labels":{"krateo.io/tenant":"false"}}}'
AN='{"metadata":{"annotations":{"example/x":"1"}}}'

step "3. Control: without the native binding the request is accepted"
kubectl get validatingadmissionpolicybinding "$POL" -o yaml > "$S/binding.yaml"
kubectl delete validatingadmissionpolicybinding "$POL" >/dev/null
for _ in $(seq 1 60); do c=$(patchAs 18092 "$PS" kube-system); revert kube-system; [ "$c" = "200" ] && break; sleep 1; done
expect "$c" "200" "3: control: without the native binding the request is accepted (pod-security label on kube-system)"
kubectl create clusterrole nsg-owner --verb=get --resource=namespaces >/dev/null
OWNUID=$(kubectl get clusterrole nsg-owner -o jsonpath='{.metadata.uid}')
OWN="{\"metadata\":{\"ownerReferences\":[{\"apiVersion\":\"rbac.authorization.k8s.io/v1\",\"kind\":\"ClusterRole\",\"name\":\"nsg-owner\",\"uid\":\"$OWNUID\"}]}}"
FIN='{"metadata":{"finalizers":["example.com/probe"]}}'
expect "$(patchAs 18092 "$FIN" plain-b)" "200" "3: control: without the native binding a finalizer is accepted (removed again below)"
expect "$(patchAs 18092 '{"metadata":{"finalizers":null}}' plain-b)" "200" "3: control: ... and removed"
expect "$(patchAs 18092 "$OWN" plain-b)" "200" "3: control: without the native binding an owner reference (to an existing owner) is accepted (removed again below)"
expect "$(patchAs 18092 '{"metadata":{"ownerReferences":null}}' plain-b)" "200" "3: control: ... and removed"
python3 -I - "$S/binding.yaml" <<'PY' | kubectl apply -f - >/dev/null
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
for k in ("uid", "resourceVersion", "creationTimestamp", "generation", "managedFields"):
    d["metadata"].pop(k, None)
d.pop("status", None)
yaml.safe_dump(d, sys.stdout)
PY
t0=$(date +%s.%N)
for _ in $(seq 1 600); do [ "$(refused 18092 "$PS" kube-system)" = "refused" ] && break; sleep 0.05; done
t1=$(date +%s.%N)
expect "$(refused 18092 "$PS" kube-system)" "refused" "3: the binding is back and enforcing"
echo "    seconds from the binding's creation to the first refusal: $(python3 -c "print(round($t1 - $t0, 2))")"

step "4. What is refused, in every namespace"
expect "$(refused 18092 "$PS" kube-system)" "refused" "4: a pod-security label on kube-system"
expect "$(refused 18092 "$PS" tenant-a)" "refused" "4: a pod-security label on a tenant namespace"
expect "$(refused 18092 "$PS" plain-b)" "refused" "4: a pod-security label on a namespace without the tenant label"
expect "$(refused 18095 "$PS" plain-b)" "refused" "4: a person who carries the group system:serviceaccounts besides a guard group is guarded"
expect "$(refused 18092 "$TN" tenant-a)" "refused" "4: the tenant label"
expect "$(refused 18092 "$AN" kube-system)" "refused" "4: another annotation on kube-system"
expect "$(refused 18092 "$AN" plain-b)" "refused" "4: another annotation elsewhere"
expect "$(refused 18092 '{"metadata":{"labels":{"node.kubernetes.io/probe":"x"}}}' plain-b)" "refused" "4: a kubernetes.io/ key"
expect "$(refused 18092 '{"metadata":{"labels":{"krateo.io/x":"x"}}}' plain-b)" "refused" "4: a krateo.io/ key"
expect "$(refused 18092 '{"metadata":{"annotations":{"krateo.io/display-name":"Ok","example/x":"1"}}}' plain-b)" "refused" "4: an allowed and a forbidden annotation in one patch"
expect "$(refused 18092 '{"metadata":{"managedFields":[{}]}}' plain-b)" "refused" "4: a patch that resets managedFields"
expect "$(refused 18092 "$FIN" plain-b)" "refused" "4: a finalizer added"
expect "$(refused 18092 "$OWN" plain-b)" "refused" "4: an owner reference added"
expect "$(refused 18092 '{"metadata":{"labels":{"identity.krateo.io/access":"none"}}}' plain-b)" "refused" "4: the access label of identity-lifecycle, set by a member of the guard groups"
kubectl annotate ns plain-b example/x=1 >/dev/null
expect "$(refused 18092 '{"metadata":{"annotations":null}}' plain-b)" "refused" "4: annotations: null while another annotation exists"
for k in "" "$(printf 'a%.0s' $(seq 65))" "<script>"; do
  expect "$(refused 18092 "$(jq -nc --arg v "$k" '{metadata:{annotations:{"krateo.io/display-name":$v}}}')" plain-b)" "refused" "4: display name refused: ${k:0:20}"
done
grep -q "$POL" "$S/patch.out" || grep -q "ValidatingAdmissionPolicy" "$S/patch.out" && pass "4: the refusal names the policy" || fail "4: the refusal does not name the policy"
kubectl get ns kube-system -o json | jq -e '.metadata.labels["pod-security.kubernetes.io/enforce"] // empty' >/dev/null && fail "4: kube-system carries the label" || pass "4: nothing of it was applied to kube-system"

step "5. What is admitted"
DN=krateo.io/display-name
expect "$(patchAs 18092 "{\"metadata\":{\"annotations\":{\"$DN\":\"Payments team\"}}}" plain-b)" "200" "5: display name set"
expect "$(patchAs 18092 "{\"metadata\":{\"annotations\":{\"$DN\":\"Payments & Billing (EU)\"}}}" plain-b)" "200" "5: display name changed"
expect "$(patchAs 18092 "{\"metadata\":{\"annotations\":{\"$DN\":null}}}" plain-b)" "200" "5: null removes it"
expect "$(patchAs 18092 "{\"metadata\":{\"annotations\":{\"$DN\":null}}}" plain-b)" "200" "5: null when already absent"
expect "$(patchAs 18092 '{"metadata":{"labels":{"cost-center":"cc9"}}}' plain-b)" "200" "5: an ordinary label (the Kyverno policy decides among these; Kyverno is not here)"
expect "$(patchAs 18092 "{\"metadata\":{\"annotations\":{\"$DN\":\"With Managers\"}}}" plain-b)" "200" "5: a permitted change is admitted although managedFields differ between old and new object"
expect "$(patchAs 18092 '{"spec":{"finalizers":["x"]}}' plain-b)" "200" "5: spec.finalizers is accepted and changes nothing (the API ignores spec on this resource)"
expect "$(kubectl get ns plain-b -o jsonpath='{.spec.finalizers[0]}')" "kubernetes" "5: ... and nothing changed"
expect "$(patchAs 18094 "$PS" plain-b)" "200" "5: a service account holding the grant is not affected"
kubectl label ns plain-b pod-security.kubernetes.io/enforce- >/dev/null
AL='{"metadata":{"labels":{"identity.krateo.io/access":"none"}}}'
expect "$(patchAs 18094 "$AL" plain-b)" "200" "5: a service account (identity-lifecycle) sets the access label"
expect "$(refused 18092 '{"metadata":{"labels":{"identity.krateo.io/access":null}}}' plain-b)" "refused" "5: a member of the guard groups cannot remove it"
expect "$(patchAs 18094 '{"metadata":{"labels":{"identity.krateo.io/access":null}}}' plain-b)" "200" "5: the service account removes it again"
expect "$(patchAs 18093 "$PS" plain-b)" "200" "5: a user outside the guard groups holding the same grant is not in the guard"
kubectl label ns plain-b pod-security.kubernetes.io/enforce- >/dev/null

step "6. The limit first, then the grant: with the policy gone, the next render drops the grant"
kubectl delete validatingadmissionpolicybinding "$POL" >/dev/null
helm upgrade "$REL" "$CHART" -n "$NS" "${VALUES[@]}" > "$S/install3.txt" 2>&1
kubectl get validatingadmissionpolicybinding "$POL" >/dev/null 2>&1 && pass "6: the render recreated the binding" || fail "6: binding not recreated"
sleep 12
kubectl get clusterrolebinding "$REL-tag-namespace-patcher" >/dev/null 2>&1 && fail "6: the grant stays although the binding was missing at render" || pass "6: the grant was dropped by that render (the binding was missing)"
helm upgrade "$REL" "$CHART" -n "$NS" "${VALUES[@]}" >/dev/null 2>&1
kubectl get clusterrolebinding "$REL-tag-namespace-patcher" >/dev/null 2>&1 && pass "6: and returned at the next render" || fail "6: the grant did not return"
# the age counts from the younger of the policy and the binding: the policy replaced while the binding stays
sleep 12
kubectl get validatingadmissionpolicy "$POL" -o yaml > "$S/policy.yaml"
kubectl delete validatingadmissionpolicy "$POL" >/dev/null
python3 -I - "$S/policy.yaml" <<'PY' | kubectl apply -f - >/dev/null
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
for k in ("uid", "resourceVersion", "creationTimestamp", "generation", "managedFields"):
    d["metadata"].pop(k, None)
d.pop("status", None)
yaml.safe_dump(d, sys.stdout)
PY
helm upgrade "$REL" "$CHART" -n "$NS" "${VALUES[@]}" >/dev/null 2>&1
kubectl get clusterrolebinding "$REL-tag-namespace-patcher" >/dev/null 2>&1 && fail "6: the grant stays although the policy is younger than the minimum age" || pass "6: a replaced policy (old binding) holds the grant back until the policy is old enough"
sleep 12
helm upgrade "$REL" "$CHART" -n "$NS" "${VALUES[@]}" >/dev/null 2>&1
kubectl get clusterrolebinding "$REL-tag-namespace-patcher" >/dev/null 2>&1 && pass "6: and the grant returns once both are old enough" || fail "6: the grant did not return"

step "7. Rename only (Apply tag off): no label at all"
helm upgrade "$REL" "$CHART" -n "$NS" --set governance.namespaceGuard.enabled=true > "$S/rename.txt" 2>&1 || { echo "    helm upgrade (rename only) failed:"; tail -5 "$S/rename.txt"; }
for _ in $(seq 1 100); do [ "$(refused 18092 '{"metadata":{"labels":{"cost-center":"cc12"}}}' plain-b)" = "refused" ] && break; sleep 0.2; done
expect "$(refused 18092 '{"metadata":{"labels":{"cost-center":"cc12"}}}' plain-b)" "refused" "7: even an ordinary label is refused"
expect "$(patchAs 18092 "{\"metadata\":{\"annotations\":{\"$DN\":\"Renamed Only\"}}}" plain-b)" "200" "7: the display name is admitted"

step "8. Off: policy, binding and grant go"
helm upgrade "$REL" "$CHART" -n "$NS" --reset-values > "$S/off.txt" 2>&1 || { echo "    helm upgrade (off) failed:"; tail -5 "$S/off.txt"; }
kubectl get validatingadmissionpolicy "$POL" >/dev/null 2>&1 && fail "8: the policy remains" || pass "8: the policy is gone"
kubectl get clusterrolebinding "$REL-tag-namespace-patcher" >/dev/null 2>&1 && fail "8: the grant remains" || pass "8: the grant is gone"

step "9. Removal order, from helm's own output"
helm upgrade --install "$REL" "$CHART" -n "$NS" "${VALUES[@]}" >/dev/null 2>&1; sleep 12
helm upgrade "$REL" "$CHART" -n "$NS" "${VALUES[@]}" >/dev/null 2>&1
helm uninstall "$REL" -n "$NS" --debug > "$S/uninstall.txt" 2>&1
cp "$S/uninstall.txt" /tmp/results/uninstall.txt 2>/dev/null; grep -a -n "Deleting\|deleted\|delete" "$S/uninstall.txt" | cut -c1-200 | sed 's/^/    /' | head -40
g=$(grep -a -n "tag-namespace-patcher" "$S/uninstall.txt" | head -1 | cut -d: -f1); v=$(grep -a -n "namespace-guard-native" "$S/uninstall.txt" | head -1 | cut -d: -f1)
if [ -n "$g" ] && [ -n "$v" ]; then
  [ "$g" -lt "$v" ] && pass "9: uninstall deletes the grant (line $g) before the policy (line $v)" || fail "9: uninstall deletes the policy (line $v) before the grant (line $g)"
else fail "9: helm's output names neither (grant line '$g', policy line '$v')"; fi
helm upgrade --install "$REL" "$CHART" -n "$NS" "${VALUES[@]}" >/dev/null 2>&1; sleep 12; helm upgrade "$REL" "$CHART" -n "$NS" "${VALUES[@]}" >/dev/null 2>&1
for _ in 1 2 3; do helm upgrade "$REL" "$CHART" -n "$NS" "${VALUES[@]}" > "$S/again.txt" 2>&1; kubectl get clusterrolebinding "$REL-tag-namespace-patcher" >/dev/null 2>&1 && break; sleep 12; done
[ -f "$S/again.txt" ] && grep -a -i "error" "$S/again.txt" | head -3 | sed 's/^/    /'
kubectl get clusterrolebinding "$REL-tag-namespace-patcher" >/dev/null 2>&1 && pass "9: the grant exists before the guard is switched off" || fail "9: no grant before the off-upgrade (the order cannot be shown)"
helm upgrade "$REL" "$CHART" -n "$NS" --reset-values --debug > "$S/off2.txt" 2>&1
cp "$S/off2.txt" /tmp/results/off2.txt 2>/dev/null; grep -a -n "Deleting\|deleted\|delete" "$S/off2.txt" | cut -c1-200 | sed 's/^/    /' | head -40
g=$(grep -a -n "tag-namespace-patcher" "$S/off2.txt" | grep -a -i "delet" | head -1 | cut -d: -f1); v=$(grep -a -n "namespace-guard-native" "$S/off2.txt" | grep -a -i "delet" | head -1 | cut -d: -f1)
if [ -n "$g" ] && [ -n "$v" ]; then
  [ "$g" -lt "$v" ] && pass "9: the upgrade with the guard off deletes the grant (line $g) before the policy (line $v)" || fail "9: the upgrade with the guard off deletes the policy (line $v) before the grant (line $g)"
else fail "9: the off-upgrade output names neither deletion (grant '$g', policy '$v')"; fi
helm uninstall "$REL" -n "$NS" >/dev/null 2>&1
kubectl delete clusterrolebinding nsg-carol nsg-sa >/dev/null 2>&1; kubectl delete clusterrole nsg-owner >/dev/null 2>&1; kubectl delete ns tenant-a plain-b >/dev/null 2>&1
echo
if [ "$FAILS" = 0 ]; then echo "all native guard checks passed"; else echo "$FAILS check(s) FAILED"; exit 1; fi
