#!/usr/bin/env bash
# End to end for `secretReaders` on a disposable kind cluster (created and deleted by this script), with External Secrets at the version
# the platform runs (ESO_CHART_VERSION, default 2.15.0). The consumer's own ServiceAccount and SecretStore (the shape restore-check renders from
# scratchStore) are applied by this script AFTER the chart. No Secret value is ever printed: only sha256 prefixes and conditions.
#   0  the chart installs while the consumer's namespace account does not exist yet; the platform's ClusterSecretStore is Ready
#   1  the consumer's store is Ready and an ExternalSecret in its namespace gets the listed entry, equal to the source (hash)
#   2  CONTROL: an ExternalSecret for ANOTHER entry of the same remote namespace is refused and creates no Secret
#   3  CONTROL: another namespace cannot use the store (an ExternalSecret there creates nothing)
#   4  access reviews: the account reads exactly the listed entry (get), not another, not a list, nothing in its own namespace, and a ServiceAccount
#      of the same name in ANOTHER namespace has no right at all in the remote namespace
#   5  the consumer's objects removed: the platform's ClusterSecretStore stays Ready; the readers removed from the release: still Ready, and the
#      account has lost the right
# usage: SCRATCH=<empty dir> bash e2e-secret-readers.sh   (kind, helm, kubectl, jq, openssl on PATH)
set -uo pipefail
: "${SCRATCH:?an empty scratch directory for the kubeconfig}"
HERE=$(cd "$(dirname "$0")/.." && pwd)
NAME=${NAME:-ss-nsstore}; KC="$SCRATCH/kubeconfig"; export KUBECONFIG="$KC"
ESO_VERSION=${ESO_CHART_VERSION:-2.15.0}
N=0; FAILS=0
pass() { N=$((N+1)); echo "PASS  $*"; }
fail() { N=$((N+1)); FAILS=$((FAILS+1)); echo "FAIL  $*"; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (want '$3', got '$2')"; fi; }
cleanup() { rc=$?; kind delete cluster --name "$NAME" >/dev/null 2>&1; echo; echo "$N checks, $FAILS failed"; [ "$FAILS" = 0 ] || rc=1; exit "$rc"; }
trap cleanup EXIT
waitFor() { local t=$1; shift; local end=$((SECONDS+t)); while [ $SECONDS -lt $end ]; do "$@" && return 0; sleep 3; done; return 1; }
kind create cluster --name "$NAME" --kubeconfig "$KC" ${KIND_NODE_IMAGE:+--image "$KIND_NODE_IMAGE"} --wait 180s > "$SCRATCH/kind.log" 2>&1 || { tail -15 "$SCRATCH/kind.log"; echo "kind failed"; exit 1; }
helm repo add eso https://charts.external-secrets.io >/dev/null 2>&1
helm install eso eso/external-secrets --version "$ESO_VERSION" -n external-secrets --create-namespace --set installCRDs=true --wait --timeout 5m >/dev/null 2>&1 \
  && pass "External Secrets $ESO_VERSION installed" || { fail "install External Secrets"; exit 1; }
for n in platform-secrets scratch-a scratch-b; do kubectl create namespace "$n" >/dev/null; done
for e in entry-a entry-b; do kubectl -n platform-secrets create secret generic "$e" --from-literal=token="$(openssl rand -hex 16)" >/dev/null; done
src_a=$(kubectl -n platform-secrets get secret entry-a -o jsonpath='{.data.token}' | sha256sum | cut -c1-16)
# the platform's own store: a kubernetes-provider ClusterSecretStore with its providerAccess, as the platform has it
kubectl create namespace krateo-system >/dev/null
kubectl -n platform-secrets create secret generic entry-main --from-literal=token="$(openssl rand -hex 16)" >/dev/null
cat > "$SCRATCH/values.yaml" <<YAML
stores:
  - name: platform-main
    conditions: [{namespaces: [krateo-system]}]
    provider:
      kubernetes:
        remoteNamespace: platform-secrets
        server: {caProvider: {type: ConfigMap, name: kube-root-ca.crt, key: ca.crt, namespace: platform-secrets}}
        auth: {serviceAccount: {name: eso-main, namespace: platform-secrets}}
    providerAccess: {manageNamespace: false, secretNames: [entry-main]}
secretReaders:
  - {namespace: scratch-a, serviceAccount: reader-store, remoteNamespace: platform-secrets, entries: [entry-a]}
YAML
helm install ss "$HERE" -n krateo-system -f "$SCRATCH/values.yaml" >/dev/null 2>&1 \
  && pass "0: the chart installed with the reader's account not existing yet" || { fail "install the chart"; exit 1; }
main_ready() { [ "$(kubectl get clustersecretstore platform-main -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
waitFor 120 main_ready && pass "0: the platform's ClusterSecretStore is Ready" || fail "0: the ClusterSecretStore is not Ready"
# the consumer's own objects, in its own namespace (what restore-check renders from scratchStore)
kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ServiceAccount
metadata: {name: reader-store, namespace: scratch-a}
automountServiceAccountToken: false
---
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata: {name: reader-store, namespace: scratch-a}
spec:
  provider:
    kubernetes:
      remoteNamespace: platform-secrets
      server: {caProvider: {type: ConfigMap, name: kube-root-ca.crt, key: ca.crt}}
      auth: {serviceAccount: {name: reader-store}}
YAML
store_ready() { [ "$(kubectl -n scratch-a get secretstore reader-store -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
waitFor 120 store_ready && pass "1: the consumer's SecretStore is Ready" || { fail "1: the SecretStore is not Ready: $(kubectl -n scratch-a get secretstore reader-store -o jsonpath='{.status.conditions[*].message}')"; }
es() { # <namespace> <name> <remote entry> <target secret>
  kubectl apply -f - >/dev/null <<YAML
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata: {name: $2, namespace: $1}
spec:
  refreshInterval: 1m
  secretStoreRef: {kind: SecretStore, name: reader-store}
  target: {name: $4}
  data: [{secretKey: token, remoteRef: {key: $3, property: token}}]
YAML
}
es_ready() { [ "$(kubectl -n "$1" get externalsecret "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
es scratch-a es-a entry-a got-a
waitFor 120 es_ready scratch-a es-a && pass "1: the ExternalSecret for the listed entry is Ready" || fail "1: not Ready: $(kubectl -n scratch-a get externalsecret es-a -o jsonpath='{.status.conditions[*].message}')"
got_a=$(kubectl -n scratch-a get secret got-a -o jsonpath='{.data.token}' 2>/dev/null | sha256sum | cut -c1-16)
check "1: and the Secret equals the source (hash)" "$got_a" "$src_a"
es scratch-a es-b entry-b got-b
sleep 45
check "2: CONTROL: another entry of the same remote namespace is not Ready" "$(kubectl -n scratch-a get externalsecret es-b -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" "False"
echo "      | reason: $(kubectl -n scratch-a get externalsecret es-b -o jsonpath='{.status.conditions[*].message}' 2>/dev/null | cut -c1-300)"
check "2: and no Secret was created for it" "$(kubectl -n scratch-a get secret got-b --ignore-not-found -o name)" ""
es scratch-b es-c entry-a got-c
sleep 30
check "3: CONTROL: another namespace cannot use the store: not Ready" "$(kubectl -n scratch-b get externalsecret es-c -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" "False"
echo "      | reason: $(kubectl -n scratch-b get externalsecret es-c -o jsonpath='{.status.conditions[*].message}' 2>/dev/null | cut -c1-300)"
check "3: and no Secret was created there" "$(kubectl -n scratch-b get secret got-c --ignore-not-found -o name)" ""
can() { kubectl auth can-i "$@" 2>/dev/null; }
SA=system:serviceaccount:scratch-a:reader-store
check "4: the account may get the listed entry" "$(can get secret/entry-a -n platform-secrets --as=$SA)" yes
check "4: CONTROL: not the other entry" "$(can get secret/entry-b -n platform-secrets --as=$SA)" no
check "4: CONTROL: not list secrets in the remote namespace" "$(can list secrets -n platform-secrets --as=$SA)" no
check "4: CONTROL: not a Secret of its own namespace" "$(can get secret/got-a -n scratch-a --as=$SA)" no
kubectl -n scratch-b create serviceaccount reader-store >/dev/null
check "4: CONTROL: a ServiceAccount of the same name in another namespace has no right" "$(can get secret/entry-a -n platform-secrets --as=system:serviceaccount:scratch-b:reader-store)" no
kubectl -n scratch-a delete secretstore reader-store >/dev/null; kubectl -n scratch-a delete serviceaccount reader-store >/dev/null
sleep 20
main_ready && pass "5: the consumer's objects removed: the platform's ClusterSecretStore stays Ready" || fail "5: the ClusterSecretStore lost Ready"
helm upgrade ss "$HERE" -n krateo-system -f "$SCRATCH/values.yaml" --set-json 'secretReaders=[]' >/dev/null 2>&1 && pass "5: the readers removed from the release" || fail "5: helm upgrade"
main_ready && pass "5: and the ClusterSecretStore is still Ready" || fail "5: the ClusterSecretStore lost Ready after the upgrade"
check "5: the account has lost the right" "$(can get secret/entry-a -n platform-secrets --as=$SA)" no
