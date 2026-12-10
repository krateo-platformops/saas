#!/usr/bin/env python3
"""The composer's admin page and its two create pages: render checks, run in CI.

The page is a Flex that the portal's sidebar-nav RESTAction lists by its krateo.io/nav-*
annotations. Its children are referenced BY NAME, so a widget renamed in another template
would leave the page silently broken. This asserts every ref of every widget resolves to a
widget the chart renders, in the same namespace, with the resource kind the ref names, and
that the page and its two create routes are shaped as the portal's nav expects.
"""
import os, re, subprocess, sys, tempfile, shutil, yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
KIND_TO_RESOURCE = {
    "PageHeader": "pageheaders", "Table": "tables", "Form": "forms", "Button": "buttons", "Card": "cards",
    "Flex": "flexes", "Row": "rows", "Listy": "listies", "Paragraph": "paragraphs", "Segmented": "segmenteds",
}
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

def widgets_of(docs):
    return [d for d in docs if d["apiVersion"].startswith("widgets.templates.krateo.io/")]

docs = render()
wds = widgets_of(docs)
nav = [d for d in wds if d["kind"] == "Flex" and "krateo.io/nav-path" in (d["metadata"].get("annotations") or {})]
sidebar = [d for d in nav if "krateo.io/nav-label" in d["metadata"]["annotations"]]
routes = [d for d in nav if "krateo.io/nav-label" not in d["metadata"]["annotations"]]
check(len(sidebar) == 1, "exactly one sidebar page is rendered")
page = sidebar[0]
a = page["metadata"]["annotations"]
check(a["krateo.io/nav-path"] == "/settings/capabilities" and a["krateo.io/nav-group"] == "Administration"
      and a["krateo.io/nav-order"] == "33", "page sits under Administration at /settings/capabilities, order 33")
check(page["metadata"]["name"].startswith("page-"), "Flex name has the page- prefix sidebar-nav derives the slug from")
check(a.get("krateo.io/filter-keys") == "projects,kind,view", "page declares the URL params its widgets receive (filter-keys)")

# The two create routes: nav-path ONLY, so they route without a sidebar entry.
check(sorted(d["metadata"]["annotations"]["krateo.io/nav-path"] for d in routes)
      == ["/settings/capabilities/grants/new", "/settings/capabilities/roles/new"],
      "exactly two route-only pages, at /settings/capabilities/grants/new and /settings/capabilities/roles/new")
for d in routes:
    check(set(d["metadata"]["annotations"]) == {"krateo.io/nav-path"},
          f"{d['metadata']['name']} carries krateo.io/nav-path and nothing else (no sidebar entry)")
    check(d["metadata"]["name"].startswith("page-"), f"{d['metadata']['name']} has the page- prefix")
    check(d["metadata"]["namespace"] == page["metadata"]["namespace"], f"{d['metadata']['name']} is in the page's namespace")

index = {(KIND_TO_RESOURCE.get(d["kind"]), d["metadata"]["name"], d["metadata"].get("namespace")): d for d in wds}
check(None not in {k[0] for k in index}, "every rendered widget kind is known to this test")
for d in wds:
    name = f"{d['kind']}/{d['metadata']['name']}"
    refs = ((d["spec"].get("resourcesRefs") or {}).get("items")) or []
    for r in refs:
        if not r.get("apiVersion", "").startswith("widgets.templates.krateo.io/"):
            continue  # a write target (rolebindings, clusterroles), not a child widget
        check((r["resource"], r["name"], r["namespace"]) in index,
              f"{name}: ref {r['id']} -> {r['resource']}/{r['name']} is rendered by the chart")
    refs = [r for r in refs if r.get("apiVersion", "").startswith("widgets.templates.krateo.io/")]
    ids = {r["id"] for r in refs}
    wd = d["spec"].get("widgetData") or {}
    laid = {i["resourceRefId"] for i in (wd.get("items") or []) if isinstance(i, dict) and "resourceRefId" in i}
    if wd.get("extraRefId"):
        laid.add(wd["extraRefId"])
    check(laid <= ids, f"{name}: every layout item has a ref")
    # a ref no layout names must be one a widgetDataTemplate expression picks by id
    tmpl = " ".join(str(t.get("expression", "")) for t in (d["spec"].get("widgetDataTemplate") or []))
    stray = [i for i in ids - laid if i not in tmpl and '"' + i.split("-")[0] not in tmpl
             and not any(i.startswith(p) for p in ("foot-",))]
    check(not stray, f"{name}: every ref is laid out or chosen by its template" + (f" (stray: {stray})" if stray else ""))
    allowed = set(wd.get("allowedResources") or [])
    if "items" in wd and allowed:
        check(allowed >= {r["resource"] for r in refs if r["id"] in laid},
              f"{name}: allowedResources covers every child kind")

# Every widget reachable from the sidebar page declares the page's URL params, or snowplow declines to cache it.
def reachable(root):
    seen, todo = set(), [root]
    while todo:
        d = todo.pop()
        key = (d["kind"], d["metadata"]["name"])
        if key in seen:
            continue
        seen.add(key)
        for r in ((d["spec"].get("resourcesRefs") or {}).get("items")) or []:
            if not r.get("apiVersion", "").startswith("widgets.templates.krateo.io/"):
                continue
            t = index.get((r["resource"], r["name"], r["namespace"]))
            if t is not None:
                todo.append(t)
    return seen
by_key = {(d["kind"], d["metadata"]["name"]): d for d in wds}
for kind, name in sorted(reachable(page)):
    extras = set(by_key[(kind, name)]["spec"].get("keyExtras") or [])
    check({"projects", "kind", "view"} <= extras, f"{kind}/{name} (on the page) declares keyExtras projects, kind, view")

# Revoke and Delete target a sentinel name the row replaces; nothing is hard-wired to a real object.
tables = {d["metadata"]["name"]: d for d in wds if d["kind"] == "Table"}
for tname, rid, res in (("cr-grants-table", "revoke-grant", "rolebindings"), ("cr-roles-table", "delete-custom-role", "clusterroles")):
    t = tables[tname]
    ref = next(r for r in t["spec"]["resourcesRefs"]["items"] if r["id"] == rid)
    check(ref["verb"] == "DELETE" and ref["resource"] == res and ref["name"].startswith("select-a-"),
          f"{tname}: {rid} is a DELETE on {res} with a sentinel name")
    check(("namespace" in ref) == (res == "rolebindings"), f"{tname}: {rid} carries a namespace only for the namespaced kind")
    act = t["spec"]["widgetData"]["actions"]["rest"][0]
    check(act["resourceRefId"] == rid and any(o["name"] == "metadata.name" for o in act["payloadToOverride"]),
          f"{tname}: the action takes the target name from the row")
    check(bool(act.get("confirmation")), f"{tname}: the action has its own confirmation words")
check(tables["cr-roles-table"]["spec"]["widgetData"]["rowActions"][0].get("visibleWhenKey") == "deletable",
      "Delete is shown only where the deletable cell says so (a role with no grants)")

check(not [d for d in render("composer.page.enabled=false") if d["kind"] == "Flex"], "composer.page.enabled=false removes the page and both create pages")
check(not [d for d in render("composer.enabled=false") if d["kind"] in ("Flex", "PageHeader")], "composer.enabled=false removes the page too")
no_recent = widgets_of(render("composer.page.recentChanges.enabled=false"))
check(not [d for d in no_recent if "recent" in d["metadata"]["name"]], "recentChanges.enabled=false removes the Recent role changes card")
no_recent_page = [d for d in no_recent if d["kind"] == "Flex" and d["metadata"]["name"].endswith("main-side")]
check(no_recent_page and all("recent-card" not in str(d["spec"]) for d in no_recent_page), "...and the column no longer refs it")

print()
if fails:
    print(f"{len(fails)} check(s) failed")
    sys.exit(1)
print("all page checks passed")
