#!/usr/bin/env bash
# End to end for `externalSecrets` on a disposable kind cluster (created and deleted by this script), with External Secrets at the version the
# platform runs (ESO_CHART_VERSION, default 2.15.0). Made-up values only; nothing but sha256 prefixes and conditions is printed.
#   0  a hand-made Secret exists BEFORE the chart is installed; the chart renders the store, the Role, the conditions and the ExternalSecrets
#   1  the store is Ready; the hand-made Secret is TAKEN OVER in place: same uid, same value, no ownerReference, no gap (polled every 0.5 s)
#   2  a Secret that did not exist is CREATED, with no ownerReference
#   3  a rotation of the source reaches the Secret, same uid
#   4  CONTROL: an ExternalSecret that the chart did not render, in a namespace the store does not allow, creates nothing
#   5  the entries are removed from the release: the ExternalSecrets go, the Secrets STAY (same uid, same value), the Role no longer lets the
#      account read the keys, and the namespace condition is gone
# usage: SCRATCH=<empty dir> bash e2e-external-secrets.sh   (kind, helm, kubectl, jq, openssl on PATH)
set -uo pipefail
: "${SCRATCH:?an empty scratch directory for the kubeconfig}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
NAME=${NAME:-ss-extsec}; KC="$SCRATCH/kubeconfig"; export KUBECONFIG="$KC"
ESO_VERSION=${ESO_CHART_VERSION:-2.15.0}
N=0; FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (want '$3', got '$2')"; fi; }
POLL=""
cleanup() { rc=$?; [ -n "$POLL" ] && kill "$POLL" 2>/dev/null; kind delete cluster --name "$NAME" >/dev/null 2>&1; echo; echo "$N checks, $FAILS failed"; [ "$FAILS" = 0 ] || rc=1; exit "$rc"; }
trap cleanup EXIT
waitFor() { local t=$1; shift; local end=$((SECONDS+t)); while [ $SECONDS -lt $end ]; do "$@" && return 0; sleep 2; done; return 1; }
sum() { printf '%s' "$1" | sha256sum | cut -c1-16; }
tsum() { kubectl -n "$1" get secret "$2" -o json 2>/dev/null | jq -r ".data[\"$3\"] // \"\"" | { read -r x; [ -z "$x" ] && echo ABSENT || printf '%s' "$x" | base64 -d | sha256sum | cut -c1-16; }; }
uid() { kubectl -n "$1" get secret "$2" -o jsonpath='{.metadata.uid}' 2>/dev/null; }
owners() { kubectl -n "$1" get secret "$2" -o json 2>/dev/null | jq -r '[.metadata.ownerReferences // [] | .[].kind] | join(",") | if .=="" then "none" else . end'; }
mk() { # mk <ns> <name> <verb> <k=v>...
  local ns=$1 name=$2 verb=$3; shift 3; local j='{}' kv
  for kv in "$@"; do j=$(printf '%s' "$j" | jq -c --arg k "${kv%%=*}" --arg v "${kv#*=}" '.+{($k):$v}'); done
  printf '%s' "$j" | jq --arg n "$name" --arg ns "$ns" '{apiVersion:"v1",kind:"Secret",metadata:{name:$n,namespace:$ns},stringData:.}' | kubectl "$verb" -f - >/dev/null; }
kind create cluster --name "$NAME" --kubeconfig "$KC" ${KIND_NODE_IMAGE:+--image "$KIND_NODE_IMAGE"} --wait 180s > "$SCRATCH/kind.log" 2>&1 || { tail -15 "$SCRATCH/kind.log"; echo "kind failed"; exit 1; }
helm repo add eso https://charts.external-secrets.io >/dev/null 2>&1
helm install eso eso/external-secrets --version "$ESO_VERSION" -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 5m >/dev/null 2>&1 \
  && pass "External Secrets $ESO_VERSION installed" || { fail "install External Secrets"; exit 1; }
for d in $(kubectl -n external-secrets get deploy -o name); do kubectl -n external-secrets rollout status "$d" --timeout=180s >/dev/null 2>&1; done
for n in app-system team-a stray; do kubectl create namespace "$n" >/dev/null; done

V1=$(openssl rand -hex 16); V2=$(openssl rand -hex 16); M1=$(openssl rand -hex 16)
mk app-system example-token create "api-token=$V1" "stale-extra=gone-after-takeover"
U0=$(uid app-system example-token)
cat > "$SCRATCH/values.yaml" <<'YAML'
stores:
  - name: app-secrets
    conditions: [{namespaces: [app-system]}]
    provider:
      kubernetes:
        remoteNamespace: protected-secrets
        server:
          caProvider: {type: ConfigMap, name: kube-root-ca.crt, key: ca.crt, namespace: protected-secrets}
        auth:
          serviceAccount: {name: eso-protected, namespace: protected-secrets}
    providerAccess:
      secretNames: [example-unrelated]
      manageNamespace: false
externalSecrets:
  - {name: example-token, namespace: app-system, key: example-token-entry, fields: [api-token], refreshInterval: 20s}
  - {name: example-token, namespace: team-a, key: example-token-entry, fields: [api-token], refreshInterval: 20s}
  - {name: example-mail, namespace: app-system, key: example-mail-entry, fields: [username], refreshInterval: 20s}
YAML
# the sources are created BEFORE the release too (the order a real roll has: values first, then the roll)
kubectl create namespace protected-secrets >/dev/null
mk protected-secrets example-token-entry create "api-token=$V1"
mk protected-secrets example-mail-entry create "username=$M1"
helm install ss "$HERE" -n krateo-system --create-namespace -f "$SCRATCH/values.yaml" >/dev/null 2>"$SCRATCH/helm.err" \
  && pass "chart installed with externalSecrets (a hand-made Secret already exists)" || { fail "chart install: $(tail -3 "$SCRATCH/helm.err")"; exit 1; }
# a poll of the hand-made Secret from now on: any missing moment shows
( while true; do kubectl -n app-system get secret example-token >/dev/null 2>&1 || echo MISSING; sleep 0.5; done > "$SCRATCH/poll" ) & POLL=$!
ready() { kubectl -n "$1" get externalsecret "$2" -o json 2>/dev/null | jq -e '[.status.conditions[]?|select(.type=="Ready" and .status=="True")]|length>0' >/dev/null; }
check "the store carries the namespaces of the entries as conditions" "$(kubectl get clustersecretstore app-secrets -o json | jq -c '[.spec.conditions[].namespaces[]]|sort')" '["app-system","team-a"]'
check "the Role lists the explicit name and the two keys" "$(kubectl -n protected-secrets get role eso-protected-read -o json | jq -c '.rules[0].resourceNames|sort')" '["example-mail-entry","example-token-entry","example-unrelated"]'
waitFor 90 ready app-system example-token && pass "ExternalSecret app-system/example-token is Ready" || fail "app-system/example-token not Ready"
waitFor 90 ready team-a example-token && pass "ExternalSecret team-a/example-token is Ready (second namespace)" || fail "team-a/example-token not Ready"
waitFor 90 ready app-system example-mail && pass "ExternalSecret app-system/example-mail is Ready" || fail "app-system/example-mail not Ready"
check "1. taken over in place: same uid" "$(uid app-system example-token)" "$U0"
check "1. taken over in place: value unchanged" "$(tsum app-system example-token api-token)" "$(sum "$V1")"
check "1. taken over: no ownerReference" "$(owners app-system example-token)" none
check "1. a key the entry does not list is removed" "$(tsum app-system example-token stale-extra)" ABSENT
check "2. a Secret that did not exist is created (value)" "$(tsum app-system example-mail username)" "$(sum "$M1")"
check "2. ... with no ownerReference" "$(owners app-system example-mail)" none
check "2. the second namespace got its Secret" "$(tsum team-a example-token api-token)" "$(sum "$V1")"
check "1. no missing moment of the hand-made Secret during the switch ($(wc -l < "$SCRATCH/poll") polls with a problem)" "$(grep -c MISSING "$SCRATCH/poll")" 0
mk protected-secrets example-token-entry replace "api-token=$V2"
rot() { [ "$(tsum app-system example-token api-token)" = "$(sum "$V2")" ] && [ "$(tsum team-a example-token api-token)" = "$(sum "$V2")" ]; }
waitFor 120 rot && pass "3. a rotation of the source reaches both Secrets" || fail "3. rotation not followed"
check "3. same uid after the rotation" "$(uid app-system example-token)" "$U0"
# control: an ExternalSecret the chart did not render, in a namespace the store does not allow
cat <<'YAML' | kubectl apply -f - >/dev/null
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: stray-try, namespace: stray}
spec:
  refreshInterval: 20s
  secretStoreRef: {kind: ClusterSecretStore, name: app-secrets}
  target: {name: stray-try}
  data: [{secretKey: api-token, remoteRef: {key: example-token-entry, property: api-token}}]
YAML
sleep 30
check "4. CONTROL: a namespace the store does not allow gets no Secret" "$(kubectl -n stray get secret stray-try 2>&1 | grep -c 'not found')" 1
# 5. remove the entries from the release
U1=$(uid team-a example-token)
sed -i '/^externalSecrets:/,$d' "$SCRATCH/values.yaml"
helm upgrade ss "$HERE" -n krateo-system -f "$SCRATCH/values.yaml" >/dev/null 2>"$SCRATCH/helm.err" && pass "5. upgrade without externalSecrets" || fail "5. upgrade: $(tail -3 "$SCRATCH/helm.err")"
sleep 5
check "5. the ExternalSecrets are gone" "$(kubectl get externalsecret -A --no-headers 2>/dev/null | grep -cv stray-try)" 0
check "5. the Secret STAYS (same uid)" "$(uid app-system example-token)" "$U0"
check "5. ... with the rotated value" "$(tsum app-system example-token api-token)" "$(sum "$V2")"
check "5. the second namespace's Secret stays too" "$(uid team-a example-token)" "$U1"
check "5. the Role lists only the explicit name again" "$(kubectl -n protected-secrets get role eso-protected-read -o json | jq -c '.rules[0].resourceNames')" '["example-unrelated"]'
check "5. the namespace condition is gone" "$(kubectl get clustersecretstore app-secrets -o json | jq -c '[.spec.conditions[].namespaces[]]')" '["app-system"]'
