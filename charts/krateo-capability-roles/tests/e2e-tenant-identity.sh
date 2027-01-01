#!/usr/bin/env bash
# The tenant role binding with tenantIdentity.source: person, end to end on a disposable kind cluster: who gets a binding, who keeps one,
# switching the source both ways with the same UIDs, one touch of the namespace per change of a Person and none per sign-in, a missed
# change made up for by Kyverno's scan, and all of it while Kyverno may not read Secrets.
#   KUBECONFIG=<disposable kind cluster> tests/e2e-tenant-identity.sh        (AUTHN_CRDS = version of the authn-crds chart)
# The Person objects are written by this script, in the form authn gives them; no authn runs here.
set -uo pipefail
CHART="$(cd "$(dirname "$0")/.." && pwd)"; SAAS="$(cd "$CHART/../.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
case "$(kubectl config current-context 2>/dev/null)" in kind-*) ;; *) echo "refusing: not a kind cluster"; exit 2;; esac
S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT
export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
NS=authn-people; BIND=krateo-tenant-admin; FAILS=0; AUTHN_CRDS="${AUTHN_CRDS:-0.122.0}"
T0=$(date +%s); step() { echo; echo "== [$(( $(date +%s) - T0 ))s] $* =="; }
k() { kubectl "$@"; }
expect() { if [ "$1" = "$2" ]; then echo "PASS  $3 ($1)"; else echo "FAIL  $3 (got '$1', want '$2')"; FAILS=$((FAILS+1)); fi; }
uid() { k -n "tenant-$1" get rolebinding "${2:-$BIND}" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
rv() { k get ns "tenant-$1" -o jsonpath='{.metadata.resourceVersion}'; }
mark() { k get ns "tenant-$1" -o jsonpath='{.metadata.annotations.krateo\.io/tenant-person-sync}'; }
comes() { local u; for _ in $(seq 1 "$2"); do u="$(uid "$1")"; [ -n "$u" ] && { echo yes; return; }; sleep 1; done; echo no; }
goes() { for _ in $(seq 1 "$2"); do [ -z "$(uid "$1")" ] && { echo yes; return; }; sleep 1; done; echo no; }
mkns() { k create ns "tenant-$1" >/dev/null; k annotate ns "tenant-$1" "krateo.io/tenant-username=$1" >/dev/null; k label ns "tenant-$1" krateo.io/tenant=true "krateo.io/tenant-user=$1" >/dev/null; }
pair() { echo "$(uid "$1")/$(uid "$1" krateo-tenant-reader)"; }
pairgone() { for _ in $(seq 1 "$2"); do [ "$(pair "$1")" = / ] && { echo yes; return; }; sleep 1; done; echo "no $(pair "$1")"; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
# failed <user> <since>: evaluations of that namespace that ended in an error. From the log: Kyverno deletes a failed request after a few tries.
failed() { k -n kyverno logs deploy/kyverno-background-controller --since-time="$2" 2>/dev/null | grep 'failed to generate resources for gpol' | grep -c "/tenant-$1:"; }
touchns() { k label ns "tenant-$1" "e2e.touch=$(date +%s)" --overwrite >/dev/null; }
pname() { printf 'person-%s' "$(printf '%s' "$1" | sha256sum | cut -c1-16)"; }
person() { # person <user> <state> <principal> [credentialUntil] [spec.username]
  k apply -f - >/dev/null <<EOF
apiVersion: person.authn.krateo.io/v1alpha1
kind: Person
metadata: {name: $(pname "$1"), namespace: $NS, labels: {authn.krateo.io/state: $2}}
spec: {username: "${5:-$1}"}
status: {state: $2, strategy: oidc, principal: "$3", credentialUntil: "${4:-2030-01-01T00:00:00Z}"}
EOF
}
ready() { # ready <kind> <name>: compiled and its rights confirmed
  local r; for _ in $(seq 1 90); do r="$(k get "$1" "$2" -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null)"; [ "$r" = true ] && break; sleep 1; done; expect "$r" true "$1 $2 is ready"; }
cr() { helm upgrade --install cr "$CHART" --set composer.enabled=false "$@" --wait >"$S/cr.log" 2>&1 || { echo "FAIL  the chart does not install"; tail -5 "$S/cr.log"; FAILS=$((FAILS+1)); }
  # The scheduled check has its own right to read Person objects and would act in the middle of a step: here it runs only when asked (check).
  k patch cronjob tenant-access-check --type merge -p '{"spec":{"suspend":true}}' >/dev/null 2>&1; }
check() { # check <name>: one run of the scheduled check, its run line
  k create job "$1" --from=cronjob/tenant-access-check >/dev/null; for _ in $(seq 1 120); do [ -n "$(k get job "$1" -o jsonpath='{.status.succeeded}{.status.failed}')" ] && break; sleep 1; done
  k logs "job/$1" 2>/dev/null | grep '"krateo.tenant-access.run"' | jq -c '[.result, .deleted, .unreadable]'; }
settle() { # settle <user>: the namespace's resourceVersion once it has stood still for 15 s, "moving" after 120 s
  local a b n=0; a="$(rv "$1")"; for _ in $(seq 1 120); do sleep 1; b="$(rv "$1")"; if [ "$a" = "$b" ]; then n=$((n+1)); [ $n -ge 15 ] && { echo "$a"; return; }; else n=0; a="$b"; fi; done; echo moving; }
PERSON=(--set tenantIdentity.source=person --set tenantIdentity.peopleNamespace=$NS)

cat > "$S/without.py" <<'PY'
import sys, yaml
v = yaml.safe_load(open(sys.argv[1]))
for c in ("backgroundController", "admissionController", "reportsController"):
    role = v[c]["rbac"]["clusterRole"]
    for r in role["extraResources"]:
        r["resources"] = [x for x in r["resources"] if x != sys.argv[3]]
    role["extraResources"] = [r for r in role["extraResources"] if r["resources"]]
yaml.safe_dump(v, open(sys.argv[2], "w"))
PY
may() { k auth can-i "$1" "$2" -n "${3:-$NS}" --as="system:serviceaccount:kyverno:kyverno-${4:-background}-controller" 2>/dev/null; } # may <verb> <resource> [namespace] [controller]
PEOPLE=people.person.authn.krateo.io
# without <resource>: Kyverno with the platform values, less every right on that resource. And without the role `view`: some Kubernetes
# services put a read on everything into it, which would hide a right that is missing.
without() {
  python3 "$S/without.py" "$SAAS/policies/kyverno/kyverno-values.yaml" "$S/without.yaml" "$1"
  helm upgrade kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 -n kyverno -f "$S/without.yaml" \
    --set 'backgroundController.extraEnvVars[0].name=BACKGROUND_SCAN_INTERVAL' --set-string 'backgroundController.extraEnvVars[0].value=1m' \
    --set backgroundController.rbac.createViewRoleBinding=false --set reportsController.rbac.createViewRoleBinding=false \
    --wait --timeout 10m >"$S/without.log" 2>&1 || { echo "FAIL  Kyverno without $1"; tail -5 "$S/without.log"; FAILS=$((FAILS+1)); }
  sleep 10; }

step "0. Kyverno 3.9.2 with the platform values, a scan every minute; no Person kind yet"
helm upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 -n kyverno --create-namespace \
  -f "$SAAS/policies/kyverno/kyverno-values.yaml" --wait --timeout 10m >"$S/kyverno.log" 2>&1 || { tail -20 "$S/kyverno.log"; exit 2; }
k create ns $NS >/dev/null; k create ns krateo-system --dry-run=client -o yaml | k apply -f - >/dev/null
without nothing

step "0b. source person while the Person kind is not installed: as without a Person, nothing is taken away and nothing is made"
cr; ready generatingpolicy tenant-admin-binding; mkns pre; expect "$(comes pre 90)" yes "pre: bound under source secret"; PRE="$(pair pre)"
cr "${PERSON[@]}"; T="$(now)"; sleep 75; touchns pre; mkns pre2; sleep 30
expect "$(pair pre)" "$PRE" "pre: the same two bindings"; expect "$(uid pre2)" "" "pre2: no new tenant role binding"
expect "$(failed pre "$T")" 0 "no evaluation failed for pre"
helm uninstall cr --wait >/dev/null; k delete ns tenant-pre tenant-pre2 >/dev/null
helm upgrade --install authn-crds oci://ghcr.io/krateo-platformops/charts/authn-crds --version "$AUTHN_CRDS" >"$S/crds.log" 2>&1 || { tail -5 "$S/crds.log"; exit 2; }
expect "$(k -n kyverno get deploy kyverno-background-controller -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="BACKGROUND_SCAN_INTERVAL")].value}')" 1m "the scan interval is set"
k wait --for=condition=Established crd/people.person.authn.krateo.io --timeout=60s >/dev/null || exit 2

step "1. source secret: two people and a machine; the report alone changes no binding"
cr --set tenantIdentity.peopleNamespace=$NS; ready generatingpolicy tenant-admin-binding; ready validatingpolicy tenant-identity-report
k -n krateo-system create secret generic robot-clientconfig --from-literal=kubeconfig=placeholder >/dev/null
k -n krateo-system annotate secret robot-clientconfig authn.krateo.io/strategy=serviceaccount >/dev/null
person ada Active human
for u in ada old robot; do mkns $u; done
expect "$(comes ada 90)$(comes old 90)" yesyes "ada and old have a binding"; expect "$(uid robot)" "" "the machine has none"
ADA="$(uid ada)"; OLD="$(uid old)"

step "2. source person: the same bindings with the same UIDs"
cr "${PERSON[@]}"; ready generatingpolicy tenant-admin-binding; ready mutatingpolicy tenant-person-resync
sleep 75 # longer than one scan
expect "$(uid ada)" "$ADA" "ada, active: the same binding"
expect "$(uid old)" "$OLD" "old, no Person: the binding that was there stays"
expect "$(uid robot)" "" "the machine still has none"
expect "$(may get $PEOPLE) $(may get $PEOPLE $NS reports)" "yes yes" "the chart's right: the background and the reports controller may get a Person"
expect "$(may list $PEOPLE) $(may watch $PEOPLE) $(may get $PEOPLE default) $(may get $PEOPLE $NS admission)" "no no no no" "not list, not watch, not in another namespace, and not the admission controller"
expect "$(k get clusterrolebinding -o name | grep -cE 'kyverno:(background|reports)-controller:view$')" 0 "neither of the two controllers holds the role view"
expect "$(may list rolebindings tenant-ada reports) $(may get rolebindings tenant-ada reports) $(may watch rolebindings tenant-ada reports)" "yes no no" "the chart's right: the reports controller may list RoleBindings, no more"
watchtried() { k -n kyverno logs deploy/kyverno-reports-controller --since="$1" 2>/dev/null | grep 'failed to start watcher' | grep -c people; }
expect "$(watchtried 5m)" 0 "the reports controller does not try to watch Person objects"
k label mutatingpolicy tenant-person-resync reports.kyverno.io/disabled- >/dev/null; for _ in $(seq 1 60); do [ "$(watchtried 5m)" -gt 0 ] && break; sleep 1; done
[ "$(watchtried 5m)" -gt 0 ]; expect $? 0 "PLANTED: without the policy's label it tries, and the same count sees it"
k label mutatingpolicy tenant-person-resync reports.kyverno.io/disabled=true --overwrite >/dev/null; ready mutatingpolicy tenant-person-resync

step "3. a new tenant: no binding without a Person, one when the Person comes, in either order"
mkns late; mkns bob; person bob Active human
expect "$(comes bob 60)" yes "bob: Person just after the namespace"
person eve Active human; mkns eve; expect "$(comes eve 60)" yes "eve: Person before the namespace"
expect "$(uid late)" "" "late: no Person, no binding, while bob and eve have theirs"
person late Reserved ""; sleep 20; expect "$(uid late)" "" "late: reserved, no binding"
person late Active human; expect "$(comes late 60)" yes "late: signed in, binding"
mkns twin; person twin Active human "" somebody-else; sleep 20; expect "$(uid twin)" "" "twin: a Person of another name under the hash does not count"
mkns bot; person bot Active service; sleep 20; expect "$(uid bot)" "" "bot: active, but not a human, no binding"

step "4. one touch per change, none per sign-in, and then the namespace stands still"
R0="$(settle bob)"; M0="$(mark bob)"; [ "$R0" != moving ]; expect $? 0 "bob's namespace stands still"
person bob Active human 2031-01-01T00:00:00Z; sleep 20
expect "$(rv bob)" "$R0" "another sign-in of bob (only credentialUntil changes) writes nothing to the namespace"
E0="$(settle eve)"; person bob Reserved human; for _ in $(seq 1 60); do [ "$(mark bob)" != "$M0" ] && break; sleep 1; done
[ "$(mark bob)" != "$M0" ]; expect $? 0 "a change of bob's state touches the namespace ($M0 -> $(mark bob))"
R1="$(settle bob)"; [ "$R1" != moving ] && [ "$R1" != "$R0" ]; expect $? 0 "after that one change the resourceVersion stands still again ($R0 -> $R1)"
sleep 75; expect "$(rv bob)" "$R1" "and it still does after another scan"
expect "$(rv eve)" "$E0" "eve's namespace was not touched by bob's change"
person bob Active human; sleep 5

step "5. the binding follows the role list and comes back; access=none takes it away"
k -n tenant-old delete rolebinding $BIND >/dev/null; expect "$(comes old 60)" yes "old, no Person: a binding deleted by hand is put back while Kyverno knows it"
k label ns tenant-ada identity.krateo.io/access=none --overwrite >/dev/null; expect "$(goes ada 60)" yes "ada: access=none"
k label ns tenant-ada identity.krateo.io/access- >/dev/null; expect "$(comes ada 60)" yes "ada, active: lifted, the binding is back"
k label ns tenant-old identity.krateo.io/access=none --overwrite >/dev/null; expect "$(goes old 60)" yes "old: access=none"
k label ns tenant-old identity.krateo.io/access- >/dev/null; sleep 75; expect "$(uid old)" "" "old, no Person: lifted, no binding comes back"

step "6. Blocked takes both bindings away and an unblock brings both back, without a sign-in; each of the two marks is enough"
mkns joe; person joe Active human; expect "$(comes joe 60)" yes "joe has the binding"
person joe Blocked human; expect "$(pairgone joe 60)" yes "joe, blocked: no tenant role binding and no reader binding"
expect "$(k get ns tenant-joe -o jsonpath='{.metadata.labels.identity\.krateo\.io/access}')" "" "control: the access label was not written"
person joe Active human; expect "$(comes joe 60)" yes "joe, unblocked: back at once"; expect "$([ -n "$(uid joe krateo-tenant-reader)" ] && echo yes)" yes "and the reader binding too"
k label ns tenant-joe identity.krateo.io/access=none >/dev/null; expect "$(pairgone joe 60)" yes "joe: marked"
person joe Blocked human; sleep 5; k label ns tenant-joe identity.krateo.io/access- >/dev/null; sleep 30; expect "$(pair joe)" / "joe: the mark is lifted, still blocked, nothing comes back"
person joe Active human; expect "$(comes joe 60)" yes "joe: both lifted"

step "7. missing, different, unreadable: nothing is made and nothing is taken away"
three() { # three <what>: joe keeps both objects through a write of the namespace and a scan; a namespace without a binding gets none
  touchns joe; touchns nil; sleep 75; expect "$(pair joe)" "$JOE" "$1: joe's two bindings are the same objects"; expect "$(uid nil)" "" "$1: no new tenant role binding"; }
mkns jim; person jim Active human; expect "$(comes jim 60)" yes "jim has the binding"; JIM="$(pair jim)"
JOE="$(pair joe)"; mkns nil; k -n $NS delete people "$(pname joe)" >/dev/null
T="$(now)"; three "missing"; expect "$(failed joe "$T")" 0 "missing: and no evaluation failed"
person joe Blocked human "" somebody-else; person nil Active human "" somebody-else
three "different username, even a blocked one"
k -n $NS delete people "$(pname joe)" "$(pname nil)" >/dev/null
k -n $NS delete rolebinding krateo-capability-roles:kyverno-people >/dev/null; sleep 5; expect "$(may get $PEOPLE)" no "the background controller may not read a Person"
person joe Blocked human; person jim Blocked human; person nil Active human
T="$(now)"; three "unreadable"; [ "$(failed joe "$T")" -gt 0 ]; expect $? 0 "PLANTED: unreadable is an error, and the same count sees it"
# The scheduled check reads with a right of its own. Without it, it takes nothing away either; with it, the block it can read counts.
k -n $NS get rolebinding krateo-capability-roles:tenant-access-check -o json | jq 'del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.managedFields)' > "$S/check-rb.json"
k -n $NS delete rolebinding krateo-capability-roles:tenant-access-check >/dev/null; sleep 5
expect "$(check unreadable)" '["failed",0,["people"]]' "unreadable for the scheduled check too: its run fails and deletes nothing"
expect "$(pair joe) $(pair jim)" "$JOE $JIM" "unreadable for both: joe's and jim's two bindings are the same objects"
touchns nil; k label ns tenant-joe identity.krateo.io/access=none >/dev/null; expect "$(pairgone joe 60)" yes "unreadable, and marked: the mark still takes both away"
k create -f "$S/check-rb.json" >/dev/null; sleep 5; expect "$(pair jim)" "$JIM" "jim, blocked, and Kyverno can't read it: still bound"
expect "$(check readable)" '["success",2,[]]' "the scheduled check can read it: it deletes jim's two"
sleep 30; expect "$(pair jim)" / "and they stay away"; k delete ns tenant-jim >/dev/null; k -n $NS delete people "$(pname jim)" >/dev/null
cr "${PERSON[@]}"; sleep 5; expect "$(may get $PEOPLE)" yes "control: the chart puts its right back, readable again"
k label ns tenant-joe identity.krateo.io/access- >/dev/null; touchns nil; expect "$(comes nil 90)" yes "nil, readable: now it gets its binding"; expect "$(pair joe)" / "joe, readable: now the block counts"
person joe Active human

step "7b. without a Person nobody gets a role they don't have, neither through the list nor through a binding with the policy's label"
mkns ned; person ned Active human; expect "$(comes ned 60)" yes "ned has the default role"; k -n $NS delete people "$(pname ned)" >/dev/null
k -n krateo-system create configmap tenant-roles --from-literal=ned=auditor >/dev/null; expect "$(goes ned 60)" yes "ned, no Person, another role listed: the old role goes"
sleep 20; expect "$(uid ned krateo-tenant-auditor)" "" "and the listed one does not come"; expect "$([ -n "$(uid ned krateo-tenant-reader)" ] && echo yes)" yes "the reader binding stays"
person ned Active human; for _ in $(seq 1 60); do [ -n "$(uid ned krateo-tenant-auditor)" ] && break; sleep 1; done; expect "$([ -n "$(uid ned krateo-tenant-auditor)" ] && echo yes)" yes "ned, active: the listed role"
k -n krateo-system delete configmap tenant-roles >/dev/null
mkns fay; k -n tenant-fay create rolebinding made-by-hand --clusterrole krateo-role-auditor --user fay >/dev/null
k -n tenant-fay label rolebinding made-by-hand generate.kyverno.io/policy-name=tenant-admin-binding > "$S/label.txt" 2>&1
expect "$(grep -c 'generate labels can only be set by Kyverno' "$S/label.txt")" 1 "the policy's label can't be put on a binding by hand"
touchns fay; sleep 75; expect "$(uid fay)" "" "fay, no Person: a binding made by hand brings no other role"

step "8. a missed change: without the resync the next scan makes up for it"
mkns miss; sleep 10; expect "$(uid miss)" "" "miss: no Person, no binding"
k delete mutatingpolicy tenant-person-resync >/dev/null; sleep 10; person miss Active human
expect "$(comes miss 150)" yes "miss: binding without any event"; expect "$(mark miss)" "" "control: nothing touched the namespace"
cr "${PERSON[@]}"; k get mutatingpolicy tenant-person-resync >/dev/null 2>&1 || { helm uninstall cr --wait >/dev/null; cr "${PERSON[@]}"; }; ready mutatingpolicy tenant-person-resync

step "9. the report names the right namespaces, and no others"
ONE="has a tenant role binding, and its user has no active Person object"; TWO="has no Person object"
said() { k get policyreports,clusterpolicyreports -A -o json 2>/dev/null | jq -r --arg n "tenant-$1" '[.items[] | (.scope.name // "") as $s | .results[]? | select(.policy == "tenant-identity-report") | select((.resources[0].name // $s) == $n) | .result + " " + (.message // "")] | join("|")'; }
waitsaid() { local o; for _ in $(seq 1 120); do o="$(said "$1")"; case "$o" in *"$2"*) echo yes; return;; esac; sleep 2; done; echo "no: $o"; }
mkns kept; cr --set tenantIdentity.peopleNamespace=$NS; expect "$(comes kept 120)" yes "kept: bound under source secret"; K="$(uid kept)"
cr "${PERSON[@]}"; expect "$(waitsaid kept "$ONE")" yes "kept: a binding without a Person"
expect "$(waitsaid robot "$TWO")" yes "robot: no Person"
case "$(said ada)" in pass*) A=pass;; *) A="$(said ada)";; esac; expect "$A" pass "ada: nothing to report"
k delete clusterrolebinding krateo-capability-roles:kyverno-rolebindings >/dev/null; sleep 5; expect "$(may list rolebindings tenant-kept reports)" no "the reports controller may not list RoleBindings"
touchns kept; expect "$(waitsaid kept "error ")" yes "PLANTED: without that right the report says error, not that all is well"
cr "${PERSON[@]}"; sleep 5; expect "$(may list rolebindings tenant-kept reports)" yes "control: the chart puts its right back"
touchns kept; expect "$(waitsaid kept "$ONE")" yes "kept: reported again"; expect "$(uid kept)" "$K" "kept: the same binding all along"

step "10. the README's command lists exactly the tenant namespaces without a Person"
awk '/^   ```bash/{f=1;next} /^   ```/{f=0} f' "$CHART/README.md" | sed 's/^   //' > "$S/count.sh"; head -1 "$S/count.sh" | grep '^# people-check' >/dev/null; expect $? 0 "the command is the README's"
PEOPLE=$NS bash "$S/count.sh" > "$S/count.txt"; cat "$S/count.txt"
expect "$(grep -E '^  ' "$S/count.txt" | awk '{print $1}' | sort | xargs)" "$(printf 'tenant-%s\n' fay kept old robot twin | sort | xargs)" "the namespaces without a Person of exactly that name"
expect "$(grep -c 'tenant-kept  (has a tenant role binding)' "$S/count.txt")" 1 "and the one of them that has a binding"
expect "$(grep -c WARNING "$S/count.txt")" 0 "no warning while there are Person objects"
PEOPLE=krateo-system bash "$S/count.sh" > "$S/count0.txt"; expect "$(grep -c '^WARNING: no Person object at all' "$S/count0.txt")" 1 "PLANTED: the wrong namespace gives the warning"

step "11. Kyverno without any right on Secrets: a new person still gets the binding; PLANTED: with source secret nobody does"
without secrets
expect "$(may get secrets krateo-system)" no "the background controller may not read a Secret"; expect "$(may get $PEOPLE)" yes "control: it may read a Person"
person zoe Active human; mkns zoe; expect "$(comes zoe 90)" yes "zoe: binding, no Secret read"
cr; sleep 15; mkns max; expect "$(comes max 45)" no "PLANTED: source secret without the right makes no binding"

echo; [ "$FAILS" = 0 ] && { echo "tenant identity: ALL PASS"; exit 0; } || { echo "tenant identity: $FAILS FAILED"; exit 1; }
