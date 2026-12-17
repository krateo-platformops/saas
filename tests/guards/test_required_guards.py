#!/usr/bin/env python3
"""The schema no longer requires keys that values.yaml defaults; render guards do (CI).

For krateo-tenant-portal, krateo-tenant and krateo-tenant-composition-page:
  (a) a spec that omits each defaulted key validates against values.schema.json (as the CRD sees the raw
      custom resource) and renders byte-identically to the default render. Control: with the old
      `required` put back in memory, the same spec is refused, so the check can see the defect.
  (b) emptying each key after merging (null, or "" for strings) fails the render with the guard message
      naming the key. Control: the valid render succeeds first.
  (c) the default render equals the recorded fixture (charts/<chart>/tests/fixtures/default-render.yaml).
And the repository check refuses a planted `required` on a defaulted key and a planted conditional,
and accepts a user-set required key.

Requires: helm, python3 + PyYAML + jsonschema. krateo-tenant needs `helm dependency update` first.
"""
import copy, json, os, subprocess, sys, tempfile
import jsonschema, yaml

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
failures = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        failures.append(msg)


def helm(chart, values=None, sets=(), show=()):
    cmd = ["helm", "template", "t", os.path.join(ROOT, "charts", chart), "-n", "ns"]
    path = None
    if values is not None:
        f = tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False)
        yaml.safe_dump(values, f)
        f.close()
        path = f.name
        cmd += ["-f", path]
    for s in sets:
        cmd += ["--set-json", s]
    for s in show:
        cmd += ["--show-only", s]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if path:
        os.unlink(path)
    return r


def drop(d, dotted):
    d = copy.deepcopy(d)
    parts = dotted.split(".")
    n = d
    for p in parts[:-1]:
        n = n[p]
    del n[parts[-1]]
    return d


def add_required(schema, dotted_parent, key):
    s = copy.deepcopy(schema)
    n = s
    for p in [x for x in dotted_parent.split(".") if x]:
        n = n["properties"][p]
    n.setdefault("required", []).append(key)
    return s


# chart -> (keys with defaults, show-only, values every spec carries)
CHARTS = {
    "krateo-tenant-portal": (
        ["blueprint", "blueprint.version", "blueprint.hasPage", "form", "form.alphabeticalOrder",
         "panel", "panel.title", "panel.icon", "panel.icon.name"],
        (), {}),
    "krateo-tenant": (
        ["plan", "authMethod", "krateoVersion", "features"],
        ("templates/tenant-info.yaml", "templates/resource-quota.yaml"), {"tenantName": "t"}),
    "krateo-tenant-composition-page": (["form", "form.alphabeticalOrder"], (), {}),
}
# plan and authMethod are enums: "" is refused by the schema itself, before any guard runs
STRING_KEYS = {"blueprint.version", "panel.title", "panel.icon.name", "krateoVersion"}
ENUM_KEYS = {"plan", "authMethod"}

for chart, (keys, show, extra) in CHARTS.items():
    cdir = os.path.join(ROOT, "charts", chart)
    schema = json.load(open(os.path.join(cdir, "values.schema.json")))
    defaults = yaml.safe_load(open(os.path.join(cdir, "values.yaml")))
    defaults.update(extra)
    fixture = open(os.path.join(cdir, "tests", "fixtures", "default-render.yaml")).read()

    # (c) default render unchanged
    base = helm(chart, extra or None, show=show)
    check(base.returncode == 0, f"{chart}: default render succeeds ({base.stderr.strip()[:200]})")
    check(base.stdout == fixture, f"{chart}: default render equals the recorded fixture")

    for key in keys:
        # (a) the sparse spec is accepted by the schema and renders as the defaults
        sparse = drop(defaults, key)
        errs = list(jsonschema.Draft7Validator(schema).iter_errors(sparse))
        check(not errs, f"{chart}: spec omitting {key} validates against the schema ({[e.message for e in errs][:1]})")
        parent, _, leaf = key.rpartition(".")
        control = add_required(schema, parent, leaf)
        check(any(jsonschema.Draft7Validator(control).iter_errors(sparse)),
              f"{chart}: control, the old `required` {key} refuses that same spec")
        r = helm(chart, sparse, show=show)
        check(r.returncode == 0 and r.stdout == fixture,
              f"{chart}: omitting {key} renders the default render ({r.stderr.strip()[:200]})")

        # (b) emptying after merge is refused by the guard, naming the key
        variants = [("null", f"{key}=null")]
        if key in STRING_KEYS:
            variants.append(('""', f'{key}=""'))
        if key in ENUM_KEYS:
            r = helm(chart, extra or None, sets=[f'{key}=""'], show=show)
            check(r.returncode != 0, f'{chart}: {key}="" is refused (enum)')
        for label, setv in variants:
            r = helm(chart, extra or None, sets=[setv], show=show)
            exact = f"{chart}: {key} is missing or empty after merging with values.yaml"
            check(r.returncode != 0 and exact in r.stderr,
                  f"{chart}: {key}={label} fails the render naming {key} ({r.stderr.strip()[:160]})")

# The repository check: planted defects are refused, a user-set required key is accepted.
with tempfile.TemporaryDirectory() as td:
    def plant(name, schema, values):
        d = os.path.join(td, "all", name)
        os.makedirs(d)
        json.dump(schema, open(os.path.join(d, "values.schema.json"), "w"))
        yaml.safe_dump(values, open(os.path.join(d, "values.yaml"), "w"))
        sub = os.path.join(td, "one-" + name)
        os.makedirs(sub)
        os.symlink(d, os.path.join(sub, name))

    obj = {"type": "object", "properties": {"a": {"type": "string"}, "b": {"type": "string"}}}
    plant("defaulted", {**obj, "required": ["a"]}, {"a": "x"})
    plant("userset", {**obj, "required": ["a"]}, {"a": ""})
    plant("nested", {"type": "object", "properties": {"o": {**obj, "required": ["b"]}}}, {"o": {"b": "y"}})
    plant("cond", {**obj, "if": {"required": ["a"]}, "then": {"required": ["b"]}}, {})
    plant("items", {"type": "object", "properties": {"l": {"type": "array", "items": {**obj, "required": ["a"]}}}},
          {"l": [{"a": "x"}]})
    script = os.path.join(ROOT, "tests", "guards", "no-required-on-defaulted-keys.py")
    for name, want in (("defaulted", 1), ("userset", 0), ("nested", 1), ("cond", 1), ("items", 0)):
        r = subprocess.run([sys.executable, script, os.path.join(td, "one-" + name)], capture_output=True, text=True)
        check(r.returncode == want,
              f"repository check on planted '{name}' exits {want} (got {r.returncode})")

if failures:
    print(f"\n{len(failures)} failure(s)")
    sys.exit(1)
print("\nall checks passed")
