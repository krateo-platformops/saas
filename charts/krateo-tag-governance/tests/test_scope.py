#!/usr/bin/env python3
"""Tag-policy scope and requirement level: the policy form's own jq (the chart's rendered payloadToOverride) and
the compliance filter, run with jq. No cluster needed (tests/e2e-scope-kind.sh proves the behaviour on Kyverno).

  1. scope all (and no scope at all) renders exactly what it did before: matchConstraints holds resourceRules only;
  2. scope tenants renders a namespaceSelector on the tenant label (a chart value);
  3. scope chosen renders kubernetes.io/metadata.name In [list]; an empty list is refused;
  4. a recommended policy never denies, whatever the action; a required Enforce policy denies;
  5. the policy carries its scope and requirement as annotations, defaults all and required;
  6. the compliance filter gives each violation its policy's scope and requirement (an older policy: all, required)
     and an `area` (a Namespace is its own area);
  7. the scope picker RESTAction lists the tenant-labelled namespaces; the form fills its enum from it;
  8. the page: scope and requirement columns, filters over the violations table, Fix tag offered on a Namespace;
  9. planted controls: a form whose scope is ignored, and a filter that drops scope, are caught by the same checks.
Requires: helm, jq, python3 + PyYAML.
"""
import copy, json, os, subprocess, sys
import yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
fails = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        fails.append(msg)


def render(*sets):
    args = ["helm", "template", "tg", CHART, "-n", "krateo-system"]
    for s in sets:
        args += ["--set", s]
    r = subprocess.run(args, capture_output=True, text=True)
    if r.returncode != 0:
        print(r.stderr); sys.exit(1)
    return [d for d in yaml.safe_load_all(r.stdout) if d]


def jq(program, data, raw_error=False):
    r = subprocess.run(["jq", "-c", program], input=json.dumps(data), capture_output=True, text=True)
    if raw_error:
        return r
    if r.returncode != 0:
        print(r.stderr); sys.exit(1)
    return json.loads(r.stdout)


def unwrap(expr):
    assert expr.startswith("${") and expr.endswith("}")
    return expr[2:-1]


def form_of(docs):
    return next(d for d in docs if d["kind"] == "Form" and d["metadata"]["name"].endswith("-tag-policy-form"))


def overrides(form):
    return {o["name"]: unwrap(o["value"]) for o in form["spec"]["widgetData"]["actions"]["rest"][0]["payloadToOverride"]}


def gen(ov, **json_in):
    base = {"name": "t", "ruleType": "required-tags", "tags": ["cost-center"], "action": "Audit", "matchKinds": ["Namespace", "Deployment"]}
    base.update(json_in)
    inp = {"json": base}
    spec = jq(ov["spec"], inp)
    meta = jq(ov["metadata"], inp)
    return meta, spec


docs = render()
form = form_of(docs)
ov = overrides(form)

# 1. scope all
for label, extra in (("scope all", {"scope": "all"}), ("no scope field", {})):
    meta, spec = gen(ov, **extra)
    check(list(spec["matchConstraints"]) == ["resourceRules"], f"{label}: matchConstraints holds resourceRules only (as before)")
    check(len(spec["matchConstraints"]["resourceRules"]) == 2, f"{label}: both kinds are governed")

# 2. tenants
meta, spec = gen(ov, scope="tenants")
check(spec["matchConstraints"].get("namespaceSelector") == {"matchLabels": {"krateo.io/tenant": "true"}}, "scope tenants: namespaceSelector on krateo.io/tenant=true")
docs2 = render("governance.scope.tenantLabel.key=example.org/area", "governance.scope.tenantLabel.value=customer")
meta2, spec2 = gen(overrides(form_of(docs2)), scope="tenants")
check(spec2["matchConstraints"]["namespaceSelector"] == {"matchLabels": {"example.org/area": "customer"}}, "scope tenants: the label is the chart value, not a constant")

# 3. chosen
meta, spec = gen(ov, scope="chosen", scopeNamespaces=["team-a", "team-b"])
check(spec["matchConstraints"]["namespaceSelector"] == {"matchExpressions": [{"key": "kubernetes.io/metadata.name", "operator": "In", "values": ["team-a", "team-b"]}]}, "scope chosen: metadata.name In the chosen list")
r = jq(ov["spec"], {"json": {"name": "t", "ruleType": "required-tags", "tags": ["a"], "action": "Audit", "matchKinds": ["Namespace"], "scope": "chosen", "scopeNamespaces": []}}, raw_error=True)
check(r.returncode != 0 and "Choose at least one namespace" in r.stderr, "scope chosen with no namespace is refused, with a message")
r = jq(ov["spec"], {"json": {"name": "t", "ruleType": "required-tags", "tags": ["a"], "action": "Audit", "matchKinds": ["Namespace"], "scope": "everything"}}, raw_error=True)
check(r.returncode != 0 and "Unknown scope" in r.stderr, "an unknown scope is refused")
meta, spec = gen(ov, scope="chosen", scopeNamespaces=['x"; true; "'])
check(spec["matchConstraints"]["namespaceSelector"]["matchExpressions"][0]["values"] == ['x"; true; "'], "a quote in a namespace name stays data (no expression injection)")

# 3b. platform keys cannot be tag keys on Namespaces (Apply tag would always be refused); Deployments may use them
def tagrule(ovx, **kw):
    inp = {"json": {"name": "t", "ruleType": "required-tags", "tags": ["cost-center"], "action": "Audit", "matchKinds": ["Namespace"], **kw}}
    return jq(ovx["spec"], inp, raw_error=True)


for key in ("krateo.io/tenant", "pod-security.kubernetes.io/enforce", "node.kubernetes.io/x", "Krateo.IO/Tenant", "foo.k8s.io/x", "team.krateo.io/y", "authn.krateo.io/principal"):
    r = tagrule(ov, tags=["cost-center", key])
    check(r.returncode != 0 and "belong to the platform" in r.stderr and key in r.stderr, f"a tag policy on Namespaces naming {key} is refused, with the reason")
r = tagrule(ov, ruleType="allowed-values", tagKey="krateo.io/tenant", allowedValues=["a"])
check(r.returncode != 0, "allowed-values with a platform tagKey is refused")
r = tagrule(ov, tags=["app.kubernetes.io/name"], matchKinds=["Deployment"])
check(r.returncode == 0, "the same kind of key on a Deployment-only policy is fine (Apply tag on a Namespace is not involved)")
r = tagrule(ov, tags=["cost-center", "environment", "owner"])
check(r.returncode == 0, "ordinary tag keys are fine")
ovt = overrides(form_of(render("governance.scope.tenantLabel.key=area", "governance.scope.tenantLabel.value=x")))
r = tagrule(ovt, tags=["Area"])
check(r.returncode != 0 and "Area" in r.stderr, "an unprefixed tenant label key is refused, whatever its case")
ovx = overrides(form_of(render("governance.namespaceGuard.neverAllowedKeys={Billing-Id}")))
r = tagrule(ovx, tags=["billing-id"])
check(r.returncode != 0, "neverAllowedKeys extends the list (case-insensitive)")

# 4. requirement level and action
_, s = gen(ov, action="Enforce", severity="required"); check(s["validationActions"] == ["Deny"], "required + Enforce denies")
_, s = gen(ov, action="Enforce", severity="recommended"); check(s["validationActions"] == ["Audit"], "recommended + Enforce still only audits (a recommendation never blocks)")
_, s = gen(ov, action="Enforce"); check(s["validationActions"] == ["Deny"], "no severity field + Enforce denies (as before)")
_, s = gen(ov, action="Audit", severity="required"); check(s["validationActions"] == ["Audit"], "required + Audit audits")

# 5. annotations
m, _ = gen(ov)
a = m["annotations"]
check(a["krateo.io/tag-scope"] == "all" and a["krateo.io/tag-severity"] == "required", "defaults: scope all, requirement required")
check(a["policies.kyverno.io/severity"] == "high", "required policies carry the Kyverno severity high")
m, _ = gen(ov, scope="tenants", severity="recommended")
a = m["annotations"]
check(a["krateo.io/tag-scope"] == "tenants" and a["krateo.io/tag-severity"] == "recommended" and a["policies.kyverno.io/severity"] == "low", "scope and recommended are recorded on the policy")
check(a["krateo.io/rule-type"] == "required-tags" and "krateo.io/title" in a, "the existing annotations are kept")
check(m["labels"] == {"krateo.io/tag-policy": "true"}, "the existing label is kept")

# 7. scope picker
ra = next(d for d in docs if d["kind"] == "RESTAction" and d["metadata"]["name"].endswith("-tag-scope-namespaces"))
check(ra["spec"]["api"][0]["path"] == "/api/v1/namespaces?labelSelector=krateo.io%2Ftenant%3Dtrue", "scope picker lists namespaces by the tenant label")
out = jq(ra["spec"]["filter"].strip(), {"tenantNamespaces": {"items": [{"metadata": {"name": "b"}}, {"metadata": {"name": "a"}}]}})
check(out == {"namespaces": ["a", "b"]}, "scope picker returns the names, sorted")
fill = next(t for t in form["spec"]["widgetDataTemplate"] if t["forPath"] == "schema.properties.scopeNamespaces.items.enum")
check(jq(unwrap(fill["expression"]), {"namespaces": ["a", "b"]}) == ["a", "b"], "the form fills the namespace choices from the picker")
check(form["spec"]["apiRef"]["name"] == ra["metadata"]["name"], "the form reads the picker RESTAction")

# 6. compliance filter
comp = next(d for d in docs if d["kind"] == "RESTAction" and d["metadata"]["name"].endswith("-tag-compliance"))
filt = comp["spec"]["filter"]


def report(ns, kind, name, policy, cluster=False):
    return {"metadata": {} if cluster else {"namespace": ns}, "scope": {"kind": kind, "name": name, **({} if cluster else {"namespace": ns})},
            "results": [{"policy": policy, "result": "fail", "message": "m"}]}


data = {
    "policyReports": {"items": [report("cust-a", "Deployment", "web", "tag-policy-tenants"), report("cust-a", "Deployment", "old", "tag-policy-legacy")]},
    "clusterPolicyReports": {"items": [report("", "Namespace", "cust-a", "tag-policy-tenants", cluster=True)]},
    "validatingPolicies": {"items": [
        {"metadata": {"name": "tag-policy-tenants", "annotations": {"krateo.io/tag-scope": "tenants", "krateo.io/tag-severity": "recommended"}}},
        {"metadata": {"name": "tag-policy-legacy"}}]},
}
v = {(x["resourceKind"], x["resourceName"]): x for x in jq(filt, data)["violations"]}
check(v[("Deployment", "web")]["scope"] == "tenants" and v[("Deployment", "web")]["requirement"] == "recommended", "a violation carries its policy's scope and requirement")
check(v[("Deployment", "old")]["scope"] == "all" and v[("Deployment", "old")]["requirement"] == "required", "a policy made before scope existed reads as all and required")
check(v[("Namespace", "cust-a")]["area"] == "cust-a" and v[("Namespace", "cust-a")]["resourceNamespace"] == "", "a Namespace is its own area; its resourceNamespace stays empty (cluster-scoped)")
check(v[("Deployment", "web")]["area"] == "cust-a", "a Deployment's area is its namespace")
data2 = copy.deepcopy(data); del data2["validatingPolicies"]
check(all(x["scope"] == "all" and x["requirement"] == "required" for x in jq(filt, data2)["violations"]), "when policies cannot be read every violation reads as all and required (nothing is hidden)")

# 8. page (portal on)
pdocs = render("portal.enabled=true", "governance.remediation.namespaces.enabled=true")  # Fix tag on a Namespace is the opt-in
byname = {(d["kind"], d["metadata"]["name"]): d for d in pdocs}
vt = byname[("Table", "tg-tag-governance-violations-table")]
cols = [c["valueKey"] for c in vt["spec"]["widgetData"]["columns"]]
check("scope" in cols and "requirement" in cols, "the violations table has Scope and Requirement columns")
check(vt["spec"]["widgetData"]["prefix"] == "tg-tag-violations", "the violations table shares a filter prefix")
flt = byname[("Filters", "tg-tag-governance-filters")]
check(flt["spec"]["widgetData"]["prefix"] == vt["spec"]["widgetData"]["prefix"], "the filters share the table's prefix")
names = {byname[("Select", n)]["spec"]["widgetData"]["name"] for n in ("tg-tag-governance-filter-scope", "tg-tag-governance-filter-namespace")}
check(names == {"scope", "resourceNamespace"}, "the two filters act on the scope and namespace columns")
ns_opts = byname[("Select", "tg-tag-governance-filter-namespace")]["spec"]["widgetDataTemplate"][0]["expression"]
check(jq(unwrap(ns_opts), {"violations": [{"area": "b"}, {"area": "a"}, {"area": ""}, {"area": "a"}]}) == [{"value": "a", "label": "a"}, {"value": "b", "label": "b"}], "the namespace filter offers each area once, sorted, without the empty one")
page = byname[("Flex", "page-tag-governance")]
check("filters" in page["spec"]["widgetData"]["allowedResources"], "the page allows the Filters widget")
items = jq(unwrap(page["spec"]["widgetDataTemplate"][0]["expression"]), {"policyCount": 1, "violationCount": 2})
ids = [i["resourceRefId"] for i in items]
check(ids.index("filters") + 1 == ids.index("violations"), "the filters sit directly above the violations table")
cells = next(t for t in vt["spec"]["widgetDataTemplate"] if t["forPath"] == "dataSource")["expression"]
rows = jq(unwrap(cells), {"violations": [
    {"policy": "p", "resourceKind": "Namespace", "resourceName": "cust-a", "resourceNamespace": "", "area": "cust-a", "scope": "tenants", "requirement": "required"},
    {"policy": "p", "resourceKind": "Deployment", "resourceName": "web", "resourceNamespace": "cust-a", "area": "cust-a"}]})
cell = lambda row, k: next(c for c in row if c["valueKey"] == k)
check(cell(rows[0], "resourceNamespace")["stringValue"] == "cust-a", "a Namespace row shows its own name as the area")
check(cell(rows[0], "canFix")["stringValue"] == "true", "Fix tag is offered on a Namespace row (a cluster-scoped target)")
check(cell(rows[0], "rawNamespace")["stringValue"] == "", "...and the row's raw namespace stays empty, so the patch has no namespace")
check(cell(rows[0], "scope")["stringValue"] == "Tenants only" and cell(rows[1], "scope")["stringValue"] == "All namespaces", "scope shows in words, default All namespaces")
fix = byname[("Form", "tg-tag-fix-form")]
tmpl = fix["spec"]["resourcesRefsTemplate"][0]["iterator"]
ref = jq(unwrap(tmpl), {"rowNamespace": "", "rowKind": "Namespace", "rowName": "cust-a", "rowApiVersion": "v1"})
check(len(ref) == 1 and ref[0]["resource"] == "namespaces" and ref[0]["ns"] == "", "Fix tag on a Namespace resolves a namespaces PATCH reference with no namespace")
ref = jq(unwrap(tmpl), {"rowNamespace": "", "rowKind": "Deployment", "rowName": "web", "rowApiVersion": "apps/v1"})
check(ref == [], "a namespaced kind with no namespace still resolves nothing")
body = next(t for t in fix["spec"]["widgetDataTemplate"] if t["forPath"] == "actions.rest[0].payload")["expression"]
check(jq(unwrap(body), {"rowNamespace": "", "rowKind": "Namespace", "rowName": "cust-a"}) == {"metadata": {"name": "cust-a"}}, "the Namespace patch body names the Namespace only")
check(jq(unwrap(body), {"rowNamespace": "team", "rowKind": "Deployment", "rowName": "web"}) == {"metadata": {"name": "web", "namespace": "team"}}, "a Deployment patch body is unchanged")

# 4b. the form says why Enforce is not selectable for a recommended policy
wd = form["spec"]["widgetData"]
props = wd["schema"]["properties"]
check(list(props).index("severity") < list(props).index("action"), "the form asks the requirement level before the action")
check(props["actionRecommended"]["enum"] == ["Audit"] and "never blocks" in props["actionRecommended"]["description"], "a recommended policy's only action is Audit, and the form says why")
dd = {d["name"]: d["dependsOn"] for d in wd["displayingDependencies"]}
want = lambda v: {"name": "severity", "conditionType": "value", "value": {"type": "string", "stringValue": v}}
check(dd.get("action") == want("required") and dd.get("actionRecommended") == want("recommended"), "Audit/Enforce shows for required, the Audit-only field for recommended")
rt = lambda v: {"name": "ruleType", "conditionType": "value", "value": {"type": "string", "stringValue": v}}
check(dd == {"action": want("required"), "actionRecommended": want("recommended"), "tags": rt("required-tags"), "allowedValues": rt("allowed-values")}, "the form shows the tag list only for required-tags and the allowed values only for allowed-values, and nothing else is conditional")
check(props["action"]["enum"] == ["Audit", "Enforce"], "a required policy may be Audit or Enforce")

# 4c. the counters at the top show required and recommended separately
pol = next(d for d in render("portal.enabled=true") if d["kind"] == "RESTAction" and d["metadata"]["name"].endswith("-tag-policies"))
reports = {"policyReports": {"items": [{"metadata": {"namespace": "n"}, "results": [
    {"policy": "tag-policy-a", "result": "fail"}, {"policy": "tag-policy-a", "result": "fail"}, {"policy": "tag-policy-b", "result": "fail"},
    {"policy": "tag-policy-b", "result": "pass"}, {"policy": "other", "result": "fail"}]}]},
    "clusterPolicyReports": {"items": []},
    "validatingPolicies": {"items": [{"metadata": {"name": "tag-policy-a"}}, {"metadata": {"name": "tag-policy-b", "annotations": {"krateo.io/tag-severity": "recommended"}}}]}}
out = jq(pol["spec"]["filter"], reports)
check((out["violationCount"], out["requiredViolationCount"], out["recommendedViolationCount"]) == (3, 2, 1), "counters: 3 violations, 2 required and 1 recommended (other policies and passes not counted)")
pdocs_ = render("portal.enabled=true")
stat = {d["metadata"]["name"]: d for d in pdocs_ if d["kind"] == "Statistic"}
check(jq(unwrap(stat["tg-tag-governance-violations"]["spec"]["widgetDataTemplate"][0]["expression"]), out) == 2, "the Required violations tile shows the required count")
check(jq(unwrap(stat["tg-tag-governance-violations-recommended"]["spec"]["widgetDataTemplate"][0]["expression"]), out) == 1, "the Recommended violations tile shows the recommended count")
check(jq(unwrap(stat["tg-tag-governance-violations"]["spec"]["widgetDataTemplate"][1]["expression"]), {"requiredViolationCount": 0}) == "inherit", "no required violation: the tile is not red, even when recommended ones exist")

# 4d. the demo rule: Tenants only, required, Audit, key cost-center
m, sp = gen(ov, name="cost-center", scope="tenants", severity="required", action="Audit", tags=["cost-center"])
check(m["name"] == "tag-policy-cost-center", "demo rule: the policy is named tag-policy-cost-center")
check(sp["validationActions"] == ["Audit"] and sp["matchConstraints"]["namespaceSelector"] == {"matchLabels": {"krateo.io/tenant": "true"}}
      and "cost-center" in sp["validations"][0]["expression"], "demo rule: Tenants only, required, Audit, key cost-center")

# 4f. the default violation message names the keys
m1 = gen(ov, tags=["cost-center"])[1]["validations"][0]["message"]
check(m1 == "cost-center tag is missing", f"default message, one key: {m1!r}")
m2 = gen(ov, tags=["cost-center", "owner"])[1]["validations"][0]["message"]
check(m2 == "Required tags are missing: cost-center, owner.", f"default message, several keys: {m2!r}")
m3 = gen(ov, ruleType="allowed-values", tagKey="environment", allowedValues=["dev", "prod"])[1]["validations"][0]["message"]
check(m3 == "The environment tag must be one of: dev, prod.", f"default message, allowed values: {m3!r}")
m4 = gen(ov, ruleType="value-pattern", tagKey="cost-center", pattern="^[a-z]+$")[1]["validations"][0]["message"]
check(m4 == "The cost-center tag value must match ^[a-z]+$", f"default message, value pattern: {m4!r}")
check(gen(ov, tags=["a"], message="own text")[1]["validations"][0]["message"] == "own text", "a message the person typed is kept as it is")

# 9. planted controls: the same checks must fail on a form that ignores scope, and a filter that drops scope
ov_bad = dict(ov)
ov_bad["spec"] = ov["spec"].replace("+ $selector", "")
_, spec_bad = gen(ov_bad, scope="tenants")
check(spec_bad["matchConstraints"].get("namespaceSelector") is None, "planted: a form that ignores the scope renders no namespaceSelector, which the scope checks above would reject")
bad_filt = filt.replace("scope: ($policyMeta[.policy].scope // \"all\"),", "")
check("scope" not in jq(bad_filt, data)["violations"][0], "planted: a filter without the scope field is visible to the checks above")

print(f"\n{len(fails)} failure(s)")
sys.exit(1 if fails else 0)
