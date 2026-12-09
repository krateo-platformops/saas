#!/usr/bin/env python3
"""Repo-wide guard: no chart may render a ClusterRole that has both aggregationRule and rules.

The Kubernetes clusterrole-aggregation controller owns .rules of a ClusterRole once aggregationRule
is set. A chart that also renders `rules` (even `rules: []`) makes any reconciler that restores
drift (a composition controller, a GitOps tool) fight the controller forever: the rules flip
between filled and empty every cycle, and whoever is bound to the role loses access in between.

Every chart under charts/ is rendered with its defaults (plus ci/lint-values.yaml when it ships one).
A chart that fails to render fails the guard, so a skipped chart cannot hide a violation.
krateo-tenant needs `helm dependency update` first; CI does that before running this.

Usage: no-rules-on-aggregated-clusterroles.py [charts-dir]   (default: charts, relative to the repo root)
"""
import os, subprocess, sys, yaml

root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
charts_dir = sys.argv[1] if len(sys.argv) > 1 else os.path.join(root, "charts")
bad, rendered, agg_seen = [], 0, 0

for name in sorted(os.listdir(charts_dir)):
    chart = os.path.join(charts_dir, name)
    if not os.path.isfile(os.path.join(chart, "Chart.yaml")):
        continue
    cmd = ["helm", "template", "guard", chart, "-n", "guard"]
    lint_values = os.path.join(chart, "ci", "lint-values.yaml")
    if os.path.isfile(lint_values):
        cmd += ["-f", lint_values]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        print(f"FAIL  {name}: does not render, so it cannot be checked\n{r.stderr}")
        sys.exit(1)
    rendered += 1
    for d in yaml.safe_load_all(r.stdout):
        if isinstance(d, dict) and d.get("kind") == "ClusterRole" and "aggregationRule" in d:
            agg_seen += 1
            if "rules" in d:
                bad.append(f"{name}: ClusterRole {d['metadata']['name']} renders aggregationRule and rules")

for b in bad:
    print("FAIL  " + b)
print(f"{'FAIL' if bad else 'PASS'}  {rendered} charts rendered, {agg_seen} aggregated ClusterRoles, {len(bad)} with rules")
# A guard that saw nothing proves nothing: the repo ships aggregated roles, so zero means the walk broke.
if agg_seen == 0:
    print("FAIL  no aggregated ClusterRole seen at all; the guard is blind")
    sys.exit(1)
sys.exit(1 if bad else 0)
