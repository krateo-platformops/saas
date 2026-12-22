#!/usr/bin/env python3
"""Render checks for the admin grants (templates/rbac.admin.yaml).

Every portal action runs as the caller, so the chart ships the verbs each form writes,
bound to platform administrators only. Asserts the exact rules, that nothing broader
sneaks in (no wildcard, no verb beyond a form's write), that a tenant group is never
bound, and that the disabled and unsafe-group cases behave.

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


def render(*sets, expect_fail=False):
    args = ["helm", "template", "tg", CHART, "-n", "krateo-system"]
    for s in sets:
        args += ["--set", s]
    r = subprocess.run(args, capture_output=True, text=True)
    if expect_fail:
        return r
    if r.returncode != 0:
        print(r.stderr)
        sys.exit(1)
    return [d for d in yaml.safe_load_all(r.stdout) if d]


def grants(docs):
    roles = {d["metadata"]["name"]: d["rules"] for d in docs if d["kind"] == "ClusterRole"}
    binds = {d["metadata"]["name"]: d for d in docs if d["kind"] == "ClusterRoleBinding"}
    return roles, binds


roles, binds = grants(render())
check(roles["tg-tag-policy-author"] == [{"apiGroups": ["policies.kyverno.io"], "resources": ["validatingpolicies"], "verbs": ["create"]}],
      "policy author: create validatingpolicies.policies.kyverno.io, nothing else")
check(roles["tg-tag-delegator"] == [{"apiGroups": [""], "resources": ["events"], "verbs": ["create"]}],
      "delegator: create events, nothing else")
check(roles["tg-tag-remediator"] == [{"apiGroups": ["apps"], "resources": ["deployments"], "verbs": ["patch"]},
                                      {"apiGroups": [""], "resources": ["namespaces"], "verbs": ["patch"]}],
      "remediator: patch on the configured remediation targets only")
check(set(roles) == set(binds), "every ClusterRole has a binding of the same name")
for name, b in binds.items():
    check(b["subjects"] == [{"apiGroup": "rbac.authorization.k8s.io", "kind": "Group", "name": "admins"}],
          f"{name} is bound to the admins group by default and nothing else")
    check(b["roleRef"]["kind"] == "ClusterRole" and b["roleRef"]["name"] == name, f"{name} references its own ClusterRole")
for name, rules in roles.items():
    flat = [x for r in rules for k in ("apiGroups", "resources", "verbs") for x in r[k]]
    check("*" not in flat, f"{name} has no wildcard")
    check(all(set(r["verbs"]) <= {"create", "patch"} for r in rules), f"{name} grants no verb beyond create/patch")

# A tenant group is never bound unless an operator lists it: the default binds only admins.
check(all(s["name"] != "tenants" for b in binds.values() for s in b["subjects"]), "no tenant group is bound by default")

# Configurable groups; targets drive the remediator rules.
roles2, binds2 = grants(render("rbac.groups={platform-ops,sre}"))
check([s["name"] for s in binds2["tg-tag-policy-author"]["subjects"]] == ["platform-ops", "sre"], "groups are configurable")

docs = render("governance.kinds[0].apiVersion=networking.k8s.io/v1",
              "governance.kinds[0].kind=Ingress", "governance.kinds[0].resource=ingresses",
              "governance.remediation.targets[0].group=networking.k8s.io",
              "governance.remediation.targets[0].kind=Ingress", "governance.remediation.targets[0].resource=ingresses")
r3, _ = grants(docs)
check({"apiGroups": ["networking.k8s.io"], "resources": ["ingresses"], "verbs": ["patch"]} in r3["tg-tag-remediator"],
      "remediator follows remediation.targets (the target's group)")

# No remediation targets: no remediator role or binding.
r4, b4 = grants(render("governance.remediation.targets=null"))
check("tg-tag-remediator" not in r4 and "tg-tag-remediator" not in b4, "no remediation targets: no remediator grant")

# Disabled renders nothing.
docs = render("rbac.enabled=false")
check(not [d for d in docs if d["kind"] in ("ClusterRole", "ClusterRoleBinding")]
      and all(d["metadata"]["namespace"] == "krateo-tag-governance" for d in docs if d["kind"] in ("Role", "RoleBinding")),
      "rbac.enabled=false renders no cluster-scoped grant (the page-namespace read Role/RoleBinding is not a write grant)")

# Broad groups are refused.
for g in ("system:authenticated", "system:unauthenticated", "*"):
    r = render(f"rbac.groups={{{g}}}", expect_fail=True)
    check(r.returncode != 0, f"group {g!r} is refused")
r = render("rbac.groups={}", expect_fail=True)
check(r.returncode != 0, "an empty group list is refused by the schema")

sys.exit(1 if failures else 0)
