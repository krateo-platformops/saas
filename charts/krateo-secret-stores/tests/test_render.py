#!/usr/bin/env python3
"""Render checks for krateo-secret-stores (CI).

Default render FAILS (empty stores is refused); one gcpsm store renders one ClusterSecretStore with the ESO v1
field shape, byte-for-byte as before the ovh branch existed; ovh stores (token and mTLS) render the ESO
spec.provider.ovh shape; the closed values schema refuses unknown providers, missing fields and
extra keys. Every refusal is paired with a control: the valid variant must render first.

Requires: helm, python3 + PyYAML.
"""
import copy
import os
import re
import subprocess
import sys
import tempfile

import yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
failures = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        failures.append(msg)


def render(values=None):
    cmd = ["helm", "template", "ss", CHART, "-n", "krateo-system"]
    path = None
    if values is not None:
        with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as f:
            yaml.safe_dump(values, f)
            path = f.name
        cmd += ["-f", path]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if path:
        os.unlink(path)
    return r


STORE = {
    "name": "gcp-secret-manager",
    "provider": "gcpsm",
    "gcpsm": {
        "projectID": "example-project",
        "auth": {"workloadIdentity": {
            "serviceAccountRef": {"name": "external-secrets", "namespace": "external-secrets"},
            "clusterLocation": "europe-west1-b",
            "clusterName": "example-cluster",
        }},
    },
}


def valid():
    return {"stores": [copy.deepcopy(STORE)]}


# default is refused: empty stores would render nothing and report success
r = render()
check(r.returncode != 0 and "stores is empty, so this chart would render NOTHING" in r.stderr
      and "disable its feature" in r.stderr, "defaults fail with the empty-stores message")
check(r.stdout.strip() == "", "defaults emit no manifest")
r = render({"stores": []})
check(r.returncode != 0 and "would render NOTHING" in r.stderr, "an explicit empty stores list fails too")

# one store
r = render(valid())
check(r.returncode == 0, "one gcpsm store renders" + (f": {r.stderr}" if r.returncode else ""))
docs = [d for d in yaml.safe_load_all(r.stdout) if d]
check(len(docs) == 1 and docs[0]["kind"] == "ClusterSecretStore", "control: exactly one ClusterSecretStore (README gcpsm example)")
check(all(re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?", d["metadata"]["name"]) for d in docs), "every rendered name is RFC-1123")
if docs:
    d = docs[0]
    check(d["apiVersion"] == "external-secrets.io/v1", "apiVersion external-secrets.io/v1")
    check(d["metadata"]["name"] == "gcp-secret-manager" and "namespace" not in d["metadata"], "cluster-scoped, named from values")
    check(d["metadata"]["labels"].get("app.kubernetes.io/managed-by") == "Helm"
          and d["metadata"]["labels"].get("app.kubernetes.io/part-of") == "krateo-saas", "standard labels")
    g = d["spec"]["provider"]["gcpsm"]
    wi = g["auth"]["workloadIdentity"]
    check(g["projectID"] == "example-project", "spec.provider.gcpsm.projectID")
    check(wi["serviceAccountRef"] == {"name": "external-secrets", "namespace": "external-secrets"}, "workloadIdentity.serviceAccountRef")
    check(wi["clusterLocation"] == "europe-west1-b" and wi["clusterName"] == "example-cluster", "clusterLocation and clusterName")
    check("clusterProjectID" not in wi and "conditions" not in d["spec"], "optional fields absent when unset")

# optional fields pass through
v = valid()
v["stores"][0]["gcpsm"]["auth"]["workloadIdentity"]["clusterProjectID"] = "cluster-project"
v["stores"][0]["conditions"] = [{"namespaces": ["team-a"]}, {"namespaceSelector": {"matchLabels": {"a": "b"}}}]
r = render(v)
docs = [d for d in yaml.safe_load_all(r.stdout) if d]
check(r.returncode == 0 and docs[0]["spec"]["provider"]["gcpsm"]["auth"]["workloadIdentity"]["clusterProjectID"] == "cluster-project"
      and docs[0]["spec"]["conditions"] == v["stores"][0]["conditions"], "clusterProjectID and conditions pass through")


def refused(name, mutate):
    v = valid()
    ctl = render(v)
    check(ctl.returncode == 0, f"control for '{name}': the valid variant renders")
    mutate(v["stores"][0])
    r = render(v)
    check(r.returncode != 0 and "values don't meet the specifications of the schema" in r.stderr, f"refused: {name}")


def set_provider(s): s["provider"] = "aws"
def drop_project(s): del s["gcpsm"]["projectID"]
def drop_sa(s): del s["gcpsm"]["auth"]["workloadIdentity"]["serviceAccountRef"]
def extra_key(s): s["gcpsm"]["bogus"] = True
def extra_top(s): s["extra"] = 1
def drop_sa_ns(s): del s["gcpsm"]["auth"]["workloadIdentity"]["serviceAccountRef"]["namespace"]


refused("unknown provider", set_provider)
refused("missing projectID", drop_project)
refused("missing serviceAccountRef", drop_sa)
refused("missing serviceAccountRef.namespace", drop_sa_ns)
refused("extra key under gcpsm", extra_key)
refused("extra key on the store", extra_top)

# extra top-level value key
ctl = render(valid())
check(ctl.returncode == 0, "control for 'extra top-level key': the valid variant renders")
v = valid(); v["bogus"] = 1
check(render(v).returncode != 0, "refused: extra top-level key")

# --- gcpsm output is byte-identical to the render before the ovh branch existed (golden, taken from main) ---
GOLDEN_GCPSM = """---
# Source: krateo-secret-stores/templates/clustersecretstore.yaml
apiVersion: external-secrets.io/v1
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
with open(os.path.join(CHART, "Chart.yaml")) as f:
    ver = yaml.safe_load(f)["version"]
r = render(valid())
check(r.returncode == 0 and r.stdout == GOLDEN_GCPSM.format(ver=ver), "gcpsm render is byte-identical to the pre-ovh golden")

# --- ovh (ESO spec.provider.ovh, OKMS) ---
OVH_TOKEN = {
    "name": "ovh-secret-manager",
    "provider": "ovh",
    "ovh": {
        "server": "https://eu-west-rbx.okms.example",
        "okmsid": "00000000-0000-0000-0000-000000000000",
        "auth": {"token": {"tokenSecretRef": {"name": "ovh-token", "key": "token", "namespace": "external-secrets"}}},
    },
}
OVH_MTLS = {
    "name": "ovh-mtls",
    "provider": "ovh",
    "ovh": {
        "server": "https://eu-west-rbx.okms.example",
        "okmsid": "00000000-0000-0000-0000-000000000000",
        "casRequired": True,
        "okmsTimeout": 10,
        "auth": {"mtls": {
            "certSecretRef": {"name": "ovh-mtls", "key": "tls.crt", "namespace": "external-secrets"},
            "keySecretRef": {"name": "ovh-mtls", "key": "tls.key", "namespace": "external-secrets"},
            "caProvider": {"type": "Secret", "name": "ovh-ca", "key": "ca.crt", "namespace": "external-secrets"},
        }},
    },
}


def ovh_values(base):
    return {"stores": [copy.deepcopy(base)]}


for label, base in (("token", OVH_TOKEN), ("mtls", OVH_MTLS)):
    r = render(ovh_values(base))
    check(r.returncode == 0, f"ovh {label} store renders" + (f": {r.stderr}" if r.returncode else ""))
    docs = [d for d in yaml.safe_load_all(r.stdout) if d]
    check(len(docs) == 1 and docs[0]["kind"] == "ClusterSecretStore" and docs[0]["apiVersion"] == "external-secrets.io/v1",
          f"ovh {label}: one external-secrets.io/v1 ClusterSecretStore")
    if docs:
        check(docs[0]["spec"]["provider"] == {"ovh": base["ovh"]}, f"ovh {label}: spec.provider.ovh equals the values block, nothing added")

# gcpsm and ovh side by side
r = render({"stores": [copy.deepcopy(STORE), copy.deepcopy(OVH_TOKEN)]})
docs = [d for d in yaml.safe_load_all(r.stdout) if d]
check(r.returncode == 0 and [list(d["spec"]["provider"]) for d in docs] == [["gcpsm"], ["ovh"]], "gcpsm and ovh stores render together")


def ovh_refused(name, mutate, base=OVH_TOKEN):
    ctl = render(ovh_values(base))
    check(ctl.returncode == 0, f"control for '{name}': the valid ovh variant renders")
    v = ovh_values(base)
    mutate(v["stores"][0])
    r = render(v)
    check(r.returncode != 0 and "values don't meet the specifications of the schema" in r.stderr, f"refused: {name}")


def ovh_drop(k): return lambda s: s["ovh"].pop(k)
def ovh_no_ns(s): del s["ovh"]["auth"]["token"]["tokenSecretRef"]["namespace"]
def ovh_both(s): s["ovh"]["auth"]["mtls"] = copy.deepcopy(OVH_MTLS["ovh"]["auth"]["mtls"])
def ovh_extra(s): s["ovh"]["bogus"] = True
def ovh_extra_auth(s): s["ovh"]["auth"]["token"]["value"] = "x"
def ovh_drop_key(s): del s["ovh"]["auth"]["mtls"]["keySecretRef"]
def ovh_gcp_key(s): s["gcpsm"] = {"projectID": "p"}


ovh_refused("ovh missing server", ovh_drop("server"))
ovh_refused("ovh missing okmsid", ovh_drop("okmsid"))
ovh_refused("ovh missing auth", ovh_drop("auth"))
ovh_refused("ovh secret ref without namespace", ovh_no_ns)
ovh_refused("ovh auth with both token and mtls", ovh_both)
ovh_refused("ovh auth with neither", lambda s: s["ovh"].__setitem__("auth", {}))
ovh_refused("unknown key under ovh", ovh_extra)
ovh_refused("unknown key under ovh.auth.token (no inline credential)", ovh_extra_auth)
ovh_refused("ovh mtls missing keySecretRef", ovh_drop_key, OVH_MTLS)
ovh_refused("gcpsm block on an ovh store", ovh_gcp_key)
ovh_refused("ovh okmsTimeout below 1", lambda s: s["ovh"].__setitem__("okmsTimeout", 0))

print("FAIL" if failures else "PASS", f"({len(failures)} failures)")
sys.exit(1 if failures else 0)
