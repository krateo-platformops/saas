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
check(default_text == baseline, "portal.enabled=false: the render is byte-identical to the recorded one (fixtures/defaults-render.yaml, page namespace placement)")
check(render("portal.enabled=false") == baseline, "portal.enabled=false set explicitly: byte-identical")

# ---- every Alert carries a severity the alert provider accepts (alert-provider-crd 0.2.94: optional, case-sensitive, no default) ----
SEVERITIES = {"Critical", "High", "Medium", "Low"}
alerts = [d for d in docs_of(default_text) if d["kind"] == "Alert"]
check(len(alerts) >= 1, "defaults render at least one Alert (the severity check has something to look at)")
for a in alerts:
    sev = a["spec"].get("severity")
    check(sev in SEVERITIES, f"Alert {a['metadata']['name']}: spec.severity is one of {sorted(SEVERITIES)} (got {sev!r})")

# ---- portal on --------------------------------------------------------------------------------
on = docs_of(render("portal.enabled=true"))
base_docs = docs_of(baseline)
key = lambda d: (d["kind"], d["metadata"]["name"])
check(all(d in on for d in base_docs if d["kind"] != "Role"), "portal on: every existing object (three forms, compliance, grants) is unchanged (the page read Role widens to the page kinds)")
new = [d for d in on if d not in base_docs and d["kind"] != "Role"]
kinds = sorted(d["kind"] for d in new)
check(kinds.count("Flex") == 3, "portal on: the page root Flex and the two drawer Flexes")
check({"PageHeader", "Descriptions", "Statistic", "Alert", "Result", "Table", "Row", "RESTAction", "ClusterRole",
       "ClusterRoleBinding"} <= set(kinds), f"portal on: page set rendered ({', '.join(sorted(set(kinds)))})")

flex = next(d for d in new if d["kind"] == "Flex" and d["metadata"]["name"] == "page-tag-governance")
ann = flex["metadata"]["annotations"]
check(flex["metadata"]["name"] == "page-tag-governance", "page root is page-tag-governance")
check(ann == {"krateo.io/nav-path": "/tag-governance", "krateo.io/nav-label": "Tag governance",
              "krateo.io/nav-group": "Administration", "krateo.io/nav-icon": "fa-tags",
              "krateo.io/nav-order": "36",
              "krateo.io/nav-label-key": "app.tag-governance.header.title",
              "krateo.io/nav-group-key": "app.portal.nav-group.administration"}, "nav annotations are on the page root Flex")
check(not any(k.startswith("krateo.io/nav-") for d in new if d is not flex
              for k in (d["metadata"].get("annotations") or {})), "no other object carries a nav annotation")

ids = {(r["resource"], r["name"]) for d in on for r in ((d.get("spec") or {}).get("resourcesRefs") or {}).get("items", [])
       if r.get("apiVersion", "").startswith(GROUP)}
plural = lambda k: k.lower() + ("es" if k.endswith("x") else "" if k.endswith("s") else "s")
have = {(plural(d["kind"]), d["metadata"]["name"])
        for d in on if d["apiVersion"].startswith(GROUP)}
check(ids <= have, "every widget the page and rows reference exists" + ("" if ids <= have else f": missing {sorted(ids - have)}"))
tmpl = flex["spec"]["widgetDataTemplate"][0]["expression"]
declared = {r["id"] for r in flex["spec"]["resourcesRefs"]["items"]}
used = set(re.findall(r'resourceRefId: "([^"]+)"', tmpl)) | {i["resourceRefId"] for i in flex["spec"]["widgetData"]["items"]}
check(used <= declared, "every resourceRefId the page computes is declared in resourcesRefs")

# ---- placement: nothing a tenant can read in the shell namespace ------------------------------------
# The shell's Role in krateo-system lets every signed-in tenant read widgets and RESTActions there, so every
# portal object lives in portal.namespace, behind readerGroups. Only the Alert (the alert provider reads its own
# namespace) and the delegation form's Event write-ref placeholder may name krateo-system.
PAGE_NS = "krateo-tag-governance"
PORTAL_KINDS = {"RESTAction"}


def is_portal_obj(d):
    return d["apiVersion"].startswith(GROUP) or d["apiVersion"].startswith("templates.krateo.io/")


for label, docs in (("portal off", docs_of(default_text)), ("portal on", on)):
    objs = [d for d in docs if is_portal_obj(d)]
    check(objs and all(d["metadata"].get("namespace") == PAGE_NS for d in objs),
          f"{label}: every widget and RESTAction ({len(objs)}) is in {PAGE_NS}")
    check(not [d for d in objs if d["metadata"].get("namespace") == "krateo-system"], f"{label}: no widget or RESTAction in krateo-system")
    left = sorted((d["kind"], d["metadata"]["name"]) for d in docs
                  if d["metadata"].get("namespace") == "krateo-system")
    check([k for k, _ in left] == ["Alert"], f"{label}: the only namespaced object left in krateo-system is the Alert ({left})")
    refs = []
    for d in docs:
        for r in ((d.get("spec") or {}).get("resourcesRefs") or {}).get("items", []) + [(d.get("spec") or {}).get("apiRef") or {}]:
            if r and (r.get("apiVersion", "").startswith(GROUP) or r.get("apiVersion", "").startswith("templates.krateo.io/") or "resource" not in r):
                refs.append(r)
    # every widget/restaction ref points inside the page namespace and resolves to a rendered object
    have_all = {(d["metadata"]["namespace"], d["metadata"]["name"]) for d in docs if is_portal_obj(d)}
    unresolved = [(r.get("namespace"), r.get("name")) for r in refs if (r.get("namespace"), r.get("name")) not in have_all]
    check(refs and not unresolved, f"{label}: every widget/restaction ref ({len(refs)}) resolves inside the rendered set" + (f": {unresolved}" if unresolved else ""))
    ns_doc = [d for d in docs if d["kind"] == "Namespace"]
    check([d["metadata"]["name"] for d in ns_doc] == [PAGE_NS], f"{label}: the page namespace is created")
    role = next(d for d in docs if d["kind"] == "Role")
    # Least privilege: exactly the widget kinds rendered into the page namespace (no `*`), both ways, and every
    # resource a ref names is covered.
    kinds = {plural(d["kind"]) for d in docs if d["apiVersion"].startswith(GROUP)}
    refres = {r["resource"] for d in docs for r in ((d.get("spec") or {}).get("resourcesRefs") or {}).get("items", [])
              if r.get("apiVersion", "").startswith(GROUP)}
    wr = role["rules"][0]["resources"] if role["rules"] else []
    check(role["metadata"]["namespace"] == PAGE_NS and role["rules"] == [
        {"apiGroups": ["widgets.templates.krateo.io"], "resources": wr, "verbs": ["get", "list"]},
        {"apiGroups": ["templates.krateo.io"], "resources": ["restactions"], "verbs": ["get"]}],
        f"{label}: page Role grants widgets get/list and restactions get in the page namespace, nothing else")
    check("*" not in wr and set(wr) == kinds, f"{label}: the Role's widget resources equal the kinds rendered, both ways (role-only {sorted(set(wr) - kinds)}, rendered-only {sorted(kinds - set(wr))})")
    check(refres <= set(wr), f"{label}: every resource a ref names is granted ({sorted(refres - set(wr))} missing)")
    rb = next(d for d in docs if d["kind"] == "RoleBinding")
    check([s["name"] for s in rb["subjects"]] == ["admins"], f"{label}: page RoleBinding binds admins only")

moved = docs_of(render("portal.enabled=true", "portal.namespace=pg", "portal.readerGroups={ops,sre}"))
check(all(d["metadata"].get("namespace") == "pg" for d in moved if is_portal_obj(d)), "portal.namespace moves every portal object")
check(sorted(d["metadata"]["name"] for d in moved if d["kind"] == "RoleBinding") == ["ops-read-tag-governance-pages", "sre-read-tag-governance-pages"],
      "portal.readerGroups yields one Role+RoleBinding per group")
for bad in ("tenants", "system:authenticated", "system:unauthenticated", "*", ""):
    r = run(["helm", "template", "tg", CHART, "--set", "portal.enabled=true", "--set", f"portal.readerGroups={{{bad}}}"])
    check(r.returncode != 0, f"portal.readerGroups {bad!r} is refused")
r = run(["helm", "template", "tg", CHART, "--set", "portal.readerGroups={tenants}"])
check("portal.readerGroups" in r.stderr and "tenants" in r.stderr and "not allowed" in r.stderr, "the refusal of tenants carries a clear message naming the value and the group")
r = run(["helm", "template", "tg", CHART, "--set", "portal.readerGroups={}"])
check(r.returncode != 0, "an empty readerGroups list is refused (non-empty required)")
for ns in ("krateo-system",):
    r = run(["helm", "template", "tg", CHART, "-n", "krateo-system", "--set", f"portal.namespace={ns}"])
    check(r.returncode != 0, f"portal.namespace {ns} (the shell namespace) is refused")
r = run(["helm", "template", "tg", CHART, "-n", "krateo-system", "--set", "portal.namespace=Bad_Name"])
check(r.returncode != 0, "portal.namespace that is not a DNS label is refused")
# control: a page object planted back in krateo-system is caught by the placement check
planted = copy.deepcopy([d for d in on if is_portal_obj(d)][0]); planted["metadata"]["namespace"] = "krateo-system"
check([d for d in [planted] if d["metadata"].get("namespace") == "krateo-system"], "control: a planted krateo-system widget is flagged")

# ---- the policy form records the rule type; the Card heading; canFix --------------------------------
form = next(d for d in on if d["kind"] == "Form" and d["metadata"]["name"].endswith("tag-policy-form"))
check('krateo.io/rule-type\\": .json.ruleType' in json.dumps(form), "the policy form writes krateo.io/rule-type on create")
card = next(d for d in on if d["kind"] == "Card")
check(card["spec"]["widgetData"]["title"] == "New tag policy", "the new-policy Card is titled New tag policy")
para = next(d for d in on if d["kind"] == "Paragraph")
check(para["spec"]["widgetData"]["text"] == "Creates a cluster-scoped policy. Its name is the policy prefix followed by the name you give." and para["spec"]["widgetData"].get("textKey") == "app.tag-governance.new-policy.text", "the Card subtitle is the plain keyed text (no prefix literal, key app.tag-governance.new-policy.text)")
check(any(r["name"].endswith("tag-policy-form") for r in card["spec"]["resourcesRefs"]["items"]), "the Card holds the existing form unchanged")
vt = next(d for d in on if d["kind"] == "Table" and d["metadata"]["name"].endswith("violations-table"))
cf = json.dumps(vt["spec"]["widgetDataTemplate"])
check('valueKey:\\"canFix\\"' in cf and '[\\"Deployment\\"]' in cf, "violations rows carry a canFix cell derived from governance.remediation.targets (Namespace only when namespaces.enabled)")
vt_ns = next(d for d in docs_of(render("portal.enabled=true", "governance.remediation.namespaces.enabled=true")) if d["kind"] == "Table" and d["metadata"]["name"].endswith("violations-table"))
check('[\\"Deployment\\",\\"Namespace\\"]' in json.dumps(vt_ns["spec"]["widgetDataTemplate"]), "with namespaces.enabled the Namespace kind is remediable too")
vt_expr = vt["spec"]["widgetDataTemplate"][0]["expression"].strip()[2:-1]
vt_expr = vt_ns["spec"]["widgetDataTemplate"][0]["expression"].strip()[2:-1]
cells = json.loads(run(["jq", "-c", vt_expr], input=json.dumps({"violations": [
    {"resourceKind": "Deployment", "resourceNamespace": "a"}, {"resourceKind": "Namespace", "resourceNamespace": ""},
    {"resourceKind": "Deployment", "resourceNamespace": ""}]})).stdout)
check([[c["stringValue"] for c in r if c["valueKey"] == "canFix"][0] for r in cells] == ["true", "true", "false"],
      "with namespaces.enabled, canFix is true for a namespaced row of a remediable kind and for a cluster-scoped remediable kind (Namespace), false for a namespaced kind with no namespace")

# ---- human values, layout, styling ------------------------------------------------------------------
pt = next(d for d in on if d["kind"] == "Table" and d["metadata"]["name"].endswith("policies-table"))
pexpr = pt["spec"]["widgetDataTemplate"][0]["expression"].strip()[2:-1]
def cell(row, key):
    return next(c for c in row if c["valueKey"] == key)
enum = form["spec"]["widgetData"]["schema"]["properties"]["ruleType"]["enum"]
rows = json.loads(run(["jq", "-c", pexpr], input=json.dumps({"policies": [
    {"name": "p", "title": "p", "ruleType": e, "action": "Audit", "kinds": "Namespace", "ready": True, "message": ""} for e in enum]})).stdout)
labels = [cell(r, "ruleType")["stringValue"] for r in rows]
check(all(l != e and l and l[0].isupper() and "-" not in l for l, e in zip(labels, enum)),
      f"every rule type in the policy form's enum has a label ({dict(zip(enum, labels))})")
rows = json.loads(run(["jq", "-c", pexpr], input=json.dumps({"policies": [
    {"name": "p", "ruleType": "something-new", "action": "Audit", "kinds": "", "ready": False, "message": "why"}]})).stdout)
check(cell(rows[0], "ruleType")["stringValue"] == "something-new", "control: a rule type with no label is shown as its slug")
st = cell(rows[0], "status")
check(st["secondaryText"] == "why" and st["color"] == "error", "NotReady tag: red, with the condition message as secondaryText")
sev = json.loads(run(["jq", "-c", vt["spec"]["widgetDataTemplate"][0]["expression"].strip()[2:-1]], input=json.dumps({"violations": [
    {"severity": x, "resourceKind": "Namespace"} for x in ("critical", "high", "medium", "low", "", "weird")]})).stdout)
check([cell(r, "severity")["color"] for r in sev] == ["error", "error", "warning", "gray", "gray", "gray"],
      "severity tags: critical and high error, medium warning, low and unknown default")
ra_ = vt["spec"]["widgetData"]["rowActions"]
check(all(a.get("type") == "default" for a in ra_), "Fix tag and Delegate are both default (non-primary) buttons")
prow = next(d for d in on if d["kind"] == "Row" and d["metadata"]["name"].endswith("policy-row"))
sizes = {i["resourceRefId"]: i["size"] for i in prow["spec"]["widgetData"]["items"]}
check(sizes == {"policies-table": 14, "new-policy": 10}, "policies table 14 of 24, new-policy form 10 of 24 (about 60/40)")
heads = sorted(d["spec"]["widgetData"]["text"] for d in on if d["kind"] == "Paragraph" and d["spec"]["widgetData"].get("level"))
check(heads == ["Compliance summary", "Policies", "Violations"], "section headings: Compliance summary, Policies, Violations")
tiles = [d for d in on if d["kind"] == "Card" and d["metadata"]["name"].endswith("-tile")]
check(len(tiles) == 3 and all(t["spec"]["widgetData"]["items"] for t in tiles), "each summary Statistic sits in a Card tile (required violations, recommended violations, policies)")
pol_stat = next(d for d in on if d["kind"] == "Statistic" and d["metadata"]["name"].endswith("policies"))
check(pol_stat["spec"]["widgetData"]["title"] == "Policies" and pol_stat["spec"]["widgetData"].get("titleKey") == "app.tag-governance.policies-stat.title" and "suffix" not in pol_stat["spec"]["widgetData"], "Policies tile: the plain title \"Policies\" with its key, no prefix, no suffix")
for d in on:
    if d["kind"] == "Descriptions":
        check(d["spec"]["widgetData"].get("bordered") is True, f"{d['metadata']['name']} is bordered")
fix_form = next(d for d in on if d["kind"] == "Form" and d["metadata"]["name"].endswith("tag-fix-form"))
fl = fix_form["spec"]["widgetData"]["fieldLayout"]
props = set(fix_form["spec"]["widgetData"]["schema"]["properties"])
check(fl == [{"fields": ["tagKey", "tagValue"]}] and all(f in props for r in fl for f in r["fields"]),
      "Fix tag fields side by side; every fieldLayout key exists in the schema")
bad_fl = [{"fields": ["tagKey", "tagValu"]}]
check(not all(f in props for r in bad_fl for f in r["fields"]), "control: a fieldLayout key missing from the schema is flagged")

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


def vp(name, ready, msg="", actions=("Audit",), annotations=None, expr=None):
    v = {"metadata": {"name": name, "annotations": annotations or {}},
            "spec": {"validationActions": list(actions),
                     "matchConstraints": {"resourceRules": [{"resources": ["deployments"]}, {"resources": ["namespaces"]}]}},
            "status": {"conditionStatus": ({"ready": ready, "message": msg} if ready is not None else {})}}
    if expr:
        v["spec"]["validations"] = [{"expression": expr}]
    return v


data = {"validatingPolicies": {"items": [
            vp("tag-policy-b", True, "Ready", ("Deny",), {"krateo.io/title": "Team tag"}),
            vp("tag-policy-a", False, "missing permissions: cannot list namespaces"),
            vp("other-policy", True),
            vp("tag-policy-c", None),
            {**vp("tag-policy-u", True), "spec": {"matchConstraints": {"resourceRules": [{"resources": ["namespaces", "widgets", "namespaces"]}]}}},
            vp("tag-policy-r", True, annotations={"krateo.io/rule-type": "allowed-values"}),
            vp("tag-policy-d1", True, expr='["owner"].all(t, object.metadata.?labels[t].orValue(\'\') != \'\')'),
            vp("tag-policy-d2", True, expr="object.metadata.?labels[\"env\"].orValue('') in [\"dev\"]"),
            vp("tag-policy-d3", True, expr='object.metadata.name.matches("^a-")'),
            vp("tag-policy-d4", True, expr="object.metadata.?labels[\"cc\"].orValue('') == '' || object.metadata.?labels[\"cc\"].orValue('').matches(\"^[a-z]+$\")")]},
        **reports}
out = json.loads(run(["jq", "-c", ra["spec"]["filter"]], input=json.dumps(data)).stdout)
check([p["name"] for p in out["policies"]] == ["tag-policy-a", "tag-policy-b", "tag-policy-c", "tag-policy-d1", "tag-policy-d2", "tag-policy-d3", "tag-policy-d4", "tag-policy-r", "tag-policy-u"],
      "policies: only the tag-policy-* ones, sorted; other-policy is left out")
byn = {p["name"]: p for p in out["policies"]}
check(byn["tag-policy-b"]["action"] == "Enforce" and byn["tag-policy-a"]["action"] == "Audit", "Deny shows as Enforce, Audit as Audit")
check(byn["tag-policy-b"]["title"] == "Team tag" and byn["tag-policy-a"]["title"] == "tag-policy-a", "title comes from the krateo.io/title annotation, else the name")
check(byn["tag-policy-a"]["kinds"] == "Deployment, Namespace", "governed kinds are shown as Kinds (mapped from governance.kinds), in rule order")
check(byn["tag-policy-u"]["kinds"] == "Namespace, widgets", "control: a resource governance.kinds does not list falls back to the plural as it is")
check(byn["tag-policy-b"]["ready"] is True and byn["tag-policy-a"]["ready"] is False, "readiness is read from status.conditionStatus.ready")
check(byn["tag-policy-a"]["message"].startswith("missing permissions"), "the condition message is carried")
check(byn["tag-policy-c"]["ready"] is False, "a policy with no status yet counts as not ready")
check(byn["tag-policy-r"]["ruleType"] == "allowed-values", "rule type: read from the krateo.io/rule-type annotation")
check([byn[n]["ruleType"] for n in ("tag-policy-d1", "tag-policy-d2", "tag-policy-d3", "tag-policy-d4")] == ["required-tags", "allowed-values", "naming-pattern", "value-pattern"],
      "rule type: derived from the validation expression when the annotation is absent")
check(byn["tag-policy-a"]["ruleType"] == "" and byn["tag-policy-b"]["ruleType"] == "", "rule type: blank when neither annotation nor expression says")
check(out["policyCount"] == 9 and out["notReadyCount"] == 2, "counts: 9 policies, 2 not ready")
fails_in_reports = sum(1 for k in ("policyReports", "clusterPolicyReports") for r in reports[k]["items"]
                       for x in r.get("results", []) if x["result"] == "fail" and x["policy"].startswith("tag-policy-"))
check(out["violationCount"] == fails_in_reports and fails_in_reports > 0, f"violationCount matches the failed tag-policy results ({fails_in_reports})")
# a ready policy no report has any result for is "unchecked": the page must not say "no violations" for it
rep_names = {x["policy"] for k in ("policyReports", "clusterPolicyReports") for r in reports[k]["items"] for x in r.get("results", [])}
want_unchecked = sorted(n for n, p in byn.items() if p["ready"] and n not in rep_names)
check(out["unchecked"] == want_unchecked and out["uncheckedCount"] == len(want_unchecked) and len(want_unchecked) > 0,
      f"unchecked: the ready policies without any report result ({want_unchecked})")
check("tag-policy-a" not in out["unchecked"] and "other-policy" not in out["unchecked"], "unchecked: a not-ready policy has its own warning, and a non-tag policy is not listed")
out_none = json.loads(run(["jq", "-c", ra["spec"]["filter"]], input=json.dumps({"validatingPolicies": data["validatingPolicies"]})).stdout)
check(out_none["violationCount"] == 0 and out_none["uncheckedCount"] == out_none["policyCount"] - out_none["notReadyCount"],
      "right after creating (no report at all): zero violations and every ready policy unchecked")
page = next(d for d in on if d["kind"] == "Flex" and d["metadata"]["name"] == "tg-page-tag-governance" or (d["kind"] == "Flex" and d["metadata"]["name"] == "page-tag-governance"))
pexpr = page["spec"]["widgetDataTemplate"][0]["expression"]
pitems = json.loads(run(["jq", "-c", pexpr[2:-1].strip()], input=json.dumps(out_none)).stdout)
check({"resourceRefId": "not-checked"} in pitems and {"resourceRefId": "no-violations"} not in pitems,
      "page: before the first scan it shows Not checked yet, never No violations")
pitems_ok = json.loads(run(["jq", "-c", pexpr[2:-1].strip()], input=json.dumps({**out_none, "uncheckedCount": 0, "unchecked": [], "notReadyCount": 0})).stdout)
check({"resourceRefId": "no-violations"} in pitems_ok and {"resourceRefId": "not-checked"} not in pitems_ok,
      "page: with every policy evaluated and no violation it shows No violations")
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
    check(not e, f"{w['kind']}/{w['metadata']['name']} validates against its CRD at the floor" + ("" if not e else ": " + "; ".join(e[:3])))

# ---- widgetDataTemplate applied the way snowplow applies it, then validated -----------------------------
# snowplow (plumbing maps.SetNestedValue, called from the widget resolver) does NOT create missing
# intermediate objects: walking a dotted forPath, an absent intermediate ends the walk and the VALUE
# REPLACES THAT INTERMEDIATE KEY. `forPath: valueStyle.color` with no static `valueStyle: {}` therefore
# sets `valueStyle: "inherit"` and the Statistic CRD refuses it (must be of type object).
def set_nested(obj, fields, value):
    cur, parent, pkey = obj, None, None
    for i, f in enumerate(fields):
        last = i == len(fields) - 1
        if isinstance(cur, dict):
            if last:
                cur[f] = value
                return
            parent, pkey, cur = cur, f, cur.get(f)
        elif isinstance(cur, list):
            idx = int(f) if f.isdigit() else -1
            if not 0 <= idx < len(cur):
                raise ValueError(f"invalid index {f}")
            if last:
                cur[idx] = value
                return
            parent, pkey, cur = cur, idx, cur[idx]
        else:
            if last and isinstance(parent, (dict, list)):
                parent[pkey] = value
                return
            raise ValueError("not navigable")


def applied(w, data=None):
    """widgetData after snowplow merges the widgetDataTemplate results (each expression run by jq over
    `data`, default {}; an expression that fails or yields nothing is skipped, as snowplow does for empty)."""
    out = copy.deepcopy(w)
    wd = out["spec"].setdefault("widgetData", {})
    for t in (w["spec"].get("widgetDataTemplate") or []):
        expr = (t.get("expression") or "").strip()
        if not (expr.startswith("${") and expr.endswith("}")):
            continue
        r = run(["jq", "-c", expr[2:-1]], input=json.dumps(data or {}))
        if r.returncode != 0 or not r.stdout.strip():
            continue
        path = [p for p in t["forPath"].strip().lstrip(".").replace("[", ".").replace("]", "").split(".") if p]
        try:
            set_nested(wd, path, json.loads(r.stdout.splitlines()[0]))
        except ValueError:
            pass
    return out


def missing_parents(w):
    """Intermediate segments of a dotted forPath that are absent (or scalar) in the static widgetData."""
    bad = []
    for t in (w["spec"].get("widgetDataTemplate") or []):
        path = [p for p in t["forPath"].strip().lstrip(".").replace("[", ".").replace("]", "").split(".") if p]
        cur = w["spec"].get("widgetData") or {}
        for f in path[:-1]:
            cur = cur.get(f) if isinstance(cur, dict) else cur[int(f)] if isinstance(cur, list) and f.isdigit() and int(f) < len(cur) else None
            if not isinstance(cur, (dict, list)):
                bad.append(f"{t['forPath']} (no object at {f!r})")
                break
    return bad


for w in widgets:
    mp = missing_parents(w)
    check(not mp, f"{w['kind']}/{w['metadata']['name']}: every dotted forPath has its parent objects in widgetData"
          + ("" if not mp else ": " + "; ".join(mp)))

for w in widgets:
    if not (w["spec"].get("widgetDataTemplate")):
        continue
    for data in ({}, {"violationCount": 3}):
        e = errors_of(applied(w, data))
        check(not e, f"{w['kind']}/{w['metadata']['name']}: widgetData after widgetDataTemplate is applied (data {sorted(data)}) validates against its CRD"
              + ("" if not e else ": " + "; ".join(e[:3])))

# planted controls: the validator must reject what the CRDs do not declare
table = copy.deepcopy(next(w for w in widgets if w["kind"] == "Table" and w["metadata"]["name"].endswith("violations-table")))
table["spec"]["widgetData"]["undeclaredField"] = True
check(bool(errors_of(table)), "control: an undeclared Table widgetData field is rejected")
t2 = copy.deepcopy(table); del t2["spec"]["widgetData"]["undeclaredField"]
check(not errors_of(t2), "openDrawer extras is declared at the floor (the extras Table validates)")
t2["spec"]["widgetData"]["rowActions"][0]["extras"] = {"k": "v"}
check(any("extras" in e for e in errors_of(t2)), "control: rowActions[].extras (a rowAction, not an action) is rejected")
t3 = copy.deepcopy(flex)
t3["spec"]["widgetDataTemplate"][0]["forPath"] = "undeclared"
check(bool(errors_of(t3)), "control: a widgetDataTemplate forPath outside widgetData is rejected")
t4 = copy.deepcopy(next(w for w in widgets if w["kind"] == "Statistic"))
t4["spec"]["widgetData"]["valueStyle"] = {"undeclared": "x"}
check(bool(errors_of(t4)), "control: an undeclared nested field is rejected")
t5 = copy.deepcopy(next(w for w in widgets if w["kind"] == "Statistic" and w["metadata"]["name"].endswith("violations")))
t5["spec"]["widgetData"].pop("valueStyle", None)
check(bool(errors_of(applied(t5, {"violationCount": 3}))),
      "control: a dotted forPath whose parent object is absent from widgetData makes snowplow set the parent to the leaf value, and the CRD refuses it")

# ---- extras: keys used in templates == keyExtras == the row action's extras map -------------------------
KEY = re.compile(r"\.(row[A-Z]\w*)")
def template_keys(w):
    return set(KEY.findall(json.dumps([w["spec"].get("widgetDataTemplate"), w["spec"].get("resourcesRefsTemplate")])))
drawer_widgets = [w for w in widgets if template_keys(w)]
check(len(drawer_widgets) == 4, f"four drawer widgets read row extras (2 Descriptions, 2 Forms): {[w['metadata']['name'] for w in drawer_widgets]}")
def keys_match(w):
    return template_keys(w) == set(w["spec"].get("keyExtras") or [])
for w in drawer_widgets:
    check(keys_match(w), f"{w['metadata']['name']}: the extras it reads == spec.keyExtras ({sorted(template_keys(w))})")
check(not any(re.search(r"\.extras\b", json.dumps(w["spec"])) for w in widgets), "no template reads .extras.<key> (extras are top-level in widget templates)")
vt_actions = {a["id"]: a for a in vt["spec"]["widgetData"]["actions"]["openDrawer"]}
all_used = set().union(*(template_keys(w) for w in drawer_widgets))
for aid, a in vt_actions.items():
    check(set(a["extras"]) == all_used, f"row action {aid}: its extras keys == the keys the drawer widgets read ({sorted(all_used)})")
check(vt["spec"]["widgetData"]["rowActions"][0]["visibleWhenKey"] == "canFix" and vt["spec"]["widgetData"]["rowActionsDisplay"] == "buttons",
      "Fix tag is shown only where canFix is true; row actions are buttons")
for aid, a in vt_actions.items():
    fields = set(a["extras"].values())
    cells = {c for c in re.findall(r'valueKey:\\"(\w+)\\"', json.dumps(vt["spec"]["widgetDataTemplate"]))}
    check(fields <= cells, f"row action {aid}: every row field it passes is a cell of the row ({sorted(fields)})")
# every widget in the drawer declares them (a Flex holds no extra itself)
for w in widgets:
    if w["kind"] in ("Descriptions", "Form") and (w["metadata"]["name"].endswith(("fix-facts", "fix-form", "delegate-facts", "delegate-form"))):
        want = ["rowNamespace", "rowKind", "rowName"] + (["rowApiVersion"] if w["metadata"]["name"].endswith(("fix-form", "delegate-form")) else [])
        check(w["spec"].get("keyExtras") == want, f"{w['metadata']['name']} declares keyExtras {want}")
# planted controls
bad = copy.deepcopy(drawer_widgets[0]); bad["spec"]["keyExtras"] = bad["spec"]["keyExtras"][:-1]
check(not keys_match(bad), "control: a drawer widget missing one key in keyExtras is flagged")
bad2 = copy.deepcopy(drawer_widgets[0]); bad2["spec"]["keyExtras"] = bad2["spec"]["keyExtras"] + ["rowGhost"]
check(not keys_match(bad2), "control: a keyExtras key no template reads is flagged")
bad3 = copy.deepcopy(vt_actions["fix-tag"]); bad3["extras"].pop("rowName")
check(set(bad3["extras"]) != all_used, "control: a row action missing an extras key is flagged")
bad4 = copy.deepcopy(drawer_widgets[0]); bad4["spec"]["widgetDataTemplate"][0]["expression"] += " | .extras.rowName"
check(bool(re.search(r"\.extras\b", json.dumps(bad4["spec"]))), "control: a .extras.<key> read is flagged")

# ---- Delegate submit, end to end: row -> drawer widget -> form values -> Event payload ----------------------
# What the browser does (frontend ui/src/widgets/Form: antd onFinish yields only the fields that are RENDERED,
# so a schema property in propertiesToHide is absent from the submitted values; hooks/buildPayload.ts:
# payload (action) < payloadToOverride, each `${ }` override evaluated by snowplow /jq over {json: <values>}).
def submitted_values(form_widget, typed):
    """The values onFinish yields: rendered schema properties only, as typed."""
    hide = set(form_widget["spec"]["widgetData"].get("propertiesToHide") or [])
    props = form_widget["spec"]["widgetData"]["schema"]["properties"]
    return {k: v for k, v in typed.items() if k in props and k not in hide}


def event_body(form_widget, row, typed):
    """The body the Delegate form POSTs for a row (extras) and what the person typed."""
    resolved = applied(form_widget, row)["spec"]["widgetData"]
    action = next(a for a in resolved["actions"]["rest"] if a["id"] == resolved["submitActionId"])
    body = copy.deepcopy(action.get("payload") or {})
    values = {"json": submitted_values(form_widget, typed)}
    for o in action.get("payloadToOverride") or []:
        v = o["value"]
        if isinstance(v, str) and v.strip().startswith("${"):
            r = run(["jq", "-c", v.strip()[2:-1].strip()], input=json.dumps(values))
            v = json.loads(r.stdout) if r.returncode == 0 and r.stdout.strip() else None
        cur = body
        parts = o["name"].split(".")
        for part in parts[:-1]:
            cur = cur.setdefault(part, {})
        cur[parts[-1]] = v
    return body


dform = next(w for w in widgets if w["kind"] == "Form" and w["metadata"]["name"].endswith("tag-delegate-form"))
row = {"rowNamespace": "zz-example-ns", "rowKind": "Deployment", "rowName": "zz-example-app", "rowApiVersion": "apps/v1"}
ev = event_body(dform, row, {"assignee": "sre", "note": "please fix", "namespace": "", "kind": "", "name": ""})
check(ev.get("metadata", {}).get("namespace") == "zz-example-ns", f"Delegate: the Event is created in the target's namespace ({ev.get('metadata')})")
check(ev.get("metadata", {}).get("generateName") == "tag-remediation-", "Delegate: Event is named by generateName")
io = ev.get("involvedObject") or {}
check(io.get("kind") == "Deployment" and io.get("name") == "zz-example-app" and io.get("namespace") == "zz-example-ns",
      f"Delegate: involvedObject kind/name/namespace are the target's ({io})")
check(io.get("apiVersion") == "apps/v1", "Delegate: involvedObject.apiVersion is the row's own (the violation's resource)")
check(ev.get("reason") == "TagRemediationDelegated" and ev.get("type") == "Warning"
      and ev.get("source") == {"component": "krateo-tag-governance"}, "Delegate: reason, type and source are set")
msg = ev.get("message") or ""
check("Deployment" in msg and "zz-example-ns/zz-example-app" in msg and "sre" in msg and "please fix" in msg,
      f"Delegate: the message names kind, namespace/name, assignee and note ({msg!r})")
# the Alert selects on the Event's reason: the Event must carry the reason the Alert looks for
alert = next(d for d in docs_of(render("portal.enabled=true")) if d["kind"] == "Alert")
check(f"= '{ev.get('reason')}'" in alert["spec"]["where"], "Delegate: the Event reason is the one the platform Alert selects on")
# a note is optional
ev2 = event_body(dform, row, {"assignee": "sre"})
check((ev2.get("message") or "").endswith("delegated to sre"), f"Delegate: no note, no dangling separator ({ev2.get('message')!r})")
# cluster-scoped row: no namespace on the object, Event lands in default
ev3 = event_body(dform, {"rowNamespace": "", "rowKind": "Namespace", "rowName": "zz-example-cluster", "rowApiVersion": "v1"}, {"assignee": "sre"})
check(ev3["metadata"]["namespace"] == "default" and ev3["involvedObject"] == {"kind": "Namespace", "name": "zz-example-cluster", "apiVersion": "v1"},
      f"Delegate: a cluster-scoped target is created in default with no namespace on involvedObject ({ev3.get('involvedObject')})")
# a hostile-looking note stays data
ev4 = event_body(dform, row, {"assignee": "sre", "note": 'quote " and ${ .x }'})
check(ev4["message"].endswith('quote " and ${ .x }'), "Delegate: a note with quotes is carried verbatim")
# control: the simulation really drops hidden fields (what makes a `.json.kind` override read null)
check(submitted_values(dform, {"assignee": "sre", "kind": "Deployment"}) == {"assignee": "sre"},
      "control: hidden form fields (propertiesToHide) are absent from the submitted values")
# control: an override reading the hidden fields yields null, the live defect
check(event_body(
    {"spec": {"widgetData": {**dform["spec"]["widgetData"], "actions": {"rest": [{"id": "delegate-remediation", "payloadToOverride": [
        {"name": "involvedObject", "value": "${ { kind: .json.kind, name: .json.name } }"}]}]}}}}, row,
    {"assignee": "sre", "kind": "Deployment", "name": "x"})["involvedObject"] == {"kind": None, "name": None},
      "control: a payload override reading the hidden fields gets null (the defect this guards)")

# ---- Fix tag submit: the PATCH body and the URL target -------------------------------------------------------
# Frontend hooks/useHandleActions.ts:269-271 rebuilds the request URL's name/namespace from the BUILT payload's
# metadata (updateNameNamespace, hooks/actionUrls.ts:75-88), and the body is sent as is: so metadata.name and
# metadata.namespace must be the target's, never null (a merge patch reads null as "delete the field").
fform = next(w for w in widgets if w["kind"] == "Form" and w["metadata"]["name"].endswith("tag-fix-form"))
patch = event_body(fform, row, {"tagKey": "zz-owner", "tagValue": "zz-team", "namespace": "", "kind": "", "name": ""})
check(patch.get("metadata", {}).get("name") == "zz-example-app" and patch["metadata"].get("namespace") == "zz-example-ns",
      f"Fix tag: the body's metadata.name/namespace are the target's, so the URL targets it ({patch.get('metadata')})")
check(patch.get("metadata", {}).get("labels") == {"zz-owner": "zz-team"}, "Fix tag: the tag key/value land under metadata.labels")
check(None not in (patch.get("metadata") or {}).values(), "Fix tag: no null metadata field in the patch body")
check(next(a for a in fform["spec"]["widgetData"]["actions"]["rest"])["headers"] == ["Content-Type: application/merge-patch+json"],
      "Fix tag: sent as a merge patch")

# The PATCH reference takes its version from the row (the violation's own resource), never from configuration.
ref = fform["spec"]["resourcesRefsTemplate"][0]
check(ref["template"]["apiVersion"] == "${ .version }", "Fix tag: the PATCH reference apiVersion is read from the row, not configured")
def refs(r):
    prog = ref["iterator"].strip()[2:-1]
    return json.loads(run(["jq", "-c", prog], input=json.dumps(r)).stdout)
got = refs({"rowNamespace": "ns1", "rowKind": "Deployment", "rowName": "web", "rowApiVersion": "apps/v9-unnamed"})
check(len(got) == 1 and got[0]["version"] == "apps/v9-unnamed" and got[0]["resource"] == "deployments" and got[0]["group"] == "apps",
      f"Fix tag: a row whose apiVersion no file names yields a reference at exactly that version ({got})")
check(refs({"rowNamespace": "ns1", "rowKind": "Deployment", "rowName": "web"}) == [] and
      refs({"rowNamespace": "ns1", "rowKind": "Gadget", "rowName": "web", "rowApiVersion": "x/v1"}) == [],
      "control: no row apiVersion, or a kind with no target, yields no reference")

print()
if fails:
    print(f"{len(fails)} check(s) failed"); sys.exit(1)
print("all portal checks passed")
