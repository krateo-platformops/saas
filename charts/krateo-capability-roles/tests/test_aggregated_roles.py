#!/usr/bin/env python3
"""Aggregated ClusterRoles must not render `rules` (the aggregation controller owns them), run in CI.

Control: the capability source roles (krateo-capability-*) are the roles that get aggregated, and
they must still render their rules.
"""
import os, subprocess, sys, tempfile, yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
fails = []

def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        fails.append(msg)

# The chart ships no capabilities by default, so the control supplies one that joins two aggregated roles.
vals = tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False)
yaml.safe_dump({"capabilities": [{
    "id": "example-logs-read", "title": "Read workload logs", "enforcement": "rbac",
    "aggregateTo": ["operator", "read-only"],
    "rules": [{"apiGroups": [""], "resources": ["pods/log"], "verbs": ["get", "list"]}],
}]}, vals)
vals.close()
r = subprocess.run(["helm", "template", "cr", CHART, "-n", "krateo-system", "-f", vals.name], capture_output=True, text=True)
os.unlink(vals.name)
if r.returncode != 0:
    print(r.stderr)
    sys.exit(1)
roles = [d for d in yaml.safe_load_all(r.stdout) if d and d["kind"] == "ClusterRole"]
agg = [d for d in roles if "aggregationRule" in d]
src = [d for d in roles if d["metadata"]["name"].startswith("krateo-capability-") and "aggregationRule" not in d]

names = {d["metadata"]["name"] for d in agg}
for n in ["auditor", "operator", "org-admin", "tenant-admin", "read-only", "tenant-reader"]:
    check(f"krateo-role-{n}" in names, f"krateo-role-{n} is rendered as an aggregated role")
for d in agg:
    check("rules" not in d, f"{d['metadata']['name']} has aggregationRule and no rules key")

check(len(src) > 0, f"{len(src)} capability source roles are rendered")
for d in src:
    check(bool(d.get("rules")), f"{d['metadata']['name']} still renders its rules")

sys.exit(1 if fails else 0)
