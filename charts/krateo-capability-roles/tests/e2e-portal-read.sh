#!/usr/bin/env bash
# The narrow second exception in the custom-roles guard (customRoles.portalAdminsRead), end to end on a disposable kind cluster with
# Kyverno 3.9.2 (v1.19.2) and the platform values:
#   1. CONTROL, exception off: customRoles on together with the portal's GeneratingPolicy, no read role is written and Kyverno
#      reports the refusals (the finding).
#   (5. with LEFTOVER=1, printed and not judged: a role whose API group went while it could not be removed.)
#   2. exception on (the default): the portal's policy writes one read role per local APIService, no policy error stays, the roles
#      cover every local group; a role is updated and deleted by the background controller.
#   3. every condition broken once by itself is refused (the planted negatives), and a person gets nothing from it.
#   4. custom roles work as before (a request becomes a role and its bind sibling, a bad one is refused, the GC removes them).
#
#   usage: KUBECONFIG=<disposable kind cluster> tests/e2e-portal-read.sh
set -uo pipefail
CHART="$(cd "$(dirname "$0")/.." && pwd)"; SAAS="$(cd "$CHART/../.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
case "$(kubectl config current-context 2>/dev/null)" in kind-*) ;; *) echo "refusing: not a kind cluster"; exit 2;; esac
S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT
export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
k() { kubectl "$@"; }
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
step() { echo; echo "== $* =="; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
BGSA="--as system:serviceaccount:kyverno:kyverno-background-controller"
CLSA="--as system:serviceaccount:kyverno:kyverno-cleanup-controller"
KVOPTS="--repo https://kyverno.github.io/kyverno/ --version 3.9.2 -n kyverno --create-namespace -f $SAAS/policies/kyverno/kyverno-values.yaml"
LBL=portal.krateo.io/aggregate-to-admins-read
HASH32=$(printf 'e2egroup.example.com' | sha256sum | cut -c1-32)
roles() { k get clusterrole -l "$LBL=portal" -o name 2>/dev/null | wc -l | tr -d ' '; }
polwarn() { k get events -A -o json 2>/dev/null | jq '[.items[] | select(.type=="Warning" and (.involvedObject.name=="portal-admins-read" or (.message|test("portal-admins-read"))))] | length'; }

step "0. Kyverno 3.9.2 with the platform values and APIService let through (the portal's prerequisite)"
helm upgrade --install kyverno kyverno $KVOPTS --set-json 'config.resourceFiltersExclude=["[APIService,*,*]","[APIService/?*,*,*]"]' --wait --timeout 10m > "$S/kyverno.log" 2>&1 \
  || { echo "kyverno install failed"; tail -20 "$S/kyverno.log"; exit 2; }
helm uninstall cr >/dev/null 2>&1; k delete generatingpolicy portal-admins-read --ignore-not-found >/dev/null 2>&1
k delete clusterrole -l "$LBL=portal" --ignore-not-found >/dev/null 2>&1
cat > "$S/values.yaml" <<'EOF2'
composer:
  enabled: false
tenantReader:
  enabled: false
tenantAdmin:
  enabled: false
catalog:
  adminGroups: [admins]
  manage:
    enabled: true
capabilities:
  - id: e2e-services-read
    title: Read services
    aggregateTo: [tenant-admin]
    rules:
      - {apiGroups: [""], resources: [services], verbs: [get, list, watch]}
EOF2
# local APIServices (no spec.service), with a group: the roles the portal's policy must produce
LOCAL=$(k get apiservices -o json | jq '[.items[] | select((.spec.service // null) == null and ((.spec.group // "") != ""))] | length')
echo "local APIServices with a group: $LOCAL"
[ "$LOCAL" -gt 10 ] && pass "the cluster serves $LOCAL local API group versions" || fail "too few local APIServices ($LOCAL)"

step "1. Control, exception off (customRoles.portalAdminsRead.release empty): the guard refuses the portal's roles"
helm upgrade --install cr "$CHART" -f "$S/values.yaml" --set customRoles.enabled=true --set customRoles.portalAdminsRead.release= --wait > "$S/off.log" 2>&1 \
  && pass "chart installed, exception off" || { fail "install, exception off"; cat "$S/off.log"; }
# The background controller's write grant on ClusterRoles comes with the portal chart (the fixture below); a test-only copy lets the probe
# below reach the admission policy instead of RBAC.
k apply -f - >/dev/null <<'EOF2'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: e2e-bg-write}
rules: [{apiGroups: [rbac.authorization.k8s.io], resources: [clusterroles], verbs: [get, list, watch, create, update, delete, escalate]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: e2e-bg-write}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: e2e-bg-write}
subjects: [{kind: ServiceAccount, name: kyverno-background-controller, namespace: kyverno}]
EOF2
waitFor 30 sh -c "[ \"\$(kubectl auth can-i create clusterroles $BGSA)\" = yes ]"
# A ValidatingAdmissionPolicy is enforced a few seconds after it exists: wait until the guard refuses a foreign write, so nothing slips through
foreign() { printf '{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"e2e-foreign"},"rules":[]}' | k create $BGSA -f - 2>&1 | cat; }
for _ in $(seq 1 60); do [[ "$(foreign)" == *"denied request: krateo"* ]] && break; k delete clusterrole e2e-foreign --ignore-not-found >/dev/null 2>&1; sleep 2; done
[[ "$(foreign)" == *"denied request: krateo"* ]] && pass "the guard is enforcing (a foreign write by the background controller is refused)" || fail "the guard does not enforce"
k apply -f "$CHART/tests/fixtures/portal-admins-read.yaml" >/dev/null 2>&1 || { sleep 20; k apply -f "$CHART/tests/fixtures/portal-admins-read.yaml" >/dev/null; }
waitFor 90 sh -c "kubectl get generatingpolicy portal-admins-read -o json | jq -e '.status.conditionStatus.ready == true'"
sleep 40
expect "$(roles)" "0" "with the exception off NO read role is written (the guard refuses the portal's policy: the finding)"
expect "$(helm get manifest cr | grep -c 'name: portalBackground')" "0" "...and the exception is not rendered"

step "2. Exception on (the default release portal): the portal's policy writes its roles"
helm upgrade cr "$CHART" -f "$S/values.yaml" --set customRoles.enabled=true --set tenantAccessCleanup.everyMinutes=1 --wait > "$S/on.log" 2>&1 \
  && pass "chart upgraded, exception on (release portal)" || { fail "upgrade, exception on"; cat "$S/on.log"; }
k get validatingadmissionpolicy cr-custom-roles-controllers -o json | jq -e '[.spec.variables[].name] | index("isPortalRead")' >/dev/null \
  && pass "the live policy carries the exception" || fail "the live policy has no exception"
# the new version is enforced a few seconds after the upgrade: wait until a good portal-shaped write is admitted
for _ in $(seq 1 60); do
  printf '{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"portal-admins-read-api-v1.e2eprobe.example.com","labels":{"portal.krateo.io/aggregate-to-admins-read":"portal","portal.krateo.io/admins-read-group":"%s"}},"rules":[{"apiGroups":["e2eprobe.example.com"],"resources":["*"],"verbs":["get","list","watch"]}]}' "$HASH32" | k create $BGSA -f - >/dev/null 2>&1 && break; sleep 2; done
k delete clusterrole portal-admins-read-api-v1.e2eprobe.example.com --ignore-not-found >/dev/null 2>&1
# generateExisting runs when the policy is created: create it again, and clear the earlier warnings so the count below is the new run's
k delete generatingpolicy portal-admins-read >/dev/null 2>&1
k delete events -A --all >/dev/null 2>&1
k apply -f "$CHART/tests/fixtures/portal-admins-read.yaml" >/dev/null
waitFor 120 sh -c "[ \"\$(kubectl get clusterrole -l $LBL=portal -o name | wc -l)\" -ge $LOCAL ]" \
  && pass "the portal's policy wrote a read role for each of the $LOCAL local API group versions ($(roles))" || fail "only $(roles) of $LOCAL roles written"
sleep 20
expect "$(roles)" "$LOCAL" "exactly one role per local APIService"
expect "$(polwarn)" "0" "no warning event for the policy stays (before: about a thousand)"
k get clusterrole -l "$LBL=portal" -o json | jq -e '[.items[] | (.rules | length == 1 and .[0].resources == ["*"] and (.[0].verbs | sort) == ["get","list","watch"] and (.[0].apiGroups | length) == 1)] | all' >/dev/null \
  && pass "every written role has one rule: resources [*], verbs get, list, watch, one group" || fail "a written role has another shape"
k get clusterrole -l "$LBL=portal" -o json | jq -e '[.items[] | (.metadata.name | sub("^portal-admins-read-api-v[0-9a-z]+[.]";"")) == .rules[0].apiGroups[0]] | all' >/dev/null \
  && pass "the group in every name equals the group in its rule" || fail "a name and its rule's group differ"
# a new API group: the case that was invisible
k apply -f - >/dev/null <<'EOF2'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: widgets.e2egroup.example.com}
spec:
  group: e2egroup.example.com
  scope: Namespaced
  names: {kind: Widget, plural: widgets}
  versions: [{name: v1, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}]
EOF2
waitFor 60 k get clusterrole portal-admins-read-api-v1.e2egroup.example.com \
  && pass "a NEW API group (a CRD created now) gets its read role from the policy" || fail "no role for the new group"
expect "$(k get clusterrole portal-admins-read-api-v1.e2egroup.example.com -o jsonpath='{.metadata.labels.portal\.krateo\.io/admins-read-group}')" "$HASH32" "...with the group label sha256(group)[:32]"
k delete crd widgets.e2egroup.example.com >/dev/null
waitFor 60 sh -c "! kubectl get clusterrole portal-admins-read-api-v1.e2egroup.example.com" \
  && pass "deleting the group's APIService deletes its role (synchronize, a DELETE by the background controller)" || fail "the role of a removed group stays"
# a version with hyphens in the first segment (how every generated kind is served): its role must be admitted too
k apply -f - >/dev/null <<'EOF2'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: widgets.e2ehyphen.example.com}
spec:
  group: e2ehyphen.example.com
  scope: Namespaced
  names: {kind: Widget, plural: widgets}
  versions: [{name: v1-2-3, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}]
EOF2
waitFor 60 k get clusterrole portal-admins-read-api-v1-2-3.e2ehyphen.example.com \
  && pass "a group whose version has hyphens (v1-2-3) gets its read role from the policy" || fail "no role for the hyphenated version"
# an UPDATE of that role: the controller puts a changed role back (the real write), and the guard admits the same write sent in its name
H=portal-admins-read-api-v1-2-3.e2ehyphen.example.com; HU="$(k get clusterrole $H -o jsonpath='{.metadata.uid}')"
# the answer of the patch itself: the controller can be faster than a second read
expect "$(k patch clusterrole $H --type=json -p '[{"op":"replace","path":"/rules/0/verbs","value":["get"]}]' -o json | jq -c '.rules[0].verbs')" '["get"]' "control: the role of the hyphenated version was changed"
waitFor 90 sh -c "[ \"\$(kubectl get clusterrole $H -o jsonpath='{.rules[0].verbs}')\" = '[\"get\",\"list\",\"watch\"]' ]" \
  && pass "the changed role of a hyphenated version is put back (a real UPDATE by the background controller)" || fail "the role of the hyphenated version is not put back"
expect "$(k get clusterrole $H -o jsonpath='{.metadata.uid}')" "$HU" "...in place: the same role (an UPDATE, not a new one)"
out=$(k get clusterrole $H -o json | jq '.rules[0].verbs=["get","list"]' | k replace $BGSA -f - 2>&1); echo "$out" | grep -q replaced && pass "...and the same kind of UPDATE in the controller's name is admitted" || fail "UPDATE of the hyphenated version refused :: $out"
k delete crd widgets.e2ehyphen.example.com >/dev/null
waitFor 60 sh -c "! kubectl get clusterrole portal-admins-read-api-v1-2-3.e2ehyphen.example.com" \
  && pass "...and loses it again with its APIService" || fail "the role of the hyphenated version stays"
# heal: a drifted role is put back by the background controller (an UPDATE)
R=portal-admins-read-api-v1.apps
k patch clusterrole $R --type=json -p '[{"op":"replace","path":"/rules/0/verbs","value":["get"]}]' >/dev/null
waitFor 90 sh -c "[ \"\$(kubectl get clusterrole $R -o jsonpath='{.rules[0].verbs}')\" = '[\"get\",\"list\",\"watch\"]' ]" \
  && pass "a drifted role is healed (UPDATE by the background controller)" || echo "NOTE  drifted role not healed within 90 s (Kyverno's own schedule), not a guard question"

step "3. Each condition broken once by itself is refused"
G=e2egroup.example.com
good() { # good <name> [group] [verbs-json] [label-release] [hash]
  printf '{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"%s","labels":{"portal.krateo.io/aggregate-to-admins-read":"%s","portal.krateo.io/admins-read-group":"%s"}},"rules":[{"apiGroups":["%s"],"resources":["*"],"verbs":%s}]}' \
    "$1" "${4:-portal}" "${5:-$HASH32}" "${2-$G}" "${3:-[\"get\",\"list\",\"watch\"]}"; }
GN=portal-admins-read-api-v1.$G
out=$(good $GN | k create $BGSA -f - 2>&1); echo "$out" | grep -q created && pass "the good object is created by the background controller" || fail "good object refused :: $out"
chk() { # chk <pattern> <ok message> <failure message> <kubectl args...> : object on stdin; the output is captured whole first (grep -q would SIGPIPE the writer under pipefail)
  local pat="$1" ok="$2" bad="$3" out; shift 3; out=$(k "$@" 2>&1)
  if echo "$out" | grep -qi -- "$pat"; then pass "$ok"; else fail "$bad :: $out"; fi; }
refused() { # refused <description> ; object on stdin, create as the background controller
  local out; out=$(k create $BGSA -f - 2>&1)
  echo "$out" | grep -q "denied request: krateo" && pass "refused: $1" || fail "NOT refused: $1 :: $out"
  k delete clusterrole "$2" --ignore-not-found >/dev/null 2>&1
}
good portal-admins-read-api-v1.w1.$G "w1.$G" '["get","list","watch","*"]' | refused "a wildcard verb" portal-admins-read-api-v1.w1.$G
good portal-admins-read-api-v1.w2.$G "w2.$G" '["get","create"]' | refused "a write verb (create)" portal-admins-read-api-v1.w2.$G
good portal-admins-read-api-v1.w3.$G "w3.$G" '["get","bind"]' | refused "the verb bind" portal-admins-read-api-v1.w3.$G
good portal-admins-read-api-v1.w5.$G "" | refused "the core group (empty), also named in the rule" portal-admins-read-api-v1.w5.$G
good portal-admins-read-api-v1.w6.$G "*" | refused "a wildcard group in the rule" portal-admins-read-api-v1.w6.$G
good portal-admins-read-api-v1.w7.$G "other.example.com" | refused "a rule group that is not the group in the name" portal-admins-read-api-v1.w7.$G
good portal-admins-read-api-v1.w8.$G "w8.$G" '["get"]' portal | sed 's/"rules":\[{/"rules":[{"apiGroups":["w8.'$G'"],"resources":["*"],"verbs":["get"]},{/' | refused "a second rule" portal-admins-read-api-v1.w8.$G
good portal-admins-read-api-v1.w9.$G "w9.$G" | sed 's/"resources":\["\*"\]/"resources":["*"],"resourceNames":["x"]/' | refused "a rule key beyond apiGroups, resources, verbs (resourceNames)" portal-admins-read-api-v1.w9.$G
good portal-admins-read-api-v1.wa.$G "wa.$G" | sed 's/"resources":\["\*"\]/"resources":["pods"]/' | refused "resources other than exactly [*]" portal-admins-read-api-v1.wa.$G
good portal-admins-read-api-v1.wb.$G "wb.$G" | sed 's/"rules":\[{[^}]*}\]/"rules":[{"nonResourceURLs":["\/healthz"],"verbs":["get"]}]/' | refused "a nonResourceURLs rule" portal-admins-read-api-v1.wb.$G
good portal-admins-read-api-v1.wc.$G "wc.$G" | sed 's/"rules":/"aggregationRule":{"clusterRoleSelectors":[{"matchLabels":{"a":"b"}}]},"rules":/' | refused "an aggregationRule" portal-admins-read-api-v1.wc.$G
good portal-admins-read-api-v1.wd.$G "wd.$G" | sed 's/"portal.krateo.io\/aggregate-to-admins-read":"portal",//' | refused "the aggregate label missing" portal-admins-read-api-v1.wd.$G
good portal-admins-read-api-v1.we.$G "we.$G" '["get","list","watch"]' other | refused "the aggregate label naming another release" portal-admins-read-api-v1.we.$G
good portal-admins-read-api-v1.wf.$G "wf.$G" | sed 's/,"portal.krateo.io\/admins-read-group":"[0-9a-f]*"//' | refused "the group label missing" portal-admins-read-api-v1.wf.$G
good portal-admins-read-api-v1.wg.$G "wg.$G" '["get","list","watch"]' portal "$(printf 'x%.0s' $(seq 1 32))" | refused "the group label not hex" portal-admins-read-api-v1.wg.$G
good portal-admins-read-api-v1.wh.$G "wh.$G" '["get","list","watch"]' portal "${HASH32:0:31}" | refused "the group label 31 characters" portal-admins-read-api-v1.wh.$G
good portal-admins-read-api-.$G "$G" | refused "a name with an empty first segment" portal-admins-read-api-.$G
good portal-admins-read-api-V1.$G "$G" | refused "a name with a capital letter in the first segment" portal-admins-read-api-V1.$G
good other-admins-read-api-v1.$G "$G" | refused "a name of another release" other-admins-read-api-v1.$G
good portal-admins-read-v1.$G "$G" | refused "a name without the -api- part" portal-admins-read-v1.$G
good portal-kyverno-sneaky "$G" | refused "an unrelated name with the right labels and rule" portal-kyverno-sneaky
good portal-admins-read-api-v1.wi.$G "wi.$G" | sed 's/"labels":{/"labels":{"rbac.authorization.k8s.io\/aggregate-to-admin":"true",/' | refused "a label that joins the built-in admin role" portal-admins-read-api-v1.wi.$G
# wrong requester: the cleanup controller may delete only a custom role, never a portal role
k apply -f - >/dev/null <<'EOF2'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: e2e-cleanup-delete}
rules: [{apiGroups: [rbac.authorization.k8s.io], resources: [clusterroles], verbs: [get, list, watch, delete]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: e2e-cleanup-delete}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: e2e-cleanup-delete}
subjects: [{kind: ServiceAccount, name: kyverno-cleanup-controller, namespace: kyverno}]
EOF2
waitFor 30 sh -c "[ \"\$(kubectl auth can-i delete clusterroles $CLSA)\" = yes ]"
out=$(k delete $CLSA clusterrole $GN 2>&1); echo "$out" | grep -q "denied request: krateo" && pass "refused: the CLEANUP controller deleting a portal role (wrong requester)" || fail "cleanup controller NOT refused :: $out"
k get clusterrole $GN >/dev/null 2>&1 && pass "...and the role is still there" || fail "the role vanished"
# a binding: not a ClusterRole, outside this exception; the background controller has no grant on it at all
out=$(k create $BGSA clusterrolebinding portal-admins-read-api-v1.$G --clusterrole=view --group=nobody 2>&1); echo "$out" | grep -qi "forbidden" && pass "refused: a ClusterRoleBinding by the background controller (no grant, by RBAC; the exception names ClusterRoles only)" || fail "binding NOT refused :: $out"
# update and delete conditions
k get clusterrole $GN -o json > "$S/gn.json"
jq '.rules[0].verbs=["get","list","watch","*"]' "$S/gn.json" | chk "denied request: krateo" "refused: an UPDATE that adds a wildcard verb" "update wildcard NOT refused" replace $BGSA -f -
jq 'del(.metadata.labels["portal.krateo.io/admins-read-group"])' "$S/gn.json" | chk "denied request: krateo" "refused: an UPDATE that drops the group label" "update unlabel NOT refused" replace $BGSA -f -
jq '.rules[0].apiGroups=["other.example.com"]' "$S/gn.json" | chk "denied request: krateo" "refused: an UPDATE that changes the rule's group away from the name's" "update group NOT refused" replace $BGSA -f -
jq '.rules[0].verbs=["get","list"]' "$S/gn.json" | chk "replaced" "an UPDATE that keeps the shape (fewer verbs) is allowed" "good update refused" replace $BGSA -f -
# another role cannot be turned into a portal role by an update
k create clusterrole e2e-plain --verb=get --resource=configmaps >/dev/null
k get clusterrole e2e-plain -o json | jq --arg h "$HASH32" '.metadata.labels={"portal.krateo.io/aggregate-to-admins-read":"portal","portal.krateo.io/admins-read-group":$h}' | chk "denied request: krateo" "refused: an UPDATE that gives an ordinary role the portal's labels" "label on an ordinary role NOT refused" replace $BGSA -f -
out=$(k delete $BGSA clusterrole e2e-plain 2>&1); echo "$out" | grep -q "denied request: krateo" && pass "refused: the background controller deleting an ordinary role" || fail "delete of an ordinary role NOT refused :: $out"
k delete clusterrole e2e-plain >/dev/null
# DELETE checks name and label on the OLD object
k label clusterrole $GN portal.krateo.io/admins-read-group- >/dev/null
out=$(k delete $BGSA clusterrole $GN 2>&1); echo "$out" | grep -q "denied request: krateo" && pass "refused: DELETE of a role whose group label is gone (checked on the old object)" || fail "delete without label NOT refused :: $out"
k label clusterrole $GN portal.krateo.io/admins-read-group=$HASH32 >/dev/null
out=$(k delete $BGSA clusterrole $GN 2>&1); echo "$out" | grep -q deleted && pass "DELETE of a role with name and labels in order is allowed" || fail "good delete refused :: $out"
# a person
good $GN | chk "forbidden" "a person (group admins) cannot write the exact same role: the exception admits no one but the controller, RBAC does the rest" "a person created the role" create --as probe --as-group admins -f -
k create clusterrolebinding e2e-person-bg --clusterrole=cluster-admin --user=probe >/dev/null 2>&1
good $GN | k create --as probe -f - >/dev/null 2>&1 && pass "NOTE a cluster-admin person is outside this policy by design (it applies to the two controllers only)"; k delete clusterrole $GN --ignore-not-found >/dev/null 2>&1
k delete clusterrolebinding e2e-person-bg --ignore-not-found >/dev/null 2>&1

step "4. Custom roles still work as before, with the exception on"
k create ns krateo-custom-roles >/dev/null 2>&1
waitFor 60 sh -c "kubectl get validatingpolicy cr-custom-role-requests -o json | jq -e '.status.conditionStatus.ready == true' && kubectl get generatingpolicy cr-custom-roles -o json | jq -e '.status.conditionStatus.ready == true'"
sleep 10
k --as probe --as-group admins -n krateo-custom-roles apply -f - >/dev/null 2>&1 <<'EOF2'
apiVersion: v1
kind: ConfigMap
metadata: {name: e2e-lead, namespace: krateo-custom-roles, labels: {krateo.io/custom-role-request: "true"}}
data: {capabilities: '["e2e-services-read"]', title: Lead}
EOF2
waitFor 60 sh -c "kubectl get clusterrole -l krateo.io/custom-role=true -o name | grep -q custom-role-e2e-lead-" \
  && pass "a request ConfigMap still becomes a custom role (Kyverno, background controller)" || fail "no custom role generated"
CR=$(k get clusterrole -l krateo.io/custom-role=true -o name | sed 's#.*/##' | grep e2e-lead-)
waitFor 30 k get clusterrole "$CR-bind" && pass "...and its bind sibling" || fail "no bind sibling"
printf '{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"krateo-custom-role-e2e-evil-deadbeef","labels":{"krateo.io/custom-role":"true"}},"rules":[{"apiGroups":["*"],"resources":["*"],"verbs":["*"]}]}' | chk "denied request: krateo" "the controller is still refused a custom role with rules" "custom role with rules NOT refused" create $BGSA -f -
printf '{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"e2e-not-ours"},"rules":[]}' | chk "denied request: krateo" "...and any other name" "a foreign name NOT refused" create $BGSA -f -
k -n krateo-custom-roles delete cm e2e-lead >/dev/null
waitFor 150 sh -c "! kubectl get clusterrole $CR && ! kubectl get clusterrole $CR-bind" \
  && pass "deleting the request removes the role and its sibling (the scheduled check)" || fail "the role stays after its request is gone"

if [ "${LEFTOVER:-}" = 1 ]; then
  # Printed, not judged: is a role removed later when its API group went at a moment the controller could not remove it?
  # LEFTOVER_WAIT = seconds to wait each time (default 300; Kyverno looks at everything again once an hour).
  W="${LEFTOVER_WAIT:-300}"; PREV="${PREV:-v0.11.0}"; BGD=deploy/kyverno-background-controller
  step "5. A role whose API group went while it could not be removed (previous release $PREV, wait $W s)"
  crd() { k apply -f - >/dev/null <<EOF2
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: widgets.$1.example.com}
spec:
  group: $1.example.com
  scope: Namespaced
  names: {kind: Widget, plural: widgets}
  versions: [{name: v1-2-3, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}]
EOF2
  }
  rn() { echo "portal-admins-read-api-v1-2-3.$1.example.com"; }
  there() { k get clusterrole "$(rn "$1")" -o name >/dev/null 2>&1; }
  gone() { local s; s=$(date +%s); while [ $(( $(date +%s) - s )) -lt "$2" ]; do there "$1" || { echo "gone after $(( $(date +%s) - s )) s"; return; }; sleep 5; done; echo "STILL THERE after $2 s"; }
  enforced() { for _ in $(seq 1 60); do [[ "$(foreign)" == *"denied request: krateo"* ]] && return 0; k delete clusterrole e2e-foreign --ignore-not-found >/dev/null 2>&1; sleep 2; done; fail "the guard does not enforce"; return 1; }
  helm uninstall cr --wait >/dev/null 2>&1; sleep 10
  for g in lefta leftb; do crd $g; waitFor 90 there $g && pass "$g has its role" || fail "$g has no role"; done
  mkdir -p "$S/prev"; curl -fsSL "https://codeload.github.com/krateo-platformops/saas/tar.gz/refs/tags/$PREV" | tar -xz -C "$S/prev" --strip-components=1
  helm install cr "$S/prev/charts/krateo-capability-roles" -f "$S/values.yaml" --set customRoles.enabled=true --wait > "$S/prev.log" 2>&1 && pass "$PREV installed" || { fail "$PREV does not install"; tail -5 "$S/prev.log"; }
  enforced; k delete crd widgets.lefta.example.com >/dev/null; sleep 60
  there lefta && pass "control: with $PREV the role of lefta is still there 60 s after its group went" || fail "lefta: nothing is left over, so this measures nothing"
  k -n kyverno rollout restart $BGD >/dev/null; k -n kyverno rollout status $BGD --timeout=180s >/dev/null
  helm upgrade cr "$CHART" -f "$S/values.yaml" --set customRoles.enabled=true --wait > "$S/new.log" 2>&1 && pass "upgraded to this checkout" || fail "upgrade"
  for _ in $(seq 1 60); do k get clusterrole "$(rn leftb)" -o json | jq '.rules[0].verbs=["get","list"]' | k replace --dry-run=server $BGSA -f - >/dev/null 2>&1 && break; sleep 2; done
  k get clusterrole "$(rn leftb)" -o json | jq '.rules[0].verbs=["get","list"]' | k replace --dry-run=server $BGSA -f - >/dev/null 2>&1 && pass "control: this checkout admits the write on a hyphenated version" || fail "this checkout refuses the write"
  echo "MEASURED lefta (removal refused, restart, then this checkout): $(gone lefta "$W")"
  k -n kyverno scale $BGD --replicas=0 >/dev/null; waitFor 120 sh -c "[ -z \"\$(kubectl -n kyverno get pod -l app.kubernetes.io/component=background-controller -o name)\" ]" && pass "the background controller is away" || fail "the background controller still runs"
  k delete crd widgets.leftb.example.com >/dev/null; sleep 10; k -n kyverno scale $BGD --replicas=1 >/dev/null; k -n kyverno rollout status $BGD --timeout=180s >/dev/null
  echo "MEASURED leftb (group went while the controller was away, then started): $(gone leftb "$W")"
  for g in lefta leftb; do there $g || continue
    k annotate generatingpolicy portal-admins-read e2e-touch=$g --overwrite >/dev/null; echo "MEASURED $g, the policy written once: $(gone $g 120)"; done
  for g in lefta leftb; do there $g && { echo "MEASURED $g: labels $(k get clusterrole "$(rn $g)" -o json | jq -c '.metadata.labels')"; k delete clusterrole "$(rn $g)" >/dev/null; sleep 20; there $g && echo "MEASURED $g: back after a delete by hand" || echo "MEASURED $g: a delete by hand is final"; }; done
fi

k delete generatingpolicy portal-admins-read --ignore-not-found >/dev/null 2>&1
k delete -f "$CHART/tests/fixtures/portal-admins-read.yaml" --ignore-not-found >/dev/null 2>&1
k delete clusterrole -l "$LBL=portal" --ignore-not-found >/dev/null 2>&1
k delete clusterrole e2e-bg-write --ignore-not-found >/dev/null 2>&1; k delete clusterrolebinding e2e-bg-write --ignore-not-found >/dev/null 2>&1
k delete clusterrole e2e-cleanup-delete --ignore-not-found >/dev/null 2>&1; k delete clusterrolebinding e2e-cleanup-delete --ignore-not-found >/dev/null 2>&1
helm uninstall cr --wait >/dev/null 2>&1
echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all portal-read exception checks passed"
