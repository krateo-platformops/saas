#!/usr/bin/env python3
"""Render checks for krateo-scheduled-export (CI).

Renders the chart with two exports and checks what an export identity is granted, how
the /export query is encoded, how the CronJob handles credentials, and that the values
schema rejects unsafe grants. The live path (authn + snowplow + S3) is proven by
e2e-kind.sh.

Requires: helm, python3 + PyYAML.
"""
import os
import subprocess
import sys
import tempfile
import urllib.parse

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
CHART = os.path.dirname(HERE)
failures = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        failures.append(msg)


def render(values):
    with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as f:
        yaml.safe_dump(values, f)
    r = subprocess.run(["helm", "template", "se", CHART, "-n", "krateo-system", "-f", f.name],
                       capture_output=True, text=True)
    os.unlink(f.name)
    return r


VALUES = {"exports": [
    {"name": "cm", "schedule": "0 6 * * *", "format": "csv",
     "target": {"apiVersion": "templates.krateo.io/v1", "resource": "restactions",
                "name": "e2e-configmaps", "namespace": "krateo-system"},
     "path": ".status.rows",
     "columns": [{"field": "name", "header": "Name"}, {"field": "ns", "header": "Namespace, scope"}],
     "read": [{"rules": [{"apiGroups": ["templates.krateo.io"], "resources": ["restactions"], "verbs": ["get"]}]},
              {"namespace": "team-a", "rules": [{"apiGroups": [""], "resources": ["configmaps"], "verbs": ["list"]}]}]},
    {"name": "weekly", "schedule": "0 6 * * 1", "format": "pdf", "title": "Weekly, all",
     "target": {"apiVersion": "templates.krateo.io/v1", "resource": "restactions", "name": "w", "namespace": "krateo-system"},
     "clusterRead": [{"apiGroups": ["wgpolicyk8s.io"], "resources": ["policyreports"], "verbs": ["list"]}]},
]}

r = render(VALUES)
check(r.returncode == 0, "chart renders with two exports" + (f": {r.stderr}" if r.returncode else ""))
docs = [d for d in yaml.safe_load_all(r.stdout) if d]
by = lambda kind: [d for d in docs if d["kind"] == kind]

# identity
maps = [d for d in docs if d["apiVersion"].startswith("serviceaccount.authn.krateo.io/")]
check(sorted(m["metadata"]["name"] for m in maps) == ["scheduled-export-cm", "scheduled-export-weekly"],
      "one authn allowlist mapping per export")
check(all(m["metadata"]["namespace"] == "krateo-system" and m["spec"]["groups"] == ["krateo:services"]
          and m["spec"]["serviceAccountRef"]["name"] == m["metadata"]["name"] for m in maps),
      "mappings live in authn's namespace, group krateo:services, bound to the export's own ServiceAccount")

# grants
roles = {(d["metadata"]["namespace"], d["metadata"]["name"]) for d in by("Role")}
check(("team-a", "scheduled-export-cm-read") in roles and ("krateo-system", "scheduled-export-cm-read") in roles,
      "`read` grants land in each declared namespace (default: the target's)")
crbs = by("ClusterRoleBinding")
check([c["metadata"]["name"] for c in crbs] == ["scheduled-export-weekly-read"],
      "a ClusterRoleBinding exists only for the export that declares clusterRead")
check(all(s["kind"] == "User" and s["name"].startswith("scheduled-export-")
          for d in by("RoleBinding") + crbs for s in d["subjects"]
          if d["metadata"]["name"].endswith("-read")),
      "read grants bind only the export's own Krateo identity")

# query
cj = {c["metadata"]["name"]: c for c in by("CronJob")}
env = {e["name"]: e.get("value") for e in cj["scheduled-export-cm"]["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]}
q = urllib.parse.parse_qs(env["QUERY"], keep_blank_values=True)
check(q.get("fields") == ["name,ns"] and q.get("header") == ["Name", "Namespace, scope"],
      "fields in order; one header per field, a comma inside a label survives encoding")
check(q.get("path") == [".status.rows"] and q.get("namespace") == ["krateo-system"] and "title" not in q,
      "path and namespace passed; title omitted for csv")
qw = urllib.parse.parse_qs({e["name"]: e.get("value") for e in cj["scheduled-export-weekly"]["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]}["QUERY"])
check(qw.get("title") == ["Weekly, all"] and qw.get("format") == ["pdf"], "pdf export carries its title")

# credentials and hardening
pod = cj["scheduled-export-cm"]["spec"]["jobTemplate"]["spec"]["template"]["spec"]
vols = {v["name"]: v for v in pod["volumes"]}
tok = vols["authn-token"]["projected"]["sources"][0]["serviceAccountToken"]
check(tok["audience"] == "authn" and tok["expirationSeconds"] <= 3600, "projected token bound to authn's audience, short-lived")
check(vols["work"]["emptyDir"].get("medium") == "Memory", "exported file lives in memory, not on node disk")
check("@sha256:" in vols["jq"]["image"]["reference"] and "@sha256:" in pod["containers"][0]["image"],
      "both images pinned by digest; jq mounted as an image volume")
c = pod["containers"][0]
check(c["securityContext"]["readOnlyRootFilesystem"] and c["securityContext"]["capabilities"]["drop"] == ["ALL"]
      and pod["securityContext"]["runAsNonRoot"], "non-root, read-only root filesystem, all capabilities dropped")
check(not any(e["name"] in ("S3_ACCESS_KEY", "S3_SECRET_KEY") for e in c["env"])
      and c["envFrom"][0]["secretRef"]["name"] == "scheduled-export-s3",
      "S3 credentials come only from the operator's Secret")
script = [d for d in by("ConfigMap")][0]["data"]["run.sh"]
check("| /opt/jq/jq -er .accessToken" in script and script.count("curl -fsS -K -") + script.count("curl -sS -K -") >= 3,
      "login body piped into jq; bearer token and S3 keys reach curl via -K - (stdin)")
check("grep -qi '^x-export-truncated:" in script and 'fail "export truncated' in script
      and script.index("x-export-truncated") < script.index("--aws-sigv4"),
      "a truncated export fails the run before any upload")

# fail closed: no exports means the chart would install nothing, so it is refused
MSG = ("exports is empty, so krateo-scheduled-export would install nothing. "
       "List at least one export, or leave the chart uninstalled.")
for label, vals in [("the defaults", {}), ("an empty exports list", {"exports": []})]:
    e = render(vals)
    check(e.returncode != 0 and MSG in e.stderr, f"{label} are refused with a clear message")

# schema rejects unsafe grants
for label, read in [("a Secrets grant", {"apiGroups": [""], "resources": ["secrets"], "verbs": ["get"]}),
                    ("a wildcard resource", {"apiGroups": [""], "resources": ["*"], "verbs": ["get"]}),
                    ("a write verb", {"apiGroups": [""], "resources": ["configmaps"], "verbs": ["create"]})]:
    bad = {"exports": [{"name": "x", "schedule": "0 6 * * *",
                        "target": {"apiVersion": "v1", "resource": "r", "name": "n"},
                        "read": [{"rules": [read]}]}]}
    check(render(bad).returncode != 0, f"schema rejects {label}")
check(render({"exports": [{"name": "Bad_Name", "schedule": "0 6 * * *",
                            "target": {"apiVersion": "v1", "resource": "r", "name": "n"}}]}).returncode != 0,
      "schema rejects a non-DNS-1123 export name")

print()
if failures:
    print(f"{len(failures)} check(s) failed")
    sys.exit(1)
print("all scheduled-export render checks passed")
