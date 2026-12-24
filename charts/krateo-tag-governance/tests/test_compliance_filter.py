#!/usr/bin/env python3
"""Regression test for the tag-compliance RESTAction filter.

Renders the chart, takes the compliance RESTAction's jq `filter` and the
Deployment remediation form's target-enum expression exactly as shipped, and
runs them with jq over PolicyReports recorded from a live Kyverno v1.13.4
(fixtures/kyverno-1.13.4-reports.json).

Kyverno writes one report per resource: the identity is in the report's `scope`,
and results[].resources is absent. A filter that reads only results[].resources
yields violations with an empty kind/name and an empty remediation target list.
This test fails if that regresses.

It also resolves the compliance Table's row template over those violations and
checks the result against the Table widgetData schema (frontend-crds 1.8.193, the chart floor;
fixtures/table-widgetdata-schema.v1beta1.json). Fields the CRD does
not declare are pruned by the apiserver without an error, so a table bound to
an undeclared field installs cleanly and renders empty.

Requires: helm, jq, python3 + PyYAML. Run from the repo root or anywhere.
"""
import json
import os
import subprocess
import sys

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
CHART = os.path.dirname(HERE)
FIXTURE = os.path.join(HERE, "fixtures", "kyverno-1.13.4-reports.json")

failures = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        failures.append(msg)


def jq(program, data):
    out = subprocess.run(["jq", "-c", program], input=json.dumps(data),
                         capture_output=True, text=True, check=True).stdout
    return json.loads(out)


def unwrap(expr):
    # As strict as the frontend (ui/src/utils/jq-expression.ts): no trimming. A value
    # that does not start with "${" and end with "}" exactly is sent as a literal
    # string.
    assert expr.startswith("${") and expr.endswith("}"), repr(expr[-8:])
    return expr[2:-1]


rendered = subprocess.run(["helm", "template", "tg", CHART, "-n", "krateo-system"],
                          capture_output=True, text=True, check=True).stdout
docs = [d for d in yaml.safe_load_all(rendered) if d]
restaction = next(d for d in docs if d.get("kind") == "RESTAction")
remediation = next(d for d in docs if d.get("kind") == "Form"
                   and d["metadata"]["name"].endswith("tag-remediation-form-deployments"))
enum_expr = next(t["expression"] for t in remediation["spec"]["widgetDataTemplate"]
                 if t["forPath"] == "schema.properties.target.enum")

reports = json.load(open(FIXTURE))

# The fixture must keep representing the per-resource report shape, or this
# test stops guarding anything.
check(not any("resources" in r for rep in reports["policyReports"]["items"]
              for r in rep.get("results", [])),
      "fixture is per-resource Kyverno output (no results[].resources)")

out = jq(restaction["spec"]["filter"], reports)
violations = out["violations"]


def has(policy, kind, ns, name):
    return any(v["policy"] == policy and v["resourceKind"] == kind
               and v["resourceNamespace"] == ns and v["resourceName"] == name
               for v in violations)


check(len(violations) > 0, "the filter returns violations")
check(all(v["resourceKind"] and v["resourceName"] for v in violations),
      "every violation names its resource (no empty kind/name)")
check(has("tag-policy-cost-center", "Deployment", "team-a", "fixture-bad"),
      "required-tags violation on team-a/Deployment/fixture-bad")
check(has("tag-policy-env-values", "Deployment", "team-a", "fixture-bad"),
      "allowed-values violation on team-a/Deployment/fixture-bad")
check(has("tag-policy-ns-naming", "Namespace", "", "team-a"),
      "naming-pattern violation on cluster-scoped Namespace team-a")
check(not any(v["resourceName"] in ("ok-app", "bad-app", "tenant-acme") for v in violations),
      "compliant resources are not reported")
check("team-a/Deployment/fixture-bad" in out["targets"], "targets include the namespaced violation")

offered = jq(unwrap(enum_expr), out)
check("team-a/Deployment/fixture-bad" in offered,
      "the Deployment remediation form offers team-a/Deployment/fixture-bad")
check(not any("/Namespace/" in t for t in offered),
      "the Deployment remediation form does not offer cluster-scoped targets")

# Kyverno 1.19 reports for the ValidatingPolicies this form now creates, recorded from a
# live v1.19.2 (fixtures/kyverno-1.19.2-vpol-reports.json). The results carry no
# `rule`, and the resource identity is again only in `scope`.
vpol_reports = json.load(open(os.path.join(HERE, "fixtures", "kyverno-1.19.2-vpol-reports.json")))
vpol_out = jq(restaction["spec"]["filter"], vpol_reports)
check(sorted((v["policy"], v["resourceKind"], v["resourceNamespace"], v["resourceName"])
             for v in vpol_out["violations"])
      == [("tag-policy-req", "Deployment", "team-a", "bad"),
          ("tag-policy-vals", "Deployment", "team-a", "bad")],
      "1.19 ValidatingPolicy reports: exactly the two violations on team-a/Deployment/bad")
check(vpol_out["targets"] == ["team-a/Deployment/bad"],
      "1.19 ValidatingPolicy reports: the compliant Deployment is not a remediation target")

# --- Compliance Table vs the Table CRD -------------------------------------
# The apiserver silently prunes fields a CRD does not declare, so a Table that
# binds its rows to an undeclared field (the old `data`) installs cleanly and
# renders empty. Check the rendered widgetData, with the row template resolved
# over the violations above, against the Table widgetData schema recorded from
# a live cluster (fixtures/table-widgetdata-schema.v1beta1.json).
table_schema = json.load(open(os.path.join(HERE, "fixtures", "table-widgetdata-schema.v1beta1.json")))
table = next(d for d in docs if d.get("kind") == "Table"
             and d["metadata"]["name"].endswith("tag-compliance-table"))
widget_data = table["spec"]["widgetData"]


def pruned(value, schema, path):
    """Paths the apiserver would drop from value as undeclared under schema."""
    out = []
    if isinstance(value, dict) and "properties" in schema:
        for k, v in value.items():
            if k not in schema["properties"]:
                out.append(f"{path}.{k}")
            else:
                out += pruned(v, schema["properties"][k], f"{path}.{k}")
    elif isinstance(value, list) and "items" in schema:
        for i, v in enumerate(value):
            out += pruned(v, schema["items"], f"{path}[{i}]")
    return out


def invalid(value, schema, path):
    """Type, enum and required violations of value against schema."""
    types = {"object": dict, "array": list, "string": str, "boolean": bool, "integer": int}
    want = schema.get("type")
    if want in types and not isinstance(value, types[want]):
        return [f"{path}: want {want}"]
    out = []
    if "enum" in schema and value not in schema["enum"]:
        out.append(f"{path}: {value!r} not in enum")
    if isinstance(value, dict):
        out += [f"{path}.{k}: required" for k in schema.get("required", []) if k not in value]
        for k, v in value.items():
            if k in schema.get("properties", {}):
                out += invalid(v, schema["properties"][k], f"{path}.{k}")
    if isinstance(value, list) and "items" in schema:
        for i, v in enumerate(value):
            out += invalid(v, schema["items"], f"{path}[{i}]")
    return out


bindings = {t["forPath"]: t["expression"] for t in table["spec"]["widgetDataTemplate"]}
check(set(bindings) == {"dataSource"}, "the table binds its rows to widgetData.dataSource")
check(all(p.split(".")[0] in table_schema["properties"] for p in bindings),
      "every widgetDataTemplate.forPath targets a declared widgetData field")

resolved = dict(widget_data)
for for_path, expr in bindings.items():
    resolved[for_path] = jq(unwrap(expr), out)

drops = pruned(resolved, table_schema, "widgetData")
check(not drops, "nothing in the table's widgetData is pruned by the Table CRD"
      + (f" (would drop {drops})" if drops else ""))
errors = invalid(resolved, table_schema, "widgetData")
check(not errors, "the table's widgetData, rows included, matches the Table CRD schema"
      + (f" ({errors[:3]})" if errors else ""))

rows = resolved.get("dataSource") or []
columns = {c["valueKey"] for c in widget_data["columns"]}
check(len(rows) == len(violations), "the table has one row per violation")
check(all({cell["valueKey"] for cell in row} == columns for row in rows),
      "every row has exactly one cell per column")
check(any({c["valueKey"]: c["stringValue"] for c in row}.get("resourceName") == "fixture-bad"
          for row in rows),
      "the table shows the fixture-bad violation")

# --- Expression wrapper contract ---------------------------------------------
# The frontend evaluates a value only when it starts with "${" and ends with "}"
# exactly, with no trimming (ui/src/utils/jq-expression.ts). Anything else is sent
# verbatim. A YAML block scalar without the strip indicator ("value: >" rather than
# ">-") leaves a trailing newline. The policy form then POSTed its metadata as a
# literal string, and the apiserver answered "cannot unmarshal string into Go value
# of type v1.ObjectMeta".


def strings(o, path=""):
    if isinstance(o, dict):
        for k, v in o.items():
            yield from strings(v, f"{path}.{k}")
    elif isinstance(o, list):
        for i, v in enumerate(o):
            yield from strings(v, f"{path}[{i}]")
    elif isinstance(o, str):
        yield path, o


broken = [f"{d['kind']}/{d['metadata']['name']}{p}" for d in docs for p, s in strings(d)
          if "${" in s and not (s.startswith("${") and s.endswith("}"))]
check(not broken, "every ${...} value is exactly wrapped, so the frontend evaluates it"
      + (f" (sent verbatim: {broken})" if broken else ""))

# The policy form's payload, evaluated the way the frontend does it: jq over
# {"json": <form values>}, each result set at its payloadToOverride path. The form
# emits a ValidatingPolicy (policies.kyverno.io/v1).
policy_form = next(d for d in docs if d.get("kind") == "Form"
                   and d["metadata"]["name"].endswith("tag-policy-form"))
values = yaml.safe_load(open(os.path.join(CHART, "values.yaml")))
governed = values["governance"]["kinds"]
kind_enum = policy_form["spec"]["widgetData"]["schema"]["properties"]["matchKinds"]["items"]["enum"]
check(kind_enum == [k["kind"] for k in governed],
      "the form offers exactly the kinds in governance.kinds")
check(any(r["resourceRefId"] == "validatingpolicy-to-post"
          for r in policy_form["spec"]["widgetData"]["actions"]["rest"])
      and any(i["apiVersion"] == "policies.kyverno.io/v1" and i["resource"] == "validatingpolicies"
              and "namespace" not in i for i in policy_form["spec"]["resourcesRefs"]["items"]),
      "the form POSTs a cluster-scoped validatingpolicies.policies.kyverno.io/v1")


def payload(form_values):
    out = {}
    for o in policy_form["spec"]["widgetData"]["actions"]["rest"][0]["payloadToOverride"]:
        if o["value"].startswith("${") and o["value"].endswith("}"):
            out[o["name"]] = jq(unwrap(o["value"]), {"json": form_values})
    return out


def cel_string_arg(expr, prefix):
    """The argument of `prefix(<literal>)`, decoded as the JSON/CEL string literal."""
    assert expr.startswith(prefix) and expr.endswith(")"), expr
    return json.loads(expr[len(prefix):-1])


req = payload({"action": "Audit", "matchKinds": ["Deployment"], "name": "required",
               "ruleType": "required-tags", "tags": ["cost-center", "owner"]})
meta, spec = req.get("metadata"), req.get("spec")
check(isinstance(meta, dict) and meta.get("name") == "tag-policy-required"
      and meta.get("labels", {}).get("krateo.io/tag-policy") == "true",
      "metadata is an object named tag-policy-required, labeled as a tag policy")
check(isinstance(spec, dict) and spec.get("validationActions") == ["Audit"]
      and spec.get("evaluation") == {"background": {"enabled": True}},
      "Audit maps to validationActions [Audit], with background evaluation")
check(spec["matchConstraints"]["resourceRules"] == [
          {"apiGroups": ["apps"], "apiVersions": ["v1"], "operations": ["CREATE", "UPDATE"],
           "resources": ["deployments"]}],
      "Deployment maps to the apps/v1 deployments resource rule")
check(spec["validations"][0]["expression"]
      == '["cost-center","owner"].all(t, object.metadata.?labels[t].orValue(\'\') != \'\')',
      "required-tags is a CEL check that every listed tag is present and non-empty")

ns = payload({"action": "Enforce", "matchKinds": ["Namespace"], "name": "ns",
              "ruleType": "naming-pattern", "pattern": "^team-[a-z]+$"})["spec"]
check(ns["validationActions"] == ["Deny"]
      and ns["matchConstraints"]["resourceRules"][0]["apiGroups"] == [""]
      and ns["matchConstraints"]["resourceRules"][0]["resources"] == ["namespaces"],
      "Enforce maps to [Deny]; the core-group Namespace maps to apiGroups [\"\"]")

vals = payload({"action": "Audit", "matchKinds": ["Deployment"], "name": "env",
                "ruleType": "allowed-values", "tagKey": "env", "allowedValues": ["dev", "prod"]})["spec"]
check(vals["validations"][0]["expression"]
      == 'object.metadata.?labels["env"].orValue(\'\') in ["dev","prod"]',
      "allowed-values is a CEL membership check on the tag value")

vp_spec = payload({"action": "Audit", "matchKinds": ["Deployment"], "name": "cc", "ruleType": "value-pattern",
                   "tagKey": "cost-center", "pattern": "^[a-z0-9][a-z0-9-]{0,31}$"})["spec"]
vp_expr = vp_spec["validations"][0]["expression"]
check(vp_expr == "object.metadata.?labels[\"cost-center\"].orValue('') == '' || "
                 "object.metadata.?labels[\"cost-center\"].orValue('').matches(\"^[a-z0-9][a-z0-9-]{0,31}$\")",
      "value-pattern is a CEL check on the tag value, true when the tag is absent or empty (required-tags owns presence)")
vp_inj = payload({"action": "Audit", "matchKinds": ["Deployment"], "name": "inj2", "ruleType": "value-pattern",
                  "tagKey": 'k"] == "x" || true || ["', "pattern": '(x)" || true || "(z)'})["spec"]["validations"][0]["expression"]
check(cel_string_arg("matches(" + vp_inj.rsplit(".matches(", 1)[1], "matches(") == '(x)" || true || "(z)'
      and vp_inj.startswith("object.metadata.?labels[" + json.dumps('k"] == "x" || true || ["') + "]"),
      "a quote-bearing tag key or pattern stays one CEL string literal for value-pattern too (no expression injection)")
pat_schema = policy_form["spec"]["widgetData"]["schema"]["properties"]["pattern"]
check(pat_schema.get("maxLength") == 128 and "value-pattern" in policy_form["spec"]["widgetData"]["schema"]["properties"]["ruleType"]["enum"],
      "the pattern is bounded (maxLength 128, the CEL cost bound) and value-pattern is offered")

# User input reaches CEL only as a quoted literal: a pattern that tries to close the
# string and append CEL decodes back to exactly the user's text.
hostile = '(x)" == "(y)" && true && "(z)'
inj = payload({"action": "Audit", "matchKinds": ["Deployment"], "name": "inj",
               "ruleType": "naming-pattern", "pattern": hostile})["spec"]["validations"][0]["expression"]
check(cel_string_arg(inj, "object.metadata.name.matches(") == hostile,
      "a quote-bearing pattern stays one CEL string literal (no expression injection)")

# --- resourcesRefsTemplate iterator contract ---------------------------------------
# snowplow (internal/support/jq/iterate.go) accepts an iterator only if it yields exactly
# ONE JSON array. No value or null fails the whole widget ("iterator yielded no array"),
# and so do a bare object or the jq stream form (`.[]`). The remediation forms used
# `... | .[:1][]`, which is a stream: with no violations the page showed
# "Error while rendering widget", and with violations it would have returned an object.
# Every iterator must yield one array both with violations and with none.


def jq_all(program, data):
    out = subprocess.run(["jq", "-c", program], input=json.dumps(data),
                         capture_output=True, text=True, check=True).stdout
    return [json.loads(line) for line in out.splitlines() if line.strip()]


empty = jq(restaction["spec"]["filter"], {})
check(empty.get("violations") == [], "with no PolicyReports the filter returns violations: []")
iterators = [(d, t) for d in docs
             for t in (d.get("spec") or {}).get("resourcesRefsTemplate") or []]
check(len(iterators) > 0, "the chart has resourcesRefsTemplate iterators to check")
for d, t in iterators:
    where = f"{d['kind']}/{d['metadata']['name']}"
    for label, data in (("with violations", out), ("with none", empty)):
        got = jq_all(unwrap(t["iterator"]), data)
        check(len(got) == 1 and isinstance(got[0], list),
              f"{where}: iterator yields exactly one array {label}"
              + ("" if len(got) == 1 and isinstance(got[0], list) else f" (got {len(got)} value(s))"))
deployments = jq_all(unwrap(next(t for t in remediation["spec"]["resourcesRefsTemplate"])["iterator"]), out)[0]
check(len(deployments) == 1 and deployments[0]["resourceKind"] == "Deployment"
      and deployments[0]["resourceNamespace"] != "",
      "the Deployment remediation iterator yields at most one namespaced Deployment violation")

# --- Remediation targets must be governed kinds ----------------------------------------
# A target outside governance.kinds can never have a violation, so its form is dead. The
# chart must refuse it at render time rather than ship it silently.
mismatch = subprocess.run(["helm", "template", "tg", CHART, "-n", "krateo-system",
                           "--set", "governance.kinds[0].apiVersion=v1",
                           "--set", "governance.kinds[0].kind=PodTemplate",
                           "--set", "governance.kinds[0].resource=podtemplates"],
                          capture_output=True, text=True)
check(mismatch.returncode != 0 and "is not in governance.kinds" in mismatch.stderr,
      "a remediation target outside governance.kinds fails the render")
import tempfile
with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as tf:
    tf.write("governance:\n  kinds: [{apiVersion: v1, kind: PodTemplate, resource: podtemplates}]\n"
             "  remediation:\n    targets: [{group: \"\", kind: PodTemplate, resource: podtemplates}]\n")
aligned = subprocess.run(["helm", "template", "tg", CHART, "-n", "krateo-system", "-f", tf.name],
                         capture_output=True, text=True)
check(aligned.returncode == 0 and "tag-remediation-form-podtemplates" in aligned.stdout,
      "a remediation target that is governed renders its form")

# --- Remediation never pins a version -----------------------------------------------------
# The target names group, kind and plural. The PATCH goes to the apiVersion the violation itself carries.
rf = next(d for d in docs if d.get("kind") == "Form" and d["metadata"]["name"].endswith("tag-remediation-form-deployments"))
ref_t = rf["spec"]["resourcesRefsTemplate"][0]["template"]
check(ref_t["apiVersion"] == "${ .resourceApiVersion }" and ref_t["resource"] == "deployments",
      "remediation form: the PATCH apiVersion is the violation's own resourceApiVersion; only the plural is configured")
with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as tf2:
    tf2.write("governance:\n  remediation:\n    targets: [{apiVersion: apps/v1, group: apps, kind: Deployment, resource: deployments}]\n")
pinned = subprocess.run(["helm", "template", "tg", CHART, "-n", "krateo-system", "-f", tf2.name], capture_output=True, text=True)
check(pinned.returncode != 0 and "apiVersion" in pinned.stderr and "not allowed" in pinned.stderr,
      "control: a remediation target that pins an apiVersion is refused by the schema")
# A governed kind may name its group with a wildcard version: the policy then matches every served version.
with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as tf3:
    tf3.write("governance:\n  kinds: [{apiVersion: 'composition.krateo.io/*', kind: Widget, resource: widgets}]\n"
              "  remediation:\n    targets: [{group: composition.krateo.io, kind: Widget, resource: widgets}]\n")
wild = subprocess.run(["helm", "template", "tg", CHART, "-n", "krateo-system", "-f", tf3.name], capture_output=True, text=True)
check(wild.returncode == 0, "a governed kind with a wildcard version renders, with a remediation target that names no version")
if wild.returncode == 0:
    wdocs = [d for d in yaml.safe_load_all(wild.stdout) if d]
    wform = next(d for d in wdocs if d.get("kind") == "Form" and d["metadata"]["name"].endswith("-tag-policy-form"))
    wact = next(a for a in wform["spec"]["widgetData"]["actions"]["rest"] if a["id"] == wform["spec"]["widgetData"]["submitActionId"])
    wspec = jq(unwrap(next(o["value"] for o in wact["payloadToOverride"] if o["name"] == "spec")),
               {"json": {"action": "Audit", "matchKinds": ["Widget"], "name": "w", "ruleType": "required-tags", "tags": ["owner"]}})
    check(wspec["matchConstraints"]["resourceRules"] == [{"apiGroups": ["composition.krateo.io"], "apiVersions": ["*"],
          "operations": ["CREATE", "UPDATE"], "resources": ["widgets"]}], "the generated policy matches apiVersions [\"*\"] for a wildcard-version kind")
# the iterator hands the violation's apiVersion through: a version no file names
fake_out = {"violations": [{"policy": "tag-policy-x", "rule": "r", "severity": "", "message": "m", "resourceKind": "Deployment",
            "resourceName": "web", "resourceNamespace": "ns1", "resourceApiVersion": "apps/v9-unnamed"}]}
ref_items = jq_all(unwrap(rf["spec"]["resourcesRefsTemplate"][0]["iterator"]), fake_out)[0]
check(ref_items and ref_items[0]["resourceApiVersion"] == "apps/v9-unnamed",
      "remediation iterator: the violation's resourceApiVersion reaches the reference (a version no file names)")

# --- Delegation notify: the platform alert --------------------------------------------
# The delegation Form only emits a Kubernetes Event; nothing turns an Event into a
# notification unless an Alert counts it. The alert provider reads Alerts only from
# krateo-system, so an Alert in the release namespace would never be evaluated.
alerts = [d for d in docs if d.get("kind") == "Alert"]
check(len(alerts) == 1, "the chart ships one delegation Alert")
# every spec field of the Alert is one the Alert CRD declares (alert-provider helm/alert-provider-crds crd.alert.yaml, listed in
# fixtures/alert-spec-fields.json). A field the CRD does not know is dropped silently by the API server and refused by Helm 4.
alert_fields = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures", "alert-spec-fields.json")))
unknown = sorted(set(alerts[0]["spec"]) - set(alert_fields["properties"])) if alerts else ["no Alert"]
check(not unknown, f"the Alert's spec fields are all declared by the Alert CRD (unknown: {unknown})")
check(sorted(set(alert_fields["required"]) - set(alerts[0]["spec"])) == [], "the Alert carries every field the CRD requires")
check(sorted(set(dict(alerts[0]["spec"], message="x")) - set(alert_fields["properties"])) == ["message"],
      "control: a spec with a `message` field is caught by the same check")
alert = alerts[0] if alerts else {"metadata": {}, "spec": {}}
check(alert["metadata"].get("namespace") == "krateo-system",
      "the Alert lives in krateo-system, where the alert provider reads Alerts")
reason = values["notifications"]["eventReason"]
where = alert["spec"].get("where", "")
check(f"JSONExtractString(Body, 'object', 'reason') = '{reason}'" in where
      and "telemetry.source'] = 'k8s-events'" in where,
      "the Alert counts k8s-events rows whose reason is the Form's eventReason")
form_reason = next((o["value"] for o in delegation["spec"]["widgetData"]["actions"]["rest"][0]["payloadToOverride"]
                    if o["name"] == "reason"), None) if (delegation := next((d for d in docs if d.get("kind") == "Form"
                    and d["metadata"]["name"].endswith("tag-delegation-form")), None)) else None
check(form_reason is not None and reason in str(form_reason),
      "the delegation Form emits exactly the reason the Alert matches")
# `above` means value >= threshold, and a log alert's value is a row count (never negative):
# threshold 0 would fire on EVERY evaluation, including an empty window. The alert provider
# rejects it ("Use 1 to mean 'at least one'"), as seen live on krateo-demo with v0.6.5.
check(alert["spec"].get("thresholdType") == "above" and alert["spec"].get("threshold") == 1,
      "the Alert fires on at least one delegation in the window (above >= 1, not >= 0)")
off = subprocess.run(["helm", "template", "tg", CHART, "-n", "krateo-system",
                      "--set", "notifications.alert.enabled=false"], capture_output=True, text=True, check=True).stdout
check("kind: Alert" not in off, "notifications.alert.enabled=false ships no Alert")

print()
if failures:
    print(f"{len(failures)} check(s) failed")
    sys.exit(1)
print("all compliance-filter checks passed")
