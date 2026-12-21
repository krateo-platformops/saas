#!/usr/bin/env bash
# krateo-scheduled-export end-to-end proof on a disposable kind cluster, on the real path:
# authn + snowplow at the demo's versions, an S3-compatible store (rclone serve s3), a
# RESTAction target, and this chart. Jobs are triggered by hand from the CronJobs.
#
#   usage: KUBECONFIG=<disposable kind cluster> tests/e2e-kind.sh
#
# Runs in CI (job chart-e2e-scheduled-export) and by hand. It proves:
# - login as the export's own service identity (projected token, authn allowlist), with no
#   stored token;
# - the export holds exactly what that identity may read: the RESTAction lists ConfigMaps
#   in team-a and team-b, and the identity may read only team-a;
# - upload to the bucket, and an ExportUploaded Event;
# - a failing export uploads nothing and records ExportFailed;
# - no token appears in the job logs.
set -uo pipefail
CHART="$(cd "$(dirname "$0")/.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
AUTHN_VERSION="${AUTHN_VERSION:-0.78.0}"
SNOWPLOW_VERSION="${SNOWPLOW_VERSION:-1.12.95}"
RCLONE_IMAGE="rclone/rclone:1.75.2@sha256:2687085f718d3c628f7fdfb77c52a1d344332aed543110bb88088f2c70d43eb5"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export HELM_CONFIG_HOME="$W/helm/config" HELM_CACHE_HOME="$W/helm/cache" HELM_DATA_HOME="$W/helm/data"
NS=krateo-system
k() { kubectl "$@"; }
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }
expect() { if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got '$1', want '$2')"; fi; }
step() { echo; echo "== $* =="; }
waitFor() { local t=$1; shift; for _ in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
runjob() { # runjob <cronjob> <job> : trigger and wait for a terminal state; echo Complete|Failed
  k -n $NS delete job "$2" --ignore-not-found >/dev/null 2>&1
  k -n $NS create job "$2" --from="cronjob/$1" >/dev/null
  for _ in $(seq 1 180); do
    c=$(k -n $NS get job "$2" -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type}{"\n"}{end}' 2>/dev/null | grep -E '^(Complete|Failed)$' | head -1)
    [ -n "$c" ] && { echo "$c"; return; }; sleep 2
  done; echo Timeout; }
events() { k -n $NS get events --field-selector "involvedObject.kind=CronJob,involvedObject.name=$1,reason=$2" -o name 2>/dev/null | wc -l | tr -d ' '; }

step "1. authn + snowplow (demo versions: authn $AUTHN_VERSION, snowplow $SNOWPLOW_VERSION)"
k create ns $NS >/dev/null 2>&1
# snowplow's chart defaults to a LoadBalancer Service, which stays <pending> on kind and
# blocks `helm --wait`; the export job calls the in-cluster ClusterIP either way.
# Disposable test signing key, generated in the pipe: it never touches disk.
k -n $NS get secret authn-jwt-signing-key >/dev/null 2>&1 || \
  openssl genrsa 2048 2>/dev/null | k -n $NS create secret generic authn-jwt-signing-key --from-file=private.pem=/dev/stdin >/dev/null
for c in authn-crds:$AUTHN_VERSION snowplow-crds:$SNOWPLOW_VERSION; do
  helm upgrade --install "${c%%:*}" "oci://ghcr.io/krateo-platformops/charts/${c%%:*}" --version "${c##*:}" -n $NS --wait >/dev/null 2>&1 \
    || { fail "install ${c%%:*}"; exit 1; }
done
helm upgrade --install authn oci://ghcr.io/krateo-platformops/charts/authn --version "$AUTHN_VERSION" -n $NS --wait --timeout 10m >/dev/null 2>&1 \
  && pass "authn $AUTHN_VERSION" || { fail "authn install"; exit 1; }
helm upgrade --install snowplow oci://ghcr.io/krateo-platformops/charts/snowplow --version "$SNOWPLOW_VERSION" -n $NS --wait --timeout 15m \
  --set service.type=ClusterIP \
  --set resources.requests.cpu=100m --set resources.requests.memory=256Mi --set resources.limits.memory=2Gi \
  --set-string env.GOMEMLIMIT=1500MiB >/dev/null 2>&1 \
  && pass "snowplow $SNOWPLOW_VERSION" || { fail "snowplow install"; k -n $NS get pods; exit 1; }

step "2. S3-compatible store (rclone serve s3) and the sink Secret"
AK="e2e$(openssl rand -hex 6)"; SK="$(openssl rand -hex 16)"
k -n $NS delete secret scheduled-export-s3 --ignore-not-found >/dev/null
k -n $NS create secret generic scheduled-export-s3 \
  --from-literal=S3_ENDPOINT="http://rclone.$NS.svc.cluster.local:8080" --from-literal=S3_REGION=us-east-1 \
  --from-literal=S3_BUCKET=e2e --from-literal=S3_ACCESS_KEY="$AK" --from-literal=S3_SECRET_KEY="$SK" >/dev/null
k -n $NS apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: rclone}
spec:
  selector: {matchLabels: {app: rclone}}
  template:
    metadata: {labels: {app: rclone}}
    spec:
      containers:
        - name: rclone
          image: $RCLONE_IMAGE
          command: ["sh", "-ec", "mkdir -p /data/e2e && exec rclone serve s3 /data --addr :8080 --auth-key \"\$S3_ACCESS_KEY,\$S3_SECRET_KEY\""]
          envFrom: [{secretRef: {name: scheduled-export-s3}}]
          volumeMounts: [{name: data, mountPath: /data}]
      volumes: [{name: data, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: rclone}
spec: {selector: {app: rclone}, ports: [{port: 8080, targetPort: 8080}]}
EOF
k -n $NS rollout status deploy/rclone --timeout=180s >/dev/null && pass "rclone S3 store up" || fail "rclone"
RC=$(k -n $NS get pod -l app=rclone -o jsonpath='{.items[0].metadata.name}')

step "3. Target: a RESTAction listing ConfigMaps in team-a and team-b"
for t in a b; do k create ns "team-$t" >/dev/null 2>&1; k -n "team-$t" create configmap "cm-$t" --from-literal=k=v >/dev/null 2>&1; done
k -n $NS apply -f - >/dev/null <<'EOF'
apiVersion: templates.krateo.io/v1
kind: RESTAction
metadata: {name: e2e-configmaps}
spec:
  api:
    - name: a
      path: /api/v1/namespaces/team-a/configmaps
      verb: GET
      continueOnError: true
      errorKey: aError
    - name: b
      path: /api/v1/namespaces/team-b/configmaps
      verb: GET
      continueOnError: true
      errorKey: bError
  filter: '[((.a.items // []) + (.b.items // []))[] | select(.metadata.name | startswith("cm-")) | {name: .metadata.name, ns: .metadata.namespace}]'
EOF
pass "RESTAction e2e-configmaps"

step "4. The chart: one export that works, one that cannot"
cat > "$W/values.yaml" <<'EOF'
exports:
  - name: cm
    schedule: "0 6 * * *"
    format: csv
    target: {apiVersion: templates.krateo.io/v1, resource: restactions, name: e2e-configmaps, namespace: krateo-system}
    columns: [{field: name}, {field: ns}]
    read:
      - rules: [{apiGroups: [templates.krateo.io], resources: [restactions], verbs: [get]}]
      - namespace: team-a
        rules: [{apiGroups: [""], resources: [configmaps], verbs: [list]}]
  - name: broken
    schedule: "0 6 * * *"
    format: json
    target: {apiVersion: templates.krateo.io/v1, resource: restactions, name: does-not-exist, namespace: krateo-system}
    read:
      - rules: [{apiGroups: [templates.krateo.io], resources: [restactions], verbs: [get]}]
EOF
helm upgrade --install se "$CHART" -n $NS -f "$W/values.yaml" --wait >/dev/null 2>"$W/se.err" \
  && pass "krateo-scheduled-export installed" || { fail "chart install"; cat "$W/se.err"; exit 1; }
expect "$(k -n $NS get serviceaccounts.serviceaccount.authn.krateo.io scheduled-export-cm -o jsonpath='{.spec.groups[0]}')" "krateo:services" \
  "authn allowlist mapping for scheduled-export-cm"

step "5. A successful run"
expect "$(runjob scheduled-export-cm run-cm)" "Complete" "export job completed"
obj=$(k -n $NS exec "$RC" -- sh -c 'ls /data/e2e/exports/cm/' 2>/dev/null | head -1)
[ -n "$obj" ] && pass "uploaded e2e/exports/cm/$obj" || fail "nothing uploaded for cm"
body=$(k -n $NS exec "$RC" -- sh -c "cat /data/e2e/exports/cm/$obj" 2>/dev/null)
echo "$body" | sed 's/^/      | /'
echo "$body" | grep -q 'cm-a' && pass "export holds team-a's ConfigMap (granted)" || fail "team-a row missing"
echo "$body" | grep -q 'cm-b' && fail "export holds team-b's ConfigMap (NOT granted)" || pass "export does not hold team-b's ConfigMap (not granted)"
waitFor 30 sh -c "[ \$(kubectl -n $NS get events --field-selector involvedObject.name=scheduled-export-cm,reason=ExportUploaded -o name | wc -l) -ge 1 ]" \
  && pass "Event ExportUploaded recorded on the CronJob" || fail "no ExportUploaded Event"

step "6. A failing run uploads nothing"
expect "$(runjob scheduled-export-broken run-broken)" "Failed" "broken export job failed"
expect "$(k -n $NS exec "$RC" -- sh -c 'ls /data/e2e/exports/broken 2>/dev/null | wc -l' | tr -d ' ')" "0" "nothing uploaded for the broken export"
waitFor 30 sh -c "[ \$(kubectl -n $NS get events --field-selector involvedObject.name=scheduled-export-broken,reason=ExportFailed -o name | wc -l) -ge 1 ]" \
  && pass "Event ExportFailed recorded" || fail "no ExportFailed Event"

step "7. No credential in the job logs"
logs="$(k -n $NS logs job/run-cm 2>&1; k -n $NS logs job/run-broken 2>&1)"
echo "$logs" | sed 's/^/      | /'
echo "$logs" | grep -qE 'eyJ[A-Za-z0-9_-]{10,}|BEGIN (RSA |EC )?PRIVATE KEY|'"$SK" && fail "a token or key appears in the logs" || pass "no token, key or S3 secret in the logs"

echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all scheduled-export checks passed"
