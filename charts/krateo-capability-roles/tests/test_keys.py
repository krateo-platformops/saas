#!/usr/bin/env python3
"""The page's on-screen text is keyed, and the keyed fields are pinned (run in CI).

A widget field `foo` may carry a sibling `fooKey` naming a catalog key (frontend ui/src/i18n/en.json, it.json);
the frontend shows the person's language for it and falls back to the literal `foo`. The conversion is silent
when it is lost: a widget that drops its `fooKey` still renders, in English, for everyone. So every keyed
field of every rendered widget is pinned in tests/fixtures/keys.json, both ways.

Rules, the same as the portal's scripts/lint-chart-keys.py:
  1. every `<field>Key` names a key `app.capabilities.<component>.<purpose>` (lowercase, kebab inside a
     segment), and the literal `<field>` is still beside it;
  2. a keyed field is never a forPath of its widget (the key would REPLACE the computed text); the KEY may be
     computed (a forPath on `<field>Key`), and each key its expression can emit follows the scheme;
  3. the keys the RESTAction puts in its list items (`titleKey`, `labelKey`, `detailKey`, resolved at any depth
     by the frontend) follow the scheme too, and are pinned.
And optionally, with FRONTEND_I18N=<dir holding en.json and it.json>: every key exists in both catalogs.

  test_keys.py            check against the fixture
  test_keys.py --write    regenerate the fixture (review the diff)
Requires: helm, python3 + PyYAML.
"""
import json
import os
import re
import subprocess
import sys
import tempfile
import shutil

import yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIXTURE = os.path.join(CHART, "tests", "fixtures", "keys.json")
SCHEME = re.compile(r"^app\.capabilities\.[a-z0-9]+(-[a-z0-9]+)*\.[a-z0-9]+(-[a-z0-9]+)*$")
KEY_IN_TEXT = re.compile(r"app\.capabilities\.[a-z0-9.-]+")
fails = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        fails.append(msg)


def render():
    tmp = tempfile.mkdtemp()
    shutil.copytree(CHART, os.path.join(tmp, "c"))
    cf = os.path.join(tmp, "c", "Chart.yaml")
    text = open(cf).read()
    open(cf, "w").write(text.replace("CHART_VERSION", "0.0.0"))
    r = subprocess.run(["helm", "template", "cr", os.path.join(tmp, "c"), "-n", "krateo-system", "--set", "customRoles.enabled=true"], capture_output=True, text=True)
    shutil.rmtree(tmp)
    if r.returncode != 0:
        print(r.stderr)
        sys.exit(1)
    return [d for d in yaml.safe_load_all(r.stdout) if d]


def keyed(node, path=""):
    """(path, key) for every `<x>Key` string with a string `<x>` beside it, at any depth."""
    out = []
    if isinstance(node, dict):
        for k, v in node.items():
            p = f"{path}.{k}" if path else k
            if k.endswith("Key") and len(k) > 3 and isinstance(v, str) and v.startswith("app."):
                out.append((p, v, k[:-3] in node and isinstance(node[k[:-3]], str)))
            out += keyed(v, p)
    elif isinstance(node, list):
        for i, v in enumerate(node):
            out += keyed(v, f"{path}[{i}]")
    return out


docs = render()
found, computed, problems = {}, {}, []
for d in docs:
    if d["apiVersion"].split("/")[0] != "widgets.templates.krateo.io":
        continue
    name = f"{d['kind']}/{d['metadata']['name']}"
    spec = d["spec"]
    forpaths = {t["forPath"] for t in spec.get("widgetDataTemplate") or []}
    for p, key, literal in keyed(spec.get("widgetData") or {}):
        found.setdefault(name, {})[p] = key
        if not SCHEME.match(key):
            problems.append(f"{name}: {p} -> {key} does not follow the scheme")
        if not literal:
            problems.append(f"{name}: {p} has no literal beside it")
        stem = p[:-3]
        if stem in forpaths:
            problems.append(f"{name}: {stem} is a forPath and keyed")
    for t in spec.get("widgetDataTemplate") or []:
        fp = t["forPath"]
        if fp.endswith("Key"):
            emitted = sorted(set(KEY_IN_TEXT.findall(str(t.get("expression", "")))))
            computed.setdefault(name, {})[fp] = emitted
            if not emitted:
                problems.append(f"{name}: computed {fp} emits no key")
            for k in emitted:
                if not SCHEME.match(k):
                    problems.append(f"{name}: computed {fp} emits {k}, which does not follow the scheme")
            if not any(p == fp for p, _, _ in keyed(spec.get("widgetData") or {})):
                problems.append(f"{name}: computed {fp} has no literal and static key beside it")

ra = next(d for d in docs if d["kind"] == "RESTAction" and d["metadata"]["name"].endswith("capability-overview"))
ra_keys = sorted(set(KEY_IN_TEXT.findall(ra["spec"]["filter"])))
for k in ra_keys:
    if not SCHEME.match(k):
        problems.append(f"capability-overview: {k} does not follow the scheme")

# keys a widget's template writes into its rows (stringValueKey and friends): invisible to the walk above, so pinned per widget
in_rows = {}
for d in docs:
    if d["apiVersion"].split("/")[0] != "widgets.templates.krateo.io":
        continue
    ks = sorted({k for t in d["spec"].get("widgetDataTemplate") or [] if not t["forPath"].endswith("Key") for k in KEY_IN_TEXT.findall(str(t.get("expression", "")))})
    if ks:
        in_rows[f"{d['kind']}/{d['metadata']['name']}"] = ks
    problems += [f"{d['metadata']['name']}: {k} does not follow the scheme" for k in ks if not SCHEME.match(k)]

current = {"widgets": found, "computed": computed, "restactionItems": ra_keys, "inRows": in_rows}
if "--write" in sys.argv:
    json.dump(current, open(FIXTURE, "w"), indent=2, sort_keys=True)
    open(FIXTURE, "a").write("\n")
    print("wrote", FIXTURE)
    sys.exit(1 if problems else 0)

check(not problems, "every keyed field follows the scheme, has its literal, and is not a forPath" + ("" if not problems else ": " + "; ".join(problems[:4])))
pinned = json.load(open(FIXTURE))
check(current["widgets"] == pinned["widgets"],
      "the keyed widget fields equal the fixture exactly" + ("" if current["widgets"] == pinned["widgets"] else
      f" (differ: {sorted(set(map(str, current['widgets'].items())) ^ set(map(str, pinned['widgets'].items())))[:3]})"))
check(current["computed"] == pinned["computed"], "the computed keys (and every key they can emit) equal the fixture")
check(current["restactionItems"] == pinned["restactionItems"], "the keys in the RESTAction's list items equal the fixture")

check(current["inRows"] == pinned.get("inRows"), "the keys the templates write into rows equal the fixture")

all_keys = sorted({k for ks in in_rows.values() for k in ks} | {k for w in found.values() for k in w.values()} | {k for w in computed.values() for ks in w.values() for k in ks} | set(ra_keys))
check(len(all_keys) > 50, f"{len(all_keys)} distinct keys in use")
if os.environ.get("FRONTEND_I18N"):
    en = json.load(open(os.path.join(os.environ["FRONTEND_I18N"], "en.json")))
    it = json.load(open(os.path.join(os.environ["FRONTEND_I18N"], "it.json")))
    check(not [k for k in all_keys if k not in en], "every key is in the frontend en.json" + str([k for k in all_keys if k not in en][:5]))
    check(not [k for k in all_keys if k not in it], "every key is in the frontend it.json" + str([k for k in all_keys if k not in it][:5]))
    check(not [k for k in en if k.startswith("app.capabilities.") and k not in all_keys], "the catalog has no capabilities key this chart does not use" + str([k for k in en if k.startswith("app.capabilities.") and k not in all_keys][:5]))

print()
if fails:
    print(f"{len(fails)} check(s) failed")
    sys.exit(1)
print("all key checks passed")
