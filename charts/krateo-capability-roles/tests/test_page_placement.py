#!/usr/bin/env python3
"""Page placement: every portal object is in portal.namespace, none in krateo-system.

The portal shell's Role in krateo-system lets every signed-in tenant read widgets and RESTActions
there, so an administration page must live in a namespace of its own, readable by portal.readerGroups
only. Checks the rendered chart: placement, refs that resolve inside the rendered set, the page Role
and RoleBinding (exact rules), the refusals (tenants, system:*, *, "", the shell namespace), and
planted controls.

Requires: helm, python3 + PyYAML.
"""
import copy, os, subprocess, sys
import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
CHART = os.path.dirname(HERE)
PAGE_NS = "krateo-capabilities"
KEY = "capabilities"
EXTRA = ["customRoles.enabled=true"]
GROUP = "widgets.templates.krateo.io"
fails = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        fails.append(msg)


def run(*sets, ns="krateo-system"):
    args = ["helm", "template", "x", CHART, "-n", ns]
    for s in EXTRA + list(sets):
        args += ["--set", s]
    return subprocess.run(args, capture_output=True, text=True)


def docs(*sets):
    r = run(*sets)
    if r.returncode != 0:
        print(r.stderr); sys.exit(1)
    return [d for d in yaml.safe_load_all(r.stdout) if d]


def is_portal(d):
    return d["apiVersion"].split("/")[0] in (GROUP, "templates.krateo.io")


def placement(label, ds, page_ns=PAGE_NS):
    objs = [d for d in ds if is_portal(d)]
    check(len(objs) > 5, f"{label}: the page renders its widgets and RESTActions ({len(objs)})")
    check(all(d["metadata"].get("namespace") == page_ns for d in objs), f"{label}: every widget and RESTAction is in {page_ns}")
    check(not [d for d in ds if is_portal(d) and d["metadata"].get("namespace") == "krateo-system"], f"{label}: no widget or RESTAction in krateo-system")
    left = sorted((d["kind"], d["metadata"]["name"]) for d in ds if d["metadata"].get("namespace") == "krateo-system")
    # The scheduled check (tenantAccessCleanup) is no portal object: it runs where the release is.
    own = [(k, "tenant-access-check") for k in ("ConfigMap", "CronJob", "ServiceAccount")] + [(k, "krateo-capability-roles:tenant-access-check-roles") for k in ("Role", "RoleBinding")]
    check(left == sorted(own), f"{label}: nothing namespaced is left in krateo-system but the scheduled check ({left})")
    have = {(d["metadata"]["namespace"], d["metadata"]["name"]) for d in objs}
    refs = []
    for d in ds:
        sp = d.get("spec") or {}
        for r in (sp.get("resourcesRefs") or {}).get("items", []) + [sp.get("apiRef") or {}]:
            if r and (r.get("apiVersion", "").startswith(GROUP) or "resource" not in r):
                refs.append(r)
    miss = [(r.get("namespace"), r.get("name")) for r in refs if (r.get("namespace"), r.get("name")) not in have]
    check(refs and not miss, f"{label}: every widget/RESTAction ref ({len(refs)}) resolves inside the rendered set" + (f": {miss}" if miss else ""))
    return objs


ds = docs()
objs = placement("defaults", ds)
check(PAGE_NS in [d["metadata"]["name"] for d in ds if d["kind"] == "Namespace"], "the page namespace is created")
role = next(d for d in ds if d["kind"] == "Role" and d["metadata"].get("namespace") == PAGE_NS)
PLURAL = {"Listy": "listies"}
plural = lambda k: PLURAL.get(k) or k.lower() + ("es" if k.endswith("x") else "" if k.endswith("s") else "s")


def granted_matches_rendered(label, ds, role):
    """The widget resources the Role names equal the kinds rendered into the page namespace, both ways, with no `*`."""
    kinds = {plural(d["kind"]) for d in ds if d["apiVersion"].startswith(GROUP)}
    refres = {r["resource"] for d in ds for r in ((d.get("spec") or {}).get("resourcesRefs") or {}).get("items", [])
              if r.get("apiVersion", "").startswith(GROUP)}
    wr = role["rules"][0]["resources"]
    check("*" not in wr and set(wr) == kinds, f"{label}: Role widget resources equal the rendered kinds, both ways (role-only {sorted(set(wr) - kinds)}, rendered-only {sorted(kinds - set(wr))})")
    check(refres <= set(wr), f"{label}: every resource a ref names is granted ({sorted(refres - set(wr))} missing)")
    return wr


wr = granted_matches_rendered("defaults", ds, role)
check(role["rules"] == [
    {"apiGroups": [GROUP], "resources": wr, "verbs": ["get", "list"]},
    {"apiGroups": ["templates.krateo.io"], "resources": ["restactions"], "verbs": ["get"]}],
    "page Role: widgets get/list and restactions get, nothing else")
for extra in (["composer.page.enabled=false"],):
    d2 = docs(*extra)
    r2 = next(d for d in d2 if d["kind"] == "Role" and d["metadata"].get("namespace") == PAGE_NS)
    granted_matches_rendered("+".join(extra), d2, r2)
rb = next(d for d in ds if d["kind"] == "RoleBinding" and d["metadata"].get("namespace") == PAGE_NS)
check([s["name"] for s in rb["subjects"]] == ["admins"] and rb["roleRef"]["name"] == role["metadata"]["name"], "page RoleBinding binds admins to that Role only")
flexes = [d for d in ds if d["kind"] == "Flex" and any(k.startswith("krateo.io/nav-") for k in (d["metadata"].get("annotations") or {}))]
check(len(flexes) >= 1 and all(d["metadata"]["namespace"] == PAGE_NS for d in flexes), "the nav entries are in the page namespace")

moved = docs("portal.namespace=pg", "portal.readerGroups={ops,sre}")
placement("portal.namespace=pg", moved, "pg")
check(sorted(d["metadata"]["name"] for d in moved if d["kind"] == "RoleBinding" and d["metadata"].get("namespace") == "pg") ==
      [f"ops-read-{KEY}-pages", f"sre-read-{KEY}-pages"], "portal.readerGroups yields one Role+RoleBinding per group")

for bad in ("tenants", "system:authenticated", "system:unauthenticated", "system:masters", "*", ""):
    r = run(f"portal.readerGroups={{{bad}}}")
    check(r.returncode != 0, f"portal.readerGroups {bad!r} is refused")
r = run("portal.readerGroups={tenants}")
check("portal.readerGroups" in r.stderr and "tenants" in r.stderr and "not allowed" in r.stderr, "the refusal of tenants carries a clear message naming the value and the group")
check(run("portal.readerGroups={}").returncode != 0, "an empty readerGroups list is refused")
check(run("portal.namespace=krateo-system").returncode != 0, "portal.namespace krateo-system (the shell namespace) is refused")
check(run("portal.namespace=Bad_Name").returncode != 0, "portal.namespace that is not a DNS label is refused")
check(run("portal.bogus=1").returncode != 0, "an undeclared portal key is refused")

planted = copy.deepcopy(objs[0]); planted["metadata"]["namespace"] = "krateo-system"
check([d for d in [planted] if d["metadata"]["namespace"] == "krateo-system" and is_portal(d)], "control: a widget planted in krateo-system is what the placement check looks for")
broken = copy.deepcopy(ds)
for d in broken:
    if d["kind"] == "Flex" and d["metadata"]["namespace"] == PAGE_NS:
        d["metadata"]["namespace"] = "krateo-system"; break
have = {(d["metadata"].get("namespace"), d["metadata"]["name"]) for d in broken if is_portal(d)}
unres = [r for d in broken for r in ((d.get("spec") or {}).get("resourcesRefs") or {}).get("items", [])
         if r.get("apiVersion", "").startswith(GROUP) and (r["namespace"], r["name"]) not in have]
check(unres, "control: moving one widget out of the page namespace leaves refs that no longer resolve")

print()
if fails:
    print(f"{len(fails)} check(s) failed"); sys.exit(1)
print("all placement checks passed")
