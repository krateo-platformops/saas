#!/usr/bin/env python3
"""Render checks for the manage grants and their guard (templates/rbac.catalog-manage.yaml,
templates/guard.catalog-manage.yaml): what the Capabilities & roles page needs to list the grants it made,
Revoke them, and create and delete custom roles, and how that is narrowed.

Asserts the exact rules and subjects, that update/patch/deletecollection/escalate/wildcards never appear,
that nothing renders by default, that the catalog read and bind grants are byte-for-byte what they are
without it, the refusals, and the ValidatingAdmissionPolicy's scope and expressions. WHETHER THE
APISERVER ENFORCES IT is proved against a live cluster in tests/e2e-kind.sh.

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
    return [d for d in yaml.safe_load_all(r.stdout) if d]


def by_kind(docs, kind):
    return {d["metadata"]["name"]: d for d in docs if d["kind"] == kind}


RBAC = "rbac.authorization.k8s.io"
MANAGE = ("cr-grants-read", "cr-grants-revoke", "cr-custom-roles")
ADMINS = [{"apiGroup": RBAC, "kind": "Group", "name": "admins"}]

# Off by default: nothing of it renders.
docs = render()
check(not [n for n in list(by_kind(docs, "ClusterRole")) + list(by_kind(docs, "ClusterRoleBinding")) if n in MANAGE],
      "default: no manage ClusterRole or binding")
check(not by_kind(docs, "ValidatingAdmissionPolicy") and not by_kind(docs, "ValidatingAdmissionPolicyBinding"),
      "default: no ValidatingAdmissionPolicy or binding")
def catalog_grants(docs):
    return {(d["kind"], d["metadata"]["name"]): d for d in docs
            if d["kind"] in ("ClusterRole", "ClusterRoleBinding") and d["metadata"]["name"].startswith("cr-catalog")}


off_catalog = catalog_grants(docs)

docs = render("catalog.manage.enabled=true")
roles, binds = by_kind(docs, "ClusterRole"), by_kind(docs, "ClusterRoleBinding")
check(roles["cr-grants-read"]["rules"] == [{"apiGroups": [RBAC], "resources": ["rolebindings"], "verbs": ["get", "list", "watch"]}],
      "grants-read: get/list/watch on rolebindings, nothing else")
check(roles["cr-grants-revoke"]["rules"] == [{"apiGroups": [RBAC], "resources": ["rolebindings"], "verbs": ["delete"]}],
      "grants-revoke: delete on rolebindings, nothing else")
check(roles["cr-custom-roles"]["rules"] == [{"apiGroups": [RBAC], "resources": ["clusterroles"], "verbs": ["create", "delete"]}],
      "custom-roles: create and delete on clusterroles, nothing else")
for n in MANAGE:
    check(binds[n]["subjects"] == ADMINS, f"{n} is bound to the admins group and nothing else")
    check(binds[n]["roleRef"] == {"apiGroup": RBAC, "kind": "ClusterRole", "name": n}, f"{n} references its own ClusterRole")
    flat = [x for r in roles[n]["rules"] for k in ("apiGroups", "resources", "verbs", "resourceNames") for x in r.get(k, [])]
    bad = {"*", "escalate", "bind", "update", "patch", "deletecollection", "cluster-admin"} & set(flat)
    check(not bad, f"{n}: no wildcard, escalate, bind, update, patch or deletecollection" + (f" (found {bad})" if bad else ""))
on_catalog = catalog_grants(docs)
check(on_catalog == off_catalog and len(on_catalog) == 4, "catalog-read and catalog-bind (and their bindings) are identical with manage on")

# The guard.
pol = by_kind(docs, "ValidatingAdmissionPolicy")["cr-manage-guard"]
bnd = by_kind(docs, "ValidatingAdmissionPolicyBinding")["cr-manage-guard"]
check(pol["apiVersion"] == "admissionregistration.k8s.io/v1", "the policy is admissionregistration.k8s.io/v1 (GA in 1.30)")
check(bnd["spec"]["policyName"] == "cr-manage-guard" and bnd["spec"]["validationActions"] == ["Deny"], "the binding denies")
check(pol["spec"]["failurePolicy"] == "Fail", "failurePolicy Fail")
rules = {(tuple(r["resources"]), tuple(r["operations"])) for r in pol["spec"]["matchConstraints"]["resourceRules"]}
check(rules == {(("rolebindings",), ("DELETE",)), (("clusterroles",), ("CREATE", "DELETE"))},
      "matches DELETE of rolebindings and CREATE/DELETE of clusterroles, nothing else")
cond = pol["spec"]["matchConditions"][0]["expression"]
check('["admins"]' in cond and "request.userInfo.groups" in cond, "applies only to the catalog admin groups")
exprs = " ".join(v["expression"] for v in pol["spec"]["validations"])
check("oldObject.metadata.labels['krateo.io/capability-grant'] == 'true'" in exprs, "a RoleBinding may be deleted only with the grant label")
check("oldObject.metadata.name.startsWith(\"krateo-role-\")" in exprs and "oldObject.metadata.labels['krateo.io/custom-role'] == 'true'" in exprs,
      "a ClusterRole may be deleted only with the prefix AND the custom-role label")
check("object.metadata.name.startsWith(\"krateo-role-\")" in exprs and "has(object.aggregationRule)" in exprs and "size(object.rules) == 0" in exprs,
      "a ClusterRole may be created only as an aggregation role with the prefix, the label and no raw rules")
check(all(v.get("reason") == "Forbidden" and v.get("message") for v in pol["spec"]["validations"]), "every validation names its refusal")

# Follows configuration.
docs = render("catalog.manage.enabled=true", "catalog.adminGroups={platform-ops,sre}", "aggregationRoles.namePrefix=r-")
binds = by_kind(docs, "ClusterRoleBinding")
check([s["name"] for s in binds["cr-grants-revoke"]["subjects"]] == ["platform-ops", "sre"], "groups are configurable")
pol = by_kind(docs, "ValidatingAdmissionPolicy")["cr-manage-guard"]
check('["platform-ops","sre"]' in pol["spec"]["matchConditions"][0]["expression"], "the guard follows the groups")
check('startsWith("r-")' in " ".join(v["expression"] for v in pol["spec"]["validations"]), "the guard follows the role prefix")

# Refusals, with the render above as the control.
for g in ("system:authenticated", "system:masters", "*", ""):
    r = run("catalog.manage.enabled=true", f"catalog.adminGroups={{{g}}}")
    check(r.returncode != 0, f"group {g!r} is refused with manage on")
check(run("catalog.manage.enabled=maybe").returncode != 0, "a non-boolean enabled is refused by the schema")
check(run("catalog.manage.extra=1").returncode != 0, "an unknown manage key is refused by the schema")

sys.exit(1 if failures else 0)
