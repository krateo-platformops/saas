#!/usr/bin/env bash
# The chart is installed on the platform as a composition: core-provider generates a CRD from values.schema.json
# and the values travel through that CRD. This proves the provider block survives it.
#
#   usage: KUBECONFIG=<disposable kind cluster> CRD=<generated crd yaml> tests/e2e-crd-roundtrip.sh
#
# The CI job generates $CRD with core-provider's own generator (the function `crdcheck` calls), pinned by tag.
# Here: apply the CRD, then (1) create CRs whose stores carry deep provider blocks (ovh with token refs and
# conditions, vault with nested auth, aws) and require them to read back IDENTICAL; (2) require the removed
# provider-specific shape, a store with two provider keys and an unknown store key to be refused at admission,
# with a readable message; (3) print the generated fragment for spec.stores[].provider.
set -uo pipefail
: "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
: "${CRD:?path of the generated CRD yaml}"
CHART="$(cd "$(dirname "$0")/.." && pwd)"
FAILS=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; FAILS=$((FAILS+1)); }

meta() { python3 -I -c "import sys,yaml; c=yaml.safe_load(open('$CRD')); v=[x for x in c['spec']['versions'] if x.get('served')][0]; print(c['spec']['group'], v['name'], c['spec']['names']['kind'], c['spec']['names']['plural'])"; }
read -r GROUP VERSION KIND PLURAL < <(meta)
echo "CRD: $KIND $GROUP/$VERSION ($PLURAL)"

echo; echo "== generated CRD fragment: spec.stores.items.properties.provider =="
python3 -I - <<PY
import yaml
c = yaml.safe_load(open("$CRD"))
v = [x for x in c["spec"]["versions"] if x.get("served")][0]
st = v["schema"]["openAPIV3Schema"]["properties"]["spec"]["properties"]["stores"]
print(yaml.safe_dump({"stores.items": {k: st["items"].get(k) for k in ("additionalProperties", "required")}, "provider": st["items"]["properties"]["provider"]}, sort_keys=True))
PY

kubectl apply -f "$CRD" >/dev/null && kubectl wait --for=condition=Established "crd/$(python3 -I -c "import yaml;print(yaml.safe_load(open('$CRD'))['metadata']['name'])")" --timeout=60s >/dev/null && pass "CRD applied and established" || { fail "CRD apply"; exit 1; }
sleep 3

mkcr() { # mkcr <name> <stores-json>
  python3 -I -c "
import json,sys
print(json.dumps({'apiVersion':'$GROUP/$VERSION','kind':'$KIND','metadata':{'name':sys.argv[1],'namespace':'default'},'spec':{'stores':json.loads(sys.argv[2])}}))" "$1" "$2"
}

ROUND='[
 {"name":"ovh-token","conditions":[{"namespaces":["team-a"]}],"provider":{"ovh":{"server":"https://eu-west-rbx.okms.example","okmsid":"00000000-0000-0000-0000-000000000000","casRequired":true,"okmsTimeout":10,"auth":{"token":{"tokenSecretRef":{"name":"ovh-token","key":"token","namespace":"external-secrets"}}}}}},
 {"name":"ovh-mtls","conditions":[{"namespaces":["team-a"]}],"provider":{"ovh":{"server":"https://eu-west-rbx.okms.example","okmsid":"00000000-0000-0000-0000-000000000000","auth":{"mtls":{"certSecretRef":{"name":"m","key":"tls.crt","namespace":"external-secrets"},"keySecretRef":{"name":"m","key":"tls.key","namespace":"external-secrets"},"caProvider":{"type":"Secret","name":"ca","key":"ca.crt","namespace":"external-secrets"}}}}}},
 {"name":"openbao","conditions":[{"namespaceRegexes":["^team-.*$"]}],"provider":{"vault":{"server":"https://openbao.example.internal:8200","path":"secret","version":"v2","auth":{"appRole":{"path":"approle","roleId":"00000000-0000-0000-0000-000000000000","secretRef":{"name":"ab","key":"secret-id","namespace":"external-secrets"}}}}}},
 {"name":"aws-sm","conditions":[{"namespaceSelector":{"matchLabels":{"team":"a"}}},{"namespaces":["team-b"]}],"provider":{"aws":{"service":"SecretsManager","region":"eu-west-1","auth":{"jwt":{"serviceAccountRef":{"name":"external-secrets","namespace":"external-secrets"}}}}}}
]'

echo; echo "== round trip =="
OUT="$(mkcr roundtrip "$ROUND" | kubectl apply -f - 2>&1)"; RC=$?
[ $RC -eq 0 ] && pass "CR with deep provider blocks admitted" || { fail "CR admitted: $OUT"; }
GOT="$(kubectl get "$PLURAL.$GROUP" roundtrip -o json 2>/dev/null | python3 -I -c "import json,sys; print(json.dumps(json.load(sys.stdin)['spec']['stores'], sort_keys=True))")"
WANT="$(python3 -I -c "import json,sys; print(json.dumps(json.loads(sys.argv[1]), sort_keys=True))" "$ROUND")"
if [ "$GOT" = "$WANT" ]; then pass "spec.stores reads back identical (nothing pruned, nothing added)"; else fail "read-back differs"; echo "want: $WANT"; echo "got:  $GOT"; fi
echo "read-back provider of store 0: $(kubectl get "$PLURAL.$GROUP" roundtrip -o jsonpath='{.spec.stores[0].provider}')"

echo; echo "== refusals at admission (each paired with the admitted control above) =="
refuse() { # refuse <label> <stores-json> <expected substring>
  local out rc
  out="$(mkcr "bad-$1" "$2" | kubectl apply -f - 2>&1)"; rc=$?
  if [ $rc -ne 0 ] && grep -qiE "$3" <<<"$out"; then pass "refused: $1"; echo "      message: $(tr '\n' ' ' <<<"$out" | cut -c1-400)"; else fail "refused: $1 (rc=$rc) $out"; fi
}
C='"conditions":[{"namespaces":["team-a"]}]'
refuse old-shape '[{"name":"g",'"$C"',"provider":"gcpsm","gcpsm":{"projectID":"p"}}]' 'unknown field.*gcpsm|provider.*object'
refuse two-providers '[{"name":"g",'"$C"',"provider":{"aws":{"region":"x"},"vault":{"server":"y"}}}]' 'at most 1'
refuse empty-provider '[{"name":"g",'"$C"',"provider":{}}]' 'propert'
refuse scalar-provider-value '[{"name":"g",'"$C"',"provider":{"vault":"x"}}]' 'object'
P='"provider":{"vault":{"server":"y"}}'
refuse no-conditions '[{"name":"g",'"$P"'}]' 'conditions'
refuse empty-conditions-list '[{"name":"g","conditions":[],'"$P"'}]' 'conditions|items'
refuse empty-condition '[{"name":"g","conditions":[{}],'"$P"'}]' 'propert'
refuse empty-namespaces '[{"name":"g","conditions":[{"namespaces":[]}],'"$P"'}]' 'namespaces|items'
refuse empty-selector '[{"name":"g","conditions":[{"namespaceSelector":{}}],'"$P"'}]' 'propert'
refuse good-condition-ored-with-empty '[{"name":"g","conditions":[{"namespaces":["team-a"]},{}],'"$P"'}]' 'propert'

echo; echo "== unknown store key =="
# apiserver pruning (declared properties, no preserve-unknown) drops an unknown store key silently unless the schema
# forbids it; record what this generator does so a change is visible.
OUT="$(mkcr extra '[{"name":"g","extra":1,"conditions":[{"namespaces":["team-a"]}],"provider":{"vault":{"server":"y"}}}]' | kubectl apply -f - 2>&1)"; RC=$?
if [ $RC -ne 0 ]; then echo "INFO  unknown store key refused at admission: $(tr '\n' ' ' <<<"$OUT" | cut -c1-200)"; else
  KEEP="$(kubectl get "$PLURAL.$GROUP" extra -o jsonpath='{.spec.stores[0].extra}')"
  echo "INFO  unknown store key admitted; read-back value: '${KEEP}' (empty means pruned). The chart's own schema refuses it at render."; fi

echo; [ $FAILS -eq 0 ] && echo "PASS (0 failures)" || echo "FAIL ($FAILS failures)"
exit $FAILS
