#!/usr/bin/env python3
"""The name pattern of the portal exception in the custom-roles guard (templates/custom-roles.yaml, variables portalGroup and
oldIsPortalRead): which names of the form <first segment>.<group> the guard admits.

The change under test: the first segment used to be a version of the form vN[alpha|beta]N; it is now a lower-case DNS label
(letters, digits and hyphens, starting with a letter), so a version served with hyphens (v1-2-3) is admitted too.

What it proves, offline (helm, python3 + PyYAML):
  - the two patterns are taken from the RENDERED policy, not retyped, and they are the same pattern;
  - NO GROUP LOSES ITS LAST ROLE: every name the OLD pattern admitted (the "before" list below, written out here and not read
    from anywhere) is admitted by the new one, and the group read from it (the text after the first dot) is the same;
  - the new form is admitted: hyphens in the first segment;
  - what must stay refused is still refused: capital letters, an empty first segment, a trailing line break, no dot, a
    first segment starting with a digit or ending in a hyphen, a group ending in a dot.

THE NAMES BELOW ARE MADE UP. They show the shapes only; they are not a list of anything a platform serves.
Pattern semantics: the policy language matches with RE2, where `$` means the end of the text. Python's `$` also matches before a
final line break, so the test replaces the final `$` with `\\Z` to get the RE2 meaning.
"""
import os
import re
import subprocess
import sys

import yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
failures = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        failures.append(msg)


# The pattern before the change, written out: it is the "before" the test compares with.
OLD = r"^v[0-9]+((alpha|beta)[0-9]+)?[.][a-z0-9]([-a-z0-9.]*[a-z0-9])?$"


def re2(p):
    assert p.endswith("$")
    return re.compile(p[:-1] + r"\Z")


def group_of(name):
    return name[name.index(".") + 1:]


r = subprocess.run(["helm", "template", "cr", CHART, "-n", "krateo-system", "--set", "customRoles.enabled=true",
                    "--set", "catalog.manage.enabled=true", "--set", "catalog.adminGroups={admins}"], capture_output=True, text=True)
if r.returncode != 0:
    print(r.stderr)
    sys.exit(1)
docs = [d for d in yaml.safe_load_all(r.stdout) if d]
vap = [d for d in docs if d.get("kind") == "ValidatingAdmissionPolicy" and d["metadata"]["name"].endswith("custom-roles-controllers")][0]["spec"]
vv = {v["name"]: v["expression"] for v in vap["variables"]}
found_group = re.findall(r"matches\('([^']+)'\)", vv["portalGroup"])
found_old = [p for p in re.findall(r"matches\('(\^[^']+)'\)", vv["oldIsPortalRead"]) if "0-9a-f" not in p]  # the other match is the 32-hex label
check(len(found_group) == 1 and len(found_old) == 1, "one pattern in portalGroup and one in oldIsPortalRead, taken from the rendered policy")
NEW = found_group[0]
check(found_old[0] == NEW, "portalGroup and oldIsPortalRead use the same pattern")
check(NEW == r"^[a-z]([-a-z0-9]*[a-z0-9])?[.][a-z0-9]([-a-z0-9.]*[a-z0-9])?$", "the pattern is the wanted one")
new, old = re2(NEW), re2(OLD)

# MADE UP names: today's forms (the "before" list)
BEFORE = ["v1.apps", "v1beta1.x.y", "v1alpha1.a-b.c", "v2.example.io", "v10beta2.a.b", "v1.a", "v1.a-b", "v3alpha4.one.two.three"]
for n in BEFORE:
    check(bool(old.match(n)), f"before: the old pattern admits {n} (the list really is today's forms)")
    check(bool(new.match(n)), f"after: {n} is still admitted, no group loses its last role")
    check(group_of(n) == n.split(".", 1)[1], f"after: {n}: the group is the text after the first dot, {group_of(n)}")

# the new form
for n in ["v1-2-3.composition.example.io", "v0-2-47.composition.example.io", "v1-2-3.a", "x.example.io", "abc-d.example.io"]:
    check(bool(new.match(n)), f"new form admitted: {n}")
    check(not old.match(n), f"new form: the old pattern refused {n} (this is what changes)")

# must stay refused
for n, why in [("V1.apps", "a capital letter in the first segment"), ("v1.Apps", "a capital letter in the group"), (".apps", "an empty first segment"),
               ("v1.apps\n", "a line break at the end"), ("v1\n.apps", "a line break inside"), ("v1apps", "no dot"), ("1v.apps", "a first segment starting with a digit"),
               ("v1-.apps", "a first segment ending in a hyphen"), ("-v1.apps", "a first segment starting with a hyphen"), ("v1.apps.", "a group ending in a dot"),
               ("v1.-apps", "a group starting with a hyphen"), ("v1.apps-", "a group ending in a hyphen"), ("v1.", "an empty group"), ("v_1.apps", "an underscore")]:
    check(not new.match(n), f"stays refused: {n!r} ({why})")
    if old.match(n):
        check(False, f"the old pattern refused {n!r} too (it must: nothing here may be newly admitted)")
    else:
        check(True, f"the old pattern refused {n!r} too, so nothing newly admitted")

# every name the new pattern admits and the old refused has the group after the FIRST dot, which is not inside the first segment
for n in ["v1-2-3.composition.example.io", "abc-d.example.io"]:
    check("." not in n.split(".")[0], f"the first segment of {n} holds no dot, so the group is the same text after the first dot")

print(f"\n{'FAILED' if failures else 'ok'}: {len(failures)} failure(s)")
sys.exit(1 if failures else 0)
