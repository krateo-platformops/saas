#!/usr/bin/env python3
"""Render checks for krateo-secret-stores (CI).

The chart is provider-neutral: each store carries `provider: {<eso-provider>: {...}}`, passed through verbatim.
Checks: defaults fail; goldens (gcpsm, ovh, vault, aws) match byte for byte AND validate against the real ESO
ClusterSecretStore CRD schema; the gcpsm render is semantically identical to the render of the removed
provider-specific shape; the removed shape is refused with a migration message; provider-shape and
inline-credential refusals, each paired with a control (the valid variant renders first).

ESO CRD: env ESO_CHART_DIR (an unpacked external-secrets chart) or, by default, helm pulls chart 2.15.0 from
https://charts.external-secrets.io (env ESO_CHART_VERSION overrides).

Requires: helm, python3 + PyYAML + jsonschema.
"""
import copy
import os
import shutil
import subprocess
import sys
import tempfile

import jsonschema
import yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GOLDEN = os.path.join(CHART, "tests", "golden")
ESO_VERSION = os.environ.get("ESO_CHART_VERSION", "2.15.0")
failures = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        failures.append(msg)


def render(values=None, path=None, release="ss"):
    cmd = ["helm", "template", release, CHART, "-n", "krateo-system"]
    tmp = None
    if path is None and values is not None:
        with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as f:
            yaml.safe_dump(values, f)
            tmp = f.name
        path = tmp
    if path:
        cmd += ["-f", path]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if tmp:
        os.unlink(tmp)
    return r


def chart_version():
    with open(os.path.join(CHART, "Chart.yaml")) as f:
        return yaml.safe_load(f)["version"]


def docs_of(r):
    return [d for d in yaml.safe_load_all(r.stdout) if d]


def split_token(ds):
    """(everything else, the token Roles and RoleBindings of the stores' accounts)"""
    tok = [d for d in ds if d["kind"] in ("Role", "RoleBinding") and d["metadata"]["name"].endswith("-token")]
    return [d for d in ds if d not in tok], tok


# ---- the ESO CRD schema (real, from the pinned ESO chart) ----
def load_crd_schema():
    d = os.environ.get("ESO_CHART_DIR")
    tmpd = None
    if not d:
        tmpd = tempfile.mkdtemp()
        p = subprocess.run(["helm", "pull", "external-secrets", "--repo", "https://charts.external-secrets.io",
                            "--version", ESO_VERSION, "--untar", "-d", tmpd], capture_output=True, text=True)
        if p.returncode:
            print(p.stderr)
            sys.exit(1)
        d = os.path.join(tmpd, "external-secrets")
    r = subprocess.run(["helm", "template", "eso", d, "--set", "installCRDs=true", "--show-only",
                        "templates/crds/clustersecretstore.yaml"], capture_output=True, text=True)
    if r.returncode:
        print(r.stderr)
        sys.exit(1)
    crd = yaml.safe_load(r.stdout)
    v = [x for x in crd["spec"]["versions"] if x["name"] == "v1"][0]
    return v["schema"]["openAPIV3Schema"]


def strict(schema):
    """The schema as the apiserver applies it: declared properties prune the rest, so unknown keys are errors here."""
    if isinstance(schema, dict):
        out = {k: strict(v) for k, v in schema.items()}
        if "properties" in out and "additionalProperties" not in out and not out.get("x-kubernetes-preserve-unknown-fields"):
            out["additionalProperties"] = False
        if out.get("nullable"):
            out = {"anyOf": [{"type": "null"}, {k: v for k, v in out.items() if k != "nullable"}]}
        return out
    if isinstance(schema, list):
        return [strict(x) for x in schema]
    return schema


CRD = strict(load_crd_schema())


def crd_errors(doc):
    return sorted(jsonschema.Draft7Validator(CRD).iter_errors(doc), key=lambda e: list(e.path))


# ---- defaults are refused ----
r = render()
check(r.returncode != 0 and "stores is empty, so this chart would render NOTHING" in r.stderr
      and "disable its feature" in r.stderr, "defaults fail with the empty-stores message")
check(r.stdout.strip() == "", "defaults emit no manifest")
check(render({"stores": []}).returncode != 0, "an explicit empty stores list fails too")
with open(os.path.join(CHART, "values.yaml")) as f:
    check("provider:" not in "\n".join(l for l in f.read().splitlines() if not l.startswith("#")),
          "values.yaml carries no provider value")

# ---- goldens: byte-for-byte and valid against the real CRD ----
ver = chart_version()
for name in ("gcpsm", "ovh", "vault", "aws"):
    vals = os.path.join(GOLDEN, f"{name}.values.yaml")
    r = render(path=vals)
    check(r.returncode == 0, f"golden {name}: renders" + (f": {r.stderr}" if r.returncode else ""))
    with open(os.path.join(GOLDEN, f"{name}.rendered.yaml")) as f:
        want = f.read().replace("CHART_VERSION", ver)
    check(r.stdout == want, f"golden {name}: output equals tests/golden/{name}.rendered.yaml")
    ds, tok = split_token(docs_of(r))
    check(len(tok) == (2 if name in ("gcpsm", "aws") else 0), f"golden {name}: one token Role and RoleBinding when the store names a ServiceAccount, none when it doesn't")
    check(len(ds) > 0 and all(d["kind"] == "ClusterSecretStore" and d["apiVersion"] == "external-secrets.io/v1" for d in ds),
          f"golden {name}: otherwise only external-secrets.io/v1 ClusterSecretStores")
    for d in ds:
        errs = crd_errors(d)
        check(not errs, f"golden {name}/{d['metadata']['name']}: valid against the ESO {ESO_VERSION} CRD"
              + ("" if not errs else ": " + "; ".join(f"{'.'.join(map(str, e.path))}: {e.message}" for e in errs[:3])))
# control: the CRD check can fail (an unknown provider field is pruned/refused)
bad = docs_of(render(path=os.path.join(GOLDEN, "vault.values.yaml")))[0]
bad["spec"]["provider"]["vault"]["bogusField"] = 1
check(len(crd_errors(bad)) > 0, "control: the CRD validation refuses an unknown provider field")

# gcpsm: semantically the same as the render of the removed provider-specific shape (that render, captured from main)
LEGACY_GCPSM_RENDER = """apiVersion: external-secrets.io/v1
kind: ClusterSecretStore
metadata:
  name: gcp-secret-manager
  labels:
    helm.sh/chart: krateo-secret-stores-{ver}
    app.kubernetes.io/name: krateo-secret-stores
    app.kubernetes.io/instance: ss
    app.kubernetes.io/managed-by: Helm
    app.kubernetes.io/part-of: krateo-saas
spec:
  provider:
    gcpsm:
      projectID: "example-project"
      auth:
        workloadIdentity:
          clusterLocation: "europe-west1-b"
          clusterName: "example-cluster"
          serviceAccountRef:
            name: "external-secrets"
            namespace: "external-secrets"
"""
new = split_token(docs_of(render(path=os.path.join(GOLDEN, "gcpsm.values.yaml"))))[0]
check(len(new) == 1 and new[0]["spec"].get("conditions") == [{"namespaces": ["external-secrets"]}], "gcpsm: conditions rendered")
for d in new:
    d["spec"].pop("conditions", None)
check(new == [yaml.safe_load(LEGACY_GCPSM_RENDER.format(ver=ver))], "gcpsm: render is semantically identical to the pre-rework render (apart from the now-required conditions)")

# the removed shape is refused with a migration message (never silently ignored)
LEGACY_VALUES = {"stores": [{"name": "gcp-secret-manager", "provider": "gcpsm", "gcpsm": {
    "projectID": "example-project",
    "auth": {"workloadIdentity": {"serviceAccountRef": {"name": "external-secrets", "namespace": "external-secrets"},
                                  "clusterLocation": "europe-west1-b", "clusterName": "example-cluster"}}}}]}
r = render(LEGACY_VALUES)
check(r.returncode != 0 and r.stdout.strip() == "" and "/stores/0/provider': got string, want object" in r.stderr
      and "additional properties 'gcpsm' not allowed" in r.stderr,
      "old gcpsm values are refused by the schema (provider must be an object; the sibling block is not allowed)")
# the template carries the migration message for a render that skips schema validation
with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as f:
    yaml.safe_dump(LEGACY_VALUES, f)
    legacy_path = f.name
r = subprocess.run(["helm", "template", "ss", CHART, "-f", legacy_path, "--skip-schema-validation"], capture_output=True, text=True)
os.unlink(legacy_path)
check(r.returncode != 0 and "removed provider-specific shape" in r.stderr and "provider: {gcpsm: {...}}" in r.stderr,
      "with schema validation skipped, the template refuses the old shape with the migration message")

# ---- structure refusals, each with a control ----
def good():
    return {"stores": [{"name": "s", "conditions": [{"namespaces": ["team-a"]}], "provider": {"vault": {"server": "https://v.example", "path": "secret",
            "auth": {"tokenSecretRef": {"name": "t", "key": "token", "namespace": "external-secrets"}}}}}]}


def refused(label, mutate, expect):
    ctl = render(good())
    check(ctl.returncode == 0, f"control for '{label}': the valid variant renders")
    v = good()
    mutate(v["stores"][0])
    r = render(v)
    check(r.returncode != 0 and expect in r.stderr and r.stdout.strip() == "", f"refused: {label}")


def two_providers(s): s["provider"]["aws"] = {"region": "x"}
def no_provider(s): del s["provider"]
def empty_provider(s): s["provider"] = {}
def scalar_value(s): s["provider"] = {"vault": "x"}
def empty_value(s): s["provider"] = {"vault": {}}
def extra_store_key(s): s["extra"] = 1
def bad_name(s): s["name"] = "Bad_Name"
def dup(s): pass


refused("two provider keys", two_providers, "provider")
refused("missing provider", no_provider, "provider")
refused("empty provider object", empty_provider, "provider")
refused("provider value not an object", scalar_value, "provider")
refused("provider value empty", empty_value, "provider")
refused("unknown store key", extra_store_key, "additional properties 'extra' not allowed")
refused("bad store name", bad_name, "values don't meet the specifications of the schema")
ctl = good()
ctl["stores"].append(copy.deepcopy(ctl["stores"][0]))
r = render(ctl)
check(r.returncode != 0 and "duplicate store name" in r.stderr, "refused: duplicate store name")
ctl["stores"][1]["name"] = "s2"
check(render(ctl).returncode == 0, "control: distinct names render")

# ---- conditions are required and restrictive ----
def skip_schema(values):
    with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as f:
        yaml.safe_dump(values, f)
        path = f.name
    r = subprocess.run(["helm", "template", "ss", CHART, "-f", path, "--skip-schema-validation"], capture_output=True, text=True)
    os.unlink(path)
    return r


def with_conditions(c):
    v = good()
    if c is None:
        del v["stores"][0]["conditions"]
    else:
        v["stores"][0]["conditions"] = c
    return v


GOOD_CONDS = [
    [{"namespaces": ["team-a"]}],
    [{"namespaceRegexes": ["^team-.*$"]}],
    [{"namespaceSelector": {"matchLabels": {"team": "a"}}}],
    [{"namespaceSelector": {"matchExpressions": [{"key": "team", "operator": "In", "values": ["a"]}]}}],
    [{"namespaces": ["team-a"]}, {"namespaceRegexes": ["^dev-[0-9]+$"]}],
]
for c in GOOD_CONDS:
    r = render(with_conditions(c))
    check(r.returncode == 0 and docs_of(r)[0]["spec"]["conditions"] == c, f"control: conditions {c} render and pass through")

# (label, conditions, expected text from the TEMPLATE (schema skipped: names the store, says what to write),
#  does the schema also refuse it (admission and plain helm)?)
BAD_CONDS = [
    ("no conditions", None, 'store "s" has no conditions', True),
    ("empty conditions list", [], 'store "s" has no conditions', True),
    ("empty condition", [{}], 'store "s" conditions[0] is empty', True),
    ("empty namespaces", [{"namespaces": []}], "namespaces is empty", True),
    ("empty namespaceRegexes", [{"namespaceRegexes": []}], "namespaceRegexes is empty", True),
    ("empty selector", [{"namespaceSelector": {}}], "namespaceSelector does not restrict", True),
    ("selector with empty matchLabels", [{"namespaceSelector": {"matchLabels": {}}}], "namespaceSelector does not restrict", True),
    ("selector with empty matchExpressions", [{"namespaceSelector": {"matchExpressions": []}}], "namespaceSelector does not restrict", True),
    ("selector with Exists only", [{"namespaceSelector": {"matchExpressions": [{"key": "kubernetes.io/metadata.name", "operator": "Exists"}]}}], "namespaceSelector does not restrict", False),
    ("selector with NotIn only", [{"namespaceSelector": {"matchExpressions": [{"key": "x", "operator": "NotIn", "values": ["y"]}]}}], "namespaceSelector does not restrict", False),
    ("selector with In and no values", [{"namespaceSelector": {"matchExpressions": [{"key": "x", "operator": "In", "values": []}]}}], "namespaceSelector does not restrict", False),
    ("catch-all regex .*", [{"namespaceRegexes": [".*"]}], "is not anchored", False),
    ("catch-all regex ^.*$", [{"namespaceRegexes": ["^.*$"]}], "matches every namespace", False),
    ("catch-all regex ^.+$", [{"namespaceRegexes": ["^.+$"]}], "matches every namespace", False),
    ("catch-all regex ^[a-z0-9-]*$", [{"namespaceRegexes": ["^[a-z0-9-]*$"]}], "matches every namespace", False),
    ("unanchored regex", [{"namespaceRegexes": ["team-a"]}], "is not anchored", False),
    ("good condition ORed with an empty one", [{"namespaces": ["team-a"]}, {}], 'conditions[1] is empty', True),
    ("good condition ORed with a catch-all regex", [{"namespaces": ["team-a"]}, {"namespaceRegexes": ["^.*$"]}], "matches every namespace", False),
    ("restrictive namespaces next to an empty selector in one condition", [{"namespaces": ["team-a"], "namespaceSelector": {}}], "namespaceSelector does not restrict", True),
    ("restrictive namespaces next to a catch-all regex in one condition", [{"namespaces": ["team-a"], "namespaceRegexes": ["^.*$"]}], "matches every namespace", False),
]
for label, c, expect, by_schema in BAD_CONDS:
    r = skip_schema(with_conditions(c))
    check(r.returncode != 0 and expect in r.stderr and r.stdout.strip() == "", f"refused by the template: {label}")
    r = render(with_conditions(c))
    check(r.returncode != 0 and r.stdout.strip() == "", f"refused by a normal render: {label}")
    if by_schema:
        check("values don't meet the specifications of the schema" in r.stderr, f"also refused by the schema (so by the CRD at admission): {label}")
v = good()
v["stores"][0]["conditions"] = [{"bogus": 1}]
check(render(v).returncode != 0, "refused: unknown key in conditions")

# ---- inline credentials ----
def set_at(path, value):
    def f(s):
        n = s["provider"]["vault"]
        for k in path[:-1]:
            n = n.setdefault(k, {})
        n[path[-1]] = value
    return f


LITERALS = [
    ("literal under a *Ref key", set_at(["auth", "tokenSecretRef"], "hunter2"), "must be a secret reference"),
    ("literal token", set_at(["auth", "token"], "abc"), "inline credential"),
    ("literal password", set_at(["auth", "userPass", "password"], "abc"), "inline credential"),
    ("literal apiKey", set_at(["apiKey"], "abc"), "inline credential"),
    ("literal under value of a credential key", set_at(["secretKey", "value"], "abc"), "inline credential"),
    ("PEM block anywhere", set_at(["notes"], "-----BEGIN PRIVATE KEY-----\nabc"), "credential material"),
    ("JWT anywhere", set_at(["notes"], "eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.sig"), "credential material"),
    ("vault token prefix anywhere", set_at(["notes"], "hvs.CAESIAbcdefghijklmnopqrstuvwxyz"), "credential material"),
    ("literal inside a list", set_at(["list"], ["ok", "-----BEGIN CERTIFICATE-----"]), "credential material"),
]
for label, mut, expect in LITERALS:
    refused(label, lambda s, m=mut: m(s), expect)

# references and non-secret config are NOT refused (false-positive controls)
v = good()
v["stores"][0]["provider"]["vault"]["auth"] = {"appRole": {"roleId": "00000000-0000-0000-0000-000000000000", "path": "approle",
        "secretRef": {"name": "a", "key": "secret-id", "namespace": "external-secrets"}}}
v["stores"][0]["provider"]["vault"]["caBundle"] = "LS0tLS1CRUdJTiBDRVJUSUZJQ0FURS0tLS0t"
check(render(v).returncode == 0, "references, ids and a public caBundle are accepted")

# known limit, recorded as a test so a change is deliberate: a literal under a non-credential-looking key passes
v = good()
v["stores"][0]["provider"]["vault"]["auth"]["appRole"] = {"roleId": "r", "path": "approle", "hint": "plain-text-secret-value"}
check(render(v).returncode == 0, "known limit: a literal under an innocuously named key is not detected")


# ---- providerAccess: protected namespace, service account, Role (get on named Secrets), RoleBinding ----
KEEP = "helm.sh/resource-policy"


def access_values():
    return copy.deepcopy(yaml.safe_load(open(os.path.join(GOLDEN, "kubernetes-access.values.yaml"))))


def access_problems(r):
    """What the fixed rules demand of a render: the four kinds, the keep annotation on the Namespace and its ABSENCE on the
    ServiceAccount, Role and RoleBinding (the keys stay, the rights go with the option), exactly get on the listed names, no
    cluster-scoped RBAC. Returns a list of problems, empty when the render is right."""
    out = []
    ds, tok = split_token(docs_of(r))
    if sorted(d["kind"] for d in tok) != ["Role", "RoleBinding"] or any((d["metadata"].get("annotations") or {}).get(KEEP) for d in tok):
        out.append("the account's token Role and RoleBinding are missing, doubled or carry a keep annotation")
    kinds = sorted(d["kind"] for d in ds)
    if kinds != sorted(["ClusterSecretStore", "Namespace", "Role", "RoleBinding", "ServiceAccount"]):
        out.append(f"kinds {kinds}")
    for d in ds:
        ann = (d["metadata"].get("annotations") or {}).get(KEEP)
        if d["kind"] == "Namespace" and ann != "keep":
            out.append(f"Namespace lacks {KEEP}: keep")
        if d["kind"] in ("ServiceAccount", "Role", "RoleBinding") and ann is not None:
            out.append(f"{d['kind']} carries {KEEP}: the access must end with the option")
    role = [d for d in ds if d["kind"] == "Role"]
    if role and role[0]["rules"] != [{"apiGroups": [""], "resources": ["secrets"], "verbs": ["get"],
                                     "resourceNames": ["example-bucket-s3", "example-app-key"]}]:
        out.append(f"rules {role[0]['rules']}")
    return out


r = render(path=os.path.join(GOLDEN, "kubernetes-access.values.yaml"))
check(r.returncode == 0, "providerAccess golden renders" + (f": {r.stderr}" if r.returncode else ""))
with open(os.path.join(GOLDEN, "kubernetes-access.rendered.yaml")) as f:
    check(r.stdout == f.read().replace("CHART_VERSION", ver), "providerAccess golden: output equals tests/golden/kubernetes-access.rendered.yaml")
check(access_problems(r) == [], f"providerAccess render: four kinds, keep on the namespace only, get on the listed names only ({access_problems(r)})")
for d in docs_of(r):
    if d["kind"] == "ClusterSecretStore":
        check(crd_errors(d) == [], "providerAccess golden: the ClusterSecretStore validates against the real ESO CRD")
ns_doc = [d for d in docs_of(r) if d["kind"] == "Namespace"][0]
check(ns_doc["metadata"]["labels"].get("pod-security.kubernetes.io/enforce") == "restricted", "the namespace is restricted by default")
sa_doc = [d for d in docs_of(r) if d["kind"] == "ServiceAccount"][0]
check(sa_doc.get("automountServiceAccountToken") is False, "the ServiceAccount mounts no token")
check(not any(d["kind"] in ("ClusterRole", "ClusterRoleBinding") for d in docs_of(r)), "no cluster-scoped RBAC is rendered")
check(render(good()).returncode == 0 and "providerAccess" not in render(good()).stdout and
      not any(k in render(good()).stdout for k in ("kind: Namespace", "kind: Role")), "without providerAccess nothing of it is rendered")

# keep is fixed on the namespace: no value switches it off, and the check really depends on the annotations (mutations)
for label, mut in (("keep: false", lambda v: v["stores"][0]["providerAccess"].update({"keep": False})),
                   ("resourcePolicy: delete", lambda v: v["stores"][0]["providerAccess"].update({"resourcePolicy": "delete"}))):
    v = access_values(); mut(v)
    r2 = render(v)
    check(r2.returncode != 0 and "not allowed" in r2.stderr, f"refused: providerAccess {label}: keep is not a setting")
mut_dir = tempfile.mkdtemp()
mut_chart = os.path.join(mut_dir, "chart")
shutil.copytree(CHART, mut_chart)
tpl = os.path.join(mut_chart, "templates", "provideraccess.yaml")
src = open(tpl).read()
MUT_ARGS = ["helm", "template", "ss", mut_chart, "-n", "krateo-system", "-f", os.path.join(GOLDEN, "kubernetes-access.values.yaml")]
open(tpl, "w").write("\n".join(l for l in src.splitlines() if l.strip() != "helm.sh/resource-policy: keep") + "\n")
m = subprocess.run(MUT_ARGS, capture_output=True, text=True)
check(m.returncode == 0 and access_problems(m) != [], "MUTATION: with the keep annotation removed from the Namespace the check fails")
open(tpl, "w").write(src.replace("  name: {{ $saName }}-read\n  namespace: {{ $ns }}\n  labels:", "  name: {{ $saName }}-read\n  namespace: {{ $ns }}\n  annotations:\n    helm.sh/resource-policy: keep\n  labels:", 1))
m = subprocess.run(MUT_ARGS, capture_output=True, text=True)
check(m.returncode == 0 and access_problems(m) != [], "MUTATION: with keep added to the Role the check fails")
open(tpl, "w").write(src.replace("verbs: [get]", "verbs: [get, list]"))
m = subprocess.run(MUT_ARGS, capture_output=True, text=True)
check(m.returncode == 0 and access_problems(m) != [], "MUTATION: with a wider verb in the template the check fails")
shutil.rmtree(mut_dir)


def access_refused(label, mutate, expect):
    v = access_values()
    ctl = render(v)
    check(ctl.returncode == 0, f"control for '{label}': the valid variant renders")
    mutate(v)
    r3 = render(v)
    check(r3.returncode != 0 and expect in r3.stderr and r3.stdout.strip() == "", f"refused: providerAccess {label}" + ("" if expect in r3.stderr else f" (stderr: {r3.stderr.strip()[:200]})"))


def st(v): return v["stores"][0]


# the template says it too when the schema is skipped (a render path that does not validate)
for label, names, expect in (("empty secretNames", [], "non-empty list of Secret names"), ("duplicate names", ["a-key", "a-key"], "twice"),
                             ("a slash", ["x/y"], "not a valid Secret name"), ("a wildcard", ["*"], "not a valid Secret name")):
    v = access_values(); v["stores"][0]["providerAccess"]["secretNames"] = names
    r4 = skip_schema(v)
    check(r4.returncode != 0 and expect in r4.stderr, f"template refusal without the schema: {label}")
access_refused("empty secretNames", lambda v: st(v)["providerAccess"].update({"secretNames": []}), "minItems: got 0, want 1")
access_refused("missing secretNames", lambda v: st(v)["providerAccess"].pop("secretNames"), "non-empty list of Secret names")
access_refused("a name with a slash", lambda v: st(v)["providerAccess"].update({"secretNames": ["team/app-key"]}), "does not match")
access_refused("a wildcard name", lambda v: st(v)["providerAccess"].update({"secretNames": ["*"]}), "does not match")
access_refused("an upper-case name", lambda v: st(v)["providerAccess"].update({"secretNames": ["Bad_Name"]}), "does not match")
access_refused("duplicate names", lambda v: st(v)["providerAccess"].update({"secretNames": ["a-key", "a-key"]}), "twice")
access_refused("an unknown key", lambda v: st(v)["providerAccess"].update({"verbs": ["list"]}), "additional properties 'verbs' not allowed")
access_refused("wrong provider", lambda v: st(v).update({"provider": {"vault": {"server": "https://v.example"}}}), "applies only to a store whose provider is `kubernetes`")
access_refused("no remoteNamespace", lambda v: st(v)["provider"]["kubernetes"].pop("remoteNamespace"), "remoteNamespace")
access_refused("no serviceAccount", lambda v: st(v)["provider"]["kubernetes"]["auth"].pop("serviceAccount"), "auth.serviceAccount")
access_refused("service account in another namespace", lambda v: st(v)["provider"]["kubernetes"]["auth"]["serviceAccount"].update({"namespace": "elsewhere"}), "must equal remoteNamespace")


def second_store(v):
    t = copy.deepcopy(st(v)); t["name"] = "other"; v["stores"].append(t)


access_refused("two stores on one namespace", second_store, "already has providerAccess")
v = access_values()
st(v)["providerAccess"]["manageNamespace"] = False
check(render(v).returncode == 0 and "kind: Namespace" not in render(v).stdout and "resource-policy" not in render(v).stdout,
      "manageNamespace: false renders no Namespace, and nothing carries keep")
v = access_values()
st(v)["providerAccess"]["namespaceLabels"] = {"team": "platform", "pod-security.kubernetes.io/enforce": "baseline"}
nsd = [d for d in docs_of(render(v)) if d["kind"] == "Namespace"][0]
check(nsd["metadata"]["labels"]["team"] == "platform" and nsd["metadata"]["labels"]["pod-security.kubernetes.io/enforce"] == "baseline",
      "namespaceLabels merge over the default and win")

# ---- secretReaders: a ServiceAccount of another namespace reads exactly the named Secrets of the remote namespace ----
def sr_values():
    return copy.deepcopy(yaml.safe_load(open(os.path.join(GOLDEN, "secret-readers.values.yaml"))))


r = render(path=os.path.join(GOLDEN, "secret-readers.values.yaml"))
check(r.returncode == 0, "secretReaders golden renders on its own (no ClusterSecretStore needed)" + (f": {r.stderr}" if r.returncode else ""))
with open(os.path.join(GOLDEN, "secret-readers.rendered.yaml")) as f:
    check(r.stdout == f.read().replace("CHART_VERSION", ver), "secretReaders golden: output equals tests/golden/secret-readers.rendered.yaml")
rds = docs_of(r)
check(sorted(d["kind"] for d in rds) == ["Role", "RoleBinding"], "secretReaders: exactly a Role and a RoleBinding (no SecretStore, no ServiceAccount, no Namespace)")
check(all(d["metadata"]["namespace"] == "platform-secrets" for d in rds), "both are in the REMOTE namespace, the one that always exists")
role = [d for d in rds if d["kind"] == "Role"][0]
check(role["rules"] == [{"apiGroups": [""], "resources": ["secrets"], "verbs": ["get"], "resourceNames": ["example-bucket-s3"]}], "the Role is get on exactly the listed names")
rb = [d for d in rds if d["kind"] == "RoleBinding"][0]
check(rb["subjects"] == [{"kind": "ServiceAccount", "name": "reader-store", "namespace": "scratch-a"}], "the RoleBinding names the ServiceAccount of the other namespace")
v = sr_values(); v["stores"] = yaml.safe_load(open(os.path.join(GOLDEN, "gcpsm.values.yaml")))["stores"]
both = render(v)
check(both.returncode == 0 and sorted(d["kind"] for d in split_token(docs_of(both))[0]) == ["ClusterSecretStore", "Role", "RoleBinding"],
      "with a ClusterSecretStore too: both render, the ClusterSecretStore unchanged")
check("kind: ClusterSecretStore" in both.stdout and docs_of(both)[0]["kind"] in ("ClusterSecretStore", "Role"), "the ClusterSecretStore is still rendered")


def sr_refused(label, mutate, expect):
    v = sr_values()
    check(render(v).returncode == 0, f"control for '{label}': the valid variant renders")
    mutate(v)
    r3 = render(v)
    check(r3.returncode != 0 and expect in r3.stderr and r3.stdout.strip() == "", f"refused: secretReaders {label}" + ("" if expect in r3.stderr else f" (stderr: {r3.stderr.strip()[:200]})"))
    check(skip_schema(v).returncode != 0, f"template refusal without the schema: secretReaders {label}")


def srd(v): return v["secretReaders"][0]


sr_refused("empty entries", lambda v: srd(v).update({"entries": []}), "minItems: got 0, want 1")
sr_refused("missing entries", lambda v: srd(v).pop("entries"), "missing property 'entries'")
sr_refused("a wildcard", lambda v: srd(v).update({"entries": ["*"]}), "does not match")
sr_refused("a slash", lambda v: srd(v).update({"entries": ["a/b"]}), "does not match")
sr_refused("a duplicate entry", lambda v: srd(v).update({"entries": ["a-key", "a-key"]}), "twice")
sr_refused("no remoteNamespace", lambda v: srd(v).pop("remoteNamespace"), "missing property 'remoteNamespace'")
sr_refused("no serviceAccount", lambda v: srd(v).pop("serviceAccount"), "missing property 'serviceAccount'")
sr_refused("no namespace", lambda v: srd(v).pop("namespace"), "missing property 'namespace'")
sr_refused("an unknown key", lambda v: srd(v).update({"verbs": ["list"]}), "additional properties 'verbs' not allowed")
sr_refused("the same reader twice", lambda v: v["secretReaders"].append(copy.deepcopy(srd(v))), "twice")
# the pair a readable join would confuse: namespace a-b + account c, and namespace a + account b-c
v = sr_values(); v["secretReaders"] = [dict(namespace="a-b", serviceAccount="c", remoteNamespace="platform-secrets", entries=["key-one"]),
                                       dict(namespace="a", serviceAccount="b-c", remoteNamespace="platform-secrets", entries=["key-two"])]
rp = render(v)
rls = [d for d in docs_of(rp) if d["kind"] == "Role"] if rp.returncode == 0 else []
check(rp.returncode == 0 and len(rls) == 2 and rls[0]["metadata"]["name"] != rls[1]["metadata"]["name"], "a-b/c and a/b-c get DIFFERENT Role names")
check(len(rls) == 2 and sorted(r["rules"][0]["resourceNames"][0] for r in rls) == ["key-one", "key-two"], "and each Role holds only its own entry")
rbs = {d["metadata"]["name"]: d for d in docs_of(rp) if d["kind"] == "RoleBinding"} if rp.returncode == 0 else {}
check(all(rbs[r["metadata"]["name"]]["subjects"][0]["namespace"] == r["metadata"]["annotations"]["krateo.io/reader"].split("/")[0] for r in rls) and len(rbs) == 2,
      "each RoleBinding binds the account its Role was made for")
check(all(len(r["metadata"]["name"]) <= 63 for r in rls) and all(len(r["metadata"]["name"]) <= 63 for r in docs_of(render(path=os.path.join(GOLDEN, "secret-readers.values.yaml")))), "Role names are within the 63-character limit")
v = sr_values(); srd(v)["serviceAccount"] = "reader.store"
rd = render(v)
check(rd.returncode == 0 and skip_schema(v).returncode == 0, "a ServiceAccount name with a dot renders (schema and template agree)")
v = sr_values(); v["secretReaders"].append(dict(copy.deepcopy(srd(v)), serviceAccount="second", entries=["other-key"]))
r5 = render(v)
check(r5.returncode == 0 and len([d for d in docs_of(r5) if d["kind"] == "Role"]) == 2, "two readers render, each with its own Role")

# ---- externalSecrets: one list renders the ExternalSecret, the Role name and the store condition ----
def load_es_crd():
    d = os.environ.get("ESO_CHART_DIR")
    tmpd = tempfile.mkdtemp()
    if not d:
        p = subprocess.run(["helm", "pull", "external-secrets", "--repo", "https://charts.external-secrets.io", "--version", ESO_VERSION, "--untar", "-d", tmpd],
                           capture_output=True, text=True)
        if p.returncode:
            print(p.stderr); sys.exit(1)
        d = os.path.join(tmpd, "external-secrets")
    r = subprocess.run(["helm", "template", "eso", d, "--set", "installCRDs=true", "--show-only", "templates/crds/externalsecret.yaml"], capture_output=True, text=True)
    if r.returncode:
        print(r.stderr); sys.exit(1)
    crd = yaml.safe_load(r.stdout)
    return strict([x for x in crd["spec"]["versions"] if x["name"] == "v1"][0]["schema"]["openAPIV3Schema"])


ES_CRD = load_es_crd()
EXTERNAL_VALUES = os.path.join(GOLDEN, "external-secrets.values.yaml")
r = render(path=EXTERNAL_VALUES)
check(r.returncode == 0, "externalSecrets golden renders" + (f": {r.stderr}" if r.returncode else ""))
with open(os.path.join(GOLDEN, "external-secrets.rendered.yaml")) as f:
    check(r.stdout == f.read().replace("CHART_VERSION", ver), "externalSecrets golden: output equals tests/golden/external-secrets.rendered.yaml")
ds = docs_of(r)
ess = [d for d in ds if d["kind"] == "ExternalSecret"]
check(len(ess) == 3, "three ExternalSecrets rendered, one per entry")
check(all(not list(jsonschema.Draft7Validator(ES_CRD).iter_errors(d)) for d in ess),
      f"every ExternalSecret validates against the real ESO {ESO_VERSION} CRD")
check(all(d["spec"]["target"]["creationPolicy"] == "Orphan" and d["spec"]["target"]["deletionPolicy"] == "Retain" for d in ess),
      "creationPolicy Orphan and deletionPolicy Retain on every ExternalSecret")
role = [d for d in split_token(ds)[0] if d["kind"] == "Role"][0]
check(role["rules"][0]["resourceNames"] == ["example-bucket-s3", "example-token-entry", "example-mail-entry"],
      "the Role lists the explicit name, then the keys of the entries, each once")
store_doc = [d for d in ds if d["kind"] == "ClusterSecretStore"][0]
check(store_doc["spec"]["conditions"] == [{"namespaces": ["app-system"]}, {"namespaces": ["team-a"]}],
      "the store allows the namespaces of the entries (one already allowed is not repeated)")
check(crd_errors(store_doc) == [], "the store with the added condition validates against the ESO CRD")
# without the list nothing changes: the other goldens are byte for byte the same (above); explicit empty list too
base = access_values()
check(render(base).stdout == render({**base, "externalSecrets": []}).stdout, "an empty externalSecrets renders byte for byte what no key renders")
# only the list names the Secret: providerAccess without secretNames works when entries supply the names
v = access_values(); st(v)["providerAccess"].pop("secretNames"); v["externalSecrets"] = [dict(name="solo", namespace="app-system", key="solo-entry", fields=["token"])]
rr = render(v)
check(rr.returncode == 0 and [d for d in split_token(docs_of(rr))[0] if d["kind"] == "Role"][0]["rules"][0]["resourceNames"] == ["solo-entry"], "providerAccess without secretNames: the Role holds the entry keys")
# a store that is not `kubernetes` needs no Role and accepts a key with a slash
vv = {"stores": [dict(name="vault-store", conditions=[{"namespaces": ["app-system"]}], provider={"vault": {"server": "https://v.example", "path": "kv"}})],
      "externalSecrets": [dict(name="from-vault", namespace="team-a", key="team/entry", fields=["token"])]}
rv = render(vv)
check(rv.returncode == 0 and not [d for d in docs_of(rv) if d["kind"] == "Role"] and
      [d for d in docs_of(rv) if d["kind"] == "ExternalSecret"][0]["spec"]["data"][0]["remoteRef"]["key"] == "team/entry",
      "a non-kubernetes store: no Role, and a key with a slash is passed through")


def ex_values():
    v = access_values(); v["externalSecrets"] = [dict(name="one-secret", namespace="app-system", key="one-entry", fields=["token"])]
    return v


def ex_refused(label, mutate, expect, skip=False):
    v = ex_values()
    ctl = render(v)
    check(ctl.returncode == 0, f"control for '{label}': the valid variant renders")
    mutate(v)
    r6 = skip_schema(v) if skip else render(v)
    check(r6.returncode != 0 and expect in r6.stderr and r6.stdout.strip() == "", f"refused: externalSecrets {label}" + ("" if expect in r6.stderr else f" (stderr: {r6.stderr.strip()[:200]})"))


def ex0(v): return v["externalSecrets"][0]


ex_refused("a duplicate target", lambda v: v["externalSecrets"].append(dict(ex0(v), key="other-entry")), "each target (namespace and name) may appear once", skip=True)
ex_refused("a key with a slash for the kubernetes provider", lambda v: ex0(v).update({"key": "team/one-entry"}), "no slash", skip=True)
ex_refused("empty fields", lambda v: ex0(v).update({"fields": []}), "fields must be a non-empty list", skip=True)
ex_refused("empty fields (schema)", lambda v: ex0(v).update({"fields": []}), "minItems")
ex_refused("missing fields", lambda v: ex0(v).pop("fields"), "missing property 'fields'")
ex_refused("a duplicate field", lambda v: ex0(v).update({"fields": ["token", "token"]}), "twice", skip=True)
ex_refused("an unknown store", lambda v: ex0(v).update({"store": "nowhere"}), "is not declared in stores")
ex_refused("an unknown key", lambda v: ex0(v).update({"creationPolicy": "Owner"}), "additional properties 'creationPolicy' not allowed")
ex_refused("a bad refreshInterval", lambda v: ex0(v).update({"refreshInterval": "soon"}), "does not match")
ex_refused("a bad namespace", lambda v: ex0(v).update({"namespace": "Bad_Ns"}), "does not match")
ex_refused("no key", lambda v: ex0(v).pop("key"), "missing property 'key'")
ex_refused("a kubernetes store without providerAccess", lambda v: st(v).pop("providerAccess"), "has no providerAccess")
def second_vault(v):
    v["stores"].append(dict(name="second", conditions=[{"namespaces": ["app-system"]}], provider={"vault": {"server": "https://v.example", "path": "kv"}}))


ex_refused("two stores and no store named", second_vault, "store is required when 2 stores", skip=True)
v = ex_values(); second_vault(v); ex0(v)["store"] = "app-secrets"
check(render(v).returncode == 0, "control: with two stores, an entry that names its store renders")

# ---- a token for each store's own account: a Role in the account's namespace, bound to External Secrets' controller ----
CONTROLLER = {"kind": "ServiceAccount", "name": "external-secrets", "namespace": "krateo-system"}


def k8s_store(name, sa, ns, remote="remote-secrets"):
    auth = {"name": sa}
    if ns:
        auth["namespace"] = ns
    return dict(name=name, conditions=[{"namespaces": ["app-system"]}], provider={"kubernetes": {"remoteNamespace": remote, "auth": {"serviceAccount": auth},
                "server": {"caProvider": {"type": "ConfigMap", "name": "kube-root-ca.crt", "key": "ca.crt", "namespace": remote}}}})


def ref_store(name, provider, at, sa, ns, **extra):
    spec = dict(extra)   # may hold a key `path` (vault), hence `at` for the place of the account
    n = spec
    for k in at[:-1]:
        n = n.setdefault(k, {})
    n[at[-1]] = {"name": sa, "namespace": ns}
    return dict(name=name, conditions=[{"namespaces": ["app-system"]}], provider={provider: spec})


def token_problems(ds, accounts, controller=CONTROLLER):
    """Exactly one Role and one RoleBinding per (namespace, account), nothing more, each naming that account alone."""
    tok = split_token(ds)[1]
    out = []
    for kind in ("Role", "RoleBinding"):
        got = sorted((d["metadata"]["namespace"], d["metadata"]["name"]) for d in tok if d["kind"] == kind)
        if got != sorted((ns, f"ss-{sa}-token") for ns, sa in accounts):
            out.append(f"{kind}s {got}")
    for d in tok:
        sa = d["metadata"]["name"][len("ss-"):-len("-token")]
        if d["kind"] == "Role" and d["rules"] != [{"apiGroups": [""], "resources": ["serviceaccounts/token"], "verbs": ["create"], "resourceNames": [sa]}]:
            out.append(f"rules {d['rules']}")
        if d["kind"] == "RoleBinding" and (d["subjects"] != [controller] or d["roleRef"] != {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": f"ss-{sa}-token"}):
            out.append(f"binding {d['subjects']} {d['roleRef']}")
    return out


def token_case(label, stores, accounts, controller=CONTROLLER, **values):
    r7 = render({"stores": stores, **values})
    p = token_problems(docs_of(r7), accounts, controller) if r7.returncode == 0 else [r7.stderr.strip()[:300]]
    check(p == [], f"token access: {label}" + (f" ({p})" if p else ""))
    return r7


r = token_case("the account's own namespace, not the release's nor the remote one", [k8s_store("one", "reader", "accounts")], [("accounts", "reader")])
check(token_problems(docs_of(r), [("accounts", "other")]) != [], "control: the token check fails for another account")
token_case("two stores that share an account get one Role and one RoleBinding", [k8s_store("one", "reader", "accounts"), k8s_store("two", "reader", "accounts", "more-secrets")], [("accounts", "reader")])
token_case("the same account name in two namespaces gets one pair in each", [k8s_store("one", "reader", "a"), k8s_store("two", "reader", "b")], [("a", "reader"), ("b", "reader")])
v = {"stores": [k8s_store("one", "reader", "accounts")]}
pairs = [{(d["kind"], d["metadata"]["namespace"], d["metadata"]["name"]) for d in docs_of(render(v, release=rel)) if d["kind"] in ("Role", "RoleBinding")} for rel in ("first", "second")]
check(all(len(p) == 2 for p in pairs) and not pairs[0] & pairs[1], f"token access: two releases that name one account have a pair each ({pairs})")
token_case("an account without a namespace gets nothing", [k8s_store("one", "reader", None)], [])
token_case("the controller's account is a value", [k8s_store("one", "reader", "accounts")], [("accounts", "reader")],
           {"kind": "ServiceAccount", "name": "eso", "namespace": "external-secrets"}, externalSecretsController={"name": "eso", "namespace": "external-secrets"})
token_case("one of the two values alone keeps the other's default", [k8s_store("one", "reader", "accounts")], [("accounts", "reader")],
           {"kind": "ServiceAccount", "name": "external-secrets", "namespace": "external-secrets"}, externalSecretsController={"namespace": "external-secrets"})
# every provider of External Secrets names such an account as serviceAccountRef, at different depths
for provider, path, extra in (("aws", ["auth", "jwt", "serviceAccountRef"], {"service": "SecretsManager", "region": "eu-west-1"}),
                              ("gcpsm", ["auth", "workloadIdentity", "serviceAccountRef"], {"projectID": "example-project"}),
                              ("azurekv", ["serviceAccountRef"], {"vaultUrl": "https://v.example", "authType": "WorkloadIdentity"}),
                              ("vault", ["auth", "kubernetes", "serviceAccountRef"], {"server": "https://v.example", "path": "secret"}),
                              ("vault", ["auth", "jwt", "kubernetesServiceAccountToken", "serviceAccountRef"], {"server": "https://v.example", "path": "secret"})):
    r = token_case(f"{provider} {'.'.join(path)}", [ref_store("one", provider, path, "reader", "accounts", **extra)], [("accounts", "reader")])
token_case("a kubernetes and a vault store with one account share the pair",
           [k8s_store("one", "reader", "accounts"), ref_store("two", "vault", ["auth", "kubernetes", "serviceAccountRef"], "reader", "accounts", server="https://v.example", path="secret")],
           [("accounts", "reader")])
token_case("a store that signs in with a Secret gets nothing", good()["stores"], [])
v = sr_values()
check(split_token(docs_of(render(v)))[1] == [], "token access: secretReaders render none: that account belongs to the consumer")
for label, c in (("an empty name", {"name": ""}), ("an empty namespace", {"namespace": ""})):
    v = {"stores": [k8s_store("one", "reader", "accounts")], "externalSecretsController": c}
    check("values don't meet the specifications of the schema" in render(v).stderr, f"refused by the schema: externalSecretsController with {label}")
    check("externalSecretsController." in skip_schema(v).stderr and "is required" in skip_schema(v).stderr, f"refused by the template: externalSecretsController with {label}")
v = {"stores": [k8s_store("one", "reader", "accounts")], "externalSecretsController": {"serviceAccount": "x"}}
check("additional properties 'serviceAccount' not allowed" in render(v).stderr, "refused: an unknown key in externalSecretsController")

print("FAIL" if failures else "PASS", f"({len(failures)} failures)")
sys.exit(1 if failures else 0)
