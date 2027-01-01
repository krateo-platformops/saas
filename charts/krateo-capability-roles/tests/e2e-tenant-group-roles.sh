#!/usr/bin/env bash
# The tenant role from the user's groups (tenantAdmin.groupRoles), end to end on a disposable kind cluster: first entry that fits, the default,
# what is not known changes nothing, one touch per change of the groups, the roles ConfigMap refused, what the example capabilities allow, and the
# scheduled check going by the same groups, without Kyverno too.
#   KUBECONFIG=<disposable kind cluster> tests/e2e-tenant-group-roles.sh        (AUTHN_CRDS = version of the authn-crds chart)
# The Person objects are written by this script, in the form authn gives them; no authn runs here.
set -uo pipefail
CHART="$(cd "$(dirname "$0")/.." && pwd)"; SAAS="$(cd "$CHART/../.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
case "$(kubectl config current-context 2>/dev/null)" in kind-*) ;; *) echo "refusing: not a kind cluster"; exit 2;; esac
S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT
export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
NS=authn-people; JOB=tenant-access-check; SUSPEND=true; FAILS=0; AUTHN_CRDS="${AUTHN_CRDS:-0.122.0}"; CRD=people.person.authn.krateo.io
T0=$(date +%s); step() { echo; echo "== [$(( $(date +%s) - T0 ))s] $* =="; }
k() { kubectl "$@"; }
expect() { if [ "$1" = "$2" ]; then echo "PASS  $3 ($1)"; else echo "FAIL  $3 (got '$1', want '$2')"; FAILS=$((FAILS+1)); fi; }
# roles <user>: the roles of the policy's bindings in that user's namespace, sorted; "-" for none
roles() {
  local r; r="$(k -n "tenant-$1" get rolebinding -l generate.kyverno.io/policy-name=tenant-admin-binding -o json 2>/dev/null \
    | jq -r '[.items[].roleRef.name | sub("^krateo-role-"; "")] | sort | join(" ")')"; echo "${r:--}"; }
uids() { k -n "tenant-$1" get rolebinding -o json | jq -r '[.items[].metadata.uid] | sort | join(" ")'; }
becomes() { local r; for _ in $(seq 1 "${3:-60}"); do r="$(roles "$1")"; [ "$r" = "$2" ] && break; sleep 1; done; echo "$r"; }
mark() { k get ns "tenant-$1" -o jsonpath='{.metadata.annotations.krateo\.io/tenant-person-sync}'; }
mkns() { k create ns "tenant-$1" >/dev/null; k annotate ns "tenant-$1" "krateo.io/tenant-username=$1" >/dev/null; k label ns "tenant-$1" krateo.io/tenant=true "krateo.io/tenant-user=$1" >/dev/null; }
touchns() { k label ns "tenant-$1" "e2e.touch=$(date +%s)" --overwrite >/dev/null; }
pname() { printf 'person-%s' "$(printf '%s' "$1" | sha256sum | cut -c1-16)"; }
person() { # person <user> <state> [more status, JSON]: replaces the whole object, so a key that is not named is missing afterwards
  local more="${3:-}" rv; [ -n "$more" ] || more='{}'
  rv="$(k -n $NS get people "$(pname "$1")" -o jsonpath='{.metadata.resourceVersion}' 2>/dev/null)"
  jq -n --arg n "$(pname "$1")" --arg ns "$NS" --arg u "$1" --arg s "$2" --arg rv "$rv" --argjson m "$more" '{apiVersion: "person.authn.krateo.io/v1alpha1", kind: "Person",
    metadata: ({name: $n, namespace: $ns, labels: {"authn.krateo.io/state": $s}} + (if $rv == "" then {} else {resourceVersion: $rv} end)),
    spec: {username: $u}, status: ({state: $s, strategy: "oidc", principal: "human"} + $m)}' > "$S/p.json"
  if [ -n "$rv" ]; then k replace -f "$S/p.json" >/dev/null; else k create -f "$S/p.json" >/dev/null; fi || { echo "FAIL  the Person of $1 was not written"; FAILS=$((FAILS+1)); }; }
hold() { R="$(roles "$1")"; U="$(uids "$1")"; }
same() { # same <user> <what>: after a write of the namespace and a scan, the same bindings as at the last hold, as the same objects
  touchns "$1"; sleep 75; expect "$(roles "$1")" "$R" "$2: the role stays"; expect "$(uids "$1")" "$U" "$2: the same binding objects"; }
ready() { local r; for _ in $(seq 1 90); do r="$(k get "$1" "$2" -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null)"; [ "$r" = true ] && break; sleep 1; done; expect "$r" true "$1 $2 is ready"; }
cat > "$S/list.yaml" <<'YAML'
composer: {enabled: false}
tenantIdentity: {source: person, peopleNamespace: authn-people}
YAML
cat > "$S/groups.yaml" <<'YAML'
composer: {enabled: false}
tenantIdentity: {source: person, peopleNamespace: authn-people}
tenantAdmin:
  groupRoles:
    - {group: /tenant-admins, role: tenant-admin}
    - {group: /operators, role: operator}
    - {group: /auditors, role: auditor}
    - {group: /read-only, role: read-only}
YAML
cat > "$S/wrong-order.yaml" <<'YAML'
tenantAdmin:
  groupRoles:
    - {group: /read-only, role: read-only}
    - {group: /auditors, role: auditor}
    - {group: /operators, role: operator}
    - {group: /tenant-admins, role: tenant-admin}
YAML
try() { helm upgrade --install cr "$CHART" -f "$CHART/tests/fixtures/tenant-capabilities.yaml" "$@" --wait >"$S/cr.log" 2>&1 || return 1
  # Up to step 7 the policies are tested alone: the scheduled check would make up for what they miss. Step 8 is about the check.
  k patch cronjob $JOB --type merge -p "{\"spec\":{\"suspend\":$SUSPEND,\"successfulJobsHistoryLimit\":200,\"failedJobsHistoryLimit\":200}}" >/dev/null; }
cr() { try -f "$S/groups.yaml" "$@" || { echo "FAIL  the chart does not install"; tail -5 "$S/cr.log"; FAILS=$((FAILS+1)); }; }
said() {
  k get policyreports,clusterpolicyreports -A -o json 2>/dev/null | jq -r --arg n "tenant-$1" '[.items[] | (.scope.name // "") as $s | .results[]?
    | select(.policy == "tenant-identity-report") | select((.resources[0].name // $s) == $n) | "\(.result) \(.message)"] | join(" | ")'; }

step "0. Kyverno 3.9.2 with the platform values, a scan every minute, and the Person kind"
helm upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 -n kyverno --create-namespace -f "$SAAS/policies/kyverno/kyverno-values.yaml" \
  --set 'backgroundController.extraEnvVars[0].name=BACKGROUND_SCAN_INTERVAL' --set-string 'backgroundController.extraEnvVars[0].value=1m' \
  --wait --timeout 10m >"$S/kyverno.log" 2>&1 || { tail -20 "$S/kyverno.log"; exit 2; }
k create ns $NS >/dev/null; k create ns krateo-system --dry-run=client -o yaml | k apply -f - >/dev/null
helm upgrade --install authn-crds oci://ghcr.io/krateo-platformops/charts/authn-crds --version "$AUTHN_CRDS" >"$S/crds.log" 2>&1 || { tail -5 "$S/crds.log"; exit 2; }
k wait --for=condition=Established crd/$CRD --timeout=60s >/dev/null || exit 2
# An authn-crds version without issuedGroupsIncomplete drops the field: declare it, so that the rows below test what they say.
k get crd $CRD -o json | jq '(.spec.versions[].schema.openAPIV3Schema.properties.status.properties) |= ({issuedGroupsIncomplete: {type: "boolean"}} + .)' | k replace -f - >/dev/null; sleep 5
person probe Active '{"issuedGroups": [], "issuedGroupsIncomplete": true}'
expect "$(k -n $NS get people "$(pname probe)" -o json | jq -c '[(.status | has("issuedGroups")), .status.issuedGroupsIncomplete]')" "[true,true]" "control: the API server keeps an empty list and the mark"

step "1. the first entry that fits, else the default"
cr; ready generatingpolicy tenant-admin-binding; ready mutatingpolicy tenant-person-resync; ready validatingpolicy tenant-identity-report
for u in ann ben cat dot; do mkns $u; done
person ann Active '{"issuedGroups": []}'; person ben Active '{"issuedGroups": ["/tenants", "/auditors"]}'
person cat Active '{"issuedGroups": ["/read-only"]}'; person dot Active '{"issuedGroups": ["/tenants"]}'
expect "$(becomes ann tenant-admin 90)" tenant-admin "ann, an empty list: the default"
expect "$(becomes dot tenant-admin)" tenant-admin "dot, no group of the list: the default"
expect "$(becomes ben auditor)" auditor "ben: the role of the group"
expect "$(becomes cat read-only)" read-only "cat: the role of the group"

step "2. a change of the groups changes the role, both ways; another sign-in with the same groups writes nothing"
M="$(mark ben)"; person ben Active '{"issuedGroups": ["/operators"]}'; for _ in $(seq 1 15); do [ "$(mark ben)" != "$M" ] && break; sleep 1; done; [ "$(mark ben)" != "$M" ]; expect $? 0 "ben: the change itself touches the namespace, without waiting for a scan, though the writer sends no generation ($M -> $(mark ben))"
expect "$(becomes ben operator)" operator "ben: another group, another role, and the old one is gone"
M="$(mark ben)"; person ben Active '{"issuedGroups": ["/operators"], "credentialUntil": "2031-01-01T00:00:00Z"}'; sleep 20
expect "$(mark ben)" "$M" "ben: the same groups, no touch of the namespace"
person ben Active '{"issuedGroups": []}'; expect "$(becomes ben tenant-admin)" tenant-admin "ben: the last group gone, the default"
person ben Active '{"issuedGroups": ["/auditors"]}'; expect "$(becomes ben auditor)" auditor "ben: auditor again"
# In both objects the Person is new, in the same state; only the groups differ. A user of its own, gone afterwards: later steps count users.
mkns fay; person fay Active '{"issuedGroups": ["/auditors"]}'; expect "$(becomes fay auditor)" auditor "fay: the role of the group"
k -n $NS delete people "$(pname fay)" >/dev/null; sleep 20; M="$(mark fay)"; person fay Active '{"issuedGroups": ["/operators"]}'
for _ in $(seq 1 15); do [ "$(mark fay)" != "$M" ] && break; sleep 1; done; [ -n "$M" ] && [ "$(mark fay)" != "$M" ]; expect $? 0 "fay: deleted and created again with other groups, the namespace is touched at once ($M -> $(mark fay))"
expect "$(becomes fay operator 30)" operator "fay: the role of the new group, and the old one is gone"
k -n $NS delete people "$(pname fay)" >/dev/null; k delete ns tenant-fay --wait=true >/dev/null

step "3. what is not known changes nothing, in either direction"
hold ben
person ben Active; same ben "no list"
person ben Active '{"issuedGroups": [], "issuedGroupsIncomplete": true}'; same ben "an empty list marked as incomplete"
person ben Active '{"issuedGroups": ["/operators"], "issuedGroupsIncomplete": true}'; same ben "another group in a list marked as incomplete"
person ben Reserved; same ben "not active"
k -n $NS delete people "$(pname ben)" >/dev/null; same ben "no Person"
hold ann; person ann Active '{"issuedGroups": ["/auditors"], "issuedGroupsIncomplete": true}'; same ann "ann: an incomplete list does not lower either"
person ann Active '{"issuedGroups": ["/auditors"]}'; expect "$(becomes ann auditor)" auditor "control: the same list, complete, does"
person ben Active '{"issuedGroups": ["/operators"]}'; expect "$(becomes ben operator)" operator "control: known again, ben follows"
mkns new; person new Active '{"issuedGroups": ["/auditors"], "issuedGroupsIncomplete": true}'; sleep 75
expect "$(roles new)" - "new, not known from the start: no tenant role"
expect "$(k -n tenant-new get rolebinding krateo-tenant-reader -o name 2>/dev/null | wc -l | tr -d ' ')" 1 "new: the reader binding only"
ok=no; for _ in $(seq 1 90); do case "$(said new)" in *"no list of groups, or one that is marked as incomplete"*) ok=yes; break;; esac; sleep 2; done; expect $ok yes "new: reported"
ok=no; for _ in $(seq 1 90); do case "$(said ben)" in pass*) ok=pass; break;; esac; sleep 2; done; expect $ok pass "ben: nothing to report"
person new Active '{"issuedGroups": []}'; expect "$(becomes new tenant-admin)" tenant-admin "new, known: the default"

step "4. Blocked takes the role; after the unblock it waits for the next sign-in"
person ben Blocked; expect "$(becomes ben -)" - "ben, blocked: no role"
person ben Active; sleep 20; expect "$(roles ben)" - "ben, active without a list: nothing is guessed"
person ben Active '{"issuedGroups": ["/operators"]}'; expect "$(becomes ben operator)" operator "ben, signed in: the role of the group"

step "5. the roles ConfigMap is refused, and not read"
k -n krateo-system create configmap tenant-roles --from-literal=ann=operator > "$S/cm.txt" 2>&1; expect "$(grep -c 'tenantAdmin.groupRoles is set' "$S/cm.txt")" 1 "an entry is refused with the reason"
expect "$(k get mutatingpolicy tenant-roles-resync -o name 2>/dev/null)" "" "the ConfigMap's resync is not there"
try -f "$S/list.yaml"; expect $? 0 "back to the list"; expect "$(becomes ann tenant-admin 120)" tenant-admin "without groupRoles the default applies again"
ready validatingpolicy tenant-roles-guard; ready mutatingpolicy tenant-roles-resync; sleep 10
k -n krateo-system create configmap tenant-roles --from-literal=ann=operator >/dev/null; expect "$(becomes ann operator 120)" operator "control: the list works again"
try -f "$S/groups.yaml"; [ $? != 0 ]; expect $? 0 "groupRoles while the list has entries: refused"; expect "$(grep -c 'still lists 1 users' "$S/cr.log")" 1 "and the refusal says why"
k -n krateo-system delete configmap tenant-roles >/dev/null; cr; expect "$(becomes ann auditor 120)" auditor "list emptied: the groups decide again"

step "6. another default"
cr --set tenantAdmin.defaultRole=read-only; expect "$(becomes dot read-only 120)" read-only "dot, in no group of the list: the new default"; expect "$(roles ben)" operator "ben: unchanged"
cr; expect "$(becomes dot tenant-admin 120)" tenant-admin "dot: back"

step "7. what the example capabilities allow, by access reviews"
# can USER VERB RESOURCE[.GROUP] [NAMESPACE]. A SubjectAccessReview, not "kubectl auth can-i": that one asks about the group "" when the
# cluster does not know the kind, and `platforms` is only a stand-in here.
can() {
  local r=${3%%.*} g=""; [ "$r" = "$3" ] || g=${3#*.}
  jq -n --arg u "$1" --arg v "$2" --arg r "$r" --arg g "$g" --arg n "${4:-tenant-$1}" '{apiVersion: "authorization.k8s.io/v1", kind: "SubjectAccessReview",
    spec: {user: $u, resourceAttributes: {namespace: $n, verb: $v, group: $g, resource: $r}}}' \
    | k create -f - -o jsonpath='{.status.allowed}' 2>/dev/null | sed 's/true/yes/; s/false/no/'
}
P=platforms.composition.krateo.io; RB=rolebindings.rbac.authorization.k8s.io
all() { echo "$(can "$1" create $P) $(can "$1" patch $P) $(can "$1" delete $P) $(can "$1" get $P) $(can "$1" list $RB) $(can "$1" create $RB) $(can "$1" get secrets)"; }
for _ in $(seq 1 30); do [ "$(can dot create $P)" = yes ] && break; sleep 1; done
expect "$(all dot)" "yes yes yes yes yes no no" "tenant-admin: order, change, delete, read; see the members, not add one; no Secret"
expect "$(all ann)" "no no no yes yes no no" "auditor: read the orders, see the members"
expect "$(all ben)" "no no no yes no no no" "operator: read the orders"
expect "$(all cat)" "no no no yes no no no" "read-only: read the orders"
expect "$(can dot create $P tenant-ann)" no "tenant-admin of one namespace: nothing in another"
k -n tenant-ann create rolebinding granted --clusterrole krateo-role-tenant-admin --user dot >/dev/null
expect "$(can dot create $P tenant-ann)" yes "granted tenant-admin in another namespace: ordering there too"
# The right by name in access.krateo.io goes with ordering only, and "every kind of compositions" does not contain it.
A=platforms.access.krateo.io; by() { echo "$(can "$1" create $A "$2") $(can "$1" update $A "$2") $(can "$1" delete $A "$2")"; }
expect "$(by dot tenant-dot)" "yes yes yes" "tenant-admin: the right by name for a write"; expect "$(by dot tenant-ann)" "yes yes yes" "and where the role was granted"
for u in ann ben cat; do expect "$(by $u tenant-$u)" "no no no" "$u ($(roles $u)): not"; done
echo '{"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": {"name": "every-kind", "namespace": "tenant-cat"}, "rules": [{"apiGroups": ["composition.krateo.io"], "resources": ["*"], "verbs": ["*"]}]}' > "$S/every.json"
k create -f "$S/every.json" >/dev/null; k -n tenant-cat create rolebinding every-kind --role every-kind --user cat >/dev/null; for _ in $(seq 1 30); do [ "$(can cat create $P)" = yes ] && break; sleep 1; done
expect "$(can cat create $P) $(can cat delete $P)" "yes yes" "control: a grant on every kind of compositions reaches cat"; expect "$(by cat tenant-cat)" "no no no" "and does not bring the right by name"

step "7a. an administrator who is also in a lower group, and the wrong order"
# A user of its own, gone afterwards: later steps count users.
mkns eve; person eve Active '{"issuedGroups": ["/tenant-admins"]}'; expect "$(becomes eve tenant-admin)" tenant-admin "eve: in the administrators' group"
for _ in $(seq 1 30); do [ "$(can eve create $P)" = yes ] && break; sleep 1; done; ADMIN="yes yes yes yes yes no no"; expect "$(all eve)" "$ADMIN" "eve may order"
hold eve; M="$(mark eve)"; person eve Active '{"issuedGroups": ["/auditors", "/tenant-admins", "/read-only"]}'; for _ in $(seq 1 30); do [ "$(mark eve)" != "$M" ] && break; sleep 1; done; [ "$(mark eve)" != "$M" ]; expect $? 0 "control: the change of eve's groups reached the namespace"
same eve "eve, auditor and read-only as well"; expect "$(all eve)" "$ADMIN" "eve, in all three groups, may still order, change and delete"
# The command of the README, taken from it.
awk '$1" "$2 == "# in-several-groups" {on=1; next} on && /```/ {exit} on {print}' "$CHART/README.md" > "$S/several.sh"; [ -s "$S/several.sh" ]; expect $? 0 "the README has the command"
several() { bash "$S/several.sh" | xargs; }; for _ in $(seq 1 90); do [ "$(several)" = tenant-eve ] && break; sleep 2; done; expect "$(several)" tenant-eve "the report names who is in more than one group, and nobody else"
cr -f "$S/wrong-order.yaml"; expect "$(becomes eve read-only 120)" read-only "PLANTED: in the wrong order the lower role wins"; for _ in $(seq 1 30); do [ "$(can eve create $P)" = no ] && break; sleep 1; done
expect "$(all eve)" "no no no yes no no no" "PLANTED: and eve may no longer order"
cr; expect "$(becomes eve tenant-admin 120)" tenant-admin "the right order again"; for _ in $(seq 1 30); do [ "$(can eve create $P)" = yes ] && break; sleep 1; done; expect "$(all eve)" "$ADMIN" "eve may order again"
person eve Active '{"issuedGroups": ["/auditors"]}'; expect "$(becomes eve auditor)" auditor "eve, out of the administrators' group: the lower role"; for _ in $(seq 1 90); do [ -z "$(several)" ] && break; sleep 2; done; expect "$(several)" "" "one group only: not in the report"
person eve Active '{"issuedGroups": []}'; expect "$(becomes eve tenant-admin)" tenant-admin "eve, in no group: administrator by the default"
person eve Active '{"issuedGroups": ["/auditors"]}'; expect "$(becomes eve auditor)" auditor "an administrator by the default only is not protected: one lower group, and the role is lower"
k -n $NS delete people "$(pname eve)" >/dev/null; k delete ns tenant-eve --wait=true >/dev/null

step "8. the scheduled check goes by the same groups"
# Kyverno's default scan interval from here on (1 hour), so that no scan does the check's work.
kk() { kubectl -n kyverno "$@"; }
kk set env deploy/kyverno-background-controller BACKGROUND_SCAN_INTERVAL- >/dev/null; kk rollout status deploy/kyverno-background-controller --timeout=180s >/dev/null
expect "$(kk get deploy kyverno-background-controller -o yaml | grep -c BACKGROUND_SCAN_INTERVAL)" 0 "the scan interval is the default"
scale() { kk scale "deploy/kyverno-$1-controller" --replicas="$2" >/dev/null
  if [ "$2" = 0 ]; then for _ in $(seq 1 120); do [ "$(kk get pod -l "app.kubernetes.io/component=$1-controller" -o name | wc -l | tr -d ' ')" = 0 ] && return; sleep 1; done; echo "FAIL  $1 is still running"; FAILS=$((FAILS+1))
  else kk rollout status "deploy/kyverno-$1-controller" --timeout=180s >/dev/null; fi; }
hooks() { k get validatingwebhookconfiguration,mutatingwebhookconfiguration -o json | jq -r '[.items[] | .metadata.name as $c | .webhooks[]? | $c + "/" + .name] | sort | join(" ")'; }
last() { k get cronjob $JOB -o jsonpath="{.status.$1}" 2>/dev/null; }
newer() { local a b; a="$(last "$1")"; for _ in $(seq 1 180); do b="$(last "$1")"; [ -n "$b" ] && [ "$b" != "$a" ] && return 0; sleep 1; done; echo "FAIL  the check had no new $1"; FAILS=$((FAILS+1)); return 1; }
ran() { newer lastSuccessfulTime; }
tried() { newer lastScheduleTime; for _ in $(seq 1 90); do [ -z "$(last active)" ] && break; sleep 1; done; }
# logs: everything the newest run with a run line said; said_run <jq>: that of its run line
logs() { local p; for p in $(k get pod -l "app.kubernetes.io/name=$JOB" -o json | jq -r '.items | sort_by(.metadata.creationTimestamp) | reverse[] | .metadata.name'); do
  k logs "$p" > "$S/run.log" 2>/dev/null; grep -q '"krateo.tenant-access.run"' "$S/run.log" && { cat "$S/run.log"; return; }; done; }
said_run() { logs | grep '^{' | jq -c "select(.event == \"krateo.tenant-access.run\") | $1"; }
deletions() { for p in $(k get pod -l "app.kubernetes.io/name=$JOB" -o name); do k logs "$p" 2>/dev/null; done | grep '^{' | jq -s --arg n "tenant-$1" --arg r "$2" '[.[] | select(.event == "krateo.tenant-access.deleted" and .namespace == $n and .reason == $r)] | length'; }
# turns <user> <role> <seconds>: until that is the only role; prints "yes" and how often there was no role at all
turns() { local n=0 r="" _; for _ in $(seq 1 "$3"); do r="$(roles "$1")"; [ "$r" = - ] && n=$((n+1)); [ "$r" = "$2" ] && { echo "yes $n"; return; }; sleep 1; done; echo "no $n ($r)"; }
stays() { local e=$(( $(date +%s) + $3 )) n=0; while [ "$(date +%s)" -lt $e ]; do [ "$(roles "$1")" = "$2" ] || n=$((n+1)); sleep 2; done; echo $n; } # how often it was anything else
all_uids() { for u in ann ben cat dot new; do uids $u; done | xargs; }
SA=system:serviceaccount:default:$JOB; may() { k auth can-i "$1" "$2" -n "$3" --as=$SA 2>/dev/null; }
SUSPEND=false; CHECKED=(--set tenantAccessCleanup.everyMinutes=1); cr "${CHECKED[@]}"
expect "$(roles ann) $(roles ben) $(roles cat) $(roles dot) $(roles new)" "auditor operator read-only tenant-admin tenant-admin" "control: three roles from groups, two defaults"; U="$(all_uids)"
ran; ran; expect "$(all_uids)" "$U" "two runs later: the same binding objects"; expect "$(said_run '[.result,.deleted,.waiting,.unknownGroups]')" '["success",0,0,0]' "nothing to do, and everybody's groups are known"
expect "$(may get configmaps/tenant-roles krateo-system) $(may list people.person.authn.krateo.io $NS) $(may get people.person.authn.krateo.io $NS) $(may get secrets krateo-system)" "no yes no no" "the account lists the Person objects, and may not read the roles ConfigMap"
# The same Job with other groups: nobody is in one of them, so everybody should have the default.
k create job planted --from=cronjob/$JOB --dry-run=client -o json | jq '(.spec.template.spec.containers[0].env[] | select(.name == "GROUP_ROLES") | .value) = "[{\"group\":\"/nobody\",\"role\":\"operator\"}]" | .metadata.ownerReferences = []' | k create -f - >/dev/null
k wait --for=condition=Complete job/planted --timeout=120s >/dev/null; expect "$(k logs job/planted | tail -1 | jq -c '[.result,.deleted,.waiting]')" '["success",0,3]' "PLANTED: with other groups the same check counts three wrong roles"; expect "$(all_uids)" "$U" "and still takes nobody's only role"

step "8a. another group while the background controller is away: the old role waits for the new one"
scale background 0; person ben Active '{"issuedGroups": ["/auditors"]}'; ran; ran
expect "$(roles ben)" operator "ben: the old role stays, nobody is without one"; expect "$(said_run '[.result,.waiting]')" '["success",1]' "and the run line says that one waits"
expect "$(logs | grep '^{' | jq -r 'select(.event == "krateo.tenant-access.waiting") | .namespace + "/" + .name + " " + .wanted')" "tenant-ben/krateo-tenant-operator auditor" "and names the old binding"
scale background 1; expect "$(turns ben auditor 300)" "yes 0" "ben: the controller is back: the new role alone, and never none"; expect "$(stays ben auditor 90)" 0 "ben: no other role seen again"

step "8b. an old binding beside the new one, without any of Kyverno's controllers"
# What is left when the removal was missed. A label of Kyverno can be set by hand only while its webhooks are away.
H="$(hooks)"; for c in background admission reports; do scale $c 0; done; k delete validatingwebhookconfiguration,mutatingwebhookconfiguration -l webhook.kyverno.io/managed-by=kyverno >/dev/null 2>&1
person ben Active '{"issuedGroups": ["/auditors"], "issuedGroupsIncomplete": true}'
k -n tenant-ben create rolebinding krateo-tenant-operator --clusterrole krateo-role-operator --user ben >/dev/null; k -n tenant-ben label rolebinding krateo-tenant-operator generate.kyverno.io/policy-name=tenant-admin-binding >/dev/null
expect "$(roles ben)" "auditor operator" "control: both are there"; N="$(deletions ben role)"; ran; ran
expect "$(roles ben)" "auditor operator" "ben, groups not known: both stay"; expect "$(said_run '[.result,.unknownGroups]')" '["success",1]' "and the run counts it"
person ben Active '{"issuedGroups": ["/auditors"]}'; expect "$(turns ben auditor 150)" "yes 0" "ben, known again: the old one goes"; expect "$(( $(deletions ben role) - N ))" 1 "and it was the check that deleted it"
for c in admission background reports; do scale $c 1; done; for _ in $(seq 1 120); do [ "$(hooks)" = "$H" ] && break; sleep 1; done; expect "$(hooks)" "$H" "control: Kyverno's webhooks are complete again"
expect "$(stays ben auditor 120)" 0 "ben: with Kyverno back, no other role"

step "8c. what is not known changes nothing while the check runs"
person new Active '{"issuedGroups": ["/operators"]}'; expect "$(turns new operator 120)" "yes 0" "control: new has a role from a group"; ran; U="$(all_uids)"
person ann Active; person ben Active '{"issuedGroups": ["/operators"], "issuedGroupsIncomplete": true}'; person cat Reserved '{"issuedGroups": []}'; k -n $NS delete people "$(pname new)" >/dev/null
ran; ran; ran; expect "$(all_uids)" "$U" "no list, an incomplete one, not active, no Person: three runs later the same binding objects"
expect "$(said_run '[.result,.deleted,.waiting,.unknownGroups]')" '["success",0,0,4]' "the run counts four, and is no failure"
expect "$(logs | grep '^{' | jq -c 'select(.event == "krateo.tenant-access.unknown-groups") | .namespaces')" '["tenant-ann","tenant-ben","tenant-cat","tenant-new"]' "and names them"
PR=krateo-capability-roles:tenant-access-check; k -n $NS get rolebinding $PR -o json | jq 'del(.metadata.uid,.metadata.resourceVersion,.metadata.creationTimestamp,.metadata.managedFields)' > "$S/pr.json"
k -n $NS delete rolebinding $PR >/dev/null; person ann Active '{"issuedGroups": ["/auditors"]}'; tried; tried
expect "$(said_run '[.result,.unreadable,.deleted]')" '["failed",["people"],0]' "the Person objects are not readable: the run fails and says so"; expect "$(all_uids)" "$U" "and nobody's role changes"
k create -f "$S/pr.json" >/dev/null; person cat Active '{"issuedGroups": ["/read-only"]}'; person new Active '{"issuedGroups": []}'; person ben Active '{"issuedGroups": ["/operators"]}'
expect "$(turns new tenant-admin 150)" "yes 0" "control: known again, new follows"; expect "$(turns ben operator 150)" "yes 0" "control: and ben"; ran; expect "$(roles ann) $(roles cat)" "auditor read-only" "ann and cat keep theirs"; expect "$(said_run '[.result,.unknownGroups]')" '["success",0]' "and everybody is known again"

step "8d. Blocked ends the role without the background controller, and is not counted as unknown"
scale background 0; person dot Blocked; expect "$(becomes dot - 150)" - "dot, blocked: no role"; ran; expect "$(said_run '[.result,.unknownGroups]')" '["success",0]' "and nobody is unknown"
scale background 1; expect "$(stays dot - 60)" 0 "dot: nothing comes back"; person dot Active '{"issuedGroups": []}'; expect "$(becomes dot tenant-admin)" tenant-admin "dot, signed in again: the default"

step "8e. to the list and back to the groups, with the check running"
try -f "$S/list.yaml" "${CHECKED[@]}"; expect $? 0 "groupRoles taken out"; expect "$(turns ann tenant-admin 180)" "yes 0" "ann: the default, and never none"; expect "$(turns ben tenant-admin 180)" "yes 0" "ben: the default, and never none"
expect "$(may get configmaps/tenant-roles krateo-system)" yes "the account may read the list again"; ran; expect "$(said_run '[.result,.waiting,.unknownGroups]')" '["success",0,0]' "and the check goes by the list"
cr "${CHECKED[@]}"; expect "$(turns ann auditor 180)" "yes 0" "ann: the role of the group again, and never none"; expect "$(turns ben operator 180)" "yes 0" "ben: too"; ran; ran; expect "$(roles ann) $(roles ben) $(roles cat) $(roles dot) $(roles new)" "auditor operator read-only tenant-admin tenant-admin" "two runs later: unchanged"

echo; [ "$FAILS" = 0 ] && { echo "tenant group roles: ALL PASS"; exit 0; } || { echo "tenant group roles: $FAILS FAILED"; exit 1; }
