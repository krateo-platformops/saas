#!/usr/bin/env bash
# Regression test for the tenant role policies (templates/tenant-admin-policies.yaml).
#
# 1. The rendered policies agree with the chart: the role list is exactly the catalog's roles
#    (aggregationRoles.roles plus tenantReader.roleName), every GeneratingPolicy evaluates the
#    background controller's requests (onboarding creates tenant namespaces through it), and the
#    chart renders no ClusterRoleBinding.
#    The binding is conditioned on the login not being a machine, read from the one annotation
#    of its clientconfig Secret; with no strategies listed, no Secret is looked up at all.
# 2. An invalid tenantAdmin.defaultRole fails the render.
# 3. `kyverno test` runs each case in tests/tenant-admin against the policies as rendered:
#    the guard accepts a valid roles ConfigMap, refuses an unknown role, a malformed user name
#    and binaryData, and ignores other ConfigMaps; the binding gives a tenant the default
#    RoleBinding when no roles ConfigMap exists.
# Role changes through the ConfigMap, the resync and the machine rule need a cluster (resource.Get,
# background controller): they are verified on a live install.
#
# Requires: helm, kyverno CLI (>= 1.19), python3 with PyYAML. Run from anywhere.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CHART="$(dirname "$HERE")"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

helm template cr "$CHART" --show-only templates/tenant-admin-policies.yaml > "$WORK/policies.yaml"
# catalog.enabled=false: the catalog admin grants are the only ClusterRoleBindings the chart renders, bound to
# platform admin groups (tests/test_catalog_admin.py); this check is about tenant grants.
helm template cr "$CHART" --set catalog.enabled=false > "$WORK/all.yaml"

python3 -I - "$WORK/policies.yaml" "$WORK/all.yaml" "$CHART/values.yaml" <<'PY'
import json, sys, yaml
pol = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
alld = [d for d in yaml.safe_load_all(open(sys.argv[2])) if d]
vals = yaml.safe_load(open(sys.argv[3]))
want = [r["name"] for r in vals["aggregationRoles"]["roles"]] + [vals["tenantReader"]["roleName"]]
byname = {p["metadata"]["name"]: p for p in pol}
assert set(byname) == {"tenant-admin-binding", "tenant-roles-guard", "tenant-roles-resync"}, \
    "FAIL  rendered policies: %s" % sorted(byname)
for name in ("tenant-admin-binding", "tenant-roles-guard"):
    roles = {v["name"]: v["expression"] for v in byname[name]["spec"]["variables"]}["roles"]
    assert json.loads(roles) == want, "FAIL  %s roles %s, want the catalog's %s" % (name, roles, want)
print("PASS  binding and guard list exactly the catalog's roles: %s" % want)
skip = (byname["tenant-admin-binding"]["spec"].get("evaluation") or {}).get("skipBackgroundRequests")
assert skip is False, "FAIL  tenant-admin-binding: evaluation.skipBackgroundRequests is %r, want false" % skip
print("PASS  tenant-admin-binding evaluates the background controller's requests")
orphan = ((byname["tenant-admin-binding"]["spec"].get("evaluation") or {}).get("orphanDownstreamOnPolicyDelete") or {}).get("enabled")
assert orphan is True, "FAIL  tenant-admin-binding: evaluation.orphanDownstreamOnPolicyDelete.enabled is %r, want true" % orphan
print("PASS  tenant-admin-binding orphans its RoleBindings on policy delete")
bvars = {v["name"]: v["expression"] for v in byname["tenant-admin-binding"]["spec"]["variables"]}
assert bvars["bindings"].lstrip().startswith("!variables.isMachine &&"), \
    "FAIL  tenant-admin-binding: the binding is not conditioned on the login not being a machine"
for s in vals["tenantAdmin"]["machineIdentities"]["strategies"]:
    assert json.dumps(s) in bvars["isMachine"], "FAIL  isMachine does not name strategy %r" % s
assert ".data" not in bvars["isMachine"] and "authn.krateo.io/strategy" in bvars["isMachine"], \
    "FAIL  isMachine must read the strategy annotation and never the Secret's data"
print("PASS  the binding skips machines, by the strategy annotation only")
# the access label is a mandatory part of the AND chain, next to the machine condition, and the match is exact (no case folding)
assert "&& !variables.blocked &&" in bvars["bindings"] and bvars["bindings"].lstrip().startswith("!variables.isMachine && !variables.blocked &&"), \
    "FAIL  tenant-admin-binding: the access label is not part of the AND chain after the machine condition"
assert bvars["blocked"].endswith('== "none"') and "lowerAscii" not in bvars["blocked"] and "upperAscii" not in bvars["blocked"], \
    "FAIL  tenant-admin-binding: the access label match must be exact, value none"
print("PASS  the admin binding reads the access label exactly (none)")
crbs = [(d["metadata"]["name"], [(s["kind"], s.get("namespace"), s["name"]) for s in d["subjects"]]) for d in alld if d["kind"] == "ClusterRoleBinding"]
assert crbs == [("krateo-capability-roles:tenant-access-check", [("ServiceAccount", "default", "tenant-access-check")])], \
    "FAIL  the chart renders another ClusterRoleBinding than the scheduled check's; tenant grants must be namespaced: %s" % crbs
print("PASS  the only ClusterRoleBinding is the scheduled check's")
PY

if helm template cr "$CHART" --set tenantAdmin.defaultRole=emperor >/dev/null 2>&1; then
  echo "FAIL  an invalid tenantAdmin.defaultRole rendered"; exit 1
fi
echo "PASS  an invalid tenantAdmin.defaultRole fails the render"

if helm template cr "$CHART" --set-json 'tenantAdmin.machineIdentities.strategies=[]' \
     --show-only templates/tenant-admin-policies.yaml | grep -E 'isMachine|"secrets"' >/dev/null; then
  echo "FAIL  with no machine strategies the binding still looks a Secret up"; exit 1
fi
echo "PASS  with no machine strategies no Secret is looked up"

# Who is a person (tenantIdentity). At the defaults nothing about a Person is rendered; with source person no Secret is looked up,
# and "no Person" is an explicit result (an existing binding is generated again), never a condition that stops matching.
helm template cr "$CHART" > "$WORK/default.yaml"
# The script of the scheduled check is the same at every setting and names the kind; whether it asks is PEOPLE_NS (below).
python3 -I -c 'import sys, yaml
print(yaml.safe_dump_all(d for d in yaml.safe_load_all(open(sys.argv[1])) if d and (d["kind"], d["metadata"]["name"]) != ("ConfigMap", "tenant-access-check")))' \
  "$WORK/default.yaml" > "$WORK/default-objects.yaml" || { echo "FAIL  the default render cannot be read"; exit 1; }
grep -c '^kind: GeneratingPolicy' "$WORK/default-objects.yaml" >/dev/null || { echo "FAIL  control: no policy in what is searched"; exit 1; }
if grep -E 'person\.authn\.krateo\.io|tenant-person-resync|tenant-identity-report' "$WORK/default-objects.yaml" >/dev/null; then
  echo "FAIL  the default render mentions the Person object"; exit 1
fi
echo "PASS  at the defaults nothing about a Person is rendered"
if helm template cr "$CHART" --set tenantIdentity.source=person > /dev/null 2> "$WORK/no-ns.txt"; then
  echo "FAIL  source person rendered without peopleNamespace"; exit 1
fi
grep 'tenantIdentity.source person needs tenantIdentity.peopleNamespace' "$WORK/no-ns.txt" >/dev/null \
  || { echo "FAIL  the render failed for another reason"; cat "$WORK/no-ns.txt"; exit 1; }
echo "PASS  source person without peopleNamespace fails the render and says why"
helm template cr "$CHART" --set tenantIdentity.peopleNamespace=authn-people > "$WORK/report.yaml"
helm template cr "$CHART" --set tenantAccessCleanup.enabled=false > "$WORK/off.yaml"
helm template cr "$CHART" --set tenantIdentity.source=person --set tenantIdentity.peopleNamespace=authn-people > "$WORK/person.yaml"
python3 -I - "$WORK/default.yaml" "$WORK/report.yaml" "$WORK/person.yaml" "$CHART/../../policies/kyverno/kyverno-values.yaml" "$WORK/off.yaml" <<'PY'
import json, sys, yaml
def load(p): return {(d["kind"], d["metadata"]["name"]): d for d in yaml.safe_load_all(open(p)) if d}
default, report, person, off = (load(p) for p in (*sys.argv[1:4], sys.argv[5]))
REPORT, RESYNC, BIND = ("ValidatingPolicy", "tenant-identity-report"), ("MutatingPolicy", "tenant-person-resync"), ("GeneratingPolicy", "tenant-admin-binding")
READER = ("GeneratingPolicy", "krateo-tenant-reader-binding")
NAME = "krateo-capability-roles:kyverno-people"
NAMED, CHECK, VAP = "tenant-access-check", "krateo-capability-roles:tenant-access-check", "krateo-tenant-access-check"
JOB, THEIRS = ("CronJob", NAMED), {("Role", CHECK), ("RoleBinding", CHECK)}
PARTS = {JOB, ("ServiceAccount", NAMED), ("ConfigMap", NAMED), ("ClusterRole", CHECK), ("ClusterRoleBinding", CHECK), ("ValidatingAdmissionPolicy", VAP),
         ("ValidatingAdmissionPolicyBinding", VAP), ("MutatingPolicy", "tenant-access-resync"), ("Role", CHECK + "-roles"), ("RoleBinding", CHECK + "-roles")}
LIST = "krateo-capability-roles:kyverno-rolebindings"
RIGHT = {("Role", NAME), ("RoleBinding", NAME), ("ClusterRole", LIST), ("ClusterRoleBinding", LIST)}
def must(ok, what):
    if not ok: sys.exit("FAIL  " + what)
    print("PASS  " + what)
must({k: v for k, v in report.items() if k not in {REPORT} | RIGHT} == default and {REPORT} | RIGHT <= set(report), "peopleNamespace alone adds the report and the right to read a Person, and changes nothing else")
changed = {k for k in person if person[k] != default.get(k)}
must(changed == {REPORT, RESYNC, BIND, READER, JOB} | RIGHT | THEIRS and set(default) <= set(person), "source person changes the two binding policies and the scheduled check, and adds the report, the resync and the rights, nothing else")
def narrow(d):
    role, binding = d.get(("Role", NAME)), d.get(("RoleBinding", NAME))
    return role is not None and binding is not None and role["rules"] == [{"apiGroups": ["person.authn.krateo.io"], "resources": ["people"], "verbs": ["get"]}] \
        and role["metadata"]["namespace"] == binding["metadata"]["namespace"] == "authn-people" and binding["roleRef"]["name"] == NAME \
        and [(s["kind"], s["namespace"], s["name"]) for s in binding["subjects"]] == [("ServiceAccount", "kyverno", "kyverno-background-controller"), ("ServiceAccount", "kyverno", "kyverno-reports-controller")] \
        and not [k for k, v in d.items() if k[0] == "ClusterRole" and "person.authn.krateo.io" in str(v)]
must(narrow(person) and narrow(report), "Kyverno may get a Person in the one namespace, and nothing more")
def lists(d):
    return d[("ClusterRole", LIST)]["rules"] == [{"apiGroups": ["rbac.authorization.k8s.io"], "resources": ["rolebindings"], "verbs": ["list"]}] \
        and d[("ClusterRoleBinding", LIST)]["roleRef"]["name"] == LIST and d[("ClusterRoleBinding", LIST)]["subjects"] == d[("RoleBinding", NAME)]["subjects"][:2]
must(lists(person) and lists(report), "the same two controllers may list RoleBindings, and nothing more")
wide = yaml.safe_load(yaml.safe_dump(person[("Role", NAME)])); wide["rules"][0]["verbs"].append("list")
must(not narrow({**person, ("Role", NAME): wide}), "PLANTED: the same check refuses a wider right")
must("person.authn.krateo.io" not in open(sys.argv[4]).read(), "that right stands in one place: Kyverno's own values don't carry it")
must(person[RESYNC]["metadata"]["labels"]["reports.kyverno.io/disabled"] == "true", "Kyverno's reports controller is not made to watch Person objects")
def keeps(d):
    v = {x["name"]: x["expression"] for x in d["spec"]["variables"]}
    return v["bindings"].lstrip().startswith("(variables.isActivePerson || variables.isBound) && !variables.blocked &&") and "secrets" not in str(d["spec"]) \
        and [c["name"] for c in d["spec"]["matchConditions"]] == ["has-tenant-user"]
ended = lambda d: [x["expression"] for x in d["spec"]["variables"] if x["name"] in ("blocked", "accessEnded")]
mark = 'object.metadata.?labels[?"identity.krateo.io/access"].orValue("") == "none"'
must(ended(default[BIND]) == ended(default[READER]) == [mark], "by default the access has ended by the label only, for both bindings")
def env(d): return {e["name"]: e["value"] for e in d[JOB]["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]}
must(env(default)["PEOPLE_NS"] == env(report)["PEOPLE_NS"] == "" and env(person)["PEOPLE_NS"] == "authn-people", "the scheduled check asks for Person objects with source person only")
names = ["krateo-tenant-reader", "krateo-tenant-org-admin", "krateo-tenant-admin", "krateo-tenant-operator", "krateo-tenant-read-only", "krateo-tenant-auditor"]
def rights(d): return d[("ClusterRole", CHECK)]["rules"] == [{"apiGroups": [""], "resources": ["namespaces"], "verbs": ["list"]},
    {"apiGroups": ["rbac.authorization.k8s.io"], "resources": ["rolebindings"], "verbs": ["list"]},
    {"apiGroups": ["rbac.authorization.k8s.io"], "resources": ["rolebindings"], "resourceNames": names, "verbs": ["delete"]}]
must(rights(default) and rights(person), "the scheduled check may list namespaces and RoleBindings and delete exactly the generated names")
loose = yaml.safe_load(yaml.safe_dump(default[("ClusterRole", CHECK)])); del loose["rules"][2]["resourceNames"]
must(not rights({("ClusterRole", CHECK): loose}), "PLANTED: the same check refuses the right without names")
must(person[("Role", CHECK)]["rules"] == [{"apiGroups": ["person.authn.krateo.io"], "resources": ["people"], "verbs": ["list"]}] and person[("Role", CHECK)]["metadata"]["namespace"] == "authn-people", "with source person it may list Person objects in the one namespace, and nothing more")
def reads_list(d): r = d[("Role", CHECK + "-roles")]; return r["metadata"]["namespace"] == "krateo-system" and r["rules"] == [{"apiGroups": [""], "resources": ["configmaps"], "resourceNames": ["tenant-roles"], "verbs": ["get"]}]
must(reads_list(default) and reads_list(person), "it may read the one ConfigMap with the listed roles, and no other")
loose = yaml.safe_load(yaml.safe_dump(default[("Role", CHECK + "-roles")])); del loose["rules"][0]["resourceNames"]
must(not reads_list({("Role", CHECK + "-roles"): loose}), "PLANTED: the same check refuses the right without the name")
policy = {x["name"]: x["expression"] for x in default[BIND]["spec"]["variables"]}
e = env(default)
must(sorted(json.loads(e["ROLES"])) == sorted(json.loads(policy["roles"])) and json.dumps(e["DEFAULT_ROLE"]) in policy["role"] and json.dumps(e["ROLE_PREFIX"]) in policy["bindings"]
     and json.dumps(e["LISTED_NAME"]) in policy["tenantRoles"] and json.dumps(e["LISTED_NS"]) in policy["tenantRoles"] and json.dumps(e["READER_ROLE"]) in policy["bindings"] and e["ADMIN_POLICY"] == BIND[1],
     "the scheduled check judges the role by the policy's own list, default, prefix and ConfigMap")
job = default[JOB]["spec"]
must(job["concurrencyPolicy"] == "Forbid" and job["startingDeadlineSeconds"] == 60 and job["jobTemplate"]["spec"]["activeDeadlineSeconds"] == 240 and job["jobTemplate"]["spec"]["backoffLimit"] == 0, "one run at a time, with a deadline")
must(job["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["resources"]["limits"] == {"memory": "256Mi"}, "the memory limit of a run is the value's")
asks = lambda d: [e["value"] for e in d[JOB]["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"] if e["name"] == "PEOPLE_NS"]
must(asks(default) == [""] and asks(person) == ["authn-people"], "the scheduled check asks for Person objects with source person only")
must(set(default) - set(off) == PARTS and all(default[k] == v for k, v in off.items()), "switched off, exactly these ten objects are missing")
must(not [k for k in default if k[0] == "DeletingPolicy"], "no DeletingPolicy at the defaults")
must(ended(person[BIND]) == ended(person[READER]) == ended(person[REPORT]) == ended(report[REPORT]) == [mark + " || variables.isBlockedPerson"], "source person: the label or a blocked person, the same words in both bindings and the report")
must(keeps(person[BIND]), "source person: not blocked, and active or already bound, no Secret, and no match condition about the Person")
must(not keeps(default[BIND]), "PLANTED: the same check refuses the policy that reads the Secret")
r = person[RESYNC]["spec"]
must(r["failurePolicy"] == "Ignore" and person[REPORT]["spec"]["validationActions"] == ["Audit"], "a sign-in never waits for the resync, and the report refuses nothing")
PY

# The role from the user's groups (tenantAdmin.groupRoles).
P=(--set tenantIdentity.source=person --set tenantIdentity.peopleNamespace=authn-people)
G=(--set 'tenantAdmin.groupRoles[0].group=/auditors' --set 'tenantAdmin.groupRoles[0].role=auditor')
helm template cr "$CHART" "${P[@]}" "${G[@]}" > "$WORK/groups.yaml"
refuses() { # refuses <text> <what> <helm arguments>: the render fails, and for this reason
  local t="$1" w="$2"; shift 2
  if helm template cr "$CHART" "$@" > /dev/null 2> "$WORK/refused.txt"; then echo "FAIL  $w: it rendered"; exit 1; fi
  grep -F -- "$t" "$WORK/refused.txt" > /dev/null || { echo "FAIL  $w: another reason"; cat "$WORK/refused.txt"; exit 1; }
  echo "PASS  $w"; }
refuses 'groupRoles needs tenantIdentity.source person' "groupRoles without source person is refused" "${G[@]}"
refuses "is not one of the catalog's roles" "a role outside the catalog is refused" "${P[@]}" --set 'tenantAdmin.groupRoles[0].group=/a' --set 'tenantAdmin.groupRoles[0].role=nobody'
refuses 'is listed twice' "a group listed twice is refused" "${P[@]}" "${G[@]}" --set 'tenantAdmin.groupRoles[1].group=/auditors' --set 'tenantAdmin.groupRoles[1].role=operator'
python3 -I - "$WORK/person.yaml" "$WORK/groups.yaml" <<'PY'
import json, sys, yaml
person, groups = ({(d["kind"], d["metadata"]["name"]): d for d in yaml.safe_load_all(open(p)) if d} for p in sys.argv[1:3])
def must(ok, what):
    if not ok: sys.exit("FAIL  " + what)
    print("PASS  " + what)
BIND, GUARD, LIST = ("GeneratingPolicy", "tenant-admin-binding"), ("ValidatingPolicy", "tenant-roles-guard"), ("MutatingPolicy", "tenant-roles-resync")
RESYNC, REPORT = ("MutatingPolicy", "tenant-person-resync"), ("ValidatingPolicy", "tenant-identity-report")
JOB, RIGHT = ("CronJob", "tenant-access-check"), {(k, "krateo-capability-roles:tenant-access-check-roles") for k in ("Role", "RoleBinding")}
must(set(person) - set(groups) == {LIST} | RIGHT and not set(groups) - set(person) and {k for k in groups if groups[k] != person[k]} == {BIND, GUARD, RESYNC, REPORT, JOB},
     "groupRoles changes the binding, the guard, the person resync, the report and the scheduled check, and leaves out the list's resync and the check's right to read the list")
env = lambda d: {e["name"]: e["value"] for e in d[JOB]["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]}
words = {x["name"]: x["expression"] for x in groups[BIND]["spec"]["variables"]}
g, p = env(groups), env(person)
must(json.loads(g["GROUP_ROLES"]) == json.loads(words["groupRoles"]) == [{"group": "/auditors", "role": "auditor"}] and json.dumps(g["DEFAULT_ROLE"]) in words["groupRole"] and g["PEOPLE_NS"] == "authn-people",
     "the scheduled check goes by the policy's own groups and default, and reads the Person objects")
must(not {"LISTED_NS", "LISTED_NAME"} & set(g) and "GROUP_ROLES" not in p and {k: v for k, v in g.items() if k != "GROUP_ROLES"} == {k: v for k, v in p.items() if not k.startswith("LISTED_")},
     "it has either the groups or the list, never both, and the rest is the same")
must("configmaps" not in str(groups[BIND]["spec"]) and "secrets" not in str(groups[BIND]["spec"]), "the binding reads neither the list nor a Secret")
changed = lambda d: [c["expression"] for c in d[RESYNC]["spec"]["matchConditions"] if c["name"] == "state-or-principal-changed"][0]
must("issuedGroupsIncomplete" in changed(groups) and "issuedGroups" not in changed(person), "the resync reacts to the groups, and only with groupRoles")
PY

for c in "$HERE"/tenant-admin/*/; do
  name="$(basename "$c")"
  mkdir -p "$WORK/cases/$name"
  cp "$c"* "$WORK/cases/$name/"
  cp "$WORK/policies.yaml" "$WORK/cases/$name/"
done
kyverno test "$WORK/cases"

# 4. The refusal texts name the field and the reason, never a value. A roles ConfigMap with a planted user name and a planted
#    role is refused, and neither planted string is in what the guard says. Control: the previous texts (rendered back in) do
#    print them, so this check can fail.
cat > "$WORK/planted.yaml" <<'YAML'
apiVersion: v1
kind: ConfigMap
metadata:
  name: tenant-roles
  namespace: krateo-system
data:
  Planted_User_4711: planted-role-4712
YAML
python3 -I - "$WORK/policies.yaml" "$WORK/policies-old.yaml" <<'PY'
import sys
s = open(sys.argv[1]).read()
new1 = [l for l in s.split("\n") if "an entry has a value that is not one of" in l]
new2 = [l for l in s.split("\n") if "an entry key is not a tenant user name" in l]
assert len(new1) == 1 and len(new2) == 1, "FAIL  the new refusal texts are not rendered once each"
ind = lambda l: l[:len(l) - len(l.lstrip())]
s = s.replace(new1[0], ind(new1[0]) + 'messageExpression: \'variables.badRoles.map(u, u + "=" + variables.data[u]).join(", ")\'')
s = s.replace(new2[0], ind(new2[0]) + 'messageExpression: \'variables.badUsers.join(", ")\'')
open(sys.argv[2], "w").write(s)
PY
refusal() { kyverno apply "$1" --resource "$WORK/planted.yaml" --detailed-results 2>&1 | grep -E '^[0-9]+ - ' || true; }
refusal "$WORK/policies.yaml" > "$WORK/said-new.txt"
refusal "$WORK/policies-old.yaml" > "$WORK/said-old.txt"
if grep -qiE 'planted_user_4711|planted-role-4712' "$WORK/said-new.txt"; then
  echo "FAIL  a planted value is in the refusal text"; cat "$WORK/said-new.txt"; exit 1
fi
grep -q 'tenant-roles' "$WORK/said-new.txt" && grep -qiE 'an entry has a value|an entry key is not' "$WORK/said-new.txt" \
  || { echo "FAIL  the refusal does not carry the new text"; cat "$WORK/said-new.txt"; exit 1; }
grep -qiE 'planted_user_4711|planted-role-4712' "$WORK/said-old.txt" \
  || { echo "FAIL  control: the previous texts did not print the planted values, so this check cannot fail"; cat "$WORK/said-old.txt"; exit 1; }
echo "PASS  refusal texts carry no planted value (control: the previous texts do)"
# Kyverno refuses a policy that reads a field of `request` it doesn't know, and only a cluster shows that. These are the fields it knows.
helm template cr "$CHART" --set tenantIdentity.source=person --set tenantIdentity.peopleNamespace=authn-people --set 'tenantAdmin.groupRoles[0].group=/a' \
  --set 'tenantAdmin.groupRoles[0].role=auditor' --set customRoles.enabled=true > "$WORK/request-fields.yaml"
unknown() { grep -v '^ *#' "$1" | grep -oE '\brequest\.\??[a-zA-Z]+' | sed -E 's/request\.\??//' | sort -u \
  | grep -vxE 'kind|resource|subResource|requestKind|requestResource|requestSubResource|name|namespace|operation|userInfo|object|oldObject|dryRun|options' || true; }
[ -z "$(unknown "$WORK/request-fields.yaml")" ] || { echo "FAIL  a policy reads a field of the request that Kyverno doesn't know: $(unknown "$WORK/request-fields.yaml")"; exit 1; }
sed 's/request\.operation == "CREATE"/request.?uid.orValue("") == ""/' "$WORK/request-fields.yaml" > "$WORK/request-planted.yaml"
[ "$(unknown "$WORK/request-planted.yaml")" = uid ] || { echo "FAIL  PLANTED: the same check does not see request.uid"; exit 1; }
echo "PASS  the policies read only fields of the request that Kyverno knows (planted: request.uid is seen)"
