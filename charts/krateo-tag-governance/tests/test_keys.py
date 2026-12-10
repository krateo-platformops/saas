#!/usr/bin/env python3
"""The Tag governance page's on-screen text is keyed, and the keyed fields are pinned (run in CI).

A widget field `foo` may carry a sibling `fooKey` naming a catalog key (frontend ui/src/i18n en.json, it.json);
the frontend shows the person's language for it and falls back to the literal `foo`. The conversion is silent
when it is lost: a widget that drops its `fooKey` still renders, in English, for everyone. So every keyed
field of every rendered widget is pinned in tests/fixtures/keys.json, both ways.

  1. every `<field>Key` names a key `app.tag-governance.<component>.<purpose>` (lowercase, kebab inside a
     segment) or the shared `app.common.action.cancel`, and the literal `<field>` is still beside it;
  2. a keyed field is never a forPath of its widget (the key would REPLACE the computed text);
  3. the keys used in the templates (widgets, and the jq objects of the Descriptions items) are exactly the
     keys of tests/fixtures/i18n-en.json (the English catalog source), both directions;
  4. the literal beside each key is the English of that key;
  5. the page header carries titleKey only while portal.nav.label is the chart's default (a customised label
     is never shadowed by the catalog text).
And optionally, with FRONTEND_I18N=<dir holding en.json and it.json>: every key exists in both catalogs.

  test_keys.py            check against the fixtures
  test_keys.py --write    regenerate tests/fixtures/keys.json (review the diff)
Requires: helm, python3 + PyYAML.
"""
import json
import os
import re
import subprocess
import sys

import yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIXT = os.path.join(CHART, "tests", "fixtures")
SCHEME = re.compile(r"^app\.tag-governance\.[a-z0-9]+(-[a-z0-9]+)*\.[a-z0-9]+(-[a-z0-9]+)*(\.[a-z0-9]+(-[a-z0-9]+)*)?$")
COMMON = {"app.common.action.cancel"}
KEY_IN_TEXT = re.compile(r"app\.(?:tag-governance|common)\.[a-z0-9.-]+")
DEFAULT_TITLE = "Tag governance"
fails = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        fails.append(msg)


def render(*sets):
    args = ["helm", "template", "tg", CHART, "-n", "krateo-system", "--set", "portal.enabled=true"]
    for s in sets:
        args += ["--set", s]
    r = subprocess.run(args, capture_output=True, text=True)
    if r.returncode != 0:
        print(r.stderr)
        sys.exit(1)
    return r.stdout


def keyed(node, path=""):
    """(path, key, literal) for every `<x>Key` string naming a catalog key, at any depth."""
    out = []
    if isinstance(node, dict):
        for k, v in node.items():
            p = f"{path}.{k}" if path else k
            if k.endswith("Key") and len(k) > 3 and isinstance(v, str) and v.startswith("app."):
                lit = node.get(k[:-3])
                out.append((p, v, lit if isinstance(lit, str) else None))
            out += keyed(v, p)
    elif isinstance(node, list):
        for i, v in enumerate(node):
            out += keyed(v, f"{path}[{i}]")
    return out


text = render()
docs = [d for d in yaml.safe_load_all(text) if d]
en = json.load(open(os.path.join(FIXT, "i18n-en.json")))
found, problems, used, wrong_literal = {}, [], set(), []
for d in docs:
    if not d["apiVersion"].startswith("widgets.templates.krateo.io/"):
        continue
    name = f"{d['kind']}/{d['metadata']['name']}"
    spec = d["spec"]
    forpaths = {t["forPath"] for t in spec.get("widgetDataTemplate") or []}
    for p, key, lit in keyed(spec.get("widgetData") or {}):
        found.setdefault(name, {})[p] = key
        used.add(key)
        if not (SCHEME.match(key) or key in COMMON):
            problems.append(f"{name}: {p} -> {key} does not follow the scheme")
        if lit is None:
            problems.append(f"{name}: {p} has no literal beside it")
        elif key in en and en[key] != lit:
            wrong_literal.append(f"{name}: {p} literal {lit!r} != catalog {en[key]!r}")
        if p[:-3] in forpaths:
            problems.append(f"{name}: {p[:-3]} is a forPath and keyed")
    # keys written inside a jq expression (the Descriptions items are rebuilt there)
    for t in spec.get("widgetDataTemplate") or []:
        for k in KEY_IN_TEXT.findall(str(t.get("expression", ""))):
            used.add(k)
            if not (SCHEME.match(k) or k in COMMON):
                problems.append(f"{name}: expression emits {k}, which does not follow the scheme")
            found.setdefault(name, {})["expr:" + t["forPath"]] = sorted(set(KEY_IN_TEXT.findall(str(t["expression"]))))

if "--write" in sys.argv:
    json.dump(found, open(os.path.join(FIXT, "keys.json"), "w"), indent=2, sort_keys=True)
    open(os.path.join(FIXT, "keys.json"), "a").write("\n")
    print("wrote keys.json")
    sys.exit(1 if problems else 0)

check(not problems, "every keyed field follows the scheme, has its literal, and is not a forPath" + ("" if not problems else ": " + "; ".join(problems[:4])))
check(not wrong_literal, "the literal beside each key is its English catalog text" + ("" if not wrong_literal else ": " + "; ".join(wrong_literal[:3])))
pinned = json.load(open(os.path.join(FIXT, "keys.json")))
check(found == pinned, "the keyed widget fields equal the fixture exactly" + ("" if found == pinned else
      f" (differ: {sorted(set(map(str, found.items())) ^ set(map(str, pinned.items())))[:3]})"))
mine = {k for k in used if k.startswith("app.tag-governance.")}
check(mine == set(en), "the keys used in the templates equal the English catalog source, both ways" +
      f" (unused: {sorted(set(en) - mine)[:3]}, missing: {sorted(mine - set(en))[:3]})")
check(COMMON <= used, "the shared Cancel key is used")
check(all(k in en for k in en) and all(k == k.lower() for k in en), f"{len(en)} catalog keys, lower-case")

# the page header: titleKey only on the default label
def header(*sets):
    ds = [d for d in yaml.safe_load_all(render(*sets)) if d and d["kind"] == "PageHeader"]
    return ds[0]["spec"]["widgetData"]
h = header()
check(h.get("title") == DEFAULT_TITLE and h.get("titleKey") == "app.tag-governance.header.title", "default nav label: the header carries titleKey")
h = header("portal.nav.label=Platform tags")
check(h.get("title") == "Platform tags" and "titleKey" not in h, "customised nav label: no titleKey, the label is not shadowed")
check(h.get("subtitleKey") == "app.tag-governance.header.subtitle", "subtitle stays keyed with a customised label")

if os.environ.get("FRONTEND_I18N"):
    fe = os.environ["FRONTEND_I18N"]
    for lang in ("en", "it"):
        cat = json.load(open(os.path.join(fe, lang + ".json")))
        miss = [k for k in sorted(used) if k not in cat]
        check(not miss, f"every key is in the frontend {lang}.json" + str(miss[:5]))

print()
if fails:
    print(f"{len(fails)} check(s) failed")
    sys.exit(1)
print("all key checks passed")
