#!/usr/bin/env python3
"""End to end for `providerAccess`: install this chart as a composition under core-provider (released charts, the version in
CORE_PROVIDER_VERSION) with External Secrets, and measure what the composition controller does with the namespace,
ServiceAccount, Role and RoleBinding the option renders.

  1 first install     the four objects are created; keep is on the namespace ONLY; the store is Ready and reads a Secret. External Secrets
                      runs with rbac.serviceAccountTokenCreate=false, so this works through the account's token Role, which the
                      composition controller has to be able to write
  2 adoption          the objects exist beforehand (applied by hand) with one Secret in the namespace: after the install the
                      namespace, Secret, ServiceAccount, Role and RoleBinding have the same UIDs, the Role has the same rules,
                      Helm ownership is set, keep is on the namespace only, the Secret is unchanged, and a store reads it.
                      A keep annotation already on a hand-applied Role is NOT removed by Helm (measured); the test removes it by hand.
  3 add a name        the Role gets the name (same UID), a store that lacked the name reads it, no restart
  4 delete            deleting the composition keeps the namespace and the Secret (same UIDs) and removes the ServiceAccount, Role
                      and RoleBinding: the account can no longer read (can-i no). A copy synced earlier stays in its target
                      namespace but is no longer refreshed. CONTROL: the ClusterSecretStore is gone too. Reinstalling on the
                      namespace that stayed: Ready again, Secret unchanged, rights back, the copy refreshed again.
  5 option off        removing providerAccess does the same as deleting (once a hand-applied keep is gone), and putting it back restores the rights
Invented names and values only. No Secret value is printed (uids, rules and checksums only). Standard library + PyYAML.
Usage: KUBECONFIG=... e2e-provider-access.py   (kind cluster, Kubernetes >= 1.36, helm, kubectl, jq on PATH)"""
import base64, datetime, hashlib, json, os, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
CHART = os.path.dirname(HERE)
NS, CP = "exercise", "krateo-system"
VERSION = os.environ.get("CORE_PROVIDER_VERSION", "2.13.182")
ESO_VERSION = os.environ.get("ESO_CHART_VERSION", "2.15.0")
NAMES = ["example-bucket-s3", "example-app-key", "example-token"]
results = []


def log(m): print(f"[{datetime.datetime.now(datetime.timezone.utc):%H:%M:%S}] {m}", flush=True)


def sh(*a, check=True, inp=None, env=None):
    p = subprocess.run(a, input=inp, capture_output=True, text=True, env=env)
    if check and p.returncode:
        raise RuntimeError(f"{' '.join(a)[:200]}: exit {p.returncode}: {(p.stderr or p.stdout).strip()[:600]}")
    return p.stdout if check else (p.returncode, p.stdout, p.stderr)


def kget(kind, name=None, ns=None):
    a = ["kubectl", "get", kind] + ([name] if name else []) + (["-n", ns] if ns else []) + ["-o", "json"]
    rc, out, err = sh(*a, check=False)
    if rc:
        if name and "NotFound" in err: return None
        raise RuntimeError(f"get {kind} {name}: {err.strip()[:300]}")
    o = json.loads(out)
    return o if name else o["items"]


def uid(o): return o and o["metadata"]["uid"]


def wait(what, fn, timeout=240, every=2.0):
    end = time.time() + timeout
    while time.time() < end:
        r = fn()
        if r: return r
        time.sleep(every)
    raise TimeoutError(f"timed out after {timeout}s waiting for {what}")


def apply(objs): sh("kubectl", "apply", "-f", "-", inp=json.dumps({"apiVersion": "v1", "kind": "List", "items": objs}))


def pipe_secret(ns, name, verb="create"):
    """The clean pipe: the values exist only in this process's environment and on the pipe."""
    env = dict(os.environ, AK="AKIA" + os.urandom(8).hex().upper(), SK=os.urandom(20).hex(), RG="eu-west-par")
    man = subprocess.run(["jq", "-n", "--arg", "n", name, "--arg", "ns", ns,
        '{apiVersion:"v1",kind:"Secret",metadata:{name:$n,namespace:$ns},type:"Opaque",stringData:{"access-key-id":env.AK,"secret-access-key":env.SK,region:env.RG}}'],
        capture_output=True, text=True, env=env, check=True).stdout
    sh("kubectl", verb, "-f", "-", inp=man)


def secret_sum(ns, name, field="secret-access-key"):
    o = kget("secret", name, ns)
    return o and hashlib.sha256(base64.b64decode(o["data"][field])).hexdigest()[:16]


def state(ns, sa):
    role = kget("role", f"{sa}-read", ns)
    meta = (role or {}).get("metadata") or {}
    nso = kget("ns", ns)
    return {"ns": uid(nso), "sa": uid(kget("sa", sa, ns)), "role": uid(role), "rb": uid(kget("rolebinding", f"{sa}-read", ns)),
            "rules": json.dumps((role or {}).get("rules"), sort_keys=True),
            "keep": [((o or {}).get("metadata", {}).get("annotations") or {}).get("helm.sh/resource-policy") for o in (nso, kget("sa", sa, ns), role, kget("rolebinding", f"{sa}-read", ns))],
            "owner": (meta.get("labels") or {}).get("app.kubernetes.io/managed-by"), "release": (meta.get("annotations") or {}).get("meta.helm.sh/release-name")}


def TOKEN_RULES(sa): return [{"apiGroups": [""], "resources": ["serviceaccounts/token"], "verbs": ["create"], "resourceNames": [sa]}]


def token_role(release, ns, sa):
    """The rules of the account's token Role, None when the Role or its RoleBinding is missing."""
    role, rb = kget("role", f"{release}-{sa}-token", ns), kget("rolebinding", f"{release}-{sa}-token", ns)
    return role["rules"] if role and rb else None


def check(fails, ok, msg):
    if not ok: fails.append(msg)
    return ok


def diag():
    print("::group::diagnostics")
    for a in (["kubectl", "get", "compositiondefinitions.core.krateo.io", "-A", "-o", "wide"], ["kubectl", "get", "events", "-A", "--sort-by=.lastTimestamp"], ["kubectl", "get", "pods", "-A"]):
        print("$", " ".join(a)); print(sh(*a, check=False)[1][-4000:])
    for p in kget("pods", ns=CP):
        print("--- logs", p["metadata"]["name"]); print(sh("kubectl", "logs", "-n", CP, p["metadata"]["name"], "--tail=50", check=False)[1][-5000:])
    print("::endgroup::", flush=True)


def arm(name, fn):
    log(f"=== {name}")
    fails, note = [], ""
    try:
        note = fn(fails) or ""
    except Exception as e:
        fails.append(repr(e)[:700]); diag()
    results.append((name, "FAIL" if fails else "PASS", "; ".join(fails) or note))


def setup():
    for c, extra in (("core-provider-crds", []), ("core-provider", ["--set", "chartInspector.replicaCount=1", "--set", "chartInspector.resources.requests.cpu=100m",
                                                                   "--set", "resources.requests.cpu=100m"])):
        log(f"installing {c} {VERSION}")
        sh("helm", "upgrade", "--install", c, f"oci://ghcr.io/krateo-platformops/charts/{c}", "--version", VERSION, "-n", CP, "--create-namespace", "--wait", "--timeout", "8m", *extra)
    log(f"installing external-secrets {ESO_VERSION}")
    sh("helm", "install", "external-secrets", "oci://ghcr.io/external-secrets/charts/external-secrets", "--version", ESO_VERSION, "-n", "external-secrets", "--create-namespace",
       "--set", "rbac.serviceAccountTokenCreate=false", "--wait", "--timeout", "8m")
    d = tempfile.mkdtemp()
    sh("helm", "package", CHART, "-d", d)
    t = os.listdir(d)[0]
    labels = {"app": "charts"}
    apply([{"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": NS}},
           {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "charts", "namespace": NS}, "binaryData": {t: base64.b64encode(open(os.path.join(d, t), "rb").read()).decode()}},
           {"apiVersion": "v1", "kind": "Service", "metadata": {"name": "charts", "namespace": NS}, "spec": {"selector": labels, "ports": [{"port": 8080}]}},
           {"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "charts", "namespace": NS},
            "spec": {"selector": {"matchLabels": labels}, "template": {"metadata": {"labels": labels}, "spec": {
                "containers": [{"name": "httpd", "image": "registry.k8s.io/e2e-test-images/busybox:1.36.1-1", "command": ["httpd", "-f", "-p", "8080", "-h", "/srv"],
                                "volumeMounts": [{"name": "c", "mountPath": "/srv"}]}], "volumes": [{"name": "c", "configMap": {"name": "charts"}}]}}}}])
    sh("kubectl", "rollout", "status", "-n", NS, "deployment/charts", "--timeout=180s")
    ver = yaml_load(os.path.join(CHART, "Chart.yaml"))["version"]
    sh("kubectl", "apply", "-f", "-", inp=json.dumps({"apiVersion": "core.krateo.io/v1alpha1", "kind": "CompositionDefinition", "metadata": {"name": "secretstores", "namespace": NS},
        "spec": {"chart": {"url": f"http://charts.{NS}.svc.cluster.local:8080/{t}", "version": ver}}}))

    def ready():
        st = (kget("compositiondefinitions.core.krateo.io", "secretstores", NS) or {}).get("status") or {}
        return st if any(c["type"] == "Ready" and c["status"] == "True" for c in st.get("conditions") or []) else None
    st = wait("CompositionDefinition Ready", ready, 300)
    log(f"CompositionDefinition Ready: {st['apiVersion']} {st['kind']}")
    plural = [c["spec"]["names"]["plural"] for c in kget("crd") if c["spec"]["group"] == "composition.krateo.io" and c["spec"]["names"]["kind"] == st["kind"]][0]
    return st["apiVersion"].split("/")[1], st["kind"], plural


def yaml_load(p):
    import yaml
    return yaml.safe_load(open(p))


class Comp:
    def __init__(self, arm_name, v, kind, plural, ns, sa, names, access=True):
        self.name, self.rel, self.v, self.kind, self.plural, self.ns, self.sa = arm_name, f"rel-{arm_name}", v, kind, plural, ns, sa
        self.store = f"e2e-{arm_name}"
        # External Secrets is in the namespace external-secrets here, not in the default one
        spec = {"stores": [self.store_spec(names, access)], "externalSecretsController": {"namespace": "external-secrets"}}
        sh("kubectl", "apply", "-f", "-", inp=json.dumps({"apiVersion": f"composition.krateo.io/{v}", "kind": kind,
            "metadata": {"name": arm_name, "namespace": NS, "labels": {"krateo.io/release-name": self.rel, "krateo.io/composition-version": v}}, "spec": spec}))

    def store_spec(self, names, access=True):
        s = {"name": self.store, "conditions": [{"namespaces": [NS]}],
             "provider": {"kubernetes": {"remoteNamespace": self.ns, "server": {"caProvider": {"type": "ConfigMap", "name": "kube-root-ca.crt", "key": "ca.crt", "namespace": self.ns}},
                                         "auth": {"serviceAccount": {"name": self.sa, "namespace": self.ns}}}}}
        if access: s["providerAccess"] = {"secretNames": names}
        return s

    def obj(self): return kget(f"{self.plural}.composition.krateo.io", self.name, NS)

    def ready(self):
        for c in ((self.obj() or {}).get("status") or {}).get("conditions") or []:
            if c["type"] == "Ready": return c["status"], c.get("message", "")
        return None, ""

    def wait_ready(self, fails, timeout=300):
        try:
            wait(f"{self.name} Ready", lambda: self.ready()[0] == "True", timeout)
            return True
        except TimeoutError:
            fails.append(f"{self.name}: not Ready after {timeout}s: {self.ready()}")
            return False

    def set_stores(self, names, access=True):
        sh("kubectl", "patch", f"{self.plural}.composition.krateo.io", self.name, "-n", NS, "--type", "merge", "-p", json.dumps({"spec": {"stores": [self.store_spec(names, access)]}}))
        # a merge patch replaces arrays, but an absent providerAccess key stays absent only if the list is replaced whole: it is

    def delete(self):
        sh("kubectl", "delete", f"{self.plural}.composition.krateo.io", self.name, "-n", NS, "--wait=false")
        wait(f"{self.name} deletion", lambda: self.obj() is None, 240)

    def store_ready(self):
        return sh("kubectl", "get", "clustersecretstore", self.store, "-o", "jsonpath={.status.conditions[?(@.type=='Ready')].status}", check=False)[1].strip() == "True"


def es(store, key, name):
    sh("kubectl", "apply", "-f", "-", inp=json.dumps({"apiVersion": "external-secrets.io/v1", "kind": "ExternalSecret", "metadata": {"name": name, "namespace": NS},
        "spec": {"refreshInterval": "20s", "secretStoreRef": {"kind": "ClusterSecretStore", "name": store}, "target": {"name": name, "creationPolicy": "Owner"},
                 "data": [{"secretKey": "SECRET_ACCESS_KEY", "remoteRef": {"key": key, "property": "secret-access-key"}}]}}))


def can_get(ns, sa, name):
    return sh("kubectl", "auth", "can-i", "get", f"secret/{name}", "-n", ns, f"--as=system:serviceaccount:{ns}:{sa}", check=False)[1].strip()


def es_ready(name):
    o = kget("externalsecret", name, NS)
    return bool(o) and any(c["type"] == "Ready" and c["status"] == "True" for c in (o.get("status") or {}).get("conditions") or [])


def es_text(name):
    o = kget("externalsecret", name, NS)
    return o and "; ".join(f"{c['reason']}: {c.get('message', '')[:200]}" for c in (o.get("status") or {}).get("conditions") or [])


def hand_applied(ns, sa, names, keep=False):
    """What a person applied before this option existed: same names and rules the chart renders. keep=True: the rights carry a
    keep annotation, as an earlier version of the chart would have written them."""
    ann = {"annotations": {"helm.sh/resource-policy": "keep"}} if keep else {}
    apply([{"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": ns, "labels": {"pod-security.kubernetes.io/enforce": "restricted"}}},
           {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": {"name": sa, "namespace": ns, **ann}, "automountServiceAccountToken": False},
           {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": {"name": f"{sa}-read", "namespace": ns, **ann},
            "rules": [{"apiGroups": [""], "resources": ["secrets"], "verbs": ["get"], "resourceNames": names}]},
           {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": {"name": f"{sa}-read", "namespace": ns, **ann},
            "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": f"{sa}-read"}, "subjects": [{"kind": "ServiceAccount", "name": sa, "namespace": ns}]}])


def main():
    v, kind, plural = setup()
    sa = "eso-example"

    def first(f):
        c = Comp("fresh", v, kind, plural, "fresh-secrets", sa, NAMES)
        if not c.wait_ready(f): return
        s = state("fresh-secrets", sa)
        check(f, all(s[k] for k in ("ns", "sa", "role", "rb")), f"objects missing: {s}")
        check(f, s["keep"] == ["keep", None, None, None] and s["owner"] == "Helm", f"keep (namespace, ServiceAccount, Role, RoleBinding) / owner: {s['keep']} {s['owner']}")
        check(f, token_role(c.rel, "fresh-secrets", sa) == TOKEN_RULES(sa), f"the account's token Role: {token_role(c.rel, 'fresh-secrets', sa)}")
        check(f, wait("store Ready", c.store_ready, 120), "the store is not Ready")
        pipe_secret("fresh-secrets", NAMES[0]); es(c.store, NAMES[0], "fresh-es")
        check(f, wait("ExternalSecret synced", lambda: es_ready("fresh-es"), 180, 3) and secret_sum(NS, "fresh-es", "SECRET_ACCESS_KEY") == secret_sum("fresh-secrets", NAMES[0]), f"a store did not read the Secret: {es_text('fresh-es')}")
        return f"created, Ready, owner Helm, store Ready, Secret read through the store with equal checksum"
    arm("1 first install creates the four objects", first)

    holder = {}

    def adopt(f):
        ns = "adopt-secrets"
        hand_applied(ns, sa, NAMES); pipe_secret(ns, NAMES[0])
        before, secret, total = state(ns, sa), uid(kget("secret", NAMES[0], ns)), secret_sum(ns, NAMES[0])
        c = Comp("adopt", v, kind, plural, ns, sa, NAMES); holder["c"] = c
        if not c.wait_ready(f): return
        after = state(ns, sa)
        for k in ("ns", "sa", "role", "rb", "rules"):
            check(f, before[k] == after[k], f"{k} changed: {before[k]} -> {after[k]}")
        check(f, uid(kget("secret", NAMES[0], ns)) == secret and secret_sum(ns, NAMES[0]) == total, "the Secret changed")
        check(f, after["owner"] == "Helm" and after["release"] == c.rel and after["keep"] == ["keep", None, None, None], f"ownership/keep not set: {after}")
        check(f, wait("store Ready", c.store_ready, 120), "the store is not Ready")
        es(c.store, NAMES[0], "adopt-es")
        check(f, wait("ExternalSecret synced", lambda: es_ready("adopt-es"), 180, 3) and secret_sum(NS, "adopt-es", "SECRET_ACCESS_KEY") == total, f"a store did not read the Secret: {es_text('adopt-es')}")
        return "same UIDs for namespace, Secret, ServiceAccount, Role, RoleBinding; rules identical; Helm owner set, keep on the namespace only; the store reads the Secret (equal checksum)"
    arm("2 adoption of hand-applied objects, Secret untouched", adopt)

    def add(f):
        c, ns, extra = holder["c"], "adopt-secrets", "example-added"
        pipe_secret(ns, extra); es(c.store, extra, "added-es")
        time.sleep(15)
        before_text, role0 = es_text("added-es"), state(ns, sa)["role"]
        check(f, not es_ready("added-es"), "CONTROL: the store read a Secret that is not in the list")
        t0 = time.time()
        c.set_stores(NAMES + [extra])
        wait("Role carries the name", lambda: extra in json.loads(state(ns, sa)["rules"])[0]["resourceNames"], 240)
        t_role = time.time() - t0
        check(f, state(ns, sa)["role"] == role0, "Role UID changed")
        if check(f, wait("ExternalSecret synced", lambda: es_ready("added-es"), 300, 2), f"the store did not read the added name: {es_text('added-es')}"):
            check(f, secret_sum(NS, "added-es", "SECRET_ACCESS_KEY") == secret_sum(ns, extra), "checksum differs")
        return f"before the change: {before_text!r}; Role updated {t_role:.0f}s after the change (same UID); the store read the name {time.time() - t0:.0f}s after the change; no restart"
    arm("3 adding a name to the list", add)

    def rights_gone(ns, f, what):
        st = state(ns, sa)
        check(f, st["sa"] is None and st["role"] is None and st["rb"] is None, f"{what}: ServiceAccount, Role and RoleBinding should be gone: {st['sa']} {st['role']} {st['rb']}")
        check(f, can_get(ns, sa, NAMES[0]) == "no", f"{what}: the service account can still read ({can_get(ns, sa, NAMES[0])})")

    def delete(f):
        c, ns = holder["c"], "adopt-secrets"
        before, secret, total = state(ns, sa), uid(kget("secret", NAMES[0], ns)), secret_sum(ns, NAMES[0])
        copy_uid, copy_sum = uid(kget("secret", "adopt-es", NS)), secret_sum(NS, "adopt-es", "SECRET_ACCESS_KEY")
        check(f, kget("clustersecretstore", c.store) is not None, "control precondition: the store exists")
        check(f, token_role(c.rel, ns, sa) is not None, "control precondition: the account's token Role exists")
        c.delete()
        wait("the rights to go", lambda: state(ns, sa)["role"] is None, 120)
        after = state(ns, sa)
        check(f, after["ns"] == before["ns"], "the namespace did not survive")
        check(f, uid(kget("secret", NAMES[0], ns)) == secret and secret_sum(ns, NAMES[0]) == total, "the Secret did not survive")
        rights_gone(ns, f, "after deleting the composition")
        check(f, token_role(c.rel, ns, sa) is None, "after deleting the composition the account's token Role is still there")
        gone_can = can_get(ns, sa, NAMES[0])
        check(f, kget("clustersecretstore", c.store) is None, "CONTROL: the ClusterSecretStore should be gone")
        # a copy synced earlier stays, but is not refreshed any more
        pipe_secret(ns, NAMES[0], "replace"); new_sum = secret_sum(ns, NAMES[0])
        time.sleep(70)
        check(f, uid(kget("secret", "adopt-es", NS)) == copy_uid and secret_sum(NS, "adopt-es", "SECRET_ACCESS_KEY") == copy_sum, "the copy in the target namespace was removed or changed")
        check(f, secret_sum(NS, "adopt-es", "SECRET_ACCESS_KEY") != new_sum, "the copy was refreshed although the rights are gone")
        stale = es_text("adopt-es")
        # reinstall on the namespace that stayed
        c2 = Comp("adopt", v, kind, plural, ns, sa, NAMES); holder["c"] = c2
        if not c2.wait_ready(f): return
        check(f, state(ns, sa)["ns"] == before["ns"] and uid(kget("secret", NAMES[0], ns)) == secret, "namespace or Secret changed on reinstall")
        check(f, secret_sum(ns, NAMES[0]) == new_sum, "the Secret changed on reinstall")
        check(f, can_get(ns, sa, NAMES[0]) == "yes", "the rights did not come back")
        check(f, wait("the copy refreshed", lambda: secret_sum(NS, "adopt-es", "SECRET_ACCESS_KEY") == new_sum, 240, 3), "the copy was not refreshed after the reinstall")
        return f"composition gone; namespace and Secret same UIDs; ServiceAccount, Role, RoleBinding gone, can-i {gone_can}; CONTROL: the ClusterSecretStore is gone; the synced copy stayed (same UID, same value) and was not refreshed (ExternalSecret: {stale!r}); reinstall: Ready, Secret unchanged, rights back, copy refreshed"
    arm("4 deleting the composition: the keys stay, the rights go", delete)

    def off(f):
        ns = "off-secrets"
        hand_applied(ns, sa, NAMES, keep=True); pipe_secret(ns, NAMES[0])
        before_keep = state(ns, sa)["keep"]
        check(f, before_keep == [None, "keep", "keep", "keep"], f"precondition: the hand-applied rights carry keep: {before_keep}")
        c = Comp("off", v, kind, plural, ns, sa, NAMES)
        if not c.wait_ready(f): return
        mid = state(ns, sa)
        # MEASURED, not assumed: Helm does not drop a keep annotation that the adopted objects already carry (the template does not
        # render one, so there is nothing to patch). The test records it, then removes it by hand as the README tells a person to.
        check(f, mid["keep"] == ["keep", "keep", "keep", "keep"], f"expected the hand-applied keep to survive the adoption (namespace gets its own): {mid['keep']}")
        sh("kubectl", "-n", ns, "annotate", f"serviceaccount/{sa}", f"role/{sa}-read", f"rolebinding/{sa}-read", "helm.sh/resource-policy-")
        check(f, state(ns, sa)["keep"] == ["keep", None, None, None], "the by-hand removal of the keep annotation did not work")
        before, secret, total = mid, uid(kget("secret", NAMES[0], ns)), secret_sum(ns, NAMES[0])
        check(f, can_get(ns, sa, NAMES[0]) == "yes", "precondition: the service account can read")
        c.set_stores(NAMES, access=False)
        wait("the rights to go", lambda: state(ns, sa)["role"] is None, 180)
        check(f, "providerAccess" not in json.dumps(c.obj()["spec"]), "providerAccess is still in the composition")
        check(f, state(ns, sa)["ns"] == before["ns"] and uid(kget("secret", NAMES[0], ns)) == secret and secret_sum(ns, NAMES[0]) == total, "namespace or Secret changed")
        rights_gone(ns, f, "after removing the option")
        c.set_stores(NAMES, access=True)
        wait("the rights to return", lambda: can_get(ns, sa, NAMES[0]) == "yes", 180)
        check(f, state(ns, sa)["ns"] == before["ns"] and uid(kget("secret", NAMES[0], ns)) == secret and secret_sum(ns, NAMES[0]) == total, "namespace or Secret changed on putting the option back")
        return "a hand-applied keep on the rights SURVIVES the adoption (Helm does not remove it; removed by hand with kubectl annotate ...-); then, option removed: ServiceAccount, Role, RoleBinding gone, can-i no, namespace and Secret same UIDs; option put back: rights return, Secret unchanged"
    arm("5 turning the option off: the keys stay, the rights go (a hand-applied keep must be removed by hand first)", off)

    print("\n===== TABLE")
    for n, vd, d in results:
        print(f"{vd:5} {n}\n      {d}")
    bad = [r for r in results if r[1] == "FAIL"]
    print(f"\n{len(results)} arms, {len(bad)} failed")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
