#!/usr/bin/env bash
# The access mark, end to end on a disposable kind cluster: a tenant namespace labelled identity.krateo.io/access=none gets NO
# tenant reader and NO tenant admin binding (the existing ones are removed), any other value (the match is exact: None, NONE, full) or no
# label is access, removing the label gives the bindings back, and replacing the chart by this checkout leaves every existing binding with
# its UID, from each previous release in PREVS.
#   KUBECONFIG=<disposable kind cluster> tests/e2e-no-access.sh        (PREVS = tags of the previous charts, default "v0.7.18 v0.10.0")
# A previous chart that cannot be installed is a FAILURE, unless ALLOW_NO_PREV=1.
set -uo pipefail
CHART="$(cd "$(dirname "$0")/.." && pwd)"; SAAS="$(cd "$CHART/../.." && pwd)"
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
case "$(kubectl config current-context 2>/dev/null)" in kind-*) ;; *) echo "refusing: not a kind cluster"; exit 2;; esac
S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT
export HELM_CONFIG_HOME="$S/helm/config" HELM_CACHE_HOME="$S/helm/cache" HELM_DATA_HOME="$S/helm/data"
k() { kubectl "$@"; }
LBL=identity.krateo.io/access; FAILS=0; PREVS="${PREVS:-v0.7.18 v0.10.0}"
T0=$(date +%s); step() { echo; echo "== [$(( $(date +%s) - T0 ))s] $* =="; }
expect() { if [ "$1" = "$2" ]; then echo "PASS  $3 ($1)"; else echo "FAIL  $3 (got '$1', want '$2')"; FAILS=$((FAILS+1)); fi; }
uid() { k -n "$1" get rolebinding "$2" -o jsonpath='{.metadata.uid}' 2>/dev/null | cut -c1-8; }
untilS() { local s=$(date +%s); for _ in $(seq 1 "$1"); do [ -n "$(eval "echo $2")" ] && { echo "$(( $(date +%s) - s ))s"; return; }; sleep 1; done; echo ">$1 s"; }
untilGone() { local s=$(date +%s); for _ in $(seq 1 "$1"); do [ -z "$(eval "echo $2")" ] && { echo "$(( $(date +%s) - s ))s"; return; }; sleep 1; done; echo ">$1 s"; }
both() { echo "reader=$(uid "$1" krateo-tenant-reader) admin=$(uid "$1" krateo-tenant-admin)"; }
bothThere() { [ -n "$(uid "$1" krateo-tenant-reader)" ] && [ -n "$(uid "$1" krateo-tenant-admin)" ] && echo both; }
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
mkns() { k create ns "tenant-$1" >/dev/null; k label ns "tenant-$1" krateo.io/tenant=true "krateo.io/tenant-user=$1" >/dev/null; k annotate ns "tenant-$1" "krateo.io/tenant-username=$1" >/dev/null; }

step "0. Kyverno 3.9.2 with the platform values"
helm upgrade --install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version 3.9.2 -n kyverno --create-namespace \
  -f "$SAAS/policies/kyverno/kyverno-values.yaml" --wait --timeout 10m >"$S/kyverno.log" 2>&1 || { tail -20 "$S/kyverno.log"; exit 2; }
k create ns krateo-system --dry-run=client -o yaml | k apply -f - >/dev/null   # as on a platform: the chart needs it

PREVOK=0
for PREV in $PREVS; do
  step "1. previous chart $PREV: both tenants get a reader and an admin binding"
  helm uninstall cr >/dev/null 2>&1; k delete ns tenant-acme tenant-ada --ignore-not-found --wait=true >/dev/null 2>&1
  rm -rf "$S/prev"; mkdir -p "$S/prev"
  if curl -fsSL "https://codeload.github.com/krateo-platformops/saas/tar.gz/refs/tags/$PREV" -o "$S/prev.tgz" 2>/dev/null \
     && tar -xzf "$S/prev.tgz" -C "$S/prev" --strip-components=1 \
     && helm upgrade --install cr "$S/prev/charts/krateo-capability-roles" -f "$S/values.yaml" --wait >"$S/prev-install.log" 2>&1; then
    PREVOK=$((PREVOK+1))
  else
    if [ "${ALLOW_NO_PREV:-}" = 1 ]; then echo "NOTE previous chart $PREV not installed, skipped (ALLOW_NO_PREV=1)"; continue; fi
    echo "FAIL  previous chart $PREV could not be installed"; tail -5 "$S/prev-install.log" 2>/dev/null; FAILS=$((FAILS+1)); continue
  fi
  for u in acme ada; do mkns "$u"; done
  for u in acme ada; do echo "tenant-$u reader after $(untilS 90 "\$(uid tenant-$u krateo-tenant-reader)"), admin after $(untilS 90 "\$(uid tenant-$u krateo-tenant-admin)")"; done
  A0="$(both tenant-acme)"; D0="$(both tenant-ada)"; echo "acme $A0"; echo "ada  $D0"
  expect "$(bothThere tenant-acme)$(bothThere tenant-ada)" bothboth "the starting state exists: all four bindings"
  step "2. replace $PREV by this checkout, then a policy change with a scan: every binding keeps its UID"
  helm upgrade cr "$CHART" -f "$S/values.yaml" --wait >"$S/install.log" 2>&1 || { tail -20 "$S/install.log"; FAILS=$((FAILS+1)); }
  sleep 30; helm upgrade cr "$CHART" -f "$S/values.yaml" --set tenantReader.orphanDownstreamOnPolicyDelete=false --wait >/dev/null 2>&1; sleep 45
  expect "$(both tenant-acme)" "$A0" "from $PREV: acme bindings unchanged after the replacement and a scan"
  expect "$(both tenant-ada)" "$D0" "from $PREV: ada bindings unchanged after the replacement and a scan"
  helm upgrade cr "$CHART" -f "$S/values.yaml" --wait >/dev/null 2>&1; sleep 20
done
expect "$PREVOK" "$(echo $PREVS | wc -w | tr -d ' ')" "every previous chart was installed and replaced"
if [ "$PREVOK" = 0 ]; then helm upgrade --install cr "$CHART" -f "$S/values.yaml" --wait >"$S/install.log" 2>&1 || { tail -20 "$S/install.log"; exit 2; }
  k delete ns tenant-acme tenant-ada --ignore-not-found --wait=true >/dev/null 2>&1; for u in acme ada; do mkns "$u"; done; sleep 20; fi
D0="$(both tenant-ada)"

step "3. the label on tenant-acme: both bindings go; ada is untouched"
k label ns tenant-acme "$LBL=none" --overwrite >/dev/null
echo "reader gone after $(untilGone 60 "\$(uid tenant-acme krateo-tenant-reader)"), admin gone after $(untilGone 60 "\$(uid tenant-acme krateo-tenant-admin)")"
expect "$(both tenant-acme)" "reader= admin=" "acme has neither binding"
expect "$(both tenant-ada)" "$D0" "ada (not labelled) keeps both, same UIDs"
step "4. it stays like that: another namespace write, a policy change with a scan"
k annotate ns tenant-acme --overwrite "e2e.touch=$RANDOM" >/dev/null; sleep 15
expect "$(both tenant-acme)" "reader= admin=" "still none after a namespace write"
helm upgrade cr "$CHART" -f "$S/values.yaml" --set tenantAdmin.orphanDownstreamOnPolicyDelete=false --wait >/dev/null 2>&1; sleep 45
expect "$(both tenant-acme)" "reader= admin=" "still none after a policy change and scan"
step "5. any other value is access: the match is exact (full, None, NONE)"
for v in full None NONE; do
  k label ns tenant-acme "$LBL=none" --overwrite >/dev/null; untilGone 60 "\$(uid tenant-acme krateo-tenant-reader)" >/dev/null; sleep 3
  k label ns tenant-acme "$LBL=$v" --overwrite >/dev/null
  echo "value $v: reader back after $(untilS 60 "\$(uid tenant-acme krateo-tenant-reader)"), admin back after $(untilS 60 "\$(uid tenant-acme krateo-tenant-admin)")"
  expect "$(bothThere tenant-acme)" both "value $v gives access"
done
step "6. the label set again, then removed"
k label ns tenant-acme "$LBL=none" --overwrite >/dev/null; sleep 10
k label ns tenant-acme "$LBL-" >/dev/null
echo "reader back after $(untilS 60 "\$(uid tenant-acme krateo-tenant-reader)"), admin back after $(untilS 60 "\$(uid tenant-acme krateo-tenant-admin)")"
expect "$(bothThere tenant-acme)" both "bindings back after the label is removed"
step "7. a namespace created with its tenant labels and the label in ONE request gets nothing; the same without the label gets both, in the same 20 s"
k apply -f - >/dev/null <<EOT
apiVersion: v1
kind: Namespace
metadata:
  name: tenant-eve
  labels: {krateo.io/tenant: "true", krateo.io/tenant-user: eve, $LBL: none}
  annotations: {krateo.io/tenant-username: eve}
---
apiVersion: v1
kind: Namespace
metadata:
  name: tenant-fred
  labels: {krateo.io/tenant: "true", krateo.io/tenant-user: fred}
  annotations: {krateo.io/tenant-username: fred}
EOT
sleep 20
expect "$(both tenant-fred)" "reader=$(uid tenant-fred krateo-tenant-reader) admin=$(uid tenant-fred krateo-tenant-admin)" "control: fred, same request without the label"
expect "$(bothThere tenant-fred)" both "control: fred gets both bindings within the 20 s"
expect "$(both tenant-eve)" "reader= admin=" "eve, created labelled, gets no binding in the same 20 s"
step "8. a machine identity: no admin binding either way; the reader binding follows the label"
# What makes a login a machine is the annotation on its Secret, so the rows below stop being about machines when that Secret is missing.
k create ns krateo-system --dry-run=client -o yaml | k apply -f - >/dev/null
login() { # login <user> <strategy>: the Secret of a login, read back
  k -n krateo-system create secret generic "$1-clientconfig" --from-literal=kubeconfig=placeholder >/dev/null
  k -n krateo-system annotate secret "$1-clientconfig" "authn.krateo.io/strategy=$2" --overwrite >/dev/null
  expect "$(k -n krateo-system get secret "$1-clientconfig" -o jsonpath='{.metadata.annotations.authn\.krateo\.io/strategy}')" "$2" "precondition: the login $1 exists with its strategy"; }
adminWithin() { # adminWithin <namespace> <seconds>: the UID of an admin binding as soon as one is there, nothing when none came
  local u; for _ in $(seq 1 "$2"); do u="$(uid "$1" krateo-tenant-admin)"; [ -n "$u" ] && { echo "$u"; return; }; sleep 1; done; }
login svc serviceaccount; login ana basic
mkns svc; mkns ana
echo "control ana: reader after $(untilS 60 "\$(uid tenant-ana krateo-tenant-reader)"), admin after $(untilS 60 "\$(uid tenant-ana krateo-tenant-admin)")"
expect "$(bothThere tenant-ana)" both "control: a person who signs in the same way gets both bindings"
expect "$(adminWithin tenant-svc 20)" "" "machine, no label: no admin binding in the 20 s after the person has one"
SVC="$(uid tenant-svc krateo-tenant-reader)"
expect "$([ -n "$SVC" ] && echo yes)" yes "machine, no label: it has its reader binding"

step "8b. the machine with the label: neither binding"
k label ns tenant-svc "$LBL=none" --overwrite >/dev/null
echo "reader gone after $(untilGone 60 "\$(uid tenant-svc krateo-tenant-reader)")"
expect "$(both tenant-svc)" "reader= admin=" "machine with the label: neither binding"

step "8c. PLANTED: a chart that knows no machine strategies gives a machine the admin binding, and the check of step 8 sees it"
helm upgrade cr "$CHART" -f "$S/values.yaml" --set-json 'tenantAdmin.machineIdentities.strategies=[]' --wait >/dev/null 2>&1 || { echo "FAIL  the planted chart does not install"; FAILS=$((FAILS+1)); }
sleep 20; login bad serviceaccount; mkns bad
B="$(adminWithin tenant-bad 60)"
expect "$([ -n "$B" ] && echo seen)" seen "PLANTED: the wrongly given admin binding is seen (${B:-none})"
echo; [ "$FAILS" = 0 ] && echo "NO-ACCESS (saas): ALL EXPECTATIONS HELD" || echo "NO-ACCESS (saas): $FAILS FAILED"; exit $FAILS
