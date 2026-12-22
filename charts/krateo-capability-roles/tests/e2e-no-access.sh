#!/usr/bin/env bash
# The access mark, end to end on a disposable kind cluster: a tenant namespace labelled identity.krateo.io/access=none gets NO
# tenant reader and NO tenant admin binding (the existing ones are removed), any other value or no label is access, the mark
# is removed and the bindings are back, and replacing the chart by this checkout leaves every existing binding with its UID.
#   KUBECONFIG=<disposable kind cluster> tests/e2e-no-access.sh        (PREV = tag of the previous chart, default v0.8.0)
set -uo pipefail
CHART="$(cd "$(dirname "$0")/.." && pwd)"; SAAS="$(cd "$CHART/../.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
case "$(kubectl config current-context 2>/dev/null)" in kind-*) ;; *) echo "refusing: not a kind cluster"; exit 2;; esac
S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT
export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
k() { kubectl "$@"; }
LBL=identity.krateo.io/access; FAILS=0; PREV="${PREV:-v0.8.0}"
T0=$(date +%s); step() { echo; echo "== [$(( $(date +%s) - T0 ))s] $* =="; }
expect() { if [ "$1" = "$2" ]; then echo "PASS  $3 ($1)"; else echo "FAIL  $3 (got '$1', want '$2')"; FAILS=$((FAILS+1)); fi; }
uid() { k -n "$1" get rolebinding "$2" -o jsonpath='{.metadata.uid}' 2>/dev/null | cut -c1-8; }
untilS() { local s=$(date +%s); for _ in $(seq 1 "$1"); do [ -n "$(eval "echo $2")" ] && { echo "$(( $(date +%s) - s ))s"; return; }; sleep 1; done; echo ">$1 s"; }
untilGone() { local s=$(date +%s); for _ in $(seq 1 "$1"); do [ -z "$(eval "echo $2")" ] && { echo "$(( $(date +%s) - s ))s"; return; }; sleep 1; done; echo ">$1 s"; }
both() { echo "reader=$(uid "$1" krateo-tenant-reader) admin=$(uid "$1" krateo-tenant-admin)"; }
cat > "$S/values.yaml" <<'EOF'
composer:
  enabled: false
capabilities:
  - id: e2e-services-read
    title: Read services
    aggregateTo: [tenant-reader]
    rules:
      - apiGroups: [""]
        resources: [services]
        verbs: [get, list, watch]
EOF
step "0. Kyverno 3.9.2 with the platform values; the PREVIOUS chart ($PREV) installed"
helm upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 -n kyverno --create-namespace \
  -f "$SAAS/policies/kyverno/kyverno-values.yaml" --wait --timeout 10m >"$S/kyverno.log" 2>&1 || { tail -20 "$S/kyverno.log"; exit 2; }
PREVOK=0
if curl -fsSL "https://codeload.github.com/krateo-platformops/saas/tar.gz/refs/tags/$PREV" -o "$S/prev.tgz" 2>/dev/null; then
  mkdir -p "$S/prev" && tar -xzf "$S/prev.tgz" -C "$S/prev" --strip-components=1 && helm upgrade --install cr "$S/prev/charts/krateo-capability-roles" -f "$S/values.yaml" --wait >"$S/prev-install.log" 2>&1 && PREVOK=1
fi
[ "$PREVOK" = 1 ] || { echo "NOTE previous chart $PREV not installed: the upgrade check is skipped; installing this checkout"; helm upgrade --install cr "$CHART" -f "$S/values.yaml" --wait >"$S/install.log" 2>&1 || { tail -20 "$S/install.log"; exit 2; }; }
for u in acme ada; do k create ns "tenant-$u" >/dev/null; k label ns "tenant-$u" krateo.io/tenant=true "krateo.io/tenant-user=$u" >/dev/null; k annotate ns "tenant-$u" "krateo.io/tenant-username=$u" >/dev/null; done
step "1. both tenants get a reader and an admin binding"
for u in acme ada; do echo "tenant-$u reader after $(untilS 90 "\$(uid tenant-$u krateo-tenant-reader)"), admin after $(untilS 90 "\$(uid tenant-$u krateo-tenant-admin)")"; done
A0="$(both tenant-acme)"; D0="$(both tenant-ada)"; echo "acme $A0"; echo "ada  $D0"
if [ "$PREVOK" = 1 ]; then
step "2. replace the chart by this checkout, then a policy change with a scan: every binding keeps its UID"
helm upgrade cr "$CHART" -f "$S/values.yaml" --wait >"$S/install.log" 2>&1 || { tail -20 "$S/install.log"; FAILS=$((FAILS+1)); }
sleep 30; helm upgrade cr "$CHART" -f "$S/values.yaml" --set tenantReader.orphanDownstreamOnPolicyDelete=false --wait >/dev/null 2>&1; sleep 45
expect "$(both tenant-acme)" "$A0" "acme bindings unchanged after the replacement and a scan"
expect "$(both tenant-ada)" "$D0" "ada bindings unchanged after the replacement and a scan"
helm upgrade cr "$CHART" -f "$S/values.yaml" --wait >/dev/null 2>&1; sleep 20
fi
step "3. the mark on tenant-acme: both bindings go; ada is untouched"
k label ns tenant-acme "$LBL=none" --overwrite >/dev/null
echo "reader gone after $(untilGone 60 "\$(uid tenant-acme krateo-tenant-reader)"), admin gone after $(untilGone 60 "\$(uid tenant-acme krateo-tenant-admin)")"
expect "$(both tenant-acme)" "reader= admin=" "acme has neither binding"
expect "$(both tenant-ada)" "$D0" "ada (not marked) keeps both, same UIDs"
step "4. it stays like that: another namespace write, a policy change with a scan"
k annotate ns tenant-acme --overwrite "e2e.touch=$RANDOM" >/dev/null; sleep 15
expect "$(both tenant-acme)" "reader= admin=" "still none after a namespace write"
helm upgrade cr "$CHART" -f "$S/values.yaml" --set tenantAdmin.orphanDownstreamOnPolicyDelete=false --wait >/dev/null 2>&1; sleep 45
expect "$(both tenant-acme)" "reader= admin=" "still none after a policy change and scan"
step "5. a value other than none, and no label, are access"
k label ns tenant-acme "$LBL=full" --overwrite >/dev/null
echo "reader back after $(untilS 60 "\$(uid tenant-acme krateo-tenant-reader)"), admin back after $(untilS 60 "\$(uid tenant-acme krateo-tenant-admin)")"
expect "$([ -n "$(uid tenant-acme krateo-tenant-reader)" ] && [ -n "$(uid tenant-acme krateo-tenant-admin)" ] && echo both)" both "value full gives access"
step "6. label set again, then removed"
k label ns tenant-acme "$LBL=none" --overwrite >/dev/null; sleep 10
k label ns tenant-acme "$LBL-" >/dev/null
echo "reader back after $(untilS 60 "\$(uid tenant-acme krateo-tenant-reader)"), admin back after $(untilS 60 "\$(uid tenant-acme krateo-tenant-admin)")"
expect "$([ -n "$(uid tenant-acme krateo-tenant-reader)" ] && [ -n "$(uid tenant-acme krateo-tenant-admin)" ] && echo both)" both "bindings back after the mark is removed"
step "7. a tenant created marked from the start gets nothing"
k create ns tenant-eve >/dev/null; k label ns tenant-eve krateo.io/tenant=true krateo.io/tenant-user=eve "$LBL=none" >/dev/null; sleep 20
expect "$(both tenant-eve)" "reader= admin=" "a namespace marked at creation gets no binding"
echo; [ "$FAILS" = 0 ] && echo "NO-ACCESS (saas): ALL EXPECTATIONS HELD" || echo "NO-ACCESS (saas): $FAILS FAILED"; exit $FAILS
