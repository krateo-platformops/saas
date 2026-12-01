#!/usr/bin/env python3
"""The composer's admin page: render checks, run in CI.

The page is a Flex that the portal's sidebar-nav RESTAction lists by its krateo.io/nav-*
annotations. Its children are referenced BY NAME, so a widget renamed in another template
would leave the page silently broken. This asserts every ref resolves to a widget the chart
renders, in the same namespace, with the resource kind the ref names.
"""
import os, subprocess, sys, tempfile, shutil, yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
KIND_TO_RESOURCE = {"PageHeader": "pageheaders", "Table": "tables", "Form": "forms"}
fails = []

def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        fails.append(msg)

def render(*sets):
    tmp = tempfile.mkdtemp()
    shutil.copytree(CHART, os.path.join(tmp, "c"))
    cf = os.path.join(tmp, "c", "Chart.yaml")
    text = open(cf).read()
    open(cf, "w").write(text.replace("CHART_VERSION", "0.0.0"))
    args = ["helm", "template", "cr", os.path.join(tmp, "c"), "-n", "krateo-system"]
    for s in sets:
        args += ["--set", s]
    r = subprocess.run(args, capture_output=True, text=True)
    shutil.rmtree(tmp)
    if r.returncode != 0:
        print(r.stderr)
        sys.exit(1)
    return [d for d in yaml.safe_load_all(r.stdout) if d]

docs = render()
pages = [d for d in docs if d["kind"] == "Flex" and "krateo.io/nav-path" in (d["metadata"].get("annotations") or {})]
check(len(pages) == 1, "exactly one sidebar page is rendered")
page = pages[0]
a = page["metadata"]["annotations"]
check(a["krateo.io/nav-path"] == "/settings/capabilities" and a["krateo.io/nav-group"] == "Administration"
      and a["krateo.io/nav-order"] == "33", "page sits under Administration at /settings/capabilities, order 33")
check(page["metadata"]["name"].startswith("page-"), "Flex name has the page- prefix sidebar-nav derives the slug from")

widgets = {(KIND_TO_RESOURCE.get(d["kind"]), d["metadata"]["name"], d["metadata"].get("namespace")) for d in docs}
refs = page["spec"]["resourcesRefs"]["items"]
for r in refs:
    check((r["resource"], r["name"], r["namespace"]) in widgets,
          f"ref {r['id']} -> {r['resource']}/{r['name']} is rendered by the chart")
ids = {r["id"] for r in refs}
items = {i["resourceRefId"] for i in page["spec"]["widgetData"]["items"]}
check(items == ids, "every ref is laid out and every layout item has a ref")
check(set(page["spec"]["widgetData"]["allowedResources"]) >= {r["resource"] for r in refs},
      "allowedResources covers every child kind")

check(not [d for d in render("composer.page.enabled=false") if d["kind"] == "Flex"], "composer.page.enabled=false removes the page")
check(not [d for d in render("composer.enabled=false") if d["kind"] in ("Flex", "PageHeader")], "composer.enabled=false removes the page too")

print()
if fails:
    print(f"{len(fails)} check(s) failed"); sys.exit(1)
print("all composer page checks passed")
