#!/usr/bin/env python3
"""Validate every rendered portal widget against the REAL widget CRD schemas (CI).

Render-only tests check what the chart author expected; they cannot see what the apiserver
will reject. capability-roles 0.6.0 shipped a PageHeader without spec.resourcesRefs, which
the PageHeader CRD requires, and only the live upgrade failed. Required fields differ per
kind (PageHeader and Flex require resourcesRefs; Form and Table do not), so this validates
against the CRDs themselves rather than a hand-kept list: it pulls the public
frontend-crds chart and checks each rendered widgets.templates.krateo.io object against
its CRD's openAPIV3Schema (required fields, types, enums).

  env FRONTEND_CRDS_VERSION  frontend-crds chart version (default: the floor in Chart.yaml, krateo.io/requires-frontend-crd)
Requires: helm, python3 + PyYAML + jsonschema.
"""
import os, shutil, subprocess, sys, tempfile
import jsonschema, yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
def _floor():
    """The chart's own requires-frontend-crd floor (Chart.yaml): the oldest CRDs the widgets must validate against."""
    for line in open(os.path.join(CHART, "Chart.yaml")):
        if line.strip().startswith("krateo.io/requires-frontend-crd:"):
            return line.split('"')[1].lstrip("> =")
    raise SystemExit("Chart.yaml has no krateo.io/requires-frontend-crd floor")


CRDS_VERSION = os.environ.get("FRONTEND_CRDS_VERSION") or _floor()
GROUP = "widgets.templates.krateo.io"
fails = []

def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        fails.append(msg)

def helm(*args):
    r = subprocess.run(["helm", *args], capture_output=True, text=True)
    if r.returncode != 0:
        print(r.stderr); sys.exit(1)
    return r.stdout

tmp = tempfile.mkdtemp()
try:
    # The widget CRDs, from the published (anonymously pullable) frontend-crds chart.
    helm("pull", "oci://ghcr.io/krateo-platformops/charts/frontend-crds", "--version", CRDS_VERSION,
         "--untar", "-d", os.path.join(tmp, "crds"))
    schemas = {}
    for d in yaml.safe_load_all(helm("template", "f", os.path.join(tmp, "crds", "frontend-crds"))):
        if d and d.get("kind") == "CustomResourceDefinition" and d["spec"]["group"] == GROUP:
            for v in d["spec"]["versions"]:
                if v.get("served"):
                    schemas[(d["spec"]["names"]["kind"], v["name"])] = v["schema"]["openAPIV3Schema"]
    check(len(schemas) > 0, f"loaded {len(schemas)} widget CRD schemas from frontend-crds {CRDS_VERSION}")

    # This chart, rendered with defaults (the page and every composer widget on).
    shutil.copytree(CHART, os.path.join(tmp, "c"))
    cf = os.path.join(tmp, "c", "Chart.yaml")
    text = open(cf).read()
    open(cf, "w").write(text.replace("CHART_VERSION", "0.0.0"))
    docs = [d for d in yaml.safe_load_all(helm("template", "cr", os.path.join(tmp, "c"), "-n", "krateo-system", "--set", "customRoles.enabled=true")) if d]
finally:
    shutil.rmtree(tmp)

def strict(schema):
    """The CRD schema as the apiserver applies it: an object schema with declared
    properties and no x-kubernetes-preserve-unknown-fields PRUNES every other key. Pruned
    keys vanish silently on install, and snowplow rejects them in a resolved widget
    ("forbidden property"), so here they are errors."""
    if isinstance(schema, dict):
        out = {k: strict(v) for k, v in schema.items()}
        if ("properties" in out and "additionalProperties" not in out
                and not out.get("x-kubernetes-preserve-unknown-fields")):
            out["additionalProperties"] = False
        return out
    if isinstance(schema, list):
        return [strict(x) for x in schema]
    return schema

widgets = [d for d in docs if d["apiVersion"].startswith(GROUP + "/")]
check(len(widgets) > 0, f"chart renders {len(widgets)} widgets")
for w in widgets:
    version = w["apiVersion"].split("/")[1]
    schema = schemas.get((w["kind"], version))
    name = f"{w['kind']}/{w['metadata']['name']}"
    if schema is None:
        check(False, f"{name}: no CRD for {w['kind']} {version} in frontend-crds {CRDS_VERSION}")
        continue
    errors = sorted(jsonschema.Draft7Validator(strict(schema)).iter_errors(w), key=lambda e: list(e.path))
    check(not errors, f"{name} validates against its CRD"
          + ("" if not errors else ": " + "; ".join(f"{'.'.join(map(str, e.path)) or '<root>'}: {e.message}" for e in errors[:3])))

    # widgetDataTemplate writes into widgetData at resolve time, which the CRD never sees
    # statically: each forPath must target a field the CRD declares under widgetData.
    wd = (schema.get("properties", {}).get("spec", {}).get("properties", {})
          .get("widgetData", {}).get("properties", {}))
    for t in (w.get("spec") or {}).get("widgetDataTemplate") or []:
        root = str(t.get("forPath", "")).split(".")[0].split("[")[0]
        check(root in wd, f"{name}: widgetDataTemplate forPath '{t.get('forPath')}' targets a declared widgetData field")

print()
if fails:
    print(f"{len(fails)} check(s) failed"); sys.exit(1)
print("all widget CRD checks passed")
