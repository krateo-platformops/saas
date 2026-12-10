#!/usr/bin/env python3
"""The jq filter of the page's RESTAction (templates/restaction.capability-overview.yaml), run over recorded
apiserver answers with the jq CLI (snowplow runs gojq; the filter uses only the common subset).

The input in tests/fixtures/overview-input.json is shaped as snowplow hands the filter: one key per api stage
(capabilityClusterRoles, aggregatedClusterRoles, bindings) holding the apiserver's list, and the extras (kind,
view, projects). Each case has a control: the default answer is asserted first, then the change.

Requires: helm, jq, python3 + PyYAML.
"""
import copy
import json
import os
import shutil
import subprocess
import sys
import tempfile

import yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BASE = json.load(open(os.path.join(CHART, "tests", "fixtures", "overview-input.json")))
fails = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        fails.append(msg)


tmp = tempfile.mkdtemp()
try:
    shutil.copytree(CHART, os.path.join(tmp, "c"))
    cf = os.path.join(tmp, "c", "Chart.yaml")
    text = open(cf).read()
    open(cf, "w").write(text.replace("CHART_VERSION", "0.0.0"))
    out = subprocess.run(["helm", "template", "cr", os.path.join(tmp, "c"), "-n", "krateo-system"], capture_output=True, text=True, check=True).stdout
    ra = next(d for d in yaml.safe_load_all(out) if d and d["kind"] == "RESTAction" and d["metadata"]["name"] == "cr-capability-overview")
    open(os.path.join(tmp, "f.jq"), "w").write(ra["spec"]["filter"])

    def run(**changes):
        data = copy.deepcopy(BASE)
        for k, v in changes.items():
            if v is None:
                data.pop(k, None)
            else:
                data[k] = v
        r = subprocess.run(["jq", "-f", os.path.join(tmp, "f.jq")], input=json.dumps(data), capture_output=True, text=True)
        if r.returncode != 0:
            print(r.stderr)
            sys.exit(1)
        return json.loads(r.stdout)

    o = run(kind="", view="")
    tiles = {t["titleKey"].split(".")[-1]: t for t in o["stats"]}
    check([t["value"] for t in o["stats"]] == ["2", "3", "2", "2"], "tiles count capabilities, predefined roles, custom roles and grants")
    check(all(t["color"] == "" and t["highlight"] is False for t in o["stats"]), "no tile is coloured when every read worked")
    check(tiles["predefined"]["detail"] == "auditor, operator, org-admin" and tiles["predefined"]["detailKey"] == "",
          "the predefined caption is data: the role names, no key")
    check(tiles["grants"]["detailKey"] == "app.capabilities.tiles.grants-detail", "a static caption carries its key beside the literal")

    # Grants: newest first, the Summary caps at five, the chips count every kind and mark the active one.
    check([g["name"] for g in o["grants"]] == ["g1", "g2"], "grants are listed newest first")
    check([c["count"] for c in o["chips"]] == [2, 1, 1, 0] and [c["active"] for c in o["chips"]] == [True, False, False, False],
          "chips count All, Users, Groups, Service accounts; All is active by default")
    many = copy.deepcopy(BASE["bindings"])
    many["items"] = [dict(many["items"][0], metadata=dict(many["items"][0]["metadata"], name=f"b{i}", creationTimestamp=f"2026-12-0{i}T10:00:00Z")) for i in range(1, 8)]
    check(len(run(bindings=many, view="")["grants"]) == 5 and len(run(bindings=many, view="table")["grants"]) == 7,
          "the Summary holds five grants, the Full list all of them")
    f = run(kind="groups", view="table", projects="p 1")
    check([g["name"] for g in f["grants"]] == ["g2"] and f["grantsMatched"] == 1 and f["chips"][2]["active"], "?kind=groups narrows the list and activates its chip")
    check(f["chips"][1]["route"] == "/settings/capabilities?kind=users&view=table&projects=p%201", "chip routes keep ?view and ?projects")
    check(run(kind="bogus")["chips"][0]["active"], "an unknown ?kind is All")

    # Custom roles: Delete only when no grant names the role.
    cr = {r["roleName"]: r for r in o["customRoles"]}
    SL, UN = "krateo-custom-role-support-lead-0a1b2c3d", "krateo-custom-role-unused-4e5f6a7b"
    check(set(cr) == {SL, UN}, "the Custom roles are the labelled roles that carry the custom prefix (a labelled krateo-role-* is neither custom nor predefined)")
    check(all(r["name"] != "sneaky" for r in o["byRole"]) and "sneaky" not in str(o["stats"][1]), "...and a labelled role without the prefix is not counted as predefined either")
    check(cr[SL]["deletable"] == "false" and cr[SL]["grants"] == "1", "a role with a grant is not deletable")
    check(cr[UN]["deletable"] == "true", "a role with none is")
    check(cr[SL]["capabilities"] == "tickets-open" and cr[SL]["role"] == "Support lead · " + SL,
          "the role row reads its capabilities from the aggregationRule and its title from the annotation")
    check(cr[SL]["requestName"] == "support-lead", "the request name comes from the role's annotation (Delete removes that ConfigMap)")
    check(cr[UN]["requestName"] == "unused", "...or, without the annotation, from the name minus the prefix and the uid suffix")

    # By role and the foot line.
    check([(b["name"], b["count"], b["percent"]) for b in o["byRole"]] == [("auditor", 1, 100), ("operator", 1, 100), ("org-admin", 1, 100)],
          "capabilities by role are counted from the aggregate-to labels, the largest first")
    check(o["footId"] == "foot-all-joined-some-step-up", "foot: every capability joins a role, one needs a step-up")
    caps = copy.deepcopy(BASE["capabilityClusterRoles"])
    caps["items"][1]["metadata"]["annotations"] = {}
    caps["items"][1]["metadata"]["labels"] = {"krateo.io/capability-id": "tickets-open"}
    check(run(capabilityClusterRoles=caps)["footId"] == "foot-some-unjoined-none-step-up", "foot: a capability that joins no role, none needs a step-up")
    check(run(capabilityClusterRoles={"items": []})["footId"] == "", "foot: no capability, no foot line")

    # A read the caller could not make is "could not be read", never a 0, and offers nothing destructive.
    g = run(bindings=None, bindingsError="403")
    tile = g["stats"][3]
    check(tile["value"] == "" and tile["detail"] == "could not be read" and tile["detailKey"] == "app.capabilities.tiles.unreadable"
          and tile["color"] == "orange" and tile["highlight"] is True, "an unreadable grants read is an empty, highlighted tile")
    check(g["failed"] == {"capabilities": False, "roles": False, "grants": True} and g["chips"] == [], "...no chips, and failed.grants is set")
    check(all(r["deletable"] == "false" and r["grants"] == "" for r in g["customRoles"]), "...and no custom role is offered for Delete (its grants are unknown)")
    check(run(capabilityClusterRoles=None)["failed"]["capabilities"], "an unreadable catalog is failed.capabilities")
    check(run(aggregatedClusterRoles=None)["stats"][1]["value"] == "", "an unreadable role list leaves the roles tiles empty")
    check(o["askHref"].startswith("/settings/capabilities?ask=") and "%20" in o["askHref"] and "+" not in o["askHref"], "askHref is the page with an encoded ?ask seed")
    check("could not be read" in g["askHref"].replace("%20", " "), "the seed says what could not be read")
finally:
    shutil.rmtree(tmp)

print()
if fails:
    print(f"{len(fails)} check(s) failed")
    sys.exit(1)
print("all overview filter checks passed")
