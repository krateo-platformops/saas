#!/usr/bin/env python3
"""Render checks for krateo-scheduled-export (CI).

Renders the chart with two exports and checks what an export identity is granted, how
the /export query is encoded, how the CronJob handles credentials, and that the values
schema rejects unsafe grants. The live path (authn + snowplow + S3) is proven by
e2e-kind.sh.

Requires: helm, python3 + PyYAML.
"""
import os
import subprocess
import sys
import tempfile
import urllib.parse

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
CHART = os.path.dirname(HERE)
failures = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        failures.append(msg)


def render(values):
    with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as f:
        yaml.safe_dump(values, f)
    r = subprocess.run(["helm", "template", "se", CHART, "-n", "krateo-system", "-f", f.name],
                       capture_output=True, text=True)
    os.unlink(f.name)
    return r


VALUES = {"exports": [
    {"name": "cm", "schedule": "0 6 * * *", "format": "csv",
     "target": {"apiVersion": "templates.krateo.io/v1", "resource": "restactions",
                "name": "e2e-configmaps", "namespace": "krateo-system"},
     "path": ".status.rows",
     "columns": [{"field": "name", "header": "Name"}, {"field": "ns", "header": "Namespace, scope"}],
     "read": [{"rules": [{"apiGroups": ["templates.krateo.io"], "resources": ["restactions"], "verbs": ["get"]}]},
              {"namespace": "team-a", "rules": [{"apiGroups": [""], "resources": ["configmaps"], "verbs": ["list"]}]}]},
    {"name": "weekly", "schedule": "0 6 * * 1", "format": "pdf", "title": "Weekly, all",
     "target": {"apiVersion": "templates.krateo.io/v1", "resource": "restactions", "name": "w", "namespace": "krateo-system"},
     "clusterRead": [{"apiGroups": ["wgpolicyk8s.io"], "resources": ["policyreports"], "verbs": ["list"]}]},
]}

r = render(VALUES)
check(r.returncode == 0, "chart renders with two exports" + (f": {r.stderr}" if r.returncode else ""))
docs = [d for d in yaml.safe_load_all(r.stdout) if d]
by = lambda kind: [d for d in docs if d["kind"] == kind]

# identity
maps = [d for d in docs if d["apiVersion"].startswith("serviceaccount.authn.krateo.io/")]
check(sorted(m["metadata"]["name"] for m in maps) == ["scheduled-export-cm", "scheduled-export-weekly"],
      "one authn allowlist mapping per export")
check(all(m["metadata"]["namespace"] == "krateo-system" and m["spec"]["groups"] == ["krateo:services"]
          and m["spec"]["serviceAccountRef"]["name"] == m["metadata"]["name"] for m in maps),
      "mappings live in authn's namespace, group krateo:services, bound to the export's own ServiceAccount")

# grants
roles = {(d["metadata"]["namespace"], d["metadata"]["name"]) for d in by("Role")}
check(("team-a", "scheduled-export-cm-read") in roles and ("krateo-system", "scheduled-export-cm-read") in roles,
      "`read` grants land in each declared namespace (default: the target's)")
crbs = by("ClusterRoleBinding")
check([c["metadata"]["name"] for c in crbs] == ["scheduled-export-weekly-read"],
      "a ClusterRoleBinding exists only for the export that declares clusterRead")
check(all(s["kind"] == "User" and s["name"].startswith("scheduled-export-")
          for d in by("RoleBinding") + crbs for s in d["subjects"]
          if d["metadata"]["name"].endswith("-read")),
      "read grants bind only the export's own Krateo identity")

# query
cj = {c["metadata"]["name"]: c for c in by("CronJob")}
env = {e["name"]: e.get("value") for e in cj["scheduled-export-cm"]["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]}
q = urllib.parse.parse_qs(env["QUERY"], keep_blank_values=True)
check(q.get("fields") == ["name,ns"] and q.get("header") == ["Name", "Namespace, scope"],
      "fields in order; one header per field, a comma inside a label survives encoding")
check(q.get("path") == [".status.rows"] and q.get("namespace") == ["krateo-system"] and "title" not in q,
      "path and namespace passed; title omitted for csv")
qw = urllib.parse.parse_qs({e["name"]: e.get("value") for e in cj["scheduled-export-weekly"]["spec"]["jobTemplate"]["spec"]["template"]["spec"]["containers"][0]["env"]}["QUERY"])
check(qw.get("title") == ["Weekly, all"] and qw.get("format") == ["pdf"], "pdf export carries its title")

# credentials and hardening
pod = cj["scheduled-export-cm"]["spec"]["jobTemplate"]["spec"]["template"]["spec"]
vols = {v["name"]: v for v in pod["volumes"]}
tok = vols["authn-token"]["projected"]["sources"][0]["serviceAccountToken"]
check(tok["audience"] == "authn" and tok["expirationSeconds"] <= 3600, "projected token bound to authn's audience, short-lived")
check(vols["work"]["emptyDir"].get("medium") == "Memory", "exported file lives in memory, not on node disk")
check("@sha256:" in vols["jq"]["image"]["reference"] and "@sha256:" in pod["containers"][0]["image"],
      "both images pinned by digest; jq mounted as an image volume")
c = pod["containers"][0]
check(c["securityContext"]["readOnlyRootFilesystem"] and c["securityContext"]["capabilities"]["drop"] == ["ALL"]
      and pod["securityContext"]["runAsNonRoot"], "non-root, read-only root filesystem, all capabilities dropped")
check(not any(e["name"] in ("S3_ACCESS_KEY", "S3_SECRET_KEY") for e in c["env"])
      and c["envFrom"][0]["secretRef"]["name"] == "scheduled-export-s3",
      "S3 credentials come only from the operator's Secret")
script = [d for d in by("ConfigMap")][0]["data"]["run.sh"]
check("| /opt/jq/jq -er .accessToken" in script and script.count("curl -fsS -K -") + script.count("curl -sS -K -") >= 3,
      "login body piped into jq; bearer token and S3 keys reach curl via -K - (stdin)")
check("grep -qi '^x-export-truncated:" in script and 'fail "export truncated' in script
      and script.index("x-export-truncated") < script.index("--aws-sigv4"),
      "a truncated export fails the run before any upload")

# fail closed: no exports means the chart would install nothing, so it is refused
MSG = ("exports is empty, so krateo-scheduled-export would install nothing. "
       "List at least one export, or leave the chart uninstalled.")
for label, vals in [("the defaults", {}), ("an empty exports list", {"exports": []})]:
    e = render(vals)
    check(e.returncode != 0 and MSG in e.stderr, f"{label} are refused with a clear message")

# schema rejects unsafe grants
for label, read in [("a Secrets grant", {"apiGroups": [""], "resources": ["secrets"], "verbs": ["get"]}),
                    ("a wildcard resource", {"apiGroups": [""], "resources": ["*"], "verbs": ["get"]}),
                    ("a write verb", {"apiGroups": [""], "resources": ["configmaps"], "verbs": ["create"]})]:
    bad = {"exports": [{"name": "x", "schedule": "0 6 * * *",
                        "target": {"apiVersion": "v1", "resource": "r", "name": "n"},
                        "read": [{"rules": [read]}]}]}
    check(render(bad).returncode != 0, f"schema rejects {label}")
check(render({"exports": [{"name": "Bad_Name", "schedule": "0 6 * * *",
                            "target": {"apiVersion": "v1", "resource": "r", "name": "n"}}]}).returncode != 0,
      "schema rejects a non-DNS-1123 export name")

# sink.externalSecret: off by default and inert; when on, the chart owns the sink Secret's ExternalSecret
base = render(VALUES)
planted = render({**VALUES, "sink": {"endpoint": "https://example.invalid", "region": "auto", "bucket": "b",
                                       "externalSecret": {"enabled": False}}})
check(base.returncode == 0 and planted.returncode == 0 and base.stdout == planted.stdout
      and "ExternalSecret" not in base.stdout,
      "externalSecret disabled (plain sink values set) renders byte-identical to the defaults, no ExternalSecret")

ES = {"enabled": True, "refreshInterval": "30m",
      "secretStoreRef": {"name": "my-store", "kind": "ClusterSecretStore"},
      "remoteRefs": {"accessKey": {"key": "export-access-key"},
                     "secretKey": {"key": "export-secret-key", "version": "3", "property": "value"}}}
SINK = {"secretName": "my-sink", "endpoint": "https://storage.googleapis.com", "region": "auto",
        "bucket": "example-bucket", "externalSecret": ES}
r = render({**VALUES, "sink": SINK})
check(r.returncode == 0, "externalSecret enabled renders" + (f": {r.stderr}" if r.returncode else ""))
es = [d for d in yaml.safe_load_all(r.stdout) if d and d["kind"] == "ExternalSecret"]
check(len(es) == 1 and es[0]["apiVersion"] == "external-secrets.io/v1", "exactly one external-secrets.io/v1 ExternalSecret")
if len(es) == 1:
    spec = es[0]["spec"]
    check(es[0]["metadata"]["name"] == "my-sink" and spec["target"]["name"] == "my-sink"
          and spec["target"]["creationPolicy"] == "Owner", "target Secret is sink.secretName, creationPolicy Owner")
    check(spec["secretStoreRef"] == {"name": "my-store", "kind": "ClusterSecretStore"}
          and spec["refreshInterval"] == "30m", "store ref and refresh interval are carried through")
    tdata = spec["target"]["template"]["data"]
    check(sorted(tdata) == ["S3_ACCESS_KEY", "S3_BUCKET", "S3_ENDPOINT", "S3_REGION", "S3_SECRET_KEY"],
          "target template has exactly the five S3_* keys")
    check(tdata["S3_ENDPOINT"] == "https://storage.googleapis.com" and tdata["S3_REGION"] == "auto"
          and tdata["S3_BUCKET"] == "example-bucket"
          and tdata["S3_ACCESS_KEY"] == "{{ .accessKey }}" and tdata["S3_SECRET_KEY"] == "{{ .secretKey }}",
          "plain values are literal, credentials come from the two remote refs")
    check(spec["data"] == [{"secretKey": "accessKey", "remoteRef": {"key": "export-access-key"}},
                           {"secretKey": "secretKey", "remoteRef": {"key": "export-secret-key", "version": "3", "property": "value"}}],
          "remote refs map to accessKey and secretKey (version, property optional)")
check("my-sink" in r.stdout.split("envFrom")[1][:200], "the CronJob still reads the same Secret name")

for label, mut in [("no secretStoreRef", lambda e: e.pop("secretStoreRef")),
                   ("no remoteRefs", lambda e: e.pop("remoteRefs")),
                   ("a bad store kind", lambda e: e["secretStoreRef"].update(kind="Other")),
                   ("only one remote ref", lambda e: e["remoteRefs"].pop("secretKey")),
                   ("an unknown key", lambda e: e.update(bogus=1))]:
    e = yaml.safe_load(yaml.safe_dump(ES)); mut(e)
    check(render({**VALUES, "sink": {**SINK, "externalSecret": e}}).returncode != 0,
          f"schema rejects externalSecret enabled with {label}")
for missing in ("endpoint", "region", "bucket"):
    sk = {k: v for k, v in SINK.items() if k != missing}
    check(render({**VALUES, "sink": sk}).returncode != 0, f"schema rejects externalSecret enabled without sink.{missing}")

# A failing /export is reported WITHOUT the answer's own text: the run.sh, run against a fake curl that answers 502 with a
# planted body, must not put the body in its Event or its log, and must still name the status, the type and a short error code.
# Control: the previous script (the first 300 bytes of the answer) is caught by the same check.
import shutil
PLANT = "PLANTED-BILLING-ROW-4711"
OLD_LINE = ('    [ "$CODE" = 200 ] || fail "snowplow /export returned HTTP ${CODE}: $(head -c 300 "$OUT" 2>/dev/null | tr -d \'\\n\')"\n')
def run_export(script_text):
    d = tempfile.mkdtemp()
    try:
        os.makedirs(f"{d}/sa"); os.makedirs(f"{d}/authn"); os.makedirs(f"{d}/work"); os.makedirs(f"{d}/bin")
        open(f"{d}/sa/token", "w").write("t"); open(f"{d}/sa/ca.crt", "w").write("c"); open(f"{d}/authn/token", "w").write("t")
        text = (script_text.replace("/var/run/secrets/kubernetes.io/serviceaccount", f"{d}/sa").replace("/var/run/secrets/authn", f"{d}/authn")
                .replace("W=/work", f"W={d}/work").replace("/opt/jq/jq", "jq"))
        open(f"{d}/run.sh", "w").write(text)
        open(f"{d}/bin/curl", "w").write(f"""#!/bin/sh
# fake curl: records every argument; the /export call writes a 502 answer holding a planted value
echo "$*" >> {d}/curl.log
case "$*" in
  *serviceaccount/login*) echo '{{"accessToken":"x"}}'; exit 0;;
  *"/export?"*) out=""; dump=""; prev=""
    for a in "$@"; do [ "$prev" = -o ] && out="$a"; [ "$prev" = -D ] && dump="$a"; prev="$a"; done
    printf '{{"code":"E_BILLING","detail":"%s"}}' "{PLANT}" > "$out"
    printf 'HTTP/1.1 502\r\nContent-Type: application/json\r\n\r\n' > "$dump"; printf 502; exit 0;;
esac
exit 0
""")
        os.chmod(f"{d}/bin/curl", 0o755)
        env = {"PATH": f"{d}/bin:" + os.environ["PATH"], "POD_NAMESPACE": "krateo-system", "CRONJOB": "cj", "FORMAT": "csv", "AUTHN_URL": "http://a",
               "SNOWPLOW_URL": "http://s", "QUERY": "x=1", "S3_PREFIX": "p/", "EXPORT_NAME": "e", "S3_ACCESS_KEY": "k", "S3_SECRET_KEY": "s",
               "S3_REGION": "r", "S3_ENDPOINT": "http://e", "S3_BUCKET": "b"}
        r = subprocess.run(["sh", f"{d}/run.sh"], capture_output=True, text=True, env=env)
        return r.returncode, r.stderr + open(f"{d}/curl.log").read()
    finally:
        shutil.rmtree(d, ignore_errors=True)
if shutil.which("jq"):
    rc, seen = run_export(script)
    check(rc == 1 and PLANT not in seen and "HTTP 502" in seen and "application/json" in seen and "E_BILLING" in seen,
          "a failing /export reports status, content type, length and an error code, and never the answer's text (Event and log)")
    ctl = script.replace(
        script[script.index('    if [ "$CODE" != 200 ]; then'):script.index("    if grep -qi")], OLD_LINE)
    rc2, seen2 = run_export(ctl)
    check(PLANT in seen2, "control: the previous script (first 300 bytes of the answer) does put the planted value in the Event and the log")
else:
    check(False, "jq is needed for the failing-export check")

print()
if failures:
    print(f"{len(failures)} check(s) failed")
    sys.exit(1)
print("all scheduled-export render checks passed")
