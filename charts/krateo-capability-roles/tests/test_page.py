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
    "Flex": "flexes", "Row": "rows", "Listy": "listies", "Paragraph": "paragraphs", "Segmented": "segmenteds", "Select": "selects",
}
fails = []
# CUSTOM_ROLES=1 renders with customRoles.enabled: a second create page, a Create button, and a Delete row action.
CUSTOM = bool(os.environ.get("CUSTOM_ROLES"))
SETS = ("customRoles.enabled=true",) if CUSTOM else ()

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
    return [d for d in docs if d["apiVersion"].split("/")[0] == "widgets.templates.krateo.io"]

docs = render(*SETS)
wds = widgets_of(docs)
nav = [d for d in wds if d["kind"] == "Flex" and "krateo.io/nav-path" in (d["metadata"].get("annotations") or {})]
sidebar = [d for d in nav if "krateo.io/nav-label" in d["metadata"]["annotations"]]
routes = [d for d in nav if "krateo.io/nav-label" not in d["metadata"]["annotations"]]
check(len(sidebar) == 1, "exactly one sidebar page is rendered")
page = sidebar[0]
a = page["metadata"]["annotations"]
check(a["krateo.io/nav-path"] == "/settings/capabilities" and a["krateo.io/nav-group"] == "Administration"
      and a["krateo.io/nav-order"] == "33", "page sits under Administration at /settings/capabilities, order 33")
check(a.get("krateo.io/nav-label-key") == "app.capabilities.header.title"
      and a.get("krateo.io/nav-group-key") == "app.portal.nav-group.administration", "sidebar entry carries nav-label-key and nav-group-key for translation")
check(page["metadata"]["name"].startswith("page-"), "Flex name has the page- prefix sidebar-nav derives the slug from")
check(a.get("krateo.io/filter-keys") == "projects,kind,view", "page declares the URL params its widgets receive (filter-keys)")

# The create route: nav-path ONLY, so they route without a sidebar entry.
check(sorted(d["metadata"]["annotations"]["krateo.io/nav-path"] for d in routes)
      == ["/settings/capabilities/check", "/settings/capabilities/grants/new"] + (["/settings/capabilities/roles/new"] if CUSTOM else []),
      "route-only pages: check, grants/new" + (" and roles/new" if CUSTOM else ""))
PARAMS = {"/settings/capabilities/check": "ns,grant", "/settings/capabilities/grants/new": "grantrole"}
for d in routes:
    ann = d["metadata"]["annotations"]
    check(set(ann) <= {"krateo.io/nav-path", "krateo.io/filter-keys"} and ann.get("krateo.io/filter-keys") == PARAMS.get(ann["krateo.io/nav-path"]),
          f"{d['metadata']['name']} carries its route and its URL params and nothing else (no sidebar entry)")
    check(d["metadata"]["name"].startswith("page-"), f"{d['metadata']['name']} has the page- prefix")
    check(d["metadata"]["namespace"] == page["metadata"]["namespace"], f"{d['metadata']['name']} is in the page's namespace")

index = {(KIND_TO_RESOURCE.get(d["kind"]), d["metadata"]["name"], d["metadata"].get("namespace")): d for d in wds}
check(None not in {k[0] for k in index}, "every rendered widget kind is known to this test")
for d in wds:
    name = f"{d['kind']}/{d['metadata']['name']}"
    refs = ((d["spec"].get("resourcesRefs") or {}).get("items")) or []
    for r in refs:
        if r.get("apiVersion", "").split("/")[0] != "widgets.templates.krateo.io":
            continue  # a write target (rolebindings, clusterroles), not a child widget
        check((r["resource"], r["name"], r["namespace"]) in index,
              f"{name}: ref {r['id']} -> {r['resource']}/{r['name']} is rendered by the chart")
    refs = [r for r in refs if r.get("apiVersion", "").split("/")[0] == "widgets.templates.krateo.io"]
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
            if r.get("apiVersion", "").split("/")[0] != "widgets.templates.krateo.io":
                continue
            t = index.get((r["resource"], r["name"], r["namespace"]))
            if t is not None:
                todo.append(t)
    return seen
by_key = {(d["kind"], d["metadata"]["name"]): d for d in wds}
for kind, name in sorted(reachable(page)):
    extras = set(by_key[(kind, name)]["spec"].get("keyExtras") or [])
    check({"projects", "kind", "view"} <= extras, f"{kind}/{name} (on the page) declares keyExtras projects, kind, view")

for route in routes:
    want = {k for k in (route["metadata"]["annotations"].get("krateo.io/filter-keys") or "").split(",") if k}
    for kind, name in sorted(reachable(route)):
        check(want <= set(by_key[(kind, name)]["spec"].get("keyExtras") or []), f"{kind}/{name} (on {route['metadata']['annotations']['krateo.io/nav-path']}) declares keyExtras {sorted(want)}")

# The questions go out once per opening: exactly one widget reads the RESTAction that asks, and it cannot be sorted or exported.
askers = [d for d in wds if (d["spec"].get("apiRef") or {}).get("name") == "cr-grant-check"]
check([d["metadata"]["name"] for d in askers] == ["cr-check-answers"], "exactly one widget reads cr-grant-check")
at = askers[0]["spec"]["widgetData"]
check(at["exportable"] is False and all(c.get("sortable") is False for c in at["columns"]), "the answers table has no export and no sorting (its first row is the result)")
again = by_key[("Button", "cr-check-again")]["spec"]
check([r["verb"] for r in again["resourcesRefs"]["items"]] == ["GET"] and again["widgetData"]["actions"]["rest"][0]["resourceRefId"] == "read-again", "Check again only reads")
gt = by_key[("Table", "cr-grants-table")]["spec"]
check([a["actionId"] for a in gt["widgetData"]["rowActions"]] == ["check", "revoke"] and gt["widgetData"]["actions"]["navigate"][0]["pathValueKey"] == "checkHref"
      and '"/settings/capabilities" + "/check?ns="' in gt["widgetDataTemplate"][0]["expression"], "every grant has a Check action that leads to its check page")

# Revoke targets a sentinel name the row replaces; nothing is hard-wired to a real object.
tables = {d["metadata"]["name"]: d for d in wds if d["kind"] == "Table"}
for tname, rid, res in (("cr-grants-table", "revoke-grant", "rolebindings"),):
    t = tables[tname]
    ref = next(r for r in t["spec"]["resourcesRefs"]["items"] if r["id"] == rid)
    check(ref["verb"] == "DELETE" and ref["resource"] == res and ref["name"].startswith("select-a-"),
          f"{tname}: {rid} is a DELETE on {res} with a sentinel name")
    check(("namespace" in ref) == (res == "rolebindings"), f"{tname}: {rid} carries a namespace only for the namespaced kind")
    act = t["spec"]["widgetData"]["actions"]["rest"][0]
    check(act["resourceRefId"] == rid and any(o["name"] == "metadata.name" for o in act["payloadToOverride"]),
          f"{tname}: the action takes the target name from the row")
    check(bool(act.get("confirmation")), f"{tname}: the action has its own confirmation words")
rt = tables["cr-roles-table"]["spec"]
if not CUSTOM:
    check("rowActions" not in rt["widgetData"] and "actions" not in rt["widgetData"], "the Custom roles table is read-only: no row action, no write ref")
    check(not [d for d in wds if "create-role" in d["metadata"]["name"] or "custom-role" in d["metadata"]["name"]], "no Create custom role button or form")
else:
    ra = rt["widgetData"]["rowActions"]
    check(len(ra) == 1 and ra[0]["actionId"] == "delete-role" and ra[0]["visibleWhenKey"] == "deletable" and ra[0]["danger"] is True,
          "the Custom roles table has one danger Delete, shown only when the row's deletable cell is true")
    ref = rt["resourcesRefs"]["items"][0]
    check(ref == {"id": "delete-custom-role-request", "apiVersion": "v1", "resource": "configmaps", "name": "select-a-request",
                  "namespace": "krateo-custom-roles", "verb": "DELETE"},
          "Delete is a DELETE on a ConfigMap in the request namespace with a sentinel name (never a ClusterRole)")
    act = rt["widgetData"]["actions"]["rest"][0]
    check(act["resourceRefId"] == "delete-custom-role-request" and act["payloadToOverride"] == [{"name": "metadata.name", "value": "${ .json.requestName }"}, {"name": "metadata.namespace", "value": '${ "krateo-custom-roles" }'}],
          "Delete takes the request name from the row and the namespace from the chart (without it the call has no namespace)")
    check("within about a minute" in act["confirmation"]["message"], "the confirmation says the role goes within about a minute")
    form = next(d for d in wds if d["kind"] == "Form" and d["metadata"]["name"] == "cr-custom-role-composer")["spec"]
    fa = form["widgetData"]["actions"]["rest"][0]
    check(form["resourcesRefs"]["items"] == [{"id": "request-to-post", "apiVersion": "v1", "namespace": "krateo-custom-roles", "resource": "configmaps", "verb": "POST"}],
          "the create form POSTs a ConfigMap in the request namespace (never a ClusterRole)")
    ov = {o["name"]: o["value"] for o in fa["payloadToOverride"]}
    check("krateo.io/custom-role-request" in ov["metadata"] and "krateo-custom-roles" in ov["metadata"], "the request is labelled and in the request namespace")
    check("tojson" in ov["data"] and "title" in ov["data"] and set(ov) == {"metadata", "data"}, "its data is exactly capabilities (JSON) and an optional title")
    check(form["widgetData"]["schema"]["properties"]["name"]["maxLength"] == 40, "the name is capped at 40, as the request policy requires")
    check(not [r for d in wds for r in (d["spec"].get("resourcesRefs") or {}).get("items", []) if r.get("resource") == "clusterroles"],
          "no widget writes a ClusterRole")
    btn = [d["metadata"]["name"] for d in wds if d["kind"] == "Button" and "create-role" in d["metadata"]["name"]]
    check(sorted(btn) == ["cr-create-role", "cr-create-role-small"], "a Create custom role button in the header and one in the card")
check(not [d for d in render("composer.page.enabled=false", *SETS) if d["kind"] == "Flex"], "composer.page.enabled=false removes the page and the create page")
check(not [d for d in render("composer.enabled=false") if d["kind"] in ("Flex", "PageHeader")], "composer.enabled=false removes the page too")
print()
if fails:
    print(f"{len(fails)} check(s) failed")
    sys.exit(1)
print("all page checks passed")
