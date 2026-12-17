#!/usr/bin/env python3
"""Repo-wide guard: a chart schema must not `required` a key that values.yaml already provides.

The CRD generated from values.schema.json validates the RAW custom resource, while helm validates
values MERGED with values.yaml. A `required` on a key whose value comes only from values.yaml
therefore refuses a CR that correctly relies on the default. The schema states only what is true of
a sparse spec; whatever must exist after merging is checked by a render guard on merged values.

Rules, applied to every charts/*/values.schema.json:
  1. A `required` entry at an object path P is a violation when values.yaml holds a non-empty value
     at P/key. An absent, null or empty-string value in values.yaml means the user must set it, so
     the `required` is legitimate. `required` lists inside array items (`items`) are not checked.
  2. Conditional keywords (if/then/else, dependentRequired, dependentSchemas, dependencies) are
     refused anywhere: they hide the same defect from rule 1. The reviewed exceptions are listed in
     ALLOWED below; for those, the `required` lists under then/else are still held to rule 1.

Usage: no-required-on-defaulted-keys.py [charts-dir]   (default: charts, relative to the repo root)
Requires: python3 + PyYAML.
"""
import json, os, sys, yaml

root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
charts_dir = sys.argv[1] if len(sys.argv) > 1 else os.path.join(root, "charts")
CONDITIONAL = ("if", "then", "else", "dependentRequired", "dependentSchemas", "dependencies")
bad, checked = [], 0
# (chart, schema path) -> why a conditional is sound there. Reviewed: the keys the `then` requires have
# no value in values.yaml, so the condition can never refuse a CR that relies on a default.
ALLOWED = {
    ("krateo-scheduled-export", "/properties/sink"):
        "then requires endpoint/region/bucket only when externalSecret.enabled is true; externalSecret "
        "itself is the object that carries the condition, so a CR that triggers it always has it",
}
# Keys under an allowed then/else that are exempt from rule 1 (they hold the triggering value).
EXEMPT = {("krateo-scheduled-export", "/properties/sink"): {"externalSecret"}}


def provided(values, path):
    """True when values.yaml holds a non-empty value at path."""
    n = values
    for p in path:
        if not isinstance(n, dict) or p not in n:
            return False
        n = n[p]
    return n is not None and n != ""


def walk(schema, vpath, spath, values, chart):
    global checked
    if not isinstance(schema, dict):
        return
    allowed = (chart, spath) in ALLOWED
    for kw in CONDITIONAL:
        if kw in schema and not allowed:
            bad.append(f"{chart}: conditional keyword '{kw}' at {spath or '/'}")
    if allowed:
        for br in ("then", "else"):
            for key in (schema.get(br) or {}).get("required", []):
                checked += 1
                if key not in EXEMPT.get((chart, spath), ()) and provided(values, vpath + [key]):
                    bad.append(f"{chart}: '{br}' at {spath} requires '{'.'.join(vpath + [key])}', "
                               f"but values.yaml provides it")
    for key in schema.get("required", []) if isinstance(schema.get("required"), list) else []:
        checked += 1
        if provided(values, vpath + [key]):
            bad.append(f"{chart}: schema requires '{'.'.join(vpath + [key])}' at {spath or '/'}, "
                       f"but values.yaml provides it (guard it in a template instead)")
    for name, sub in (schema.get("properties") or {}).items():
        walk(sub, vpath + [name], f"{spath}/properties/{name}", values, chart)
    # Sub-schemas that do not map onto a values path: walk them for conditional keywords only.
    for kw in ("items", "additionalProperties", "patternProperties", "allOf", "anyOf", "oneOf",
               "not", "definitions", "$defs"):
        sub = schema.get(kw)
        subs = sub.values() if kw in ("patternProperties", "definitions", "$defs") and isinstance(sub, dict) \
            else (sub if isinstance(sub, list) else [sub])
        for s in subs:
            if isinstance(s, dict):
                walk_free(s, f"{spath}/{kw}", chart)


def walk_free(schema, spath, chart):
    for kw in CONDITIONAL:
        if kw in schema:
            bad.append(f"{chart}: conditional keyword '{kw}' at {spath}")
    for k, v in schema.items():
        if isinstance(v, dict):
            walk_free(v, f"{spath}/{k}", chart)
        elif isinstance(v, list):
            for i, s in enumerate(v):
                if isinstance(s, dict):
                    walk_free(s, f"{spath}/{k}/{i}", chart)


charts = 0
for name in sorted(os.listdir(charts_dir)):
    sp = os.path.join(charts_dir, name, "values.schema.json")
    if not os.path.isfile(sp):
        continue
    charts += 1
    vp = os.path.join(charts_dir, name, "values.yaml")
    values = (yaml.safe_load(open(vp)) or {}) if os.path.isfile(vp) else {}
    walk(json.load(open(sp)), [], "", values, name)

if charts == 0:
    print("FAIL  no chart with a values.schema.json found: the guard checked nothing")
    sys.exit(1)
for b in bad:
    print("FAIL  " + b)
if bad:
    sys.exit(1)
print(f"PASS  {charts} chart schemas, {checked} required entries: none is a values.yaml default; conditionals only where allowlisted")
