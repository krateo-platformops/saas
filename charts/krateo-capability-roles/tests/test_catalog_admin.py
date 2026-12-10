#!/usr/bin/env python3
"""Render checks for the catalog admin grants (templates/rbac.catalog-admin.yaml).

The catalog RESTAction and the role-grant form run as the signed-in user, so platform
admins need to list clusterroles and to `bind` the roles the chart renders. Asserts the
exact rules and resourceNames, the subjects, that `escalate` and wildcards never appear,
that a bind rule is never rendered without resourceNames, and the refusals.

Requires: helm, python3 + PyYAML.
"""
import os
import subprocess
import sys

import yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
failures = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        failures.append(msg)


def run(*sets):
    args = ["helm", "template", "cr", CHART, "-n", "krateo-system"]
    for s in sets:
        args += ["--set", s]
    return subprocess.run(args, capture_output=True, text=True)


def render(*sets):
    r = run(*sets)
    if r.returncode != 0:
        print(r.stderr)
        sys.exit(1)
    docs = [d for d in yaml.safe_load_all(r.stdout) if d]
    roles = {d["metadata"]["name"]: d for d in docs if d["kind"] == "ClusterRole"}
    binds = {d["metadata"]["name"]: d for d in docs if d["kind"] == "ClusterRoleBinding"}
    return roles, binds


ADMINS = [{"apiGroup": "rbac.authorization.k8s.io", "kind": "Group", "name": "admins"}]
DEFAULT_ROLES = ["krateo-role-auditor", "krateo-role-operator", "krateo-role-org-admin",
                 "krateo-role-read-only", "krateo-role-tenant-admin"]

roles, binds = render()
check(roles["cr-catalog-read"]["rules"] == [{"apiGroups": ["rbac.authorization.k8s.io"], "resources": ["clusterroles"], "verbs": ["get", "list", "watch"]}],
      "read: get/list/watch on clusterroles, nothing else")
check(roles["cr-catalog-bind"]["rules"] == [{"apiGroups": ["rbac.authorization.k8s.io"], "resources": ["clusterroles"], "verbs": ["bind"], "resourceNames": DEFAULT_ROLES}],
      "bind: exactly the chart's aggregating roles, by resourceNames")
for n in ("cr-catalog-read", "cr-catalog-bind"):
    check(binds[n]["subjects"] == ADMINS, f"{n} is bound to the admins group and nothing else")
    check(binds[n]["roleRef"] == {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": n}, f"{n} references its own ClusterRole")
check(binds.keys() >= {"cr-catalog-read", "cr-catalog-bind"} and len([n for n in binds if n.startswith("cr-catalog")]) == 2,
      "exactly two catalog bindings")
for n, d in roles.items():
    if not n.startswith("cr-catalog"):
        continue
    flat = [x for r in d["rules"] for k in ("apiGroups", "resources", "verbs", "resourceNames") for x in r.get(k, [])]
    check("*" not in flat and "escalate" not in flat and "cluster-admin" not in flat, f"{n}: no wildcard, escalate or cluster-admin")

# Capability roles join the bindable set, with their configured prefix; role renames follow.
roles, _ = render("capabilities[0].id=logs-read", "capabilityRoles.namePrefix=cap-",
                  "aggregationRoles.namePrefix=r-", "aggregationRoles.roles[0].name=admin", "tenantAdmin.enabled=false", "tenantReader.enabled=false")
check(roles["cr-catalog-bind"]["rules"][0]["resourceNames"] == ["cap-logs-read", "r-admin"],
      "resourceNames follow capabilities, both prefixes and the role list")

# Custom roles are listed explicitly.
roles, _ = render("catalog.extraBindableRoles={krateo-role-custom-a}")
check("krateo-role-custom-a" in roles["cr-catalog-bind"]["rules"][0]["resourceNames"], "extraBindableRoles are added")

# Never an unscoped bind: nothing to bind means no bind role, not `bind` on everything.
roles, binds = render("aggregationRoles.enabled=false", "tenantAdmin.enabled=false", "tenantReader.enabled=false")
check("cr-catalog-bind" not in roles and "cr-catalog-bind" not in binds, "no bindable role: no bind rule at all")
check("cr-catalog-read" in roles, "...the read grant stays")

# Configurable groups.
_, binds = render("catalog.adminGroups={platform-ops,sre}")
check([s["name"] for s in binds["cr-catalog-read"]["subjects"]] == ["platform-ops", "sre"], "groups are configurable")

# Disabled renders nothing of it.
roles, binds = render("catalog.enabled=false")
check(not [n for n in list(roles) + list(binds) if n.startswith("cr-catalog")], "catalog.enabled=false renders no catalog grant")

# Refusals, each with the default render as the control above.
for g in ("system:authenticated", "system:unauthenticated", "system:masters", "*", ""):
    r = run(f"catalog.adminGroups={{{g}}}")
    check(r.returncode != 0, f"group {g!r} is refused")
check(run("catalog.adminGroups={}").returncode != 0, "an empty group list is refused by the schema")
for role in ("cluster-admin", "krateo-role-*", "system:node", ""):
    r = run(f"catalog.extraBindableRoles={{{role}}}")
    check(r.returncode != 0, f"extra bindable role {role!r} is refused")

sys.exit(1 if failures else 0)
