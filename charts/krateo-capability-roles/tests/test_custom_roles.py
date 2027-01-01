#!/usr/bin/env python3
"""Render checks for the custom-roles feature (templates/custom-roles.yaml): a request ConfigMap that
Kyverno turns into an aggregated ClusterRole, because the apiserver refuses an aggregationRule ClusterRole
to a caller without `escalate` and RBAC cannot scope a ClusterRole write.

Asserts what renders and what must never render:
  - nothing by default; the namespace, the admins' ConfigMap access (one namespace, no patch), the
    GeneratingPolicy (synchronize OFF, matches only labelled ConfigMaps in that namespace, names the role
    <prefix><name>-<uid8>), the ValidatingPolicy, the clean-up (the scheduled check, or a DeletingPolicy: prefix AND label AND no live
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
check('"krateo-custom-role-" + string(object.metadata.name) + "-" + string(object.metadata.uid).substring(0, 8)' in vars_["roleName"],
      "the role is named <prefix><name>-<first 8 of the request uid>")
check('"krateo.io/custom-role": dyn("true")' in vars_["role"] and 'krateo.io/aggregated-role' in vars_["role"]
      and "aggregationRule" in vars_["role"] and "krateo.io/capability-id" in vars_["role"],
      "labelled custom-role and aggregated-role, aggregating on the capability-id label")
check("!variables.ok ? []" in vars_["role"], "a request that fails the re-check generates nothing")
check('"name": dyn(variables.roleName + "-bind")' in vars_["role"] and '"krateo.io/custom-role-bind": dyn("true")' in vars_["role"]
      and '"verbs": dyn(["bind"])' in vars_["role"] and '"resourceNames": dyn([variables.roleName])' in vars_["role"]
      and '"resources": dyn(["clusterroles"])' in vars_["role"],
      "it also generates the role's bind sibling: one bind rule on clusterroles naming ONLY the role, labelled custom-role-bind and nothing else of ours")
sib = vars_["role"].split('"name": dyn(variables.roleName + "-bind")')[1]
check("aggregationRule" not in sib and "custom-role\"" not in sib.replace('custom-role-bind', ''), "the sibling has no aggregationRule and no custom-role label")
check(gp["generate"] == [{"expression": 'generator.Apply("", variables.role)'}], "it generates one cluster-scoped object set")

vp = named(docs, "ValidatingPolicy")["cr-custom-role-requests"]["spec"]
msgs = [v["message"] for v in vp["validations"]]
check(vp["validationActions"] == ["Deny"], "the request policy denies")
for needle in ("labelled krateo.io/custom-role-request", "at most 40 characters", "only the data keys", "JSON list of 1 to 50",
               "never a selector", "the catalog installs"):
    check(any(needle in m for m in msgs), f"request validation: {needle}")

# The clean-up. The scheduled check does it where it is rendered (the default), else a DeletingPolicy: never both, never neither.
CHECK, PROBE, CVAP = "krateo-capability-roles:tenant-access-check", "krateo-capability-roles:tenant-access-check-probe", "krateo-tenant-access-check"
check(not named(docs, "DeletingPolicy"), "with the scheduled check there is no DeletingPolicy")
def check_env(ds):
    return {e["name"]: e["value"] for e in named(ds, "CronJob")["tenant-access-check"]["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]}
env = check_env(docs)
check((env["CUSTOM_NS"], env["CUSTOM_PREFIX"], env["PROBE"]) == (NS, PFX, PROBE), "...and the check knows the requests' namespace, the prefix and what to ask about")
check("CUSTOM_NS" not in check_env(default), "...which it doesn't by default")
wide = {"apiGroups": ["rbac.authorization.k8s.io"], "resources": ["clusterroles"], "verbs": ["list", "delete"]}
check(named(docs, "ClusterRole")[CHECK]["rules"][-1] == wide and wide not in named(default, "ClusterRole")[CHECK]["rules"],
      "it may list and delete ClusterRoles, with custom roles on only")
creq = named(docs, "Role")[CHECK]
check(creq["metadata"]["namespace"] == NS and creq["rules"] == [{"apiGroups": [""], "resources": ["configmaps"], "verbs": ["list"]}]
      and named(docs, "RoleBinding")[CHECK]["subjects"] == [{"kind": "ServiceAccount", "name": "tenant-access-check", "namespace": "krateo-system"}],
      "...and list the requests, in their namespace only")
target = named(docs, "ClusterRole")[PROBE]
check(target["rules"] == [] and not target["metadata"].get("labels") and "aggregationRule" not in target
      and not [d for d in docs if d["kind"] in ("RoleBinding", "ClusterRoleBinding") and d["roleRef"]["name"] == PROBE],
      "the ClusterRole it asks about gives nothing, has no label and is bound to nobody")
check(PROBE not in named(default, "ClusterRole"), "...and is not there by default")
vals = named(docs, "ValidatingAdmissionPolicy")[CVAP]["spec"]
own, = [v for v in vals["validations"] if v["message"] == env["REFUSAL"]]
check(vals["failurePolicy"] == "Fail" and 'request.operation == "DELETE"' in own["expression"] and f'startsWith("{PFX}")' in own["expression"]
      and 'labels["krateo.io/custom-role"] == "true"' in own["expression"] and 'labels["krateo.io/custom-role-bind"] == "true"' in own["expression"],
      "the admission policy lets this account delete a ClusterRole by the prefix AND a label, and the check knows its refusal by the text")
check("clusterroles" in vals["matchConstraints"]["resourceRules"][0]["resources"]
      and [v["expression"].startswith("request.operation") for v in named(default, "ValidatingAdmissionPolicy")[CVAP]["spec"]["validations"]] == [True],
      "by default it refuses this account every ClusterRole")

NO_CHECK = "tenantAccessCleanup.enabled=false"
alone = render(*ON, NO_CHECK)
check(not named(alone, "CronJob") and PROBE not in named(alone, "ClusterRole"), "without the check nothing of it is rendered")
check(list(named(render(*ON, "tenantAdmin.enabled=false", "tenantReader.enabled=false"), "DeletingPolicy")) == ["cr-custom-roles-gc"],
      "...also where there are no tenant bindings to check: the DeletingPolicy is there then")
dp = named(alone, "DeletingPolicy")["cr-custom-roles-gc"]["spec"]
conds = {c["name"]: c["expression"] for c in dp["conditions"]}
c1 = conds["is-ours-by-prefix-and-label"]
check("startsWith(\"krateo-custom-role-\")" in c1 and 'krateo.io/custom-role"].orValue("") == "true"' in c1
      and 'endsWith("-bind")' in c1 and 'krateo.io/custom-role-bind"].orValue("") == "true"' in c1 and list(conds)[0] == "is-ours-by-prefix-and-label",
      "the GC's FIRST condition requires the prefix AND a label (custom-role, or the -bind suffix AND custom-role-bind), never the name alone")
check('"krateo-custom-role-" + c.metadata.name + "-" + string(c.metadata.uid).substring(0, 8) == (object.metadata.name.endsWith("-bind")' in conds["its-request-is-gone"]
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
vv = {v["name"]: v["expression"] for v in vap["variables"]}
check('startsWith("krateo-custom-role-")' in vv["isCustom"] and "'krateo.io/custom-role'" in vv["isCustom"] and "== 'true'" in vv["isCustom"] and "!variables.tname.endsWith('-bind')" in vv["isCustom"],
      "a custom role is the prefix AND the label, and never a -bind name")
check("endsWith('-bind')" in vv["isBind"] and "'krateo.io/custom-role-bind'" in vv["isBind"] and "!('krateo.io/custom-role' in variables.tlabels)" in vv["isBind"],
      "a bind sibling is the prefix, the -bind suffix and the bind label, and not the custom-role label")
check(vap["validations"][0]["expression"] == "variables.isCustom || variables.isBind || variables.isPortalRead",
      "a controller may write only a custom role, its bind sibling, or (background controller only) a portal read role")
vx = {n: v["expression"] for n, v in enumerate(vap["validations"])}
allv = "\n".join(vx.values())
check("aggregate-to-" in allv and "'krateo.io/capability'" in allv and "'krateo.io/capability-id'" in allv, "a generated role may not carry aggregate-to-*, krateo.io/capability or capability-id")
check("size(s.matchLabels) == 1" in allv and "!has(s.matchExpressions)" in allv and "'krateo.io/capability-id' in s.matchLabels" in allv,
      "a custom role aggregates only matchLabels {krateo.io/capability-id: <id>} selectors")
check("request.operation == 'CREATE' && size(variables.newRules) == 0" in allv and "size(variables.newRules) == 0 || variables.newRules == variables.oldRules" in allv and "object.rules != null" in vv["newRules"],
      "a custom role has no rules on CREATE, and an UPDATE leaves them as they were or blank, never set")
check("variables.newRules == [{'apiGroups': ['rbac.authorization.k8s.io'], 'resources': ['clusterroles'], 'verbs': ['bind'], 'resourceNames': [string(variables.siblingOf)]}]" in allv
      and "!has(object.aggregationRule)" in allv and "siblingOf" in vv,
      "a bind sibling has EXACTLY one rule, bind on clusterroles naming exactly its own custom role (derived from its name), and no aggregationRule")
v1 = vap["validations"][1]["expression"]
check("request.operation != 'UPDATE'" in v1 and 'oldObject.metadata.name.startsWith("krateo-custom-role-")' in v1 and "oldObject.metadata.labels['krateo.io/custom-role'] == 'true'" in v1 and "oldObject.metadata.labels['krateo.io/custom-role-bind'] == 'true'" in v1,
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
bad = [(n, r) for n, r in admin_rules if set(r.get("resources", [])) & (KYVERNO_KINDS | {"*"})]
check(not bad, f"PREMISE: no role bound to admins names a Kyverno policy resource or a wildcard {bad}")
bad = [(n, r) for n, r in admin_rules if "*" in r.get("verbs", []) or "escalate" in r.get("verbs", [])]
check(not bad, f"PREMISE: no role bound to admins has a wildcard verb or escalate {bad}")
bad = [(n, r) for n, r in admin_rules if "clusterroles" in r.get("resources", []) and set(r.get("verbs", [])) - {"get", "list", "watch"} and not (r.get("verbs") == ["bind"] and r.get("resourceNames"))]
check(not bad, f"PREMISE: admins cannot write a ClusterRole {bad}")
bad = [(n, r) for n, r in admin_rules if "validatingadmissionpolicies" in r.get("resources", []) or "validatingadmissionpolicybindings" in r.get("resources", [])]
check(not bad, f"PREMISE: admins cannot touch the admission policy that narrows the controllers {bad}")
config_rules = [(n, r) for n, r in admin_rules if "configmaps" in r.get("resources", [])]
check(config_rules == [("cr-custom-role-requests", role["rules"][0])], "admins hold ConfigMap access only through the namespaced Role")

# --- the portal exception: every condition together, never the name alone ----------------------------------
check(vv["portalBackground"].strip() == 'request.userInfo.username == "system:serviceaccount:kyverno:kyverno-background-controller"',
      "portal exception: the requester is the BACKGROUND controller only (not the cleanup controller)")
check(vv["portalRest"].strip().startswith('variables.tname.startsWith("portal-admins-read-api-")'),
      "portal exception: the name starts <release>-admins-read-api- (release portal by default)")
check("[a-z]([-a-z0-9]*[a-z0-9])?[.][a-z0-9]" in vv["portalGroup"] and "<= 253" in vv["portalGroup"] and "indexOf('.')" in vv["portalGroup"],
      "portal exception: the name is <first segment with dots excluded and hyphens allowed>.<group>, the group the rest")
check("'portal.krateo.io/aggregate-to-admins-read'] == \"portal\"" in vv["portalLabelsOk"] and "'portal.krateo.io/admins-read-group'" in vv["portalLabelsOk"] and "{32}" in vv["portalLabelsOk"],
      "portal exception: the aggregate label equals the release and the group label has 32 hex characters")
check(vv["isPortalRead"] == "variables.portalBackground && variables.portalGroup != '' && variables.portalLabelsOk", "portal exception: requester AND name AND labels, together")
pv = [x for x in vap["validations"] if "portal read role" in x["message"] and "exactly one rule" in x["message"]]
check(len(pv) == 1, "portal exception: one rule-content validation")
pe = pv[0]["expression"] if pv else ""
for needle, why in (("!has(object.aggregationRule)", "no aggregationRule"), ("size(variables.newRules) == 1", "exactly one rule"),
                    ("k in ['apiGroups', 'resources', 'verbs']", "no other rule key (no nonResourceURLs, no resourceNames)"),
                    ("apiGroups == [variables.portalGroup]", "exactly the one group in the name (so never the empty group or *)"),
                    ("resources == ['*']", "resources exactly [*]"), ("size(variables.newRules[0].verbs) > 0", "at least one verb"),
                    ("v in ['get', 'list', 'watch']", "verbs only get, list, watch")):
    check(needle in pe, f"portal exception rule: {why}")
check(pe.startswith("request.operation == 'DELETE' || !variables.isPortalRead ||"), "portal exception rule: not applied to DELETE (name and labels of the old object are checked instead)")
check("|| variables.oldIsPortalRead" in vx[1] and "request.operation == 'UPDATE'" in vv["oldIsPortalRead"] and "variables.portalBackground" in vv["oldIsPortalRead"],
      "portal exception: on UPDATE the OLD object must already be a portal read role (name and labels), by the background controller")
check("rbac.authorization.k8s.io/aggregate-to-" in allv, "portal exception: a portal role still may not carry aggregate-to-* (it cannot join the built-in roles)")
check(vap["matchConstraints"]["resourceRules"][0]["resources"] == ["clusterroles"], "portal exception: ClusterRoles only (no binding is matched or admitted)")
# the release is a value; empty switches the exception off; another release reaches every expression
off = render(*ON, "customRoles.portalAdminsRead.release=")
voff = named(off, "ValidatingAdmissionPolicy")["cr-custom-roles-controllers"]["spec"]
check(voff["validations"][0]["expression"] == "variables.isCustom || variables.isBind" and "isPortalRead" not in str(voff)
      and not any(v["name"].startswith("portal") for v in voff["variables"]), "an empty release renders no exception at all")
other = render(*ON, "customRoles.portalAdminsRead.release=acme")
vother = named(other, "ValidatingAdmissionPolicy")["cr-custom-roles-controllers"]["spec"]
tother = str(vother)
check("acme-admins-read-api-" in tother and "== \"acme\"" in tother and "portal-admins-read-api-" not in tother,
      "another release reaches every expression, no hard-coded name remains")
r = run(*ON, "customRoles.portalAdminsRead.release=Bad_Name")
check(r.returncode != 0, "a release that is not DNS-label shaped is refused")
r = run(*ON, "customRoles.portalAdminsRead.release=krateo-custom-role", "customRoles.namePrefix=krateo-custom-role-admins-read-api-")
check(r.returncode != 0, "a release whose role prefix overlaps customRoles.namePrefix is refused")

# --- the admins' bind grant for generated roles --------------------------------------------------------------
agg = named(docs, "ClusterRole")["cr-catalog-bind-custom"]
check(agg["aggregationRule"] == {"clusterRoleSelectors": [{"matchLabels": {"krateo.io/custom-role-bind": "true"}}]} and not agg.get("rules"),
      "the chart owns an aggregated ClusterRole that selects ONLY the bind label, and has no rules of its own")
crb = named(docs, "ClusterRoleBinding")["cr-catalog-bind-custom"]
check(crb["roleRef"]["name"] == "cr-catalog-bind-custom" and crb["subjects"] == [{"apiGroup": "rbac.authorization.k8s.io", "kind": "Group", "name": "admins"}],
      "...bound to catalog.adminGroups")
check(not [d for d in default if d["metadata"]["name"] == "cr-catalog-bind-custom"], "...and absent when customRoles is off")

# --- the chart gives the Kyverno controllers nothing ----------------------------------------------------
kyverno_subjects = [d["metadata"]["name"] for d in docs if d["kind"] in ("RoleBinding", "ClusterRoleBinding")
                    for s in d.get("subjects", []) if s["kind"] == "ServiceAccount" and s.get("namespace") == "kyverno"]
check(kyverno_subjects == [], f"nothing in the chart is bound to a Kyverno ServiceAccount {kyverno_subjects}")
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
custom = render(*ON, "customRoles.namePrefix=acme-role-", "customRoles.namespace=acme-requests", "customRoles.gcSchedule=*/5 * * * *", NO_CHECK,
                "customRoles.kyverno.namespace=kv", "customRoles.kyverno.backgroundServiceAccount=bg", "customRoles.kyverno.cleanupServiceAccount=cl")
text = yaml.safe_dump(custom)
check("krateo-custom-role-" not in text and "acme-role-" in text and "acme-requests" in text, "a custom prefix and namespace reach every policy")
check("system:serviceaccount:kv:bg" in text and "system:serviceaccount:kv:cl" in text and "kyverno:kyverno" not in text,
      "custom Kyverno ServiceAccounts reach the admission policy")
check(named(custom, "DeletingPolicy")["cr-custom-roles-gc"]["spec"]["schedule"] == "*/5 * * * *", "a custom GC schedule reaches the DeletingPolicy")
moved = render(*ON, "customRoles.namePrefix=acme-role-", "customRoles.namespace=acme-requests")
check("krateo-custom-role-" not in yaml.safe_dump(moved) and check_env(moved)["CUSTOM_PREFIX"] == "acme-role-" and check_env(moved)["CUSTOM_NS"] == "acme-requests",
      "a custom prefix and namespace reach the check and its admission policy")

print(f"\n{len(failures)} failure(s)" if failures else "\nall passed")
sys.exit(1 if failures else 0)
