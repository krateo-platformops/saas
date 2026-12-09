#!/usr/bin/env python3
"""Render and schema checks for the Tag governance portal page (portal.enabled).

  - defaults render byte-identically to the recorded pre-page render (fixtures/defaults-render.yaml)
  - portal on: the page set, the nav annotations on the page root Flex only, refs that resolve
  - the read grant: exact rules, admin groups only, never a tenant or system group
  - the policies RESTAction filter run with jq over recorded Kyverno 1.19.2 reports
  - every widget validated against the frontend-crds CRDs at the chart's requires-frontend-crd floor,
    with planted controls (an undeclared field must fail)
  - any widget that reads a row-action extra declares it in spec.keyExtras

  env FRONTEND_CRDS_VERSION  override the floor read from Chart.yaml (local use only)
Requires: helm, jq, python3 + PyYAML + jsonschema.
"""
import copy, json, os, re, shutil, subprocess, sys, tempfile
import jsonschema, yaml

HERE = os.path.dirname(os.path.abspath(__file__))
CHART = os.path.dirname(HERE)
GROUP = "widgets.templates.krateo.io"
fails = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        fails.append(msg)


def run(args, **kw):
    r = subprocess.run(args, capture_output=True, text=True, **kw)
    return r


def render(*sets):
    args = ["helm", "template", "tg", CHART, "-n", "krateo-system"]
    for s in sets:
        args += ["--set", s]
    r = run(args)
    if r.returncode != 0:
        print(r.stderr); sys.exit(1)
    return r.stdout


def docs_of(text):
    return [d for d in yaml.safe_load_all(text) if d]


# ---- defaults render nothing new ------------------------------------------------------------
default_text = render()
baseline = open(os.path.join(HERE, "fixtures", "defaults-render.yaml")).read()
check(default_text == baseline, "portal.enabled=false: the render is byte-identical to the recorded one")
check(render("portal.enabled=false") == baseline, "portal.enabled=false set explicitly: byte-identical")

# ---- portal on --------------------------------------------------------------------------------
on = docs_of(render("portal.enabled=true"))
base_docs = docs_of(baseline)
key = lambda d: (d["kind"], d["metadata"]["name"])
check(all(d in on for d in base_docs), "portal on: every existing object (three forms, compliance, grants) is unchanged")
new = [d for d in on if d not in base_docs]
kinds = sorted(d["kind"] for d in new)
check(kinds.count("Flex") == 1, "portal on: exactly one page root Flex")
check({"PageHeader", "Statistic", "Alert", "Result", "Table", "Row", "RESTAction", "ClusterRole",
       "ClusterRoleBinding"} <= set(kinds), f"portal on: page set rendered ({', '.join(sorted(set(kinds)))})")

flex = next(d for d in new if d["kind"] == "Flex")
ann = flex["metadata"]["annotations"]
check(flex["metadata"]["name"] == "page-tag-governance", "page root is page-tag-governance")
check(ann == {"krateo.io/nav-path": "/tag-governance", "krateo.io/nav-label": "Tag governance",
              "krateo.io/nav-group": "Administration", "krateo.io/nav-icon": "fa-tags",
              "krateo.io/nav-order": "36"}, "nav annotations are on the page root Flex")
check(not any(k.startswith("krateo.io/nav-") for d in new if d is not flex
              for k in (d["metadata"].get("annotations") or {})), "no other object carries a nav annotation")

ids = {(r["resource"], r["name"]) for d in on for r in ((d.get("spec") or {}).get("resourcesRefs") or {}).get("items", [])
       if r.get("apiVersion", "").startswith(GROUP)}
have = {(d["kind"].lower() + "s" if d["kind"] != "Statistic" else "statistics", d["metadata"]["name"])
        for d in on if d["apiVersion"].startswith(GROUP)}
check(ids <= have, "every widget the page and rows reference exists" + ("" if ids <= have else f": missing {sorted(ids - have)}"))
tmpl = flex["spec"]["widgetDataTemplate"][0]["expression"]
declared = {r["id"] for r in flex["spec"]["resourcesRefs"]["items"]}
used = set(re.findall(r'resourceRefId: "([^"]+)"', tmpl)) | {i["resourceRefId"] for i in flex["spec"]["widgetData"]["items"]}
check(used <= declared, "every resourceRefId the page computes is declared in resourcesRefs")

# ---- the read grant ---------------------------------------------------------------------------
reader = next(d for d in on if d["kind"] == "ClusterRole" and d["metadata"]["name"].endswith("tag-governance-reader"))
check(reader["rules"] == [
    {"apiGroups": ["wgpolicyk8s.io"], "resources": ["policyreports", "clusterpolicyreports"], "verbs": ["get", "list"]},
    {"apiGroups": ["policies.kyverno.io"], "resources": ["validatingpolicies"], "verbs": ["get", "list"]}],
    "reader role: get/list on the reports and validatingpolicies, nothing else")
check("aggregationRule" not in reader, "reader role carries rules, no aggregationRule")
bind = next(d for d in on if d["kind"] == "ClusterRoleBinding" and d["metadata"]["name"].endswith("tag-governance-reader"))
check([s["name"] for s in bind["subjects"]] == ["admins"] and all(s["kind"] == "Group" for s in bind["subjects"]),
      "reader binding: the admin group only")
two = docs_of(render("portal.enabled=true", "rbac.groups={ops,sre}"))
b2 = next(d for d in two if d["kind"] == "ClusterRoleBinding" and d["metadata"]["name"].endswith("tag-governance-reader"))
check([s["name"] for s in b2["subjects"]] == ["ops", "sre"], "reader binding follows rbac.groups")
for bad in ("system:authenticated", "*"):
    r = run(["helm", "template", "tg", CHART, "--set", "portal.enabled=true", "--set", f"rbac.groups={{{bad}}}"])
    check(r.returncode != 0, f"rbac.groups {bad!r} is refused with the page on")
r = run(["helm", "template", "tg", CHART, "--set", "portal.enabled=true", "--set", "rbac.enabled=false"])
check(r.returncode == 0 and "tag-governance-reader" not in r.stdout, "rbac.enabled=false renders no reader role")
for s in ("portal.bogus=1", "portal.nav.bogus=x", "portal.enabled=yes"):
    r = run(["helm", "template", "tg", CHART, "--set", s])
    check(r.returncode != 0, f"values schema refuses {s}")

# ---- the policies RESTAction, with jq over recorded reports ---------------------------------------
ra = next(d for d in on if d["kind"] == "RESTAction" and d["metadata"]["name"].endswith("tag-policies"))
reports = json.load(open(os.path.join(HERE, "fixtures", "kyverno-1.19.2-vpol-reports.json")))


def vp(name, ready, msg="", actions=("Audit",), annotations=None):
    return {"metadata": {"name": name, "annotations": annotations or {}},
            "spec": {"validationActions": list(actions),
                     "matchConstraints": {"resourceRules": [{"resources": ["deployments"]}, {"resources": ["namespaces"]}]}},
            "status": {"conditionStatus": ({"ready": ready, "message": msg} if ready is not None else {})}}


data = {"validatingPolicies": {"items": [
            vp("tag-policy-b", True, "Ready", ("Deny",), {"krateo.io/title": "Team tag"}),
            vp("tag-policy-a", False, "missing permissions: cannot list namespaces"),
            vp("other-policy", True),
            vp("tag-policy-c", None)]},
        **reports}
out = json.loads(run(["jq", "-c", ra["spec"]["filter"]], input=json.dumps(data)).stdout)
check([p["name"] for p in out["policies"]] == ["tag-policy-a", "tag-policy-b", "tag-policy-c"],
      "policies: only the tag-policy-* ones, sorted; other-policy is left out")
byn = {p["name"]: p for p in out["policies"]}
check(byn["tag-policy-b"]["action"] == "Enforce" and byn["tag-policy-a"]["action"] == "Audit", "Deny shows as Enforce, Audit as Audit")
check(byn["tag-policy-b"]["title"] == "Team tag" and byn["tag-policy-a"]["title"] == "tag-policy-a", "title comes from the krateo.io/title annotation, else the name")
check(byn["tag-policy-a"]["kinds"] == "deployments, namespaces", "governed kinds come from matchConstraints.resourceRules")
check(byn["tag-policy-b"]["ready"] is True and byn["tag-policy-a"]["ready"] is False, "readiness is read from status.conditionStatus.ready")
check(byn["tag-policy-a"]["message"].startswith("missing permissions"), "the condition message is carried")
check(byn["tag-policy-c"]["ready"] is False, "a policy with no status yet counts as not ready")
check(out["policyCount"] == 3 and out["notReadyCount"] == 2, "counts: 3 policies, 2 not ready")
fails_in_reports = sum(1 for k in ("policyReports", "clusterPolicyReports") for r in reports[k]["items"]
                       for x in r.get("results", []) if x["result"] == "fail" and x["policy"].startswith("tag-policy-"))
check(out["violationCount"] == fails_in_reports and fails_in_reports > 0, f"violationCount matches the failed tag-policy results ({fails_in_reports})")
check("status.ready" not in json.dumps(ra["spec"]["filter"]).replace("conditionStatus.ready", ""),
      "the filter never reads the removed status.ready")

# ---- widgets against the frontend CRDs at the floor ---------------------------------------------------
chart_yaml = yaml.safe_load(open(os.path.join(CHART, "Chart.yaml")))
floor = chart_yaml["annotations"]["krateo.io/requires-frontend-crd"]
version = os.environ.get("FRONTEND_CRDS_VERSION") or re.sub(r"^[^0-9]*", "", floor)
tmp = tempfile.mkdtemp()
try:
    r = run(["helm", "pull", "oci://ghcr.io/krateo-platformops/charts/frontend-crds", "--version", version,
             "--untar", "-d", tmp])
    if r.returncode != 0:
        print(r.stderr); sys.exit(1)
    crd_docs = docs_of(run(["helm", "template", "f", os.path.join(tmp, "frontend-crds")], check=True).stdout)
finally:
    shutil.rmtree(tmp)
schemas = {}
for d in crd_docs:
    if d.get("kind") == "CustomResourceDefinition" and d["spec"]["group"] == GROUP:
        for v in d["spec"]["versions"]:
            if v.get("served"):
                schemas[(d["spec"]["names"]["kind"], v["name"])] = v["schema"]["openAPIV3Schema"]
check(len(schemas) > 0, f"loaded {len(schemas)} widget CRD schemas from frontend-crds {version} (the floor {floor})")


def strict(s):
    """The CRD as the apiserver applies it: declared properties and no preserve-unknown-fields
    means every other key is pruned, which here is an error."""
    if isinstance(s, dict):
        o = {k: strict(v) for k, v in s.items()}
        if "properties" in o and "additionalProperties" not in o and not o.get("x-kubernetes-preserve-unknown-fields"):
            o["additionalProperties"] = False
        return o
    if isinstance(s, list):
        return [strict(x) for x in s]
    return s


def errors_of(w):
    sch = schemas.get((w["kind"], w["apiVersion"].split("/")[1]))
    if sch is None:
        return [f"no CRD for {w['kind']}"]
    errs = [f"{'.'.join(map(str, e.path)) or '<root>'}: {e.message}"
            for e in sorted(jsonschema.Draft7Validator(strict(sch)).iter_errors(w), key=lambda e: list(e.path))]
    wd = sch.get("properties", {}).get("spec", {}).get("properties", {}).get("widgetData", {}).get("properties", {})
    for t in (w.get("spec") or {}).get("widgetDataTemplate") or []:
        root = str(t.get("forPath", "")).split(".")[0].split("[")[0]
        if root not in wd:
            errs.append(f"widgetDataTemplate forPath {t.get('forPath')!r} is not a declared widgetData field")
    return errs


widgets = [d for d in on if d["apiVersion"].startswith(GROUP + "/")]
check(len(widgets) >= 14, f"{len(widgets)} widgets rendered with the page on (existing forms and table included)")
for w in widgets:
    e = errors_of(w)
    check(not e, f"{w['kind']}/{w['metadata']['name']} validates against its CRD" + ("" if not e else ": " + "; ".join(e[:3])))

# planted controls: the validator must reject what the CRDs do not declare
table = copy.deepcopy(next(w for w in widgets if w["kind"] == "Table" and w["metadata"]["name"].endswith("violations-table")))
table["spec"]["widgetData"]["undeclaredField"] = True
check(bool(errors_of(table)), "control: an undeclared Table widgetData field is rejected")
t2 = copy.deepcopy(table); del t2["spec"]["widgetData"]["undeclaredField"]
t2["spec"]["widgetData"]["rowActions"] = [{"actionId": "x", "label": "x", "extras": {"k": "v"}}]
check(any("extras" in e for e in errors_of(t2)), "control: rowActions[].extras is rejected at the floor (not declared there)")
t3 = copy.deepcopy(next(w for w in widgets if w["kind"] == "Flex"))
t3["spec"]["widgetDataTemplate"][0]["forPath"] = "undeclared"
check(bool(errors_of(t3)), "control: a widgetDataTemplate forPath outside widgetData is rejected")
t4 = copy.deepcopy(next(w for w in widgets if w["kind"] == "Statistic"))
t4["spec"]["widgetData"]["valueStyle"] = {"undeclared": "x"}
check(bool(errors_of(t4)), "control: an undeclared nested field is rejected")

# ---- widgets that read an extra declare it in keyExtras ------------------------------------------------
reads = [w for w in widgets if re.search(r"\.extras\b|\bextras\.", json.dumps(w["spec"].get("widgetDataTemplate") or []))]
unset = [w["metadata"]["name"] for w in reads if not w["spec"].get("keyExtras")]
check(not unset, f"every widget that reads an extra declares spec.keyExtras ({len(reads)} read one)")
planted = {"kind": "Form", "apiVersion": f"{GROUP}/v1beta1", "metadata": {"name": "p"},
           "spec": {"widgetDataTemplate": [{"forPath": "initialValues", "expression": "${ .extras.name }"}]}}
check(bool(re.search(r"\.extras\b", json.dumps(planted["spec"]["widgetDataTemplate"])) and not planted["spec"].get("keyExtras")),
      "control: the extras detector flags a widget that reads one without keyExtras")

print()
if fails:
    print(f"{len(fails)} check(s) failed"); sys.exit(1)
print("all portal checks passed")
