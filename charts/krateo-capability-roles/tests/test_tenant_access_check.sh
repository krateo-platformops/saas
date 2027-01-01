#!/usr/bin/env bash
# files/tenant-access-check.sh against a stand-in for kubectl: who is deleted, what an unreadable list changes, and how a run ends.
# Needs bash, jq, timeout and sha256sum; no cluster.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT; FAILS=0
expect() { if [ "$1" = "$2" ]; then echo "PASS  $3 ($1)"; else echo "FAIL  $3 (got '$1', want '$2')"; FAILS=$((FAILS+1)); fi; }
mkdir "$S/bin"
# The stand-in: `get <kind>` prints $S/<kind>.json, or fails while a file fail-<kind> is there (its number = how many times); `delete --raw`
# notes the name and the body, and answers what say-<name> holds, if it is there.
cat > "$S/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = get ]; then
  kind="${2%%.*}"; f="$S/fail-$kind"
  if [ -s "$f" ] && [ "$(cat "$f")" -gt 0 ]; then echo $(( $(cat "$f") - 1 )) > "$f"; echo "Error from server: no answer" >&2; exit 1; fi
  cat "$S/$kind.json"; exit 0
fi
[ "$1 $2" = "delete --raw" ] || { echo "unexpected: $*" >&2; exit 9; }
path="$3"; ns="$(echo "$path" | cut -d/ -f6)"; name="${path##*/}"
echo "$ns/$name $(jq -c '[.preconditions.uid, .preconditions.resourceVersion]' "$5")" >> "$S/asked"
[ -f "$S/say-$ns" ] && { cat "$S/say-$ns" >&2; exit 1; }
echo "$ns/$name" >> "$S/deleted"
EOF
chmod +x "$S/bin/kubectl"; export S PATH="$S/bin:$PATH"
pname() { printf 'person-%s' "$(printf '%s' "$1" | sha256sum | cut -c1-16)"; }
ns() { jq -nc --arg n "tenant-$1" --arg u "$2" --arg a "$3" '{metadata: {name: $n, labels: ({"krateo.io/tenant": "true"} + (if $a == "" then {} else {"identity.krateo.io/access": $a} end)), annotations: {"krateo.io/tenant-username": $u}}}'; }
rb() { jq -nc --arg n "tenant-$1" --arg b "$2" '{metadata: {name: $b, namespace: $n, uid: ("uid-" + $n + "-" + $b), resourceVersion: "7", labels: {"generate.kyverno.io/policy-name": "tenant-admin-binding"}}}'; }
pe() { jq -nc --arg n "$1" --arg u "$2" --arg s "$3" '{metadata: {name: $n}, spec: {username: $u}, status: {state: $s}}'; }
items() { jq -sc '{items: .}'; }
A=krateo-tenant-admin; R=krateo-tenant-reader
{ ns open open ""; ns mark mark none; ns other other blocked; ns block block ""; ns twin twin ""; ns gone gone ""; ns name name none; ns odd 'Odd Name@x' ""; } | items > "$S/namespaces.json"
{ rb open $A; rb mark $A; rb mark $R; rb other $A; rb block $A; rb twin $A; rb gone $A; rb name made-by-hand; rb odd $A; rb elsewhere $A; } | items > "$S/rolebindings.json"
{ pe "$(pname open)" open Active; pe "$(pname block)" block Blocked; pe "$(pname twin)" somebody-else Blocked; pe person-0000000000000000 gone Blocked; pe "$(pname 'Odd Name@x')" 'Odd Name@x' Blocked; } | items > "$S/people.json"
export TENANT_LABEL=krateo.io/tenant USER_LABEL=krateo.io/tenant-user USER_ANNOTATION=krateo.io/tenant-username RETRY_SLEEP=0
export POLICIES='["tenant-admin-binding","krateo-tenant-reader-binding"]' NAMES='["krateo-tenant-reader","krateo-tenant-admin"]'
# run [people namespace]: prints the exit status; the deletions are in $S/deleted, the run line in $S/line
run() { rm -rf "$S/work" "$S/deleted" "$S/asked"; mkdir "$S/work"; touch "$S/deleted" "$S/asked"
  PEOPLE_NS="${1:-}" WORK_DIR="$S/work" sh "$HERE/../files/tenant-access-check.sh" > "$S/out" 2> "$S/err"; local rc=$?; grep '"krateo.tenant-access.run"' "$S/out" > "$S/line"; echo $rc; }
who() { sort "$S/deleted" | xargs; }
line() { jq -c "$1" "$S/line"; }
MARKED="tenant-mark/$A tenant-mark/$R"; ALL="tenant-block/$A $MARKED tenant-odd/$A"

expect "$(run)" 0 "without Person objects: success"; expect "$(who)" "$MARKED" "only the marked namespace's two bindings, no other value of the label, no other name, no other namespace"
expect "$(line '[.result,.namespaces,.bindings,.deleted,.failed,.unreadable]')" '["success",8,10,2,0,[]]' "the run line counts"
expect "$(head -1 "$S/asked")" "tenant-mark/$A [\"uid-tenant-mark-$A\",\"7\"]" "the deletion names the uid and the version that were judged"
expect "$(run authn-people)" 0 "with Person objects: success"; expect "$(who)" "$ALL" "the blocked ones too; not a Person of another username, nor one of another object name, nor a missing one"
expect "$(grep -c '"reason":"blocked"' "$S/out") $(grep -c '"reason":"marked"' "$S/out")" "2 2" "each deletion gives its reason"

echo 9 > "$S/fail-people"; expect "$(run authn-people)" 1 "Person objects unreadable: the run fails"; expect "$(who)" "$MARKED" "the mark still counts, nobody counts as blocked"
expect "$(line '[.result,.unreadable]')" '["failed",["people"]]' "and the run line names it"
echo 2 > "$S/fail-people"; expect "$(run authn-people)" 0 "readable at the third try: success"; expect "$(who)" "$ALL" "and everything is judged"
for kind in namespaces rolebindings; do echo 9 > "$S/fail-$kind"; expect "$(run authn-people)" 1 "$kind unreadable: the run fails"; expect "$(who)" "" "nothing is deleted"; expect "$(line .unreadable)" "[\"$kind\"]" "and the run line names it"; rm "$S/fail-$kind"; done
cp "$S/people.json" "$S/keep"; echo '{"kind": "Status"}' > "$S/people.json"; expect "$(run authn-people)" 1 "an answer that is no list: the run fails"; expect "$(who)" "$MARKED" "and is no empty list"; cp "$S/keep" "$S/people.json"

echo 'Error from server (Forbidden): refused' > "$S/say-tenant-mark"; expect "$(run authn-people)" 1 "a deletion is refused: the run fails"; expect "$(who)" "tenant-block/$A tenant-odd/$A" "the others are deleted"
expect "$(line '[.deleted,.failed]') $(grep -c tenant-mark "$S/asked")" "[2,2] 6" "counted, and tried three times each"
echo 'Error from server (Conflict): Precondition failed: UID in precondition' > "$S/say-tenant-mark"; expect "$(run)" 0 "replaced meanwhile: success"; expect "$(line '[.deleted,.changed,.failed]')" "[0,2,0]" "left alone, and counted"
echo 'Error from server (NotFound): rolebindings "x" not found' > "$S/say-tenant-mark"; expect "$(run)" 0 "already gone: success"; rm "$S/say-tenant-mark"
expect "$(NAMES='not json' run)" 1 "PLANTED: a list of names that is no JSON fails the run"; expect "$(line .result)" '"failed"' "with a run line"

echo; [ "$FAILS" = 0 ] && { echo "tenant access check: ALL PASS"; exit 0; } || { echo "tenant access check: $FAILS FAILED"; exit 1; }
