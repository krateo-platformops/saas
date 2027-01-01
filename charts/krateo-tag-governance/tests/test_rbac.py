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


def is_ns_guard(d):
    return d["kind"] == "ValidatingPolicy" and d["metadata"]["name"].endswith("-namespace-tag-guard")


def form_guard(docs):
    return [d for d in docs if d["kind"] == "ValidatingPolicy" and d["metadata"]["name"].endswith("-tag-form-guard")]


def grants(docs):
    roles = {d["metadata"]["name"]: d["rules"] for d in docs if d["kind"] == "ClusterRole"}
    binds = {d["metadata"]["name"]: d for d in docs if d["kind"] == "ClusterRoleBinding"}
    return roles, binds


roles, binds = grants(render())
check(roles["tg-tag-policy-author"] == [{"apiGroups": ["policies.kyverno.io"], "resources": ["validatingpolicies"], "verbs": ["create"]}],
      "policy author: create validatingpolicies.policies.kyverno.io, nothing else")
check(roles["tg-tag-delegator"] == [{"apiGroups": [""], "resources": ["events"], "verbs": ["create"]}],
      "delegator: create events, nothing else")
check(roles["tg-tag-remediator"] == [{"apiGroups": ["apps"], "resources": ["deployments"], "verbs": ["patch"]}],
      "remediator: patch on the configured remediation targets only, and by default not on namespaces (opt-in)")
check(not [d for d in render() if is_ns_guard(d)], "by default no Namespace guard is rendered")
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

# The Namespace guard and the one patch-namespaces grant: off by default; on with namespaceGuard.enabled OR Apply tag on a Namespace.
def ns_patch(docs):
    return [d["metadata"]["name"] for d in docs if d["kind"] == "ClusterRole"
            for r in d["rules"] if "namespaces" in r["resources"] and "patch" in r["verbs"]]


check(ns_patch(render()) == [], "by default nobody is granted patch on namespaces by this chart")
for sets, why in ((("governance.remediation.namespaces.enabled=true",), "Apply tag on a Namespace"),
                  (("governance.namespaceGuard.enabled=true",), "namespaceGuard.enabled alone (rename)"),
                  (("governance.remediation.namespaces.enabled=true", "governance.namespaceGuard.enabled=true"), "both")):
    nd = render(*sets)
    check(ns_patch(nd) == ["tg-tag-namespace-patcher"], f"{why}: patch on namespaces is in ONE ClusterRole (tag-namespace-patcher), nowhere else")
    rn, bn = grants(nd)
    check(rn["tg-tag-remediator"] == [{"apiGroups": ["apps"], "resources": ["deployments"], "verbs": ["patch"]}], f"{why}: the remediator never carries namespaces")
    check(bn["tg-tag-namespace-patcher"]["subjects"] == [{"apiGroup": "rbac.authorization.k8s.io", "kind": "Group", "name": "admins"}], f"{why}: the patcher is bound to the guard groups")
    guards = [d for d in nd if is_ns_guard(d)]
    check(len(guards) == 1 and guards[0]["metadata"]["name"] == "tg-namespace-tag-guard", f"{why}: the guard policy comes with the grant")
check(not [d for d in render() if is_ns_guard(d)], "by default no Namespace guard is rendered")

nd = render("governance.remediation.namespaces.enabled=true")
g = [d for d in nd if is_ns_guard(d)][0]["spec"]
check(g["validationActions"] == ["Deny"] and g["matchConstraints"]["resourceRules"] == [{"apiGroups": [""], "apiVersions": ["v1"], "operations": ["UPDATE"], "resources": ["namespaces"]}],
      "the guard denies, on UPDATE of namespaces only")
cond = g["matchConditions"][0]["expression"]
check('["admins"]' in cond and "system:serviceaccounts" in cond, "the guard applies to the admin group and exempts service accounts")
vars_ = {v["name"]: v["expression"] for v in g["variables"]}
check("krateo.io/tag-keys" in vars_["tagKeyLists"], "with Apply tag on, the allowed keys are read from the tag policies' krateo.io/tag-keys")
for needle in ("krateo.io/", "kubernetes.io/", "k8s.io/", '"krateo.io/tenant"', "lowerAscii"):
    check(needle in vars_["neverKeys"], f"never-allowed label keys: {needle}")
check("k in variables.neverKeys" in vars_["refusedKeys"], "a never-allowed key is refused whatever the tag policies say")
gx = [d for d in render("governance.namespaceGuard.enabled=true", "governance.namespaceGuard.neverAllowedKeys={Billing-Id}") if is_ns_guard(d)][0]["spec"]
check('"billing-id"' in {v["name"]: v["expression"] for v in gx["variables"]}["neverKeys"], "neverAllowedKeys extends the never list (lower-cased)")
check(any("size(variables.refusedAnnotations) == 0" in v["expression"] for v in g["validations"]) and any("spec" in v["expression"] for v in g["validations"]), "the guard checks annotations and spec")
gr = [d for d in render("governance.namespaceGuard.enabled=true") if is_ns_guard(d)][0]["spec"]
check({v["name"]: v["expression"] for v in gr["variables"]}["tagKeyLists"] == "['']", "rename only (Apply tag off): no tag policy opens any label key")
gt = [d for d in render("governance.namespaceGuard.enabled=true", "governance.namespaceGuard.allowedAnnotations=null") if is_ns_guard(d)][0]["spec"]
check("in []" in {v["name"]: v["expression"] for v in gt["variables"]}["refusedAnnotations"], "an empty allowedAnnotations allows no annotation")
g2 = [d for d in render("governance.namespaceGuard.enabled=true", "governance.namespaceGuard.groups={ops}") if is_ns_guard(d)][0]
check('["ops"]' in g2["spec"]["matchConditions"][0]["expression"], "namespaceGuard.groups overrides rbac.groups for the guard")
g3 = [d for d in render("governance.namespaceGuard.enabled=true", "rbac.groups={platform-ops,sre}") if is_ns_guard(d)][0]
check('["platform-ops","sre"]' in g3["spec"]["matchConditions"][0]["expression"], "with no groups the guard follows rbac.groups")
r = render("governance.namespaceGuard.enabled=true", "governance.namespaceGuard.groups={system:authenticated}", expect_fail=True)
check(r.returncode != 0, "a broad guard group is refused")
r = subprocess.run(["helm", "template", "tg", CHART, "-n", "krateo-system", "--set-json",
                    'governance.remediation.targets=[{"group":"","kind":"Namespace","resource":"namespaces"}]'], capture_output=True, text=True)
check(r.returncode != 0 and "namespaces.enabled" in r.stderr, "a Namespace listed by hand in targets is refused (the grant never ships without the guard)")

# The tag form's guard: it comes with the remediator grant, for the same kinds and the same groups.
fg = form_guard(render())
check(len(fg) == 1 and fg[0]["spec"]["validationActions"] == ["Deny"], "the remediator grant comes with the tag form's guard, which denies")
sp = fg[0]["spec"]
check(sp["matchConstraints"]["resourceRules"] == [{"apiGroups": ["apps"], "apiVersions": ["*"], "operations": ["UPDATE"], "resources": ["deployments"]}], "the form guard covers the targets, on UPDATE, in every version")
conds = {c["name"]: c["expression"] for c in sp["matchConditions"]}
check('["admins"]' in conds["tag-form-group-and-not-a-service-account"] and "system:serviceaccounts" in conds["tag-form-group-and-not-a-service-account"], "the form guard applies to rbac.groups and exempts service accounts")
check(conds["not-the-portals-own-namespace"].endswith('!= "krateo-system"'), "the form guard leaves the portal's namespace out, krateo-system whatever the release namespace")
fv = {v["name"]: v["expression"] for v in sp["variables"]}
for needle in ("krateo.io/", "kubernetes.io/", "k8s.io/", '"krateo.io/tenant"'):
    check(needle in fv["refusedKeys"], f"form guard, never-allowed label keys: {needle}")
check([v["expression"] for v in sp["validations"]] == ["variables.onlyTags || variables.mayUpdate"], "the form guard lets tags through, and whoever may also update")
fx = form_guard(render("rbac.groups={ops}", "governance.remediation.guard.exceptNamespace=portal", "governance.namespaceGuard.neverAllowedKeys={Billing-Id}"))[0]["spec"]
check('["ops"]' in fx["matchConditions"][0]["expression"] and fx["matchConditions"][1]["expression"].endswith('!= "portal"')
      and '"billing-id"' in {v["name"]: v["expression"] for v in fx["variables"]}["refusedKeys"], "the form guard follows rbac.groups, exceptNamespace and neverAllowedKeys")
comp = ("governance.kinds[0].apiVersion=composition.krateo.io/v1", "governance.kinds[0].kind=Example", "governance.kinds[0].resource=examples", "governance.remediation.targets[0].group=composition.krateo.io",
        "governance.remediation.targets[0].kind=Example", "governance.remediation.targets[0].resource=examples")
check(form_guard(render(*comp)) == [], "a target of an excepted API group (composition.krateo.io) is not guarded")
check(form_guard(render(*comp, "governance.remediation.guard.exceptGroups=null"))[0]["spec"]["matchConstraints"]["resourceRules"][0]["apiGroups"] == ["composition.krateo.io"], "control: with no excepted group it is")
check(form_guard(render("rbac.enabled=false")) == [] and form_guard(render("governance.remediation.targets=null")) == [], "no grant, no form guard")


def on_cluster(*kinds, sets=()):
    """A render that knows the kinds of a cluster: helm lists single kinds only when it talks to one."""
    args = ["helm", "template", "tg", CHART, "-n", "krateo-system"]
    for k in kinds:
        args += ["--api-versions", k]
    for s in sets:
        args += ["--set", s]
    return subprocess.run(args, capture_output=True, text=True)


r = on_cluster("v1/Namespace")
check(r.returncode != 0 and "needs Kyverno 1.19 or later" in r.stderr, "a cluster without Kyverno's kind: the chart stops and says what it needs")
check(on_cluster("v1/Namespace", "policies.kyverno.io/v1/ValidatingPolicy").returncode == 0, "control: with the kind it renders")
check("needs Kyverno" not in on_cluster("v1/Namespace", sets=("rbac.enabled=false",)).stderr, "without the tag form it does not ask for it")
both = [d["metadata"]["name"] for d in render("governance.remediation.namespaces.enabled=true") if d["kind"] == "ValidatingPolicy"]
check(sorted(both) == ["tg-namespace-tag-guard", "tg-tag-form-guard"], "with Apply tag on a Namespace both guards are there")
check(form_guard(render("governance.remediation.namespaces.enabled=true"))[0]["spec"]["matchConstraints"] == sp["matchConstraints"], "and the form guard leaves Namespaces to theirs")

# No remediation targets: no remediator role or binding.
r4, b4 = grants(render("governance.remediation.targets=null"))
check("tg-tag-remediator" not in r4 and "tg-tag-remediator" not in b4, "no remediation targets: no remediator grant")
r4, _ = grants(render("governance.remediation.targets=null", "governance.remediation.namespaces.enabled=true"))
check("tg-tag-remediator" not in r4 and "tg-tag-namespace-patcher" in r4, "namespaces alone: no remediator, only the namespace patcher")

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
