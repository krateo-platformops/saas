#!/usr/bin/env bash
# End to end for the token Roles of the stores' accounts, on a disposable kind cluster (created and deleted by this script), with External
# Secrets where the platform installer puts it (release external-secrets in krateo-system) at ESO_CHART_VERSION (default 2.15.0).
# Three stores come from the chart: one with providerAccess, two that share an account in a namespace of its own. A fourth is made by hand and
# its account has no token Role. "general setting" is External Secrets' chart value rbac.serviceAccountTokenCreate.
#   0  PREVIOUS (a published version of this chart), general setting on: every store is Ready and its value arrives
#   1  upgrade to this chart, general setting on: one Role and RoleBinding per account; every store Ready, a changed value arrives
#   2  general setting off: the chart's stores are Ready and a changed value arrives; the fourth store is not Ready, its copy stays as it was
#   3  back to PREVIOUS, general setting off: no Role, so none of the chart's stores is Ready (the control for step 2); this chart again: Ready;
#      a second release with the same account comes and goes, and the first one's stores stay Ready
#   4  general setting on: all four Ready, a changed value arrives everywhere
#   5  back to PREVIOUS, general setting on: the Roles are gone, every store is Ready; the copies are the same objects as in step 0
# Before every reading the controller is stopped, the stores' conditions are cleared and it is started again, so no older result is read.
# Made-up values only; nothing but sha256 prefixes and conditions is printed. PLANT=role deletes one RoleBinding before step 2 is read: the
# script must then end red.
# usage: SCRATCH=<empty dir> bash e2e-account-token.sh   (kind, helm, kubectl, jq, openssl on PATH)
set -uo pipefail
: "${SCRATCH:?an empty scratch directory for the kubeconfig}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
NAME=${NAME:-ss-token}; KC="$SCRATCH/kubeconfig"; export KUBECONFIG="$KC"
ESO_VERSION=${ESO_CHART_VERSION:-2.15.0}
PREVIOUS=${PREVIOUS:-0.15.0}
ESO_NS=krateo-system; CTL="system:serviceaccount:$ESO_NS:external-secrets"
CHARTED="app-secrets shared-one shared-two"
N=0; FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (want '$3', got '$2')"; fi; }
cleanup() { rc=$?; kind delete cluster --name "$NAME" >/dev/null 2>&1; echo; echo "$N checks, $FAILS failed"; [ "$FAILS" = 0 ] || rc=1; echo "END rc=$rc"; exit "$rc"; }
trap cleanup EXIT
waitFor() { local t=$1; shift; local end=$((SECONDS+t)); while [ $SECONDS -lt $end ]; do "$@" && return 0; sleep 2; done; return 1; }
put() { # put <ns> <name> <verb>: a new made-up value, its sha256 prefix in SUM[<ns>/<name>]
  local v; v=$(openssl rand -hex 16); SUM[$1/$2]=$(printf '%s' "$v" | sha256sum | cut -c1-16)
  printf '%s' "$v" | jq -R --arg n "$2" --arg ns "$1" '{apiVersion:"v1",kind:"Secret",metadata:{name:$n,namespace:$ns},stringData:{value:.}}' | kubectl "$3" -f - >/dev/null; }
declare -A SUM SRC=([app-secrets]=protected-secrets/source-a [shared-one]=remote-one/source-b [shared-two]=remote-two/source-c [outside]=remote-one/source-d)
copysum() { kubectl -n app-system get secret "copy-$1" -o json 2>/dev/null | jq -r '.data.value // ""' | base64 -d | sha256sum | cut -c1-16; }
copyuid() { kubectl -n app-system get secret "copy-$1" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
cond() { kubectl get clustersecretstore "$1" -o json 2>/dev/null | jq -r '[.status.conditions[]?|select(.type=="Ready")|.status]|first // "none"'; }
is() { [ "$(cond "$1")" = "$2" ]; }
arrived() { [ "$(copysum "$1")" = "${SUM[${SRC[$1]}]}" ]; }
mayToken() { kubectl auth can-i create "serviceaccounts/$2" --subresource=token -n "$1" --as="$CTL" 2>/dev/null; }
eso() { # eso <true|false>: the general setting
  helm upgrade --install external-secrets oci://ghcr.io/external-secrets/charts/external-secrets --version "$ESO_VERSION" -n "$ESO_NS" --create-namespace \
    --set rbac.serviceAccountTokenCreate="$1" --wait --timeout 8m > "$SCRATCH/eso.log" 2>&1 && pass "External Secrets $ESO_VERSION, general setting $1" || { fail "External Secrets $ESO_VERSION, general setting $1: $(tail -3 "$SCRATCH/eso.log")"; exit 1; }; }
chart() { # chart <dir> <label>; retried, because External Secrets' webhook can lag its rollout by a few seconds
  local i; for i in 1 2 3 4 5 6; do helm upgrade --install ss "$1" -n "$ESO_NS" -f "$SCRATCH/values.yaml" > "$SCRATCH/helm.log" 2>&1 && { pass "$2"; return; }; sleep 8; done
  fail "$2: $(tail -3 "$SCRATCH/helm.log")"; exit 1; }
ctlpods() { kubectl -n "$ESO_NS" get pods -l app.kubernetes.io/name=external-secrets,app.kubernetes.io/instance=external-secrets -o name | wc -l | tr -d ' '; }
noctl() { [ "$(ctlpods)" = 0 ]; }
recheck() { # every store is judged again from nothing, by a controller that starts now
  local s
  kubectl -n "$ESO_NS" scale deployment external-secrets --replicas=0 >/dev/null; waitFor 90 noctl || { fail "the controller did not stop"; exit 1; }
  for s in $(kubectl get clustersecretstore -o name); do kubectl patch "$s" --subresource=status --type=merge -p '{"status":{"conditions":null}}' >/dev/null; done
  for s in $(kubectl get clustersecretstore -o name); do [ "$(cond "${s##*/}")" = none ] || { fail "the conditions of $s were not cleared"; exit 1; }; done
  kubectl -n "$ESO_NS" scale deployment external-secrets --replicas=1 >/dev/null
  kubectl -n "$ESO_NS" rollout status deployment external-secrets --timeout=180s >/dev/null 2>&1 || { fail "the controller did not start"; exit 1; }; }
good() { # good <step> <store>...: Ready, and a value changed NOW arrives
  local step=$1 s; shift
  for s in "$@"; do waitFor 120 is "$s" True && pass "$step: store $s is Ready" || fail "$step: store $s is not Ready ($(cond "$s"))"; done
  for s in "$@"; do put "${SRC[$s]%/*}" "${SRC[$s]#*/}" replace; done
  for s in "$@"; do waitFor 120 arrived "$s" && pass "$step: the changed value arrives through $s" || fail "$step: the changed value does not arrive through $s"; done; }
bad() { # bad <step> <store> <account>: not Ready, for want of a token for exactly this account, and the copy stays
  local step=$1 s=$2 before; before=$(copysum "$s")
  waitFor 120 is "$s" False && pass "$step: store $s is not Ready" || fail "$step: store $s should not be Ready ($(cond "$s"))"
  kubectl -n "$ESO_NS" logs deployment/external-secrets 2>/dev/null | tr -d '\\' > "$SCRATCH/ctl.log"   # the log escapes the quotes, more than once
  if grep -F 'serviceaccounts "'"$3"'" is forbidden' "$SCRATCH/ctl.log" > /dev/null
  then pass "$step: the reason is the token of $3"; else fail "$step: the controller names no refused token of $3: $(grep -F "$s" "$SCRATCH/ctl.log" | tail -1 | cut -c1-300)"; fi
  put "${SRC[$s]%/*}" "${SRC[$s]#*/}" replace; sleep 25
  check "$step: the copy of $s stays as it was" "$(copysum "$s")" "$before"; }
tokenroles() { kubectl get role,rolebinding -A -o json | jq -c '[.items[]|select(.metadata.name|test("^(ss|other)-(eso-protected|shared-reader|outside-reader)-token$"))|.kind+" "+.metadata.namespace+"/"+.metadata.name]|sort'; }

kind create cluster --name "$NAME" --kubeconfig "$KC" ${KIND_NODE_IMAGE:+--image "$KIND_NODE_IMAGE"} --wait 180s > "$SCRATCH/kind.log" 2>&1 || { tail -15 "$SCRATCH/kind.log"; fail "kind"; exit 1; }
helm pull oci://ghcr.io/krateo-platformops/krateo-saas/krateo-secret-stores --version "$PREVIOUS" --untar -d "$SCRATCH/previous" > "$SCRATCH/pull.log" 2>&1 \
  && pass "the published chart $PREVIOUS is here" || { fail "pull $PREVIOUS: $(tail -2 "$SCRATCH/pull.log")"; exit 1; }
OLD="$SCRATCH/previous/krateo-secret-stores"
grep -R "serviceaccounts/token" "$OLD/templates" > /dev/null && { fail "PREVIOUS $PREVIOUS already renders token Roles: name an older version"; exit 1; }
eso true
for n in app-system accounts remote-one remote-two protected-secrets; do kubectl create namespace "$n" >/dev/null; done
for s in "${!SRC[@]}"; do put "${SRC[$s]%/*}" "${SRC[$s]#*/}" create; done
kubectl apply -f - >/dev/null <<'Y'
apiVersion: v1
kind: ServiceAccount
metadata: {name: shared-reader, namespace: accounts}
---
apiVersion: v1
kind: ServiceAccount
metadata: {name: outside-reader, namespace: accounts}
Y
for n in remote-one remote-two; do for a in shared-reader outside-reader; do
  kubectl -n "$n" create role "$a" --verb=get --resource=secrets >/dev/null; kubectl -n "$n" create rolebinding "$a" --role="$a" --serviceaccount="accounts:$a" >/dev/null; done; done
cat > "$SCRATCH/values.yaml" <<'Y'
stores:
  - name: app-secrets
    conditions: [{namespaces: [app-system]}]
    provider:
      kubernetes:
        remoteNamespace: protected-secrets
        server: {caProvider: {type: ConfigMap, name: kube-root-ca.crt, key: ca.crt, namespace: protected-secrets}}
        auth: {serviceAccount: {name: eso-protected, namespace: protected-secrets}}
    providerAccess: {secretNames: [source-a], manageNamespace: false}
  - name: shared-one
    conditions: [{namespaces: [app-system]}]
    provider:
      kubernetes:
        remoteNamespace: remote-one
        server: {caProvider: {type: ConfigMap, name: kube-root-ca.crt, key: ca.crt, namespace: remote-one}}
        auth: {serviceAccount: {name: shared-reader, namespace: accounts}}
  - name: shared-two
    conditions: [{namespaces: [app-system]}]
    provider:
      kubernetes:
        remoteNamespace: remote-two
        server: {caProvider: {type: ConfigMap, name: kube-root-ca.crt, key: ca.crt, namespace: remote-two}}
        auth: {serviceAccount: {name: shared-reader, namespace: accounts}}
Y

echo; echo "== 0. the published chart $PREVIOUS, general setting on"
chart "$OLD" "0: chart $PREVIOUS installed"
kubectl apply -f - >/dev/null <<'Y' || fail "the store made by hand"
apiVersion: external-secrets.io/v1
kind: ClusterSecretStore
metadata: {name: outside}
spec:
  conditions: [{namespaces: [app-system]}]
  provider:
    kubernetes:
      remoteNamespace: remote-one
      server: {caProvider: {type: ConfigMap, name: kube-root-ca.crt, key: ca.crt, namespace: remote-one}}
      auth: {serviceAccount: {name: outside-reader, namespace: accounts}}
Y
for s in "${!SRC[@]}"; do kubectl apply -f - >/dev/null <<Y || fail "ExternalSecret copy-$s"
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: copy-$s, namespace: app-system}
spec:
  refreshInterval: 10s
  secretStoreRef: {kind: ClusterSecretStore, name: $s}
  target: {name: copy-$s}
  data: [{secretKey: value, remoteRef: {key: ${SRC[$s]#*/}, property: value}}]
Y
done
check "0: no token Role" "$(tokenroles)" '[]'
# shellcheck disable=SC2086
good 0 $CHARTED outside
declare -A UID0; for s in "${!SRC[@]}"; do UID0[$s]=$(copyuid "$s"); [ -n "${UID0[$s]}" ] || fail "0: copy-$s has no uid"; done

echo; echo "== 1. this chart, general setting on"
chart "$HERE" "1: upgraded to this chart"
WANT='["Role accounts/ss-shared-reader-token","Role protected-secrets/ss-eso-protected-token","RoleBinding accounts/ss-shared-reader-token","RoleBinding protected-secrets/ss-eso-protected-token"]'
check "1: one Role and one RoleBinding per account, two stores share one" "$(tokenroles)" "$WANT"
check "1: the Role allows a token of that account and nothing else" "$(kubectl -n accounts get role ss-shared-reader-token -o json | jq -cS .rules)" '[{"apiGroups":[""],"resourceNames":["shared-reader"],"resources":["serviceaccounts/token"],"verbs":["create"]}]'
check "1: it is bound to External Secrets' controller alone" "$(kubectl -n accounts get rolebinding ss-shared-reader-token -o json | jq -cS .subjects)" '[{"kind":"ServiceAccount","name":"external-secrets","namespace":"krateo-system"}]'
recheck
# shellcheck disable=SC2086
good 1 $CHARTED outside

echo; echo "== 2. this chart, general setting off"
check "2: with the setting on the controller may ask for outside-reader's token (so the next answer means something)" "$(mayToken accounts outside-reader)" yes
eso false
check "2: the controller may ask for shared-reader's token" "$(mayToken accounts shared-reader)" yes
check "2: the controller may ask for eso-protected's token" "$(mayToken protected-secrets eso-protected)" yes
check "2: not for outside-reader's" "$(mayToken accounts outside-reader)" no
check "2: not for another account of the same namespace" "$(mayToken accounts default)" no
[ "${PLANT:-}" = role ] && { kubectl -n accounts delete rolebinding ss-shared-reader-token >/dev/null; echo "PLANTED: RoleBinding accounts/ss-shared-reader-token deleted"; }
recheck
# shellcheck disable=SC2086
good 2 $CHARTED
bad 2 outside outside-reader
[ "${PLANT:-}" = role ] && exit 0   # cleanup turns this into 1 when a check failed

echo; echo "== 3. without the Roles, general setting off (control), and this chart again"
chart "$OLD" "3: back to chart $PREVIOUS"
check "3: the Roles are gone" "$(tokenroles)" '[]'
recheck
bad 3 app-secrets eso-protected
bad 3 shared-one shared-reader
bad 3 shared-two shared-reader
chart "$HERE" "3: this chart again"
recheck
# shellcheck disable=SC2086
good "3 (this chart again)" $CHARTED
# a second release whose store signs in with the same account: it installs beside the first, and deleting it takes nothing from the first
jq -n '{stores:[{name:"shared-three",conditions:[{namespaces:["app-system"]}],provider:{kubernetes:{remoteNamespace:"remote-one",server:{caProvider:{type:"ConfigMap",name:"kube-root-ca.crt",key:"ca.crt",namespace:"remote-one"}},auth:{serviceAccount:{name:"shared-reader",namespace:"accounts"}}}}}]}' > "$SCRATCH/other.json"
helm install other "$HERE" -n "$ESO_NS" -f "$SCRATCH/other.json" > "$SCRATCH/other.log" 2>&1 && pass "3: a second release with the same account installs" || fail "3: a second release with the same account: $(tail -2 "$SCRATCH/other.log")"
waitFor 120 is shared-three True && pass "3: the second release's store is Ready" || fail "3: the second release's store is not Ready ($(cond shared-three))"
check "3: each release has its own pair" "$(tokenroles | jq -c '[.[]|select(test("shared-reader"))]')" '["Role accounts/other-shared-reader-token","Role accounts/ss-shared-reader-token","RoleBinding accounts/other-shared-reader-token","RoleBinding accounts/ss-shared-reader-token"]'
helm uninstall other -n "$ESO_NS" --wait > "$SCRATCH/other.log" 2>&1 && pass "3: the second release is deleted" || fail "3: the second release is not deleted: $(tail -2 "$SCRATCH/other.log")"
check "3: the first release's pairs are still there" "$(tokenroles)" "$WANT"
recheck
# shellcheck disable=SC2086
good "3 (the second release deleted)" $CHARTED

echo; echo "== 4. general setting on again"
eso true
recheck
# shellcheck disable=SC2086
good 4 $CHARTED outside

echo; echo "== 5. back to the published chart, general setting on"
chart "$OLD" "5: back to chart $PREVIOUS"
check "5: the Roles are gone" "$(tokenroles)" '[]'
recheck
# shellcheck disable=SC2086
good 5 $CHARTED outside
for s in "${!SRC[@]}"; do check "5: the copy of $s is the same object as in step 0" "$(copyuid "$s")" "${UID0[$s]}"; done
