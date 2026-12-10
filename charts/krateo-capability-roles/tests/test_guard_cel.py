#!/usr/bin/env python3
"""The guard's CEL expressions (templates/guard.catalog-manage.yaml), EVALUATED over admission requests with a
CEL implementation (cel-python), each case with its expected verdict: who the guard applies to, which RoleBinding
deletes and which ClusterRole creates and deletes it allows. It proves the expressions say what the comments say;
that the apiserver ENFORCES them is step 13 of tests/e2e-kind.sh.

Requires: helm, python3 + PyYAML + cel-python.
"""
import os, subprocess, yaml, celpy, json, sys
from celpy import json_to_cel
CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
out=subprocess.run(["helm","template","cr",CHART,"-n","krateo-system","--set","catalog.manage.enabled=true"],capture_output=True,text=True,check=True).stdout
pol=[d for d in yaml.safe_load_all(out) if d and d["kind"]=="ValidatingAdmissionPolicy"][0]
env=celpy.Environment()
def ev(expr, act):
    prg=env.program(env.compile(expr))
    return bool(prg.evaluate({k: json_to_cel(v) for k,v in act.items()}))
vals=[v["expression"] for v in pol["spec"]["validations"]]
cond=pol["spec"]["matchConditions"][0]["expression"]
def req(op,res,name,labels=None,agg=None,rules=None,groups=("admins","system:authenticated")):
    obj={"metadata":{"name":name}}
    if labels is not None: obj["metadata"]["labels"]=labels
    if agg: obj["aggregationRule"]=agg
    if rules is not None: obj["rules"]=rules
    a={"request":{"operation":op,"resource":{"group":"rbac.authorization.k8s.io","version":"v1","resource":res},"userInfo":{"username":"probe","groups":list(groups)}}}
    if op=="DELETE": a["oldObject"]=obj; a["object"]=None
    else: a["object"]=obj; a["oldObject"]=None
    return a
def allowed(a):
    if not ev(cond,a): return "n/a"
    return all(ev(e,a) for e in vals)
AGG={"clusterRoleSelectors":[]}
cases=[
 ("RB delete labelled", req("DELETE","rolebindings","g",{"krateo.io/capability-grant":"true"}), True),
 ("RB delete unlabelled", req("DELETE","rolebindings","g",{}), False),
 ("RB delete no labels", req("DELETE","rolebindings","g"), False),
 ("RB delete label false", req("DELETE","rolebindings","g",{"krateo.io/capability-grant":"false"}), False),
 ("RB delete non-admin", req("DELETE","rolebindings","g",{},groups=("tenants",)), "n/a"),
 ("CR delete custom", req("DELETE","clusterroles","krateo-role-x",{"krateo.io/custom-role":"true"}), True),
 ("CR delete predefined", req("DELETE","clusterroles","krateo-role-tenant-admin",{"krateo.io/aggregated-role":"true"}), False),
 ("CR delete cluster-admin", req("DELETE","clusterroles","cluster-admin"), False),
 ("CR delete prefix-less custom label", req("DELETE","clusterroles","x",{"krateo.io/custom-role":"true"}), False),
 ("CR create ok", req("CREATE","clusterroles","krateo-role-x",{"krateo.io/custom-role":"true"},AGG,[]), True),
 ("CR create ok no rules key", req("CREATE","clusterroles","krateo-role-x",{"krateo.io/custom-role":"true"},AGG), True),
 ("CR create no prefix", req("CREATE","clusterroles","x",{"krateo.io/custom-role":"true"},AGG,[]), False),
 ("CR create no label", req("CREATE","clusterroles","krateo-role-x",{},AGG,[]), False),
 ("CR create no agg", req("CREATE","clusterroles","krateo-role-x",{"krateo.io/custom-role":"true"},None,[]), False),
 ("CR create raw rules", req("CREATE","clusterroles","krateo-role-x",{"krateo.io/custom-role":"true"},AGG,[{"verbs":["*"]}]), False),
]
bad=0
for n,a,want in cases:
    try: got=allowed(a)
    except Exception as e: got="ERR "+str(e)[:80]
    ok = got==want
    bad += not ok
    print(("ok   " if ok else "FAIL ")+n, got)
print()
print(f"{bad} case(s) failed" if bad else "all guard expression checks passed")
sys.exit(1 if bad else 0)
