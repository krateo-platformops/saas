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


def render(values=None, path=None):
    cmd = ["helm", "template", "ss", CHART, "-n", "krateo-system"]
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
    ds = docs_of(r)
    check(len(ds) > 0 and all(d["kind"] == "ClusterSecretStore" and d["apiVersion"] == "external-secrets.io/v1" for d in ds),
          f"golden {name}: only external-secrets.io/v1 ClusterSecretStores")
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
new = docs_of(render(path=os.path.join(GOLDEN, "gcpsm.values.yaml")))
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

print("FAIL" if failures else "PASS", f"({len(failures)} failures)")
sys.exit(1 if failures else 0)
