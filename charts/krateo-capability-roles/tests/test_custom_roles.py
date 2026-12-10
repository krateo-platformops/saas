#!/usr/bin/env python3
"""Render checks for the custom-roles feature (templates/custom-roles.yaml): a request ConfigMap that
Kyverno turns into an aggregated ClusterRole, because the apiserver refuses an aggregationRule ClusterRole
to a caller without `escalate` and RBAC cannot scope a ClusterRole write.

Asserts what renders and what must never render:
  - nothing by default; the namespace, the admins' ConfigMap access (one namespace, no patch), the
    GeneratingPolicy (synchronize OFF, matches only labelled ConfigMaps in that namespace, names the role
    <prefix><name>-<uid8>), the ValidatingPolicy, the DeletingPolicy (prefix AND label AND no live
    request) and the ValidatingAdmissionPolicy (prefix AND label; DELETE reads oldObject; UPDATE needs the
    label on both objects) with their expressions;
  - the PREMISE: no role bound to catalog.adminGroups can create a policy of any Kyverno kind, no wildcard,
    no escalate, no ClusterRole write, and nothing in the chart grants the Kyverno controllers anything;
  - the prefix is disjoint from the built-in prefixes, and bad values are refused.
WHETHER THE APISERVER AND KYVERNO ENFORCE IT is proved on a live cluster in tests/e2e-kind.sh (step 14).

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


def named(docs, kind):
    return {d["metadata"]["name"]: d for d in docs if d["kind"] == kind}


ON = ("customRoles.enabled=true", "catalog.manage.enabled=true", "catalog.adminGroups={admins}")
POLICY_GROUPS = {"policies.kyverno.io", "kyverno.io", "wgpolicyk8s.io", "reports.kyverno.io", "*"}
KYVERNO_KINDS = {"generatingpolicies", "mutatingpolicies", "validatingpolicies", "deletingpolicies",
                 "imagevalidatingpolicies", "clusterpolicies", "policies", "cleanuppolicies",
                 "clustercleanuppolicies", "policyexceptions", "celpolicyexceptions"}

# --- off by default ---------------------------------------------------------------------------------
default = render()
check(not [d for d in default if d["kind"] in ("GeneratingPolicy", "DeletingPolicy", "ValidatingAdmissionPolicy")
           and "custom-roles" in d["metadata"]["name"]], "nothing is rendered by default")
check(not any(d["kind"] == "Namespace" and d["metadata"]["name"] == "krateo-custom-roles" for d in default),
      "the request namespace is not rendered by default")

# --- on ---------------------------------------------------------------------------------------------
docs = render(*ON)
NS = "krateo-custom-roles"
PFX = "krateo-custom-role-"
check(any(d["kind"] == "Namespace" and d["metadata"]["name"] == NS for d in docs), "the request namespace is rendered")
role = named(docs, "Role")["cr-custom-role-requests"]
check(role["metadata"]["namespace"] == NS, "the admins' Role is in the request namespace")
check(role["rules"] == [{"apiGroups": [""], "resources": ["configmaps"],
                         "verbs": ["get", "list", "watch", "create", "update", "delete"]}],
      "the Role is configmaps get, list, watch, create, update, delete: nothing else, no patch")
rb = named(docs, "RoleBinding")["cr-custom-role-requests"]
check(rb["subjects"] == [{"apiGroup": "rbac.authorization.k8s.io", "kind": "Group", "name": "admins"}] and rb["metadata"]["namespace"] == NS,
      "bound to catalog.adminGroups, in that namespace only")

gp = named(docs, "GeneratingPolicy")["cr-custom-roles"]["spec"]
check(gp["evaluation"]["synchronize"]["enabled"] is False,
      "synchronize is OFF (on, Kyverno reverts .rules against the aggregation controller in a loop)")
check(gp["evaluation"]["skipBackgroundRequests"] is False and gp["evaluation"]["generateExisting"]["enabled"] is False,
      "skipBackgroundRequests false, generateExisting off")
rr = gp["matchConstraints"]["resourceRules"]
check(len(rr) == 1 and rr[0]["resources"] == ["configmaps"] and rr[0]["operations"] == ["CREATE", "UPDATE"],
      "it matches ConfigMap CREATE and UPDATE only")
check(gp["matchConstraints"]["namespaceSelector"]["matchLabels"] == {"kubernetes.io/metadata.name": NS}
      and gp["matchConstraints"]["objectSelector"]["matchLabels"] == {"krateo.io/custom-role-request": "true"},
      "...in the request namespace, labelled krateo.io/custom-role-request=true")
vars_ = {v["name"]: v["expression"] for v in gp["variables"]}
check("krateo.io/capability" in vars_["catalog"] and "i in variables.catalog" in vars_["ok"] and ".matches('^[a-z0-9]([-a-z0-9]*[a-z0-9])?$')" in vars_["ok"],
      "the GeneratingPolicy re-checks that every id is a plain id the catalog installs")
check('"krateo-custom-role-" + string(object.metadata.name) + "-" + string(object.metadata.uid).substring(0, 8)' in vars_["role"],
      "the role is named <prefix><name>-<first 8 of the request uid>")
check('"krateo.io/custom-role": dyn("true")' in vars_["role"] and 'krateo.io/aggregated-role' in vars_["role"]
      and "aggregationRule" in vars_["role"] and "krateo.io/capability-id" in vars_["role"],
      "labelled custom-role and aggregated-role, aggregating on the capability-id label")
check("!variables.ok ? []" in vars_["role"], "a request that fails the re-check generates nothing")
check(gp["generate"] == [{"expression": 'generator.Apply("", variables.role)'}], "it generates one cluster-scoped object set")

vp = named(docs, "ValidatingPolicy")["cr-custom-role-requests"]["spec"]
msgs = [v["message"] for v in vp["validations"]]
check(vp["validationActions"] == ["Deny"], "the request policy denies")
for needle in ("labelled krateo.io/custom-role-request", "at most 40 characters", "only the data keys", "JSON list of 1 to 50",
               "never a selector", "the catalog installs"):
    check(any(needle in m for m in msgs), f"request validation: {needle}")

dp = named(docs, "DeletingPolicy")["cr-custom-roles-gc"]["spec"]
conds = {c["name"]: c["expression"] for c in dp["conditions"]}
check(dp["matchConstraints"]["objectSelector"]["matchLabels"] == {"krateo.io/custom-role": "true"}, "the GC selects labelled ClusterRoles")
check("startsWith(\"krateo-custom-role-\")" in conds["is-a-custom-role-by-prefix-and-label"]
      and 'krateo.io/custom-role"].orValue("") == "true"' in conds["is-a-custom-role-by-prefix-and-label"],
      "...and the condition requires the prefix AND the label, never the name alone")
check('"krateo-custom-role-" + c.metadata.name + "-" + string(c.metadata.uid).substring(0, 8) == object.metadata.name' in conds["its-request-is-gone"]
      and f'"v1", "configmaps", "{NS}"' in conds["its-request-is-gone"],
      "...and deletes only a role no live request (same name and uid) in the namespace produces")
check(dp["schedule"] == "*/1 * * * *", "the GC runs every minute by default")

vap = named(docs, "ValidatingAdmissionPolicy")["cr-custom-roles-controllers"]["spec"]
check(vap["failurePolicy"] == "Fail", "the admission policy fails closed")
check(vap["matchConstraints"]["resourceRules"][0]["operations"] == ["CREATE", "UPDATE", "DELETE"]
      and vap["matchConstraints"]["resourceRules"][0]["resources"] == ["clusterroles"], "it matches ClusterRole CREATE, UPDATE and DELETE")
mc = vap["matchConditions"][0]["expression"]
check("system:serviceaccount:kyverno:kyverno-background-controller" in mc and "system:serviceaccount:kyverno:kyverno-cleanup-controller" in mc,
      "it applies to the two Kyverno controller ServiceAccounts, matched by username")
check(vap["variables"][0]["expression"] == "request.operation == 'DELETE' ? oldObject : object", "on DELETE it reads oldObject")
v0 = vap["validations"][0]["expression"]
check('startsWith("krateo-custom-role-")' in v0 and "'krateo.io/custom-role'" in v0 and "== 'true'" in v0, "it requires the prefix AND the label")
v1 = vap["validations"][1]["expression"]
check("request.operation != 'UPDATE'" in v1 and 'oldObject.metadata.name.startsWith("krateo-custom-role-")' in v1 and "oldObject.metadata.labels['krateo.io/custom-role'] == 'true'" in v1,
      "on UPDATE the label must already be on the OLD object (and on the new one, by the first rule): nobody labels a built-in")
check(named(docs, "ValidatingAdmissionPolicyBinding")["cr-custom-roles-controllers"]["spec"]["validationActions"] == ["Deny"], "the binding denies")

# --- the premise: what group admins can do ------------------------------------------------------------
admin_rules = []
all_roles = {("Role", d["metadata"].get("namespace", ""), d["metadata"]["name"]): d for d in docs if d["kind"] == "Role"}
all_roles.update({("ClusterRole", "", d["metadata"]["name"]): d for d in docs if d["kind"] == "ClusterRole"})
for d in docs:
    if d["kind"] not in ("RoleBinding", "ClusterRoleBinding"):
        continue
    if not any(s["kind"] == "Group" and s["name"] == "admins" for s in d.get("subjects", [])):
        continue
    ref = d["roleRef"]
    key = (ref["kind"], d["metadata"].get("namespace", "") if ref["kind"] == "Role" else "", ref["name"])
    for r in (all_roles.get(key) or {}).get("rules", []):
        admin_rules.append((ref["name"], r))
check(len(admin_rules) > 0, "the premise test sees the rules bound to catalog.adminGroups")
bad = [(n, r) for n, r in admin_rules if set(r.get("apiGroups", [])) & POLICY_GROUPS]
check(not bad, f"PREMISE: no role bound to admins touches a Kyverno or policy API group {bad}")
# The page's own read grant (portal.readerGroups, in the page namespace) is `*` over the widget group only, get/list:
# the portal's page pattern. It is the one wildcard allowed, and only in exactly that shape.
PAGE_READ = {"apiGroups": ["widgets.templates.krateo.io"], "resources": ["*"], "verbs": ["get", "list"]}
bad = [(n, r) for n, r in admin_rules if r != PAGE_READ and set(r.get("resources", [])) & (KYVERNO_KINDS | {"*"})]
check(not bad, f"PREMISE: no role bound to admins names a Kyverno policy resource or a wildcard (the widget-group page read apart) {bad}")
bad = [(n, r) for n, r in admin_rules if "*" in r.get("verbs", []) or "escalate" in r.get("verbs", [])]
check(not bad, f"PREMISE: no role bound to admins has a wildcard verb or escalate {bad}")
bad = [(n, r) for n, r in admin_rules if "clusterroles" in r.get("resources", []) and set(r.get("verbs", [])) - {"get", "list", "watch"} and not (r.get("verbs") == ["bind"] and r.get("resourceNames"))]
check(not bad, f"PREMISE: admins cannot write a ClusterRole {bad}")
bad = [(n, r) for n, r in admin_rules if "validatingadmissionpolicies" in r.get("resources", []) or "validatingadmissionpolicybindings" in r.get("resources", [])]
check(not bad, f"PREMISE: admins cannot touch the admission policy that narrows the controllers {bad}")
config_rules = [(n, r) for n, r in admin_rules if "configmaps" in r.get("resources", [])]
check(config_rules == [("cr-custom-role-requests", role["rules"][0])], "admins hold ConfigMap access only through the namespaced Role")

# --- the chart gives the Kyverno controllers nothing ----------------------------------------------------
kyverno_subjects = [d["metadata"]["name"] for d in docs if d["kind"] in ("RoleBinding", "ClusterRoleBinding")
                    for s in d.get("subjects", []) if s["kind"] == "ServiceAccount" and s.get("namespace") == "kyverno"]
check(not kyverno_subjects, f"nothing in the chart is bound to a Kyverno ServiceAccount {kyverno_subjects}")
every_verb = [(d["metadata"]["name"], r) for d in docs if d["kind"] in ("Role", "ClusterRole") for r in d.get("rules", [])
              if "escalate" in r.get("verbs", []) or "bind" in r.get("verbs", []) and not r.get("resourceNames")]
check(not every_verb, f"no rendered role has escalate, or bind without resourceNames {every_verb}")

# --- the prefix --------------------------------------------------------------------------------------
check(not PFX.startswith("krateo-role-") and not "krateo-role-".startswith(PFX), "the default prefix is disjoint from the built-in prefix")
for pfx, why in (("krateo-role-x-", "starts with the built-in role prefix"), ("krateo-", "is a prefix of the built-in role prefix"),
                 ("krateo-capability-z-", "starts with the capability role prefix"), ("x", "has no trailing dash"),
                 ("Bad_-", "is not DNS-label shaped"), ("", "is empty")):
    r = run(*ON, f"customRoles.namePrefix={pfx}")
    check(r.returncode != 0, f"namePrefix {pfx!r} is refused ({why})")
r = run("customRoles.enabled=true", "catalog.adminGroups={system:masters}")
check(r.returncode != 0, "a system: group is refused as an admin group")
r = run("customRoles.enabled=true", "catalog.adminGroups={*}")
check(r.returncode != 0, "a wildcard admin group is refused")
custom = render(*ON, "customRoles.namePrefix=acme-role-", "customRoles.namespace=acme-requests", "customRoles.gcSchedule=*/5 * * * *",
                "customRoles.kyverno.namespace=kv", "customRoles.kyverno.backgroundServiceAccount=bg", "customRoles.kyverno.cleanupServiceAccount=cl")
text = yaml.safe_dump(custom)
check("krateo-custom-role-" not in text and "acme-role-" in text and "acme-requests" in text, "a custom prefix and namespace reach every policy")
check("system:serviceaccount:kv:bg" in text and "system:serviceaccount:kv:cl" in text and "kyverno:kyverno" not in text,
      "custom Kyverno ServiceAccounts reach the admission policy")
check(named(custom, "DeletingPolicy")["cr-custom-roles-gc"]["spec"]["schedule"] == "*/5 * * * *", "a custom GC schedule reaches the DeletingPolicy")

print(f"\n{len(failures)} failure(s)" if failures else "\nall passed")
sys.exit(1 if failures else 0)
