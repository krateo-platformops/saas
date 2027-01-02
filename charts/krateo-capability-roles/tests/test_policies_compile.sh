#!/usr/bin/env bash
# Kyverno compiles every expression of every policy the chart renders, in every variant. A cluster refuses a policy with an expression that doesn't
# compile (a field Kyverno doesn't declare, for example), and then the chart doesn't install. helm and the cases of `kyverno test` don't show it.
# Each policy is also tried with such a field planted: a policy the command line tool doesn't compile would make this test say nothing.
#
# Requires: helm, kyverno CLI (>= 1.19), python3 with PyYAML. Run from anywhere.
set -uo pipefail
CHART="$(cd "$(dirname "$0")/.." && pwd)"; WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT; FAILS=0
PERSON="--set tenantIdentity.source=person --set tenantIdentity.peopleNamespace=authn-people"
GROUPS_SET="--set tenantAdmin.groupRoles[0].group=/a --set tenantAdmin.groupRoles[0].role=tenant-admin --set tenantAdmin.groupRoles[1].group=/b --set tenantAdmin.groupRoles[1].role=auditor"
cat > "$WORK/ns.yaml" <<'YAML'
apiVersion: v1
kind: Namespace
metadata: {name: tenant-a, labels: {krateo.io/tenant: "true", krateo.io/tenant-user: a}}
YAML
refused() { kyverno apply "$1" --resource "$WORK/ns.yaml" 2>&1 | grep -A3 'failed to compile\|undefined field'; }
variant() { # variant <name> <helm arguments>
  local n="$1" d="$WORK/$1" p r ok=0; shift; mkdir "$d"
  helm template cr "$CHART" "$@" > "$d/all" || { echo "FAIL  $n: does not render"; FAILS=$((FAILS+1)); return; }
  python3 -I - "$d" <<'PY'
import sys, yaml
d = sys.argv[1]
for p in yaml.safe_load_all(open(d + "/all")):
    if not p or not p["apiVersion"].startswith("policies.kyverno.io/"): continue
    f = "%s/%s-%s" % (d, p["kind"], p["metadata"]["name"]); yaml.safe_dump(p, open(f + ".yaml", "w"))
    p["spec"].setdefault("variables", []).append({"name": "planted", "expression": 'string(request.?uid.orValue(""))'}); yaml.safe_dump(p, open(f + ".planted", "w"))
PY
  for p in "$d"/*.yaml; do
    [ -s "$p" ] || { echo "FAIL  $n: no policy rendered"; FAILS=$((FAILS+1)); return; }
    r="$(refused "$p")"; [ -z "$r" ] || { echo "FAIL  $n: $(basename "$p" .yaml) does not compile: $(echo "$r" | grep -o 'ERROR: .*' | head -3 | cut -c1-300)"; FAILS=$((FAILS+1)); continue; }
    cp "${p%.yaml}.planted" "$WORK/planted.yaml"
    case "$(refused "$WORK/planted.yaml")" in *"undefined field 'uid'"*) ;; *) false ;; esac || { echo "FAIL  PLANTED $n: $(basename "$p" .yaml): the fault is not seen"; FAILS=$((FAILS+1)); continue; }
    ok=$((ok+1)); done
  [ "$ok" = "$(ls "$d"/*.yaml | wc -l | tr -d " ")" ] && echo "PASS  $n: all $ok policies compile, and each is seen with a fault planted"; }
variant default
variant report --set tenantIdentity.peopleNamespace=authn-people
variant person $PERSON
variant groups $PERSON $GROUPS_SET
variant custom-roles --set customRoles.enabled=true $PERSON $GROUPS_SET
variant no-check --set customRoles.enabled=true --set tenantAccessCleanup.enabled=false
[ $FAILS = 0 ] && echo "policies compile: ALL PASS" || { echo "policies compile: $FAILS FAILED"; exit 1; }
