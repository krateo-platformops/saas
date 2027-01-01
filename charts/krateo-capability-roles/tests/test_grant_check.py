#!/usr/bin/env python3
"""The grant check and the grant form's options (templates/restaction.grant-check.yaml, restaction.grant-options.yaml): their jq, run
with the jq CLI over answers a small RBAC model gives. (snowplow runs gojq; the expressions use the common subset. The real API server
and snowplow are measured on a cluster, not here.)

Every rule of the page has its planted fault beside it: one right too many from another grant, one right too many in the role, a right
the role gives and the server refuses, reviews without an answer, a refusal with an evaluation error, answers in another order.

Requires: helm, jq, python3 + PyYAML.
"""
import copy, json, os, random, subprocess, sys
import yaml

CHART = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
fails = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        fails.append(msg)


def render(*sets):
    r = subprocess.run(["helm", "template", "cr", CHART, "-n", "krateo-system"] + [a for s in sets for a in ("--set", s)], capture_output=True, text=True)
    if r.returncode:
        print(r.stderr); sys.exit(1)
    return {(d["kind"], d["metadata"]["name"]): d for d in yaml.safe_load_all(r.stdout) if d}


def marks(verbs, resources, group=""):
    return ask(world([{"apiGroups": [group], "resources": resources, "verbs": verbs}]))[1]["rules"][0]["marks"]


def jq(program, data):
    r = subprocess.run(["jq", "-c", program], input=json.dumps(data), capture_output=True, text=True)
    if r.returncode:
        print(r.stderr[:800]); sys.exit(1)
    return json.loads(r.stdout)


def expr(e):
    e = e.strip()
    return e[2:-1] if e.startswith("${") and e.endswith("}") else e


docs = render()
ra, facts, opts, pick = (docs[("RESTAction", n)] for n in ("cr-grant-check", "cr-grant-facts", "cr-grant-options", "cr-grant-pick"))
stage = {s["name"]: s for s in ra["spec"]["api"]}
rows_of = expr(docs[("Table", "cr-check-answers")]["spec"]["widgetDataTemplate"][0]["expression"])
items_of = expr(docs[("Flex", "page-cr-check")]["spec"]["widgetDataTemplate"][0]["expression"])

check(all("endpointRef" not in s and "userAccessFilter" not in s for r in (ra, facts, opts, pick) for s in r["spec"]["api"]), "every read and every question runs as the signed-in person: no endpointRef, no userAccessFilter")
check([s.get("verb", "access") for s in facts["spec"]["api"]] == ["access", "GET", "GET"], "the facts ask nothing: no POST, so they are stored and stay current")
check([n for n, s in stage.items() if s.get("verb") == "POST"] == ["asks"] and stage["asks"]["path"].endswith("/subjectaccessreviews"), "the check has one writing stage, the reviews")


def allows(rules, a):
    """Kubernetes' rule match for one request."""
    res = a["resource"] + ("/" + a["subresource"] if a.get("subresource") else "")
    for r in rules:
        if "nonResourceURLs" in r:
            continue
        if (set(r["verbs"]) & {"*", a["verb"]} and set(r["apiGroups"]) & {"*", a["group"]}
                and (set(r["resources"]) & {"*", res} or (a.get("subresource") and "*/" + a["subresource"] in r["resources"]))
                and (not r.get("resourceNames") or a.get("name") in r["resourceNames"])):
            return True
    return False


ALERTS = {"apiGroups": ["example.io"], "resources": ["alerts"], "verbs": ["get", "list"]}
ONE = {"apiGroups": ["example.io"], "resources": ["apps"], "resourceNames": ["shop"], "verbs": ["get", "patch"]}
SECRET = {"apiGroups": [""], "resources": ["secrets"], "verbs": ["get"]}


def world(rules, subjects=None, may=True, **extra):
    d = {"ns": "team-a", "grant": "g", "mayask": [{"allowed": may}],
         "binding": {"metadata": {"name": "g", "namespace": "team-a"}, "roleRef": {"kind": "ClusterRole", "name": "r"}, "subjects": subjects or [{"kind": "User", "name": "jane"}]},
         "role": {"metadata": {"name": "r"}, "rules": rules}}
    d.update(extra)
    return {k: v for k, v in d.items() if v is not None}


def ask(d, answer=None, elsewhere=(), wide=()):
    """The page's data: the questions of the iterator, answered by the model; `elsewhere` = rules another grant gives in the namespace, `wide` = in the cluster."""
    sent = [i["review"]["spec"] for i in jq(stage["asks"]["dependsOn"]["iterator"], d)]
    asks = []
    for s in sent:
        a = {k: v for k, v in s["resourceAttributes"].items()}
        ok = allows(wide, a) or (a.get("namespace") == "team-a" and allows(list(d.get("role", {}).get("rules") or []) + list(elsewhere), a))
        st = answer(s, ok) if answer else {"allowed": ok}
        if st is not None:
            echo = {k: v for k, v in s.items() if v}
            echo["resourceAttributes"] = {k: v for k, v in a.items() if v != ""}   # the API server leaves empty fields out
            asks.append({"spec": echo, "status": st})
    random.Random(7).shuffle(asks)
    full = dict(d, **({"asks": asks} if asks else {}))
    return sent, jq(ra["spec"]["filter"], full)


def wrong(o):
    return sorted((r["part"], r["verb"], r["resource"]) for r in o["rows"] if r["ok"] is False)


sent, good = ask(world([ALERTS, ONE]))
c = good["counts"]
check(good["state"] == "asked" and c["sent"] == c["planned"] == len(sent) == c["asExpected"] > 20 and c["unchecked"] == 0, f"a grant that gives exactly its role: {c['sent']} of {c['planned']} asked, all as expected")
check({r["part"] for r in good["rows"]} == {"given", "beyond", "outside", "sensitive"}, "rights inside, rights the role lacks, the same rights cluster-wide and sensitive rights are asked")
check(len({json.dumps(s, sort_keys=True) for s in sent}) == len(sent), "no question is asked twice")
check(all(s["user"] == "jane" and s["groups"] == ["system:authenticated"] for s in sent), "the person is asked about by name, with no invented group")

_, o = ask(world([ALERTS]), elsewhere=[SECRET])
check(wrong(o) == [("sensitive", "get", "secrets")], "PLANTED one right too many from another grant: exactly that right is red")
_, o = ask(world([ALERTS]), elsewhere=[{"apiGroups": ["example.io"], "resources": ["alerts"], "verbs": ["delete"]}])
check(wrong(o) == [("beyond", "delete", "alerts")], "PLANTED a verb the role lacks: exactly that right is red")
_, o = ask(world([ALERTS]), wide=[ALERTS])
check(wrong(o) == [("outside", "get", "alerts"), ("outside", "list", "alerts")], "PLANTED the same rights in the whole cluster: red")
_, o = ask(world([ALERTS, SECRET]))
check([r["marks"] for r in o["rules"]] == [[], ["secrets"]] and any(r["part"] == "given" and r["resource"] == "secrets" and r["answer"] == "allowed" for r in o["rows"]), "PLANTED one right too many in the role: its rule is marked and it stands among what the role gives")
_, o = ask(world([ALERTS]), answer=lambda s, ok: {"allowed": False} if s["resourceAttributes"]["verb"] == "list" and s["resourceAttributes"]["resource"] == "alerts" else {"allowed": ok})
check(wrong(o) == [("given", "list", "alerts")] and o["counts"]["missing"] == 1, "PLANTED a right the role gives and the server refuses: red")

is_patch = lambda s: s["resourceAttributes"]["verb"] == "patch"
_, o = ask(world([ALERTS]), answer=lambda s, ok: None if is_patch(s) else {"allowed": ok})
check([r["answer"] for r in o["rows"] if r["verb"] == "patch"] == ["unchecked"] and o["counts"]["unchecked"] == 1 and not wrong(o), "PLANTED a review without an answer: not checked, never refused; the others keep their answers")
_, o = ask(world([ALERTS]), answer=lambda s, ok: {"allowed": False, "evaluationError": "webhook timed out"} if is_patch(s) else {"allowed": ok})
check([r["answer"] for r in o["rows"] if r["verb"] == "patch"] == ["unchecked"], "PLANTED a refusal with an evaluation error: not checked")
_, o = ask(world([ALERTS]), answer=lambda s, ok: None)
check(o["counts"]["unchecked"] == o["counts"]["sent"] and o["counts"]["asExpected"] == 0, "PLANTED no answer at all: nothing reads refused, nothing reads as expected")

sent, o = ask(world([ONE]))
check(any(r["name"] == "krateo-check-another-object" and r["verb"] == "patch" and r["answer"] == "refused" for r in o["rows"]) and any(r["name"] == "shop" and r["part"] == "given" and r["answer"] == "allowed" for r in o["rows"]) and not wrong(o), "a right for one named object: allowed for it, refused for another object")
_, o = ask(world([ONE]), elsewhere=[{"apiGroups": ["example.io"], "resources": ["apps"], "verbs": ["patch"]}])
check(("beyond", "patch", "apps") in wrong(o), "PLANTED the right for every object: red")
ALL = {"apiGroups": ["*"], "resources": ["*"], "verbs": ["*"]}
sent, o = ask(world([ALL, {"nonResourceURLs": ["/metrics"], "verbs": ["get"]}]))
check("wildcard" in o["rules"][0]["marks"] and o["rules"][1]["marks"] == ["url"] and len(sent) == 2 and not wrong(o), "a wildcard rule is asked as it is written, an address rule is listed and not asked")
_, o = ask(world([{"apiGroups": [""], "resources": ["pods/log"], "verbs": ["get"]}]))
check(any(r["resource"] == "pods" and r["sub"] == "log" and r["answer"] == "allowed" for r in o["rows"]) and not wrong(o), "a subresource is asked as one")

big = world([{"apiGroups": [f"g{i}.example.io"], "resources": ["k"], "verbs": ["get", "list", "watch"]} for i in range(200)])
sent, o = ask(big)
check(len(sent) == 300 and o["counts"]["sent"] == 300 and o["counts"]["planned"] > 300 and jq(facts["spec"]["filter"], big)["cut"] is True, f"a role with 200 rules: 300 of {o['counts']['planned']} questions, and the page says so")
sent, _ = ask(world([ALERTS], subjects=[{"kind": "Group", "name": "ops"}]))
check(all(s["user"] == "" and s["groups"] == ["ops", "system:authenticated"] for s in sent), "a group is asked about as a group")
sent, _ = ask(world([ALERTS], subjects=[{"kind": "ServiceAccount", "name": "bot"}]))
check(all(s["user"] == "system:serviceaccount:team-a:bot" and "system:serviceaccounts:team-a" in s["groups"] for s in sent), "a service account is asked about with the groups it always has")

sent, _ = ask(world([ALERTS], subjects=[{"kind": "User", "name": "system:serviceaccount:team-b:bot"}]))
check(all(set(s["groups"]) == {"system:authenticated", "system:serviceaccounts", "system:serviceaccounts:team-b"} for s in sent) and jq(facts["spec"]["filter"], world([ALERTS], subjects=[{"kind": "User", "name": "system:serviceaccount:team-b:bot"}]))["userSubject"] is False,
      "a service account written as a user is asked about with its groups, and without the sentence about single sign-on")
sent, _ = ask(world([ALERTS], subjects=[{"kind": "User", "name": "system:serviceaccount:odd"}]))
check(all(s["groups"] == ["system:authenticated"] for s in sent), "CONTROL a name that only looks like one gets no invented group")

# several holders: the limit is shared out
BIG = [{"apiGroups": [f"g{i}.example.io"], "resources": ["k"], "verbs": ["get", "list", "watch"]} for i in range(200)]
two = [{"kind": "User", "name": "jane"}, {"kind": "Group", "name": "ops"}]
sent, o = ask(world(BIG, subjects=two))
per = [sum(1 for s in sent if s["user"] == "jane"), sum(1 for s in sent if "ops" in s["groups"])]
check(per == [150, 150] and o["unasked"] == [], f"PLANTED two holders and a role above the limit: the 300 questions are shared out ({per})")
small = render("composer.check.maxQuestions=20")
def small_ask(d):
    o = small[("RESTAction", "cr-grant-check")]
    n = jq({s["name"]: s for s in o["spec"]["api"]}["asks"]["dependsOn"]["iterator"], d)
    return n, jq(o["spec"]["filter"], dict(d, asks=[{"spec": i["review"]["spec"], "status": {"allowed": False}} for i in n]))
sent, o = small_ask(world([ALERTS], subjects=[{"kind": "User", "name": f"u{i:02d}"} for i in range(25)]))
t = jq(rows_of, o)
check(len(sent) == 20 and len({i["review"]["spec"]["user"] for i in sent}) == 20 and [u["name"] for u in o["unasked"]] == [f"u{i}" for i in range(20, 25)], "PLANTED more holders than questions: everybody the limit allows is asked once, the rest are named")
check([r[0]["stringValue"] for r in t[1:6]] == [f"User u{i}" for i in range(20, 25)] and all(r[2]["stringValue"] == "Not checked" for r in t[1:6]), "...and each of them stands in the table as not checked")

# marks
check(marks(["create"], ["serviceaccounts/token"]) == ["impersonate"], "PLANTED a token for a service account: marked as acting as somebody else")
check(all(marks(v, r, g) == ["programs"] for v, r, g in ((["create"], ["pods"], ""), (["get"], ["pods/exec"], ""), (["get"], ["*/exec"], ""), (["patch"], ["deployments"], "apps"), (["create"], ["cronjobs"], "batch"),
      (["create"], ["webapps"], "composition.krateo.io"), (["update"], ["compositiondefinitions"], "core.krateo.io"))), "PLANTED starting or entering programs, by pods, workloads or compositions: marked")
check(marks(["get", "list"], ["pods"]) == [] and marks(["get"], ["serviceaccounts"]) == [] and marks(["create"], ["pods"], "example.io") == [] and marks(["get", "list"], ["webapps"], "composition.krateo.io") == []
      and marks(["delete"], ["deployments"], "apps") == [], "CONTROL reading, only deleting, or a kind of the same name elsewhere: no mark")
RISKS = json.load(open(os.path.join(CHART, "tests", "fixtures", "role-risks.json")))
off = [r["name"] for r in RISKS if any(set(x["marks"]) - {"wildcard", "url"} for x in ask(world(r["rules"]))[1]["rules"]) != r["risky"]]
check(len(RISKS) > 40 and {r["risky"] for r in RISKS} == {True, False} and not off, f"the {len(RISKS)} roles of the break-glass table are judged the same here" + (f" (differ: {off})" if off else ""))
check(marks(["create"], ["rolebindings"], "rbac.authorization.k8s.io") == ["rights"] and marks(["get"], ["roles"], "rbac.authorization.k8s.io") == [], "handing out rights is marked, reading roles is not")
rules_table = expr(docs[("Table", "cr-check-rules")]["spec"]["widgetDataTemplate"][0]["expression"])
cell = jq(rules_table, ask(world([{"apiGroups": [""], "resources": ["*"], "verbs": ["get"]}]))[1])[0][3]
check(cell["stringValue"].startswith("Everything") and "Reaches Secrets" in [x["text"] for x in cell["secondaryLines"]], "PLANTED a rule with a wildcard and Secrets: both marks are shown")

table = lambda o: jq(rows_of, o)
page = lambda d: [i["resourceRefId"] for i in jq(items_of, jq(facts["spec"]["filter"], d))]
t = table(good)
check(len(t) == c["sent"] + 1 and t[0][2]["stringValue"] == "As expected" and "within what was asked" in t[0][0]["stringValue"], "the first row is the result, worded as within what was asked")
t = table(ask(world([ALERTS]), elsewhere=[SECRET])[1])
check(t[0][2]["color"] == "red" and t[1][0]["stringValue"] == "get secrets" and t[1][2]["stringValue"] == "Allowed, not by this grant", "PLANTED one right too many: the result is red and the right is the first row under it")
t = table(ask(world([ALERTS]), answer=lambda s, ok: None if is_patch(s) else {"allowed": ok})[1])
check(t[0][2]["stringValue"] == "Not everything was checked" and t[1][2]["stringValue"] == "Not checked", "a missing answer: the result says that not everything was checked")
check("check-answers-card" in page(world([ALERTS])) and "check-user-groups" in page(world([ALERTS])), "a person's grant: the answers, and the sentence about single sign-on groups")
check("check-user-groups" not in page(world([ALERTS], subjects=[{"kind": "Group", "name": "ops"}])), "a group's grant: no such sentence")
d = world([ALERTS], may=False)
sent, o = ask(d)
check(sent == [] and o["state"] == "may-not-ask" and table(o) == [] and "check-may-not-ask" in page(d) and "check-answers-card" not in page(d), "somebody who may not ask about others: nothing is asked, one sentence, no table")
for label, d, state in (("a grant that is gone", world([], binding=None, role=None, bindingError=[{"code": 404}]), "no-binding"), ("a grant that could not be read", world([], binding=None, role=None, bindingError=[{"code": 403}]), "unread"),
                        ("a role that is gone", world([], role=None, roleError=[{"code": 404}]), "no-role"), ("a role that could not be read", world([], role=None, roleError=["text"]), "unread")):
    sent, o = ask(d)
    check(o["state"] == state and "check-" + state in page(d) and "check-answers-card" not in page(d) and sent == [], f"{label}: {state}, a sentence, no table")
sent, o = ask(world(None))
check(o["state"] == "asked" and len(sent) > 5 and {r["part"] for r in o["rows"]} == {"sensitive"}, "CONTROL a role that exists and has no rules: the fixed list is still asked")
check("check-none" in page({"mayask": [{"allowed": True}]}), "no grant in the address: a sentence")

# ---- the grant form's options
grantable = {s["name"]: s for s in opts["spec"]["api"]}["grantable"]
cr = lambda n, rules=(): {"metadata": {"name": n, "annotations": {"krateo.io/title": n.upper()}}, "rules": list(rules)}
base = {"roles": {"items": [cr("role-a", [ALERTS]), cr("role-forbidden", [SECRET])]}, "capabilities": {"items": [cr("cap-a")]}, }
names = [i["role"] for i in jq(grantable["dependsOn"]["iterator"], base)]
review = jq(expr(grantable["payload"]), {"role": "role-a"})
check(sorted(names) == ["cap-a", "role-a", "role-forbidden"], "one question per role and capability")
spec = json.loads(review)
check(spec["kind"] == "SelfSubjectAccessReview" and spec["spec"]["resourceAttributes"] == {"verb": "bind", "group": "rbac.authorization.k8s.io", "resource": "clusterroles", "name": "role-a"}, "the question is: may I bind this role")


def options(drop=(), **extra):
    d = copy.deepcopy(base); d.update(extra)
    d["grantable"] = [{"role": n, "status": {"allowed": n != "role-forbidden"}} for n in names if n not in drop]
    return jq(opts["spec"]["filter"], d)


o = options()
check(sorted(o["roles"]) == ["cap-a", "role-a"] and o["incomplete"] is False, "PLANTED a role the person may not grant: it is not offered, the others are")
o = options(drop=("role-a",))
check(o["roles"] == ["cap-a"] and o["incomplete"] is True, "PLANTED a question without an answer: not offered, and the form says the list may be incomplete")
gpage = expr(docs[("Flex", "page-cr-grant-create")]["spec"]["widgetDataTemplate"][0]["expression"])
shown = lambda o: [x["resourceRefId"] for x in jq(gpage, o)]
check(shown(options()) == ["page-header", "grant-role-select", "grant-say-pick"], "without a pick: the picker and one sentence, no form")
check(shown(options(grantrole="role-a")) == ["page-header", "grant-role-select", "grant-rules-card", "form"], "with a pick: its rules, then the form")
check(shown(options(grantrole="role-forbidden")) == ["page-header", "grant-role-select", "grant-say-not-offered"], "PLANTED a role in the address that may not be granted: a sentence, no form")
none = jq(opts["spec"]["filter"], dict(base, grantable=[{"role": n, "status": {"allowed": False}} for n in names]))
check(shown(none) == ["page-header", "grant-say-nothing"], "PLANTED nobody may grant anything: a sentence instead of an empty picker")
check(shown(jq(opts["spec"]["filter"], base)) == ["page-header", "grant-say-unread"], "PLANTED no answer at all: could not be checked, never 'nothing to grant'")
check("grant-say-incomplete" in shown(options(drop=("role-a",))), "PLANTED one missing answer: the page says the list may be incomplete")

lab = cr("role-a", [ALERTS]); lab["metadata"]["labels"] = {"krateo.io/aggregated-role": "true"}
ps = {s["name"]: s for s in pick["spec"]["api"]}
picked = lambda allowed, role=lab: jq(pick["spec"]["filter"], dict({"grantrole": "role-a", "pick": role, "namespaces": {"items": [{"metadata": {"name": "team-a"}}]}}, **({} if allowed is None else {"maybind": {"status": {"allowed": allowed}}})))
check(jq(ps["maybind"]["dependsOn"]["iterator"], {"pick": lab}) == [{"role": "role-a"}] and jq(ps["maybind"]["dependsOn"]["iterator"], {"pick": cr("cluster-admin")}) == [], "the picked role is asked about; a role outside the catalogue is not")
check(picked(True)["picked"] == "role-a" and picked(True)["rules"][0]["resources"] == ["alerts"], "a picked role shows its rules")
check(all(picked(a)["picked"] == "" and picked(a)["rules"] == [] for a in (False, None)), "PLANTED refused, or no answer: not picked")
form = docs[("Form", "cr-role-grant")]["spec"]
tm = {t["forPath"]: expr(t["expression"]) for t in form["widgetDataTemplate"]}
check(form["apiRef"]["name"] == "cr-grant-pick" and jq(tm["schema.properties.role.enum"], picked(True)) == ["role-a"] and jq(tm["initialValues"], picked(True)) == {"role": "role-a"}, "the form grants the role that is shown, and no other")
check(jq(tm["schema.properties.role.enum"], picked(False)) == [], "without a role that may be granted the form offers none")
readers = sorted(k[1] for k, d in docs.items() if ((d.get("spec") or {}).get("apiRef") or {}).get("name") == "cr-grant-options")
check(readers == ["cr-grant-role-select", "page-cr-grant-create"], "two widgets, not more, ask about every role")
check("grantableRoles" not in json.dumps(docs[("RESTAction", "cr-capability-catalog")]), "the old list of every role is gone")

print()
if fails:
    print(f"{len(fails)} check(s) failed"); sys.exit(1)
print("all grant check tests passed")
