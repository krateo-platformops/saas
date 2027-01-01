#!/usr/bin/env bash
# The scheduled check of the access label (tenantAccessCleanup), end to end on a disposable kind cluster: what the two binding policies did not
# remove is deleted and STAYS away, with Kyverno's default scan interval (1 hour), so no scan helps here; it comes back when access does, and is
# allowed again; nothing else is deleted or written; an outage of the API server or unreadable Person objects stop one run and not the next;
# replacing the chart by a previous release leaves nothing of it behind.
#   KUBECONFIG=<disposable kind cluster> tests/e2e-tenant-access-cleanup.sh        (needs docker: one step stops the API server of the node)
#   STAY = seconds the bindings are watched afterwards (default 180), PREVS = previous releases to go back to
set -uo pipefail
CHART="$(cd "$(dirname "$0")/.." && pwd)"; SAAS="$(cd "$CHART/../.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
CONTEXT="$(kubectl config current-context 2>/dev/null)"; case "$CONTEXT" in kind-*) ;; *) echo "refusing: not a kind cluster"; exit 2;; esac
NODE="${CONTEXT#kind-}-control-plane"
S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT
export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
NS=authn-people; FAILS=0; STAY="${STAY:-180}"; PREVS="${PREVS:-v0.11.0 v0.14.0}"; ADMIN=krateo-tenant-admin; READER=krateo-tenant-reader
JOB=tenant-access-check; RN=default; RIGHT=krateo-capability-roles:tenant-access-check; SA="system:serviceaccount:$RN:$JOB"; POLICY=krateo-tenant-access-check
T0=$(date +%s); step() { echo; echo "== [$(( $(date +%s) - T0 ))s] $* =="; }
k() { kubectl "$@"; }; kk() { kubectl -n kyverno "$@"; }
expect() { if [ "$1" = "$2" ]; then echo "PASS  $3 ($1)"; else echo "FAIL  $3 (got '$1', want '$2')"; FAILS=$((FAILS+1)); fi; }
uid() { k -n "tenant-$1" get rolebinding "$2" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
pair() { echo "$(uid "$1" $ADMIN)/$(uid "$1" $READER)"; }
both() { case "$(pair "$1")" in /*|*/) echo no;; *) echo yes;; esac; }
mkns() { k create ns "tenant-$1" >/dev/null; k annotate ns "tenant-$1" "krateo.io/tenant-username=$1" >/dev/null; k label ns "tenant-$1" krateo.io/tenant=true "krateo.io/tenant-user=$1" >/dev/null; }
comes() { for _ in $(seq 1 "$2"); do [ "$(both "$1")" = yes ] && { echo yes; return; }; sleep 1; done; echo no; }
goes() { for _ in $(seq 1 "$2"); do [ "$(pair "$1")" = / ] && { echo yes; return; }; sleep 1; done; echo "no $(pair "$1")"; }
close() { k label ns "tenant-$1" identity.krateo.io/access=none --overwrite >/dev/null; }
returns() { # returns <seconds> <user>...: how often one of these namespaces had a binding again, looked at every 2 s
  local e=$(( $(date +%s) + $1 )) n=0 u; shift; while [ "$(date +%s)" -lt $e ]; do for u in "$@"; do [ "$(pair "$u")" = / ] || n=$((n+1)); done; sleep 2; done; echo $n; }
scale() { kk scale "deploy/kyverno-$1-controller" --replicas="$2" >/dev/null
  if [ "$2" = 0 ]; then for _ in $(seq 1 120); do [ "$(kk get pod -l "app.kubernetes.io/component=$1-controller" -o name | wc -l | tr -d ' ')" = 0 ] && return; sleep 1; done; echo "FAIL  $1 is still running"; FAILS=$((FAILS+1))
  else kk rollout status "deploy/kyverno-$1-controller" --timeout=180s >/dev/null; fi; }
pname() { printf 'person-%s' "$(printf '%s' "$1" | sha256sum | cut -c1-16)"; }
person() { k apply -f - >/dev/null <<EOF
apiVersion: person.authn.krateo.io/v1alpha1
kind: Person
metadata: {name: $(pname "$1"), namespace: $NS, labels: {authn.krateo.io/state: $2}}
spec: {username: "$1"}
status: {state: $2, strategy: oidc, principal: human}
EOF
}
cat > "$S/values.yaml" <<'EOF'
composer: {enabled: false}
tenantAccessCleanup: {everyMinutes: 1}
capabilities:
  - {id: e2e-services-read, title: Read services, aggregateTo: [tenant-reader], rules: [{apiGroups: [""], resources: [services], verbs: [get]}]}
  - {id: e2e-configmaps-read, title: Read configuration, aggregateTo: [tenant-admin], rules: [{apiGroups: [""], resources: [configmaps], verbs: [get]}]}
EOF
can() { # can <user>: a real access review of one right per binding, in the user's own namespace
  echo "$(k auth can-i get services -n "tenant-$1" --as "$1" 2>/dev/null) $(k auth can-i get configmaps -n "tenant-$1" --as "$1" 2>/dev/null)"; }
rv() { for u in "$@"; do k get ns "tenant-$u" -o jsonpath='{.metadata.resourceVersion} '; done; }
hooks() { k get validatingwebhookconfiguration,mutatingwebhookconfiguration -o json | jq -r '[.items[] | .metadata.name as $c | .webhooks[]? | $c + "/" + .name] | sort | join(" ")'; } # by name, so that a missing one is seen
# All runs are kept, so that their lines can be counted.
cr() { helm upgrade --install cr "$CHART" -f "$S/values.yaml" "$@" --wait >"$S/cr.log" 2>&1 || { echo "FAIL  the chart does not install"; tail -5 "$S/cr.log"; FAILS=$((FAILS+1)); }
  k patch cronjob $JOB --type merge -p '{"spec":{"successfulJobsHistoryLimit":200,"failedJobsHistoryLimit":200}}' >/dev/null 2>&1; sleep 15; }
last() { k get cronjob $JOB -o jsonpath="{.status.$1}" 2>/dev/null; }
newer() { local a b; a="$(last "$1")"; for _ in $(seq 1 180); do b="$(last "$1")"; [ -n "$b" ] && [ "$b" != "$a" ] && return 0; sleep 1; done; echo "FAIL  the check had no new $1"; FAILS=$((FAILS+1)); return 1; }
ran() { newer lastSuccessfulTime; }                                                                          # the next successful run has ended
tried() { newer lastScheduleTime; for _ in $(seq 1 90); do [ -z "$(last active)" ] && break; sleep 1; done; }  # the next run has ended, however
lines() { for p in $(k get pod -l "app.kubernetes.io/name=$JOB" -o name); do k logs "$p" 2>/dev/null; done | grep '"event":"krateo.tenant-access'; }
deleted() { lines | jq -s --arg n "tenant-$1" '[.[] | select(.event == "krateo.tenant-access.deleted" and .namespace == $n)] | length'; }
newest() { k get pod -l "app.kubernetes.io/name=$JOB" --sort-by=.metadata.creationTimestamp -o name | tail -1; }
back() { # back <user> <what>: both bindings come by themselves, are allowed, and are the same two after two more runs
  local p; expect "$(comes "$1" 120)" yes "$1: $2, both bindings are back"; expect "$(can "$1")" "yes yes" "$1: and both are allowed"
  p="$(pair "$1")"; ran; ran; expect "$(pair "$1")" "$p" "$1: the same two bindings after two more runs"; expect "$(can "$1")" "yes yes" "$1: still allowed"; }
may() { k auth can-i "$1" "$2" -n "${3:-tenant-ada}" --as=$SA 2>/dev/null; }

step "0. Kyverno 3.9.2 with the platform values and its default scan interval"
helm upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 -n kyverno --create-namespace \
  -f "$SAAS/policies/kyverno/kyverno-values.yaml" --wait --timeout 10m >"$S/kyverno.log" 2>&1 || { tail -20 "$S/kyverno.log"; exit 2; }
expect "$(kk get deploy kyverno-background-controller -o yaml | grep -c BACKGROUND_SCAN_INTERVAL)" 0 "the scan interval is the default"
k create ns $NS >/dev/null; k create ns krateo-system >/dev/null 2>&1
helm upgrade --install authn-crds oci://ghcr.io/krateo-platformops/charts/authn-crds --version "${AUTHN_CRDS:-0.122.0}" >"$S/crds.log" 2>&1 || { tail -5 "$S/crds.log"; exit 2; }
expect "$(k auth can-i update namespaces --as=system:serviceaccount:kyverno:kyverno-background-controller 2>/dev/null)" yes "the background controller may update namespaces (the platform values give it)"
# Kyverno's cleanup controller is not needed by any step. Its two webhooks go with it: nobody else would put them back after a later removal.
scale cleanup 0; k delete validatingwebhookconfiguration kyverno-cleanup-validating-webhook-cfg kyverno-ttl-validating-webhook-cfg >/dev/null; expect $? 0 "the cleanup controller's own two webhooks were there, and are gone"
ALL="ada bob cleo dan eve fred hal ida"; cr; for u in $ALL; do mkns $u; done; for u in $ALL; do expect "$(comes $u 90)" yes "$u has both bindings"; done
expect "$(can ada)" "yes yes" "ada is allowed what each binding gives"; expect "$(k auth can-i get services -n tenant-bob --as ada 2>/dev/null)" no "control: not in bob's namespace"
ran; expect "$(k logs "$(newest)" 2>/dev/null | tail -1 | jq -c '[.result,.deleted,.unreadable]')" '["success",0,[]]' "a run with nothing to do: success, nothing deleted"

step "1. what the check's account may do"
expect "$(may list rolebindings) $(may list namespaces) $(may delete rolebindings/$ADMIN) $(may delete rolebindings/$READER) $(may delete rolebindings/krateo-tenant-operator)" "yes yes yes yes yes" "it may list, and delete the generated names"
expect "$(may delete rolebindings/made-by-hand) $(may delete rolebindings) $(may create rolebindings) $(may patch rolebindings/$ADMIN) $(may delete roles) $(may get secrets) $(may list secrets) $(may list people.person.authn.krateo.io $NS)" "no no no no no no no no" "no other name, no other verb, no other kind, no Secret, and no Person with source secret"
# The admission policy, with an account that RBAC would let do more. Labels of Kyverno can be set by hand only while its webhooks are away.
k create clusterrole e2e-more --verb=delete,create --resource=rolebindings.rbac.authorization.k8s.io,clusterrolebindings.rbac.authorization.k8s.io >/dev/null; k create clusterrole e2e-none --verb=list --resource=namespaces >/dev/null
k create clusterrolebinding e2e-more --clusterrole e2e-more --serviceaccount $RN:$JOB >/dev/null; k create clusterrolebinding e2e-planted --clusterrole e2e-none --user nobody >/dev/null
H="$(hooks)"; scale admission 0; k delete validatingwebhookconfiguration,mutatingwebhookconfiguration -l webhook.kyverno.io/managed-by=kyverno >/dev/null 2>&1
k create ns plain >/dev/null; k create ns tenant-zoe >/dev/null; k label ns tenant-zoe krateo.io/tenant=true >/dev/null
for n in plain tenant-zoe; do k -n $n create rolebinding $ADMIN --clusterrole e2e-none --user nobody >/dev/null; done
k -n plain label rolebinding $ADMIN generate.kyverno.io/policy-name=tenant-admin-binding >/dev/null
k -n tenant-zoe create rolebinding other --clusterrole e2e-none --user nobody >/dev/null; k -n tenant-zoe label rolebinding other generate.kyverno.io/policy-name=tenant-admin-binding >/dev/null
says() { "$@" --as=$SA 2>&1 | grep -c 'krateo: the tenant access check may only delete'; }
for _ in $(seq 1 30); do [ "$(says kubectl -n tenant-zoe delete rolebinding $ADMIN --dry-run=server)" = 1 ] && break; sleep 1; done
expect "$(says kubectl -n tenant-zoe delete rolebinding $ADMIN)" 1 "refused: our name, without the label"
expect "$(says kubectl -n plain delete rolebinding $ADMIN)" 1 "refused: our name and the label, outside a tenant namespace"
expect "$(says kubectl -n tenant-zoe delete rolebinding other)" 1 "refused: the label, another name"
expect "$(says kubectl delete clusterrolebinding e2e-planted)" 1 "refused: a ClusterRoleBinding"
expect "$(says kubectl -n tenant-zoe create rolebinding mine --clusterrole e2e-none --user nobody)" 1 "refused: a new RoleBinding"
expect "$(k get rolebinding -A -o name | grep -c "/$ADMIN$") $(k get clusterrolebinding e2e-planted -o name | wc -l | tr -d ' ')" "10 1" "all of them are still there"
k -n tenant-ada delete rolebinding $ADMIN --dry-run=server --as=$SA >/dev/null 2>&1; expect $? 0 "control: a generated binding in a tenant namespace is let through"
k -n plain delete rolebinding $ADMIN >/dev/null 2>&1; expect $? 0 "control: the policy is about this account only"
scale admission 1; for _ in $(seq 1 120); do [ "$(hooks)" = "$H" ] && break; sleep 1; done; expect "$(hooks)" "$H" "control: Kyverno's webhooks are complete again"
k delete clusterrolebinding e2e-more e2e-planted >/dev/null; k delete clusterrole e2e-more e2e-none >/dev/null; k delete ns plain tenant-zoe >/dev/null

# What the script takes for "replaced meanwhile" and "already gone", as kubectl really says it.
raw() { echo '{"apiVersion":"v1","kind":"DeleteOptions","preconditions":{"uid":"another"}}' | k delete --raw "/apis/rbac.authorization.k8s.io/v1/namespaces/tenant-ada/rolebindings/$1" -f - 2>&1; }
expect "$(raw $ADMIN | grep -c '(Conflict)') $(raw krateo-tenant-nobody | grep -c '(NotFound)') $(both ada)" "1 1 yes" "a deletion with another uid is a Conflict, one of a missing binding NotFound, and nothing is deleted"

step "2. the background controller is away: the check removes both bindings, and they stay away when it is back"
ADA="$(pair ada)"; scale background 0; close bob
expect "$(goes bob 150)" yes "bob: closed, both bindings gone without the background controller"; expect "$(can bob)" "no no" "bob: and nothing is allowed"
expect "$(pair ada)" "$ADA" "ada: open, the same two bindings"
scale background 1; expect "$(returns 90 bob)" 0 "bob: nothing comes back with the background controller"
k label ns tenant-bob identity.krateo.io/access- >/dev/null; back bob "opened again"

step "3. the closing is missed while the background controller runs: gone, and away for $STAY s"
# Kyverno's webhooks go too, so the write is not refused; Kyverno puts them back when it starts.
miss() { local h; h="$(hooks)"; scale admission 0; k delete validatingwebhookconfiguration,mutatingwebhookconfiguration -l webhook.kyverno.io/managed-by=kyverno >/dev/null 2>&1
  k patch cronjob $JOB -p '{"spec":{"suspend":true}}' >/dev/null; for _ in $(seq 1 60); do [ -z "$(last active)" ] && break; sleep 1; done
  close "$1"; expect "$(k get ns "tenant-$1" -o jsonpath='{.metadata.labels.identity\.krateo\.io/access}')" none "control: $1 is closed"
  scale admission 1; for _ in $(seq 1 120); do [ "$(hooks)" = "$h" ] && break; sleep 1; done; expect "$(hooks)" "$h" "control: Kyverno's webhooks are complete again"; sleep 5
  expect "$(both "$1")" yes "control: $1's closing was really missed"; k patch cronjob $JOB -p '{"spec":{"suspend":false}}' >/dev/null; }
k delete mutatingpolicy tenant-access-resync >/dev/null; sleep 10; miss cleo
ran; R="$(returns 130 cleo)"; [ "$R" -gt 0 ]; expect $? 0 "PLANTED: without tenant-access-resync the bindings come back ($R times seen)"
cr; k get mutatingpolicy tenant-access-resync >/dev/null 2>&1 || { helm uninstall cr --wait >/dev/null; cr; }
RV="$(rv ada bob eve fred)"; miss dan
expect "$(goes dan 150)" yes "dan: both bindings gone"; expect "$(goes cleo 150)" yes "cleo: gone as well"
sleep 75; D="$(deleted dan)"; V="$(rv dan)"; echo "MEASURED dan: $D bindings deleted by the check"; [ "$D" -ge 1 ]; expect $? 0 "dan: the check deleted them"
expect "$(returns "$STAY" dan cleo)" 0 "dan and cleo: no binding seen again in $STAY s"
expect "$(rv dan)$(deleted dan)" "$V$D" "dan: the namespace was not written and nothing was deleted again in $STAY s, so no loop"
expect "$(rv ada bob eve fred)" "$RV" "the other namespaces were not written at all"
k label ns tenant-ada probe=1 >/dev/null; [ "$(rv ada bob eve fred)" != "$RV" ]; expect $? 0 "PLANTED: the same comparison sees one write"
expect "$(pair ada)" "$ADA" "ada: open, the same two bindings"
k label ns tenant-cleo identity.krateo.io/access- >/dev/null; back cleo "opened again after the check deleted them"

step "4. it can be seen"
A="$(k get ns tenant-dan -o jsonpath='{.metadata.annotations.krateo\.io/tenant-access-cleanup}')"; case "$A" in krateo-tenant-*/*) V=yes;; *) V="no: $A";; esac; expect "$V" yes "the namespace names what was deleted ($A)"
expect "$(k get ns tenant-ada -o jsonpath='{.metadata.annotations.krateo\.io/tenant-access-cleanup}')" "" "control: nothing on ada's namespace"
expect "$(lines | jq -s -c '[.[] | select(.event == "krateo.tenant-access.deleted" and .namespace == "tenant-dan") | .reason] | unique')" '["marked"]' "the log gives the reason"

step "5. the whole of Kyverno is away, and restarts"
for c in background admission reports; do scale $c 0; done; k delete validatingwebhookconfiguration,mutatingwebhookconfiguration -l webhook.kyverno.io/managed-by=kyverno >/dev/null 2>&1
close eve; expect "$(goes eve 150)" yes "eve: gone without any of Kyverno's controllers"
for c in admission background reports cleanup; do scale $c 1; done; kk rollout restart deploy/kyverno-cleanup-controller >/dev/null; kk rollout status deploy/kyverno-cleanup-controller --timeout=180s >/dev/null
expect "$(returns 90 eve)" 0 "eve: and nothing comes back"; ran; expect "$(pair ada)" "$ADA" "ada: the same two bindings"; scale cleanup 0

step "6. the API server is away for 60 s in the middle of a run: that run fails, and the next one does the work"
scale background 0; close hal; k patch cronjob $JOB -p '{"spec":{"suspend":true}}' >/dev/null
k create job outage --from=cronjob/$JOB --dry-run=client -o json | jq '.spec.template.spec.containers[0].command = ["sh", "-c", "sleep 25; exec sh /scripts/check.sh"] | .metadata.ownerReferences = []' | k create -f - >/dev/null
k wait --for=jsonpath='{.status.phase}'=Running pod -l job-name=outage --timeout=60s >/dev/null; expect $? 0 "control: a run has started"
expect "$(both hal)" yes "control: hal is closed and still has both bindings"
docker exec "$NODE" mv /etc/kubernetes/manifests/kube-apiserver.yaml /root/kube-apiserver.yaml; sleep 15
k get --raw /readyz >/dev/null 2>&1; [ $? != 0 ]; expect $? 0 "control: the API server does not answer"
sleep 45; k get --raw /readyz >/dev/null 2>&1; [ $? != 0 ]; expect $? 0 "control: nor 60 s after it was stopped"
docker exec "$NODE" mv /root/kube-apiserver.yaml /etc/kubernetes/manifests/kube-apiserver.yaml
for _ in $(seq 1 180); do [ "$(k get --raw /readyz 2>/dev/null)" = ok ] && break; sleep 1; done; expect "$(k get --raw /readyz 2>/dev/null)" ok "the API server is back"
for _ in $(seq 1 120); do F="$(k get job outage -o jsonpath='{.status.failed}' 2>/dev/null)"; [ "$F" = 1 ] && break; sleep 1; done; expect "$F" 1 "the run in the outage failed"
expect "$(k logs job/outage 2>/dev/null | tail -1 | jq -c '[.result,.unreadable,.deleted]')" '["failed",["namespaces"],0]' "and its line says what it could not read"
k patch cronjob $JOB -p '{"spec":{"suspend":false}}' >/dev/null
expect "$(goes hal 240)" yes "hal: gone with the next run, nobody touched anything"; ran; expect "$(pair ada)" "$ADA" "ada: the same two bindings"
for c in admission reports; do kk rollout status "deploy/kyverno-$c-controller" --timeout=300s >/dev/null; done; scale background 1; expect "$(returns 60 hal)" 0 "hal: nothing comes back"

step "7. what must stay: made by hand, and somebody whose Person is missing or can't be read"
k create ns tenant-gina >/dev/null; k label ns tenant-gina krateo.io/tenant=true identity.krateo.io/access=none >/dev/null # no user, so no generated binding
k -n tenant-gina create rolebinding $ADMIN --clusterrole krateo-role-auditor --user gina >/dev/null; k -n tenant-dan create rolebinding extra --clusterrole krateo-role-auditor --user dan >/dev/null
G="$(uid gina $ADMIN)"; X="$(uid dan extra)"; ran; ran; expect "$(uid gina $ADMIN)" "$G" "gina: a binding made by hand with one of our names stays"; expect "$(uid dan extra)" "$X" "dan: a binding made by hand with another name stays"
for u in fred ada ida; do person $u Active; done; cr --set tenantIdentity.source=person --set tenantIdentity.peopleNamespace=$NS
expect "$(comes fred 60)" yes "fred has both bindings with source person"; F="$(pair fred)"; ADA="$(pair ada)"
expect "$(may list people.person.authn.krateo.io $NS) $(may get people.person.authn.krateo.io $NS) $(may list people.person.authn.krateo.io default)" "yes no no" "the account may list Person objects, in the one namespace only"
k -n $NS get rolebinding $RIGHT -o json > "$S/rb.json"; k -n $NS delete rolebinding $RIGHT >/dev/null; scale background 0; person fred Blocked; close ida
tried; tried; expect "$(pair fred)" "$F" "fred: blocked, but not readable: nothing is deleted"; expect "$(pair ida)" / "ida: marked at the same time: both bindings are gone"
expect "$(k logs "$(newest)" 2>/dev/null | tail -1 | jq -c '[.result,.unreadable]')" '["failed",["people"]]' "the run failed and says what it could not read"
jq 'del(.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.managedFields)' "$S/rb.json" | k apply -f - >/dev/null 2>&1
expect "$(goes fred 150)" yes "fred: blocked and readable again: gone, without the background controller"
k -n $NS delete people "$(pname ada)" >/dev/null; B="$(last lastSuccessfulTime)"; ran; ran; [ "$(last lastSuccessfulTime)" != "$B" ]; expect $? 0 "control: runs succeeded meanwhile"
expect "$(pair ada)" "$ADA" "ada: no Person, nothing is deleted"; scale background 1; expect "$(returns 60 fred)" 0 "fred: nothing comes back"
person fred Active; back fred "unblocked"

step "8. off, and back to a previous release: nothing of it is left"
left() { { k get cronjob,sa,configmap $JOB -o name; k get mutatingpolicy tenant-access-resync -o name; k get clusterrole,clusterrolebinding $RIGHT -o name; k get validatingadmissionpolicy,validatingadmissionpolicybinding $POLICY -o name; } 2>/dev/null | wc -l | tr -d ' '; }
runs() { k get job -o json | jq '[.items[] | select(.metadata.ownerReferences[]?.name == "tenant-access-check")] | length'; }
cr; expect "$(left)" 8 "control: eight objects with the check on"; B="$(pair bob)"
cr --set tenantAccessCleanup.enabled=false; expect "$(left)" 0 "off: none"; for _ in $(seq 1 60); do [ "$(runs)" = 0 ] && break; sleep 1; done; expect "$(runs)" 0 "off: no run is left"
for P in $PREVS; do cr; expect "$(left)" 8 "control: on again"
  rm -rf "$S/prev"; mkdir "$S/prev"; curl -fsSL "https://codeload.github.com/krateo-platformops/saas/tar.gz/refs/tags/$P" | tar -xz -C "$S/prev" --strip-components=1
  helm upgrade cr "$S/prev/charts/krateo-capability-roles" --reset-values --set composer.enabled=false --wait >"$S/prev.log" 2>&1; expect $? 0 "back to $P"; sleep 20
  expect "$(left)" 0 "$P: none of the eight objects"; expect "$(may delete rolebindings/$ADMIN)" no "$P: the right is gone"; expect "$(pair bob)" "$B" "$P: bob keeps the same two bindings"
  cr; ran; expect "$(pair bob)" "$B" "from $P to this version: the check runs, and bob keeps the same two bindings"; done

echo; [ "$FAILS" = 0 ] && { echo "tenant access cleanup: ALL PASS"; exit 0; } || { echo "tenant access cleanup: $FAILS FAILED"; exit 1; }
