#!/usr/bin/env python3
"""The optional translation key of a role's or capability's title (annotation krateo.io/title-key), run in CI.

The title stays what it was (annotation krateo.io/title, a literal); the key is a second, optional annotation. Cases, each with its control:
  1. no key given: no title-key annotation is rendered at all (the render is the one from before the option existed);
  2. a key given: the annotation is rendered beside the title, on capabilities, aggregating roles and the tenant reader role;
  3. a key that does not follow the scheme is refused by the chart's schema;
  4. the catalog RESTAction passes the key on, and the catalog Table puts it on the title cell as stringValueKey while the literal title
     stays in stringValue; an entry without a key has NO stringValueKey (its title still shows, as before);
  5. the overview RESTAction keeps the joined "title · name" of a custom role readable and adds title/titleKey only when a key exists.
Requires: helm, jq, python3 + PyYAML.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile

import yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
fails = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        fails.append(msg)


tmp = tempfile.mkdtemp()
shutil.copytree(CHART, os.path.join(tmp, "c"))
cf = os.path.join(tmp, "c", "Chart.yaml")
text = open(cf).read()
open(cf, "w").write(text.replace("CHART_VERSION", "0.0.0"))


def render(values=None, expect_ok=True):
    args = ["helm", "template", "cr", os.path.join(tmp, "c"), "-n", "krateo-system"]
    if values is not None:
        f = os.path.join(tmp, "v.yaml")
        yaml.safe_dump(values, open(f, "w"))
        args += ["-f", f]
    r = subprocess.run(args, capture_output=True, text=True)
    if not expect_ok:
        return r
    if r.returncode != 0:
        print(r.stderr)
        sys.exit(1)
    return [d for d in yaml.safe_load_all(r.stdout) if d]


def title_key(d):
    return (d["metadata"].get("annotations") or {}).get("krateo.io/title-key")


def jq(filter_text, data):
    r = subprocess.run(["jq", "-c", filter_text], input=json.dumps(data), capture_output=True, text=True)
    if r.returncode != 0:
        print(r.stderr)
        sys.exit(1)
    return json.loads(r.stdout)


try:
    plain_roles = [{"name": "org-admin", "title": "Organization Admin"}, {"name": "tenant-admin", "title": "Tenant Admin"}, {"name": "operator", "title": "Operator"}]
    caps = [{"id": "keyed-read", "title": "Keyed read", "titleKey": "app.capabilities.titles.keyed-read", "aggregateTo": ["operator"],
             "rules": [{"apiGroups": [""], "resources": ["pods"], "verbs": ["get"]}]},
            {"id": "plain-read", "title": "Plain read", "aggregateTo": ["operator"],
             "rules": [{"apiGroups": [""], "resources": ["pods"], "verbs": ["get"]}]}]

    # 1. nothing keyed: no annotation anywhere (roles overridden without keys, the tenant reader key cleared)
    ds = render({"capabilities": [caps[1]], "aggregationRoles": {"roles": plain_roles}, "tenantReader": {"titleKey": ""}})
    check(not [d["metadata"]["name"] for d in ds if d["kind"] == "ClusterRole" and title_key(d)],
          "no key given: no ClusterRole carries krateo.io/title-key")

    # 2. keys given
    ds = render({"capabilities": caps, "aggregationRoles": {"roles": plain_roles + [{"name": "auditor", "title": "Auditor", "titleKey": "app.capabilities.titles.role-auditor"}]}})
    by = {d["metadata"]["name"]: d for d in ds if d["kind"] == "ClusterRole"}
    check(title_key(by["krateo-capability-keyed-read"]) == "app.capabilities.titles.keyed-read", "a capability with titleKey carries the annotation")
    check(by["krateo-capability-keyed-read"]["metadata"]["annotations"]["krateo.io/title"] == "Keyed read", "...beside its literal title")
    check(title_key(by["krateo-capability-plain-read"]) is None and by["krateo-capability-plain-read"]["metadata"]["annotations"]["krateo.io/title"] == "Plain read",
          "a capability without titleKey has no annotation, and still its title")
    check(title_key(by["krateo-role-auditor"]) == "app.capabilities.titles.role-auditor" and title_key(by["krateo-role-operator"]) is None,
          "an aggregating role carries it only when given")
    check(title_key(by["krateo-role-tenant-reader"]) == "app.capabilities.titles.role-tenant-reader", "the tenant reader role carries its built-in key by default")
    d0 = render()
    by0 = {d["metadata"]["name"]: d for d in d0 if d["kind"] == "ClusterRole"}
    T = "app.capabilities.titles."
    EXPECTED = {"krateo-role-org-admin": T + "role-organization-admin", "krateo-role-tenant-admin": T + "role-tenant-admin",
                "krateo-role-operator": T + "role-operator", "krateo-role-read-only": T + "role-read-only",
                "krateo-role-auditor": T + "role-auditor", "krateo-role-tenant-reader": T + "role-tenant-reader"}
    for n, k in EXPECTED.items():
        check(title_key(by0[n]) == k, f"the built-in role {n} defaults to {k}")
    used = {title_key(d): d["metadata"]["annotations"]["krateo.io/title"] for d in d0 if d["kind"] == "ClusterRole" and title_key(d)}
    check(set(used) == set(EXPECTED.values()), "the defaults use exactly the six role keys (no other key by default)")
    # against the portal's catalogue: every key used exists there with the same English text; the keys nobody uses here are named
    catalogue = json.load(open(os.path.join(CHART, "tests", "fixtures", "frontend-title-keys.json")))["en"]
    check(len(catalogue) == 16, "the catalogue fixture holds the 16 title keys")
    missing = sorted(k for k in used if k not in catalogue)
    check(not missing, "every key the defaults use exists in the portal's catalogue" + (": missing " + ", ".join(missing) if missing else ""))
    wrong = sorted(f"{k}: chart says {t!r}, catalogue says {catalogue[k]!r}" for k, t in used.items() if k in catalogue and catalogue[k] != t)
    check(not wrong, "...and the English title beside each key is the catalogue's text" + (": " + "; ".join(wrong) if wrong else ""))
    print("INFO  keys in the catalogue that this chart's defaults do not use (other charts or an assembly use them): "
          + ", ".join(sorted(k.replace(T, "") for k in catalogue if k not in used)))
    # the title of the tenant reader can be set (an installation that calls its customers organizations says so)
    ds = render({"tenantReader": {"title": "Organization reader’s role", "titleKey": T + "role-tenant-reader-organization"}})
    tr = next(d for d in ds if d["kind"] == "ClusterRole" and d["metadata"]["name"] == "krateo-role-tenant-reader")
    check(tr["metadata"]["annotations"]["krateo.io/title"] == "Organization reader’s role" and title_key(tr) == T + "role-tenant-reader-organization",
          "tenantReader.title and titleKey can be set together")

    # 3. the scheme
    r = render({"capabilities": [{"id": "x", "titleKey": "Not A Key"}]}, expect_ok=False)
    check(r.returncode != 0 and "titleKey" in r.stderr, "a titleKey that does not follow the scheme is refused by the schema")
    r = render({"aggregationRoles": {"roles": [{"name": "x", "titleKey": "app.capabilities.Titles.x"}]}}, expect_ok=False)
    check(r.returncode != 0, "...also on an aggregating role")

    # 4. catalog RESTAction and Table
    ds = render({"capabilities": caps})
    ra = next(d for d in ds if d["kind"] == "RESTAction" and d["metadata"]["name"] == "cr-capability-catalog")
    table = next(d for d in ds if d["kind"] == "Table" and d["metadata"]["name"] == "cr-capability-catalog-table")

    def crole(name, ann, labels=None):
        return {"metadata": {"name": name, "labels": {"krateo.io/capability": "true", "krateo.io/capability-id": name, **(labels or {})}, "annotations": ann}, "rules": []}

    answers = {"capabilityClusterRoles": {"items": [
        crole("a", {"krateo.io/title": "Alpha", "krateo.io/title-key": "app.capabilities.titles.alpha"}),
        crole("b", {"krateo.io/title": "Beta"})]},
        "aggregatedClusterRoles": {"items": [
            {"metadata": {"name": "krateo-role-r", "annotations": {"krateo.io/title": "R", "krateo.io/title-key": "app.capabilities.titles.role-r"}}},
            {"metadata": {"name": "krateo-role-s", "annotations": {"krateo.io/title": "S"}}}]},
        "namespaces": {"items": []}}
    out = jq(ra["spec"]["filter"], answers)
    cap = {c["name"]: c for c in out["capabilities"]}
    check(cap["a"]["titleKey"] == "app.capabilities.titles.alpha" and cap["a"]["title"] == "Alpha", "the catalog passes the key on, beside the title")
    check("titleKey" not in cap["b"] and cap["b"]["title"] == "Beta", "an entry without a key has no titleKey field and keeps its title")
    agg = {c["name"]: c for c in out["aggregatedRoles"]}
    check(agg["krateo-role-r"]["titleKey"] == "app.capabilities.titles.role-r" and "titleKey" not in agg["krateo-role-s"], "...aggregated roles too")

    expr = next(t["expression"] for t in table["spec"]["widgetData"].get("widgetDataTemplate", []) or table["spec"].get("widgetDataTemplate", []) if t["forPath"] == "dataSource")
    expr = expr.strip()
    assert expr.startswith("${") and expr.endswith("}")
    rows = jq(expr[2:-1], out)
    tcell = {r[1]["stringValue"]: r[0] for r in rows}  # keyed by the capability id
    check(tcell["a"]["stringValueKey"] == "app.capabilities.titles.alpha" and tcell["a"]["stringValue"] == "Alpha",
          "the Table's title cell carries stringValueKey, with the literal in stringValue")
    # planted: the entry with no key must still show its title
    brow = tcell["b"]
    check("stringValueKey" not in brow and brow["stringValue"] == "Beta", "PLANTED: a title without a key still shows (no stringValueKey, literal kept)")

    # 5. overview
    ov = next(d for d in ds if d["kind"] == "RESTAction" and d["metadata"]["name"] == "cr-capability-overview")
    fixture = json.load(open(os.path.join(CHART, "tests", "fixtures", "overview-input.json")))
    base = jq(ov["spec"]["filter"], fixture)
    check(all("titleKey" not in r for r in base["customRoles"]), "overview: custom roles without a key have no titleKey (unchanged items)")
    sl = [r for r in base["customRoles"] if r["role"].startswith("Support lead")]
    check(len(sl) == 1, "control: the fixture's Support lead role is a custom role row")
    fx = json.loads(json.dumps(fixture))
    for it in fx["aggregatedClusterRoles"]["items"]:
        if (it["metadata"].get("annotations") or {}).get("krateo.io/title") == "Support lead":
            it["metadata"]["annotations"]["krateo.io/title-key"] = "app.capabilities.titles.role-support-lead"
    keyed = jq(ov["spec"]["filter"], fx)
    kr = [r for r in keyed["customRoles"] if r["role"].startswith("Support lead")][0]
    check(kr["titleKey"] == "app.capabilities.titles.role-support-lead" and kr["title"] == "Support lead", "overview: a custom role with a key carries title and titleKey")
    check(kr["role"] == sl[0]["role"] and "·" in kr["role"], "...and its joined 'title · name' cell is unchanged, so the name stays readable in every language")
finally:
    shutil.rmtree(tmp)

print()
if fails:
    print(f"{len(fails)} check(s) failed")
    sys.exit(1)
print("all title-key checks passed")
