#!/usr/bin/env bash
# The tenant role from the user's groups (tenantAdmin.groupRoles), end to end on a disposable kind cluster: first entry that fits, the default,
# what is not known changes nothing, one touch per change of the groups, the roles ConfigMap refused, and what the example capabilities allow.
#   KUBECONFIG=<disposable kind cluster> tests/e2e-tenant-group-roles.sh        (AUTHN_CRDS = version of the authn-crds chart)
# The Person objects are written by this script, in the form authn gives them; no authn runs here.
set -uo pipefail
CHART="$(cd "$(dirname "$0")/.." && pwd)"; SAAS="$(cd "$CHART/../.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
case "$(kubectl config current-context 2>/dev/null)" in kind-*) ;; *) echo "refusing: not a kind cluster"; exit 2;; esac
S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT
export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
NS=authn-people; FAILS=0; AUTHN_CRDS="${AUTHN_CRDS:-0.122.0}"; CRD=people.person.authn.krateo.io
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
    - {group: /read-only, role: read-only}
    - {group: /auditors, role: auditor}
    - {group: /operators, role: operator}
YAML
try() { helm upgrade --install cr "$CHART" -f "$CHART/tests/fixtures/tenant-capabilities.yaml" "$@" --wait >"$S/cr.log" 2>&1 || return 1
  # Here the policies are tested alone: the scheduled check would make up for what they miss.
  k patch cronjob tenant-access-check --type merge -p '{"spec":{"suspend":true}}' >/dev/null; }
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
person cat Active '{"issuedGroups": ["/operators", "/read-only"]}'; person dot Active '{"issuedGroups": ["/tenants"]}'
expect "$(becomes ann tenant-admin 90)" tenant-admin "ann, an empty list: the default"
expect "$(becomes dot tenant-admin)" tenant-admin "dot, no group of the list: the default"
expect "$(becomes ben auditor)" auditor "ben: the role of the group"
expect "$(becomes cat read-only)" read-only "cat, two groups: the entry that stands first, whatever the order in the Person"

step "2. a change of the groups changes the role, both ways; another sign-in with the same groups writes nothing"
M="$(mark ben)"; person ben Active '{"issuedGroups": ["/operators"]}'; for _ in $(seq 1 15); do [ "$(mark ben)" != "$M" ] && break; sleep 1; done; [ "$(mark ben)" != "$M" ]; expect $? 0 "ben: the change itself touches the namespace, without waiting for a scan"
expect "$(becomes ben operator)" operator "ben: another group, another role, and the old one is gone"
M="$(mark ben)"; person ben Active '{"issuedGroups": ["/operators"], "credentialUntil": "2031-01-01T00:00:00Z"}'; sleep 20
expect "$(mark ben)" "$M" "ben: the same groups, no touch of the namespace"
person ben Active '{"issuedGroups": []}'; expect "$(becomes ben tenant-admin)" tenant-admin "ben: the last group gone, the default"
person ben Active '{"issuedGroups": ["/auditors"]}'; expect "$(becomes ben auditor)" auditor "ben: auditor again"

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

echo; [ "$FAILS" = 0 ] && { echo "tenant group roles: ALL PASS"; exit 0; } || { echo "tenant group roles: $FAILS FAILED"; exit 1; }
