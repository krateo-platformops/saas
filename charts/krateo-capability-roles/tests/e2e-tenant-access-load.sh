#!/usr/bin/env bash
# The scheduled check (tenantAccessCleanup) with thousands of tenant namespaces, on a disposable kind cluster without Kyverno: a run ends within its
# memory limit and its deadline and deletes what it should; a run that is killed writes no successful run line; and the alert for no successful
# run sees that, asked of ClickHouse with the real lines of these runs.
#   KUBECONFIG=<disposable kind cluster> tests/e2e-tenant-access-load.sh        (COUNT = namespaces, default 3000; needs docker, jq, python3 with yaml)
set -uo pipefail
CHART="$(cd "$(dirname "$0")/.." && pwd)"; : "${KUBECONFIG:?point KUBECONFIG at a disposable kind cluster}"
case "$(kubectl config current-context 2>/dev/null)" in kind-*) ;; *) echo "refusing: not a kind cluster"; exit 2;; esac
S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT; FAILS=0; COUNT="${COUNT:-3000}"; NS=authn-people; JOB=tenant-access-check
CLICKHOUSE=docker.io/clickhouse/clickhouse-server:26.10.3.7@sha256:739e099abd1157390960a59e4532d21781d8fde57e6e4151cb920ea02c30b1ce
T0=$(date +%s); step() { echo; echo "== [$(( $(date +%s) - T0 ))s] $* =="; }; k() { kubectl "$@"; }
expect() { if [ "$1" = "$2" ]; then echo "PASS  $3 ($1)"; else echo "FAIL  $3 (got '$1', want '$2')"; FAILS=$((FAILS+1)); fi; }

step "1. the check as the chart renders it, and $COUNT namespaces, $((2*COUNT)) bindings, $COUNT Person objects"
helm template cr "$CHART" -n default --set tenantIdentity.source=person --set tenantIdentity.peopleNamespace=$NS --set tenantAccessCleanup.alerts.enabled=true > "$S/all.yaml" || exit 2
python3 - "$S" <<'PY' || exit 2
import json, sys, yaml
s = sys.argv[1]; docs = [d for d in yaml.safe_load_all(open(s + "/all.yaml")) if d]
part = [d for d in docs if "tenant-access-check" in d["metadata"]["name"]]
json.dump({"apiVersion": "v1", "kind": "List", "items": [d for d in part if d["kind"] not in ("Alert", "CronJob")]}, open(s + "/check.json", "w"))
cron, = [d for d in part if d["kind"] == "CronJob"]; json.dump(cron["spec"]["jobTemplate"]["spec"], open(s + "/job.json", "w"))
for d in part:
    if d["kind"] == "Alert": open(s + "/" + d["metadata"]["name"] + ".sql", "w").write(d["spec"]["where"])
PY
helm upgrade --install authn-crds oci://ghcr.io/krateo-platformops/charts/authn-crds --version "${AUTHN_CRDS:-0.122.0}" >"$S/crds.log" 2>&1 || { tail -5 "$S/crds.log"; exit 2; }
k wait --for=condition=Established crd/people.person.authn.krateo.io --timeout=60s >/dev/null || exit 2
k create namespace $NS >/dev/null; k create namespace krateo-system >/dev/null; k apply -f "$S/check.json" >/dev/null || exit 2
# User 1 is marked, user 2 is blocked, user 3 is in the group /auditors and user 4 has no list of groups; every other namespace stays as it is. Names and labels as long as real ones.
python3 - "$S" "$COUNT" $NS <<'PY'
import hashlib, json, sys
s, n, people = sys.argv[1], int(sys.argv[2]), sys.argv[3]
def save(name, items):
    for p in range(4): json.dump({"apiVersion": "v1", "kind": "List", "items": items[p::4]}, open(f"{s}/{name}-{p}.json", "w"))
U = [f"first-name.family-name-{i}" for i in range(1, n + 1)]
save("ns", [{"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": "tenant-" + u.replace(".", "-"), "labels": {"krateo.io/tenant": "true", "krateo.io/tenant-user": u,
    **({"identity.krateo.io/access": "none"} if i == 0 else {})}, "annotations": {"krateo.io/tenant-username": u}}} for i, u in enumerate(U)])
def binding(u, name, role, policy): return {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": {"name": name, "namespace": "tenant-" + u.replace(".", "-"), "labels": {
    "app.kubernetes.io/managed-by": "kyverno", "generate.kyverno.io/policy-name": policy, "generate.kyverno.io/policy-namespace": "", "generate.kyverno.io/rule-name": "", "generate.kyverno.io/trigger-group": "",
    "generate.kyverno.io/trigger-kind": "Namespace", "generate.kyverno.io/trigger-namespace": "", "generate.kyverno.io/trigger-uid": "00000000-0000-0000-0000-000000000000", "generate.kyverno.io/trigger-version": "v1"}},
    "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": role}, "subjects": [{"apiGroup": "rbac.authorization.k8s.io", "kind": "User", "name": u}]}
save("rb", [b for u in U for b in (binding(u, "krateo-tenant-admin", "krateo-role-tenant-admin", "tenant-admin-binding"), binding(u, "krateo-tenant-reader", "krateo-role-tenant-reader", "krateo-tenant-reader-binding"))])
save("pe", [{"apiVersion": "person.authn.krateo.io/v1alpha1", "kind": "Person", "metadata": {"name": "person-" + hashlib.sha256(u.encode()).hexdigest()[:16], "namespace": people}, "spec": {"username": u},
    "status": {"state": "Blocked" if i == 1 else "Active", "strategy": "oidc", "principal": "human", **({} if i == 3 else {"issuedGroups": [f"/customers/one-of-them/team-{g}" for g in range(5)] + (["/auditors"] if i == 2 else [])})}}
    for i, u in enumerate(U)])
PY
for kind in ns rb pe; do pids=""; for p in 0 1 2 3; do k create -f "$S/$kind-$p.json" >/dev/null 2>"$S/$kind-$p.err" & pids="$pids $!"; done; for p in $pids; do wait "$p" || { echo "FAIL  creating $kind"; head -3 "$S/$kind"-*.err; exit 1; }; done; done
have() { k get rolebinding -A -l generate.kyverno.io/policy-name -o name | wc -l | tr -d ' '; }
expect "$(k get ns -l krateo.io/tenant=true -o name | wc -l | tr -d ' ') $(have) $(k -n $NS get people.person.authn.krateo.io -o name | wc -l | tr -d ' ')" "$COUNT $((2*COUNT)) $COUNT" "namespaces, bindings, Person objects"

# job <name> <jq change of the Job's spec>: runs it, leaves the log in $S/<name>.log (followed, since a pod past its deadline is removed)
job() { local pod=""
  jq --arg n "$1" "{apiVersion: \"batch/v1\", kind: \"Job\", metadata: {name: \$n, namespace: \"default\"}, spec: (. | $2)}" "$S/job.json" | k create -f - >/dev/null || { FAILS=$((FAILS+1)); return; }
  for _ in $(seq 1 120); do pod="$(k get pod -l "job-name=$1" -o name | head -1)"; [ -n "$pod" ] && [ "$(k get "$pod" -o jsonpath='{.status.phase}')" != Pending ] && break; sleep 1; done
  k logs -f "$pod" > "$S/$1.log" 2>/dev/null
  for _ in $(seq 1 90); do [ "$(ended "$1")" != null ] && break; sleep 1; done
  k get pod -l "job-name=$1" -o jsonpath='{.items[0].status.containerStatuses[0].state.terminated.reason}' > "$S/$1.pod" 2>/dev/null; }
ended() { k get job "$1" -o json | jq -r '[.status.conditions[]? | select(.type == "Complete" or .type == "Failed") | .type + (if .reason then ":" + .reason else "" end)] | first' | sed 's/^Complete.*/Complete/'; }
runs() { grep -c "\"event\":\"krateo.tenant-access.run\",\"result\":\"$2\"" "$S/$1.log"; }
PEAK='.template.spec.containers[0].command = ["sh", "-c", "sh /scripts/check.sh; rc=$?; echo PEAK $(($(cat /sys/fs/cgroup/memory.peak) / 1048576)); exit $rc"]'
C='.template.spec.containers[0]'

step "2. a run with the chart's limits"
job full "$PEAK"; expect "$(ended full)" Complete "the run succeeds"
expect "$(jq -c 'select(.event == "krateo.tenant-access.run") | [.result, .namespaces, .bindings, .deleted]' <(grep '^{' "$S/full.log"))" "[\"success\",$COUNT,$((2*COUNT)),4]" "it saw everything and deleted four"
expect "$(have)" $((2*COUNT-4)) "the others are still there"
peak="$(sed -n 's/^PEAK //p' "$S/full.log")"; echo "MEASURED peak memory of the container, page cache included: ${peak:-unknown} MiB of $(jq -r "$C.resources.limits.memory" "$S/job.json"), run $(k get job full -o json | jq -r '(.status.completionTime | fromdate) - (.status.startTime | fromdate)') s of $(jq .activeDeadlineSeconds "$S/job.json") s"
job half "$C.resources.limits.memory = \"128Mi\" | $PEAK"; echo "MEASURED the same run with 128Mi: $(ended half), container $(cat "$S/half.pod"), $(sed -n 's/^PEAK //p' "$S/half.log") MiB"

step "2b. with the roles from the groups (tenantAdmin.groupRoles)"
secs() { k get job "$1" -o json | jq -r 'if .status.completionTime then ((.status.completionTime | fromdate) - (.status.startTime | fromdate)) else "not completed" end'; }
measured() { echo "MEASURED $2: $(ended "$1"), $(secs "$1") s of $(jq .activeDeadlineSeconds "$S/job.json") s, $(sed -n 's/^PEAK //p' "$S/$1.log") MiB"; }
counts() { jq -c 'select(.event == "krateo.tenant-access.run") | [.result, .deleted, .waiting, .unknownGroups]' <(grep '^{' "$S/$1.log"); }
BY_GROUPS="$C.env |= (map(select(.name | startswith(\"LISTED_\") | not)) + [{name: \"GROUP_ROLES\", value: \"[{\\\"group\\\":\\\"/auditors\\\",\\\"role\\\":\\\"auditor\\\"}]\"}])"
job groups "$BY_GROUPS | $PEAK"; expect "$(counts groups)" '["success",0,1,1]' "nobody loses a role; one waits for another role, one has no list"; measured groups "a run by the groups"
k create namespace no-people >/dev/null; k -n no-people create role reads --verb=list --resource=people.person.authn.krateo.io >/dev/null; k -n no-people create rolebinding reads --role reads --serviceaccount default:$JOB >/dev/null
job nobody "$BY_GROUPS | ($C.env[] | select(.name == \"PEOPLE_NS\") | .value) = \"no-people\" | $PEAK"
expect "$(counts nobody)" "[\"success\",0,0,$((COUNT-2))]" "nobody's groups are known: nothing changes, and the run ends in time"; expect "$(grep -c unknown-groups "$S/nobody.log")" 1 "with one line about it"; measured nobody "a run where nobody's groups are known"
expect "$(have)" $((2*COUNT-4)) "all the bindings are still there"
# The default changed and Kyverno not there yet: every namespace waits, and each one costs a few programs. Measured, not asserted.
job everybody "($C.env[] | select(.name == \"DEFAULT_ROLE\") | .value) = \"auditor\" | $PEAK"; measured everybody "a run where every namespace waits for another role"

step "3. PLANTED: runs that are killed"
job memory "$C.resources.limits.memory = \"24Mi\" | $C.resources.requests.memory = \"24Mi\""
expect "$(ended memory) $(cat "$S/memory.pod")" "Failed:BackoffLimitExceeded OOMKilled" "too little memory: killed"
expect "$(runs memory success)" 0 "and no successful run line"; echo "MEASURED run lines with an error of that run: $(runs memory failed)"
# An address nobody answers on: the run hangs until its deadline.
job deadline ".activeDeadlineSeconds = 10 | $C.env += [{name: \"KUBERNETES_SERVICE_HOST\", value: \"192.0.2.1\"}]"
expect "$(ended deadline)" "Failed:DeadlineExceeded" "a run that hangs: ended at its deadline"
expect "$(runs deadline success)" 0 "and no successful run line"; echo "MEASURED run lines with an error of that run: $(runs deadline failed)"

step "4. what the three alerts make of these lines"
# fires <alert> <minutes ago>:<log> ...: the alert's condition over a table with these logs and one line of another program. The alert provider counts
# the rows of its interval that meet the condition; `silent` fires below 1, `failed` and `waiting` from 1 on.
fires() { local a="$1" n; shift
  for r in other "$@"; do case "$r" in other) jq -nc '{ago: 0, ServiceName: "other", ResourceAttributes: {}, Body: "a line"}';; *) grep '^{' "$S/${r#*:}.log" | jq -Rc --argjson m "${r%%:*}" '{ago: $m, ServiceName: "krateo-tenant-access-check", ResourceAttributes: {"k8s.namespace.name": "default"}, Body: .}';; esac; done > "$S/rows"
  n="$(docker run --rm -i $CLICKHOUSE clickhouse-local --input-format JSONEachRow --structure 'ago UInt32, ServiceName String, ResourceAttributes Map(String, String), Body String' --table src --query "
    CREATE TABLE otel_logs ENGINE = Memory AS SELECT now() - toIntervalMinute(ago) AS Timestamp, ServiceName, ResourceAttributes, Body FROM src;
    SELECT count() FROM otel_logs WHERE Timestamp >= now() - INTERVAL 15 MINUTE AND ($(cat "$S/tenant-access-check-$a.sql"))" < "$S/rows" 2>"$S/ch.err")"
  case "$n" in ''|*[!0-9]*) echo "no answer: $(head -c 300 "$S/ch.err")";; *) if [ "$a" = silent ]; then [ "$n" -lt 1 ] && echo yes || echo no; else [ "$n" -ge 1 ] && echo yes || echo no; fi;; esac; }
docker pull -q $CLICKHOUSE >/dev/null || { echo "FAIL  no ClickHouse image"; FAILS=$((FAILS+1)); }
: > "$S/nothing.log"; echo '{"event":"krateo.tenant-access.run","result":"failed"}' > "$S/error.log"
expect "$(fires silent 1:full) $(fires failed 1:full)" "no no" "a successful run a minute ago: neither alert"
expect "$(fires silent 1:memory)" yes "only the run killed for memory: the alert for no successful run fires"
expect "$(fires silent 1:deadline)" yes "only the run ended at its deadline: it fires"
expect "$(fires silent 20:full 11:memory 6:memory 1:memory)" yes "a success 20 minutes ago and killed runs since: it fires"
expect "$(fires silent 11:full 6:memory 1:memory)" no "the last success is 11 minutes old: not yet"
expect "$(fires silent 1:nothing) $(fires failed 1:nothing)" "yes no" "PLANTED: no line at all: only the alert for no successful run can see it"
expect "$(fires failed 1:error)" yes "a run line with an error: the other alert fires"
echo '{"event":"krateo.tenant-access.run","result":"success","waiting":2}' > "$S/waits.log"
expect "$(fires waiting 1:full) $(fires waiting 1:nothing)" "no no" "nobody waits, or no line at all: the alert for a changed role stays quiet"
expect "$(fires waiting 20:full 11:waits 6:waits 1:waits)" yes "somebody waits in every run of 15 minutes: it fires"
expect "$(fires waiting 11:waits 6:waits 1:full) $(fires waiting 11:full 6:waits 1:waits)" "no no" "one run without: not"
expect "$(fires silent 1:waits) $(fires failed 1:waits)" "no no" "waiting is no error"

echo; [ "$FAILS" = 0 ] && { echo "tenant access load: ALL PASS"; exit 0; } || { echo "tenant access load: $FAILS FAILED"; exit 1; }
