#!/usr/bin/env bash
# files/tenant-access-check.sh against a stand-in for kubectl: what each of its three rules deletes, what an unreadable list changes, and how a run
# ends.
# Needs bash, jq, timeout and sha256sum; no cluster.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; S="$(mktemp -d)"; trap 'rm -rf "$S"' EXIT; FAILS=0
expect() { if [ "$1" = "$2" ]; then echo "PASS  $3 ($1)"; else echo "FAIL  $3 (got '$1', want '$2')"; FAILS=$((FAILS+1)); fi; }
mkdir "$S/bin"
# The stand-in: `get <kind>` prints $S/<kind>.json, or fails while a file fail-<kind> is there (its number = how many times), or says NotFound while
# absent-<kind> is there; `delete --raw` notes the name and the body, and answers what say-<name> holds, if it is there. A dry run is never a
# deletion: it answers what say-dry-run holds, or is allowed without that file. Two lists that come from one kind have names of their own.
cat > "$S/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = get ]; then
  kind="${2%%.*}"
  case "$*" in *custom-role=true*) kind=customroles;; *custom-role-bind=true*) kind=custombinds;; *"get namespaces -l"*field-selector*) kind=area;; *"get people"*field-selector*) kind=person;; *field-selector*) kind=requestspace;; "get configmaps -n"*) kind=requests;; "get configmaps"*) kind=listed;; esac
  echo "$kind" >> "$S/read"; f="$S/fail-$kind"
  [ -f "$S/absent-$kind" ] && { echo "Error from server (NotFound): $kind \"x\" not found" >&2; exit 1; }
  if [ -s "$f" ] && [ "$(cat "$f")" -gt 0 ]; then echo $(( $(cat "$f") - 1 )) > "$f"; echo "Error from server: no answer" >&2; exit 1; fi
  case "$kind" in area|person) of=namespaces; [ $kind = area ] || of=people; all="$*"; n="${all##*metadata.name=}"; jq -c --arg n "${n%% *}" '{items: [.items[] | select(.metadata.name == $n)]}' "$S/$of.json";; *) cat "$S/$kind.json";; esac
  # then-<kind>: what happens right after this list was read, once.
  [ -f "$S/then-$kind" ] && { mv "$S/then-$kind" "$S/now"; . "$S/now"; }
  exit 0
fi
[ "$1 $2" = "delete --raw" ] || { echo "unexpected: $*" >&2; exit 9; }
path="$3"; ns="$(echo "$path" | cut -d/ -f6)"; name="${path##*/}"; case "$path" in */v1/clusterroles/*) ns=cluster;; esac
if [ "$(jq -c '.dryRun // empty' "$5")" = '["All"]' ]; then echo "$name" >> "$S/dry"; [ -f "$S/say-dry-run" ] && { cat "$S/say-dry-run" >&2; exit 1; }; exit 0; fi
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
CHECK="$HERE/../files/tenant-access-check.sh"
# run [people namespace]: prints the exit status; the deletions are in $S/deleted, the run line in $S/line
run() { rm -rf "$S/work" "$S/deleted" "$S/asked" "$S/read" "$S/dry"; mkdir "$S/work"; touch "$S/deleted" "$S/asked" "$S/read" "$S/dry"
  PEOPLE_NS="${1:-}" WORK_DIR="$S/work" sh "$CHECK" > "$S/out" 2> "$S/err"; local rc=$?; grep '"krateo.tenant-access.run"' "$S/out" > "$S/line"; echo $rc; }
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


echo; echo "== somebody comes back while the check runs =="
cp "$S/namespaces.json" "$S/keep-ns"; cp "$S/rolebindings.json" "$S/keep-rb"; cp "$S/people.json" "$S/keep-pe"
fresh() { cp "$S/keep-ns" "$S/namespaces.json"; cp "$S/keep-rb" "$S/rolebindings.json"; cp "$S/keep-pe" "$S/people.json"; rm -f "$S"/then-*; }
unmark='jq -c "(.items[] | select(.metadata.name == \"tenant-mark\") | .metadata.labels) |= del(.[\"identity.krateo.io/access\"])" "$S/keep-ns" > "$S/namespaces.json"'
unblock='jq -c "(.items[] | select(.spec.username == \"block\") | .status.state) |= \"Active\"" "$S/keep-pe" > "$S/people.json"'
none='jq -c "{items: [.items[] | select(.metadata.namespace != \"tenant-mark\")]}" "$S/keep-rb" > "$S/rolebindings.json"'
back='cp "$S/keep-rb" "$S/rolebindings.json"'
expect "$(run authn-people)" 0 "control: nobody comes back: success"; expect "$(who)" "$ALL" "the ended ones go"
expect "$(grep '^rolebindings$\|^namespaces$\|^people$' "$S/read" | xargs)" "rolebindings namespaces people" "the bindings are read first, then the namespaces, then the Person objects"
expect "$(grep -c '^area$' "$S/read") $(grep -c '^person$' "$S/read")" "2 2" "and one read more for each deletion"
# late: the mark is taken off after the lists, and the binding is the old one still.
late() { fresh; echo "$unmark" > "$S/then-people"; }
late; expect "$(run authn-people)" 0 "the mark is taken off after the lists: success"; expect "$(who) $(line '[.deleted,.changed]')" "tenant-block/$A tenant-odd/$A [2,2]" "the two bindings of that namespace stay, and are counted as changed"
fresh; echo "$unblock" > "$S/then-people"; expect "$(run authn-people)" 0 "a block is lifted after the lists: success"; expect "$(who) $(line '[.deleted,.changed]')" "$MARKED tenant-odd/$A [3,1]" "that person's binding stays"
# early: between the first list and the second the mark is taken off and the binding is made.
early() { fresh; eval "$none"; printf '%s\n%s\n' "$unmark" "$back" > "$S/then-$1"; }
early rolebindings; expect "$(run authn-people)" 0 "the mark is taken off and the binding made between the two lists: success"; expect "$(who) $(line .changed)" "tenant-block/$A tenant-odd/$A 0" "the new binding is not even judged"
for kind in area person; do fresh; echo 9 > "$S/fail-$kind"; expect "$(run authn-people)" 1 "PLANTED: $kind unreadable right before the deletion: the run fails"; case $kind in area) L="tenant-block/$A tenant-odd/$A";; *) L="$MARKED";; esac; expect "$(who)" "$L" "and that deletion does not happen"; rm "$S/fail-$kind"; done
REAL="$CHECK"
# The same script without the last look, and with the old order too.
sed 's/^    still_ended || continue$//' "$REAL" > "$S/blind.sh"; cmp -s "$REAL" "$S/blind.sh"; expect $? 1 "control: the last look is taken out"
python3 -I - "$S/blind.sh" "$S/old.sh" <<'PY'
import re, sys
t = open(sys.argv[1]).read()
m = re.search(r'^if (list rolebindings .*?) \\\n  && (list namespaces .*?); then$', t, re.M); assert m
open(sys.argv[2], "w").write(t[:m.start()] + "if " + m[2] + " \\\n  && " + m[1] + "; then" + t[m.end():])
PY
late; CHECK="$S/blind.sh"; run authn-people > /dev/null; expect "$(grep -c '^tenant-mark/' "$S/deleted")" 2 "PLANTED without the last look: the bindings of somebody who came back go"
early namespaces; CHECK="$S/old.sh"; run authn-people > /dev/null; expect "$(grep -c '^tenant-mark/' "$S/deleted")" 2 "PLANTED with the old order too: the new binding goes, judged by the old mark"
early rolebindings; CHECK="$S/blind.sh"; run authn-people > /dev/null; expect "$(grep -c '^tenant-mark/' "$S/deleted")" 0 "the new order alone keeps the new binding"
CHECK="$REAL"; fresh

echo; echo "== another role than the listed one =="
export LISTED_NS=krateo-system LISTED_NAME=tenant-roles ADMIN_POLICY=tenant-admin-binding ROLE_PREFIX=krateo-role- DEFAULT_ROLE=tenant-admin READER_ROLE=tenant-reader
export ROLES='["tenant-reader","org-admin","tenant-admin","operator","auditor"]' NAMES='["krateo-tenant-reader","krateo-tenant-admin","krateo-tenant-auditor","krateo-tenant-operator"]'
# role <area> <role> [user of the binding] [policy]: a generated binding with its subject
role() { local b="krateo-tenant-${2#tenant-}"; jq -nc --arg n "tenant-$1" --arg b "$b" --arg r "krateo-role-$2" --arg u "${3:-$1}" --arg p "${4:-tenant-admin-binding}" \
  '{metadata: {name: $b, namespace: $n, uid: ("uid-" + $n + "-" + $b), resourceVersion: "7", labels: {"generate.kyverno.io/policy-name": $p}}, roleRef: {kind: "ClusterRole", name: $r}, subjects: [{kind: "User", name: $u}]}'; }
act() { jq -nc --arg n "$(pname "$1")" --arg u "$1" --arg s "${2:-Active}" --arg k "${3:-human}" '{metadata: {name: $n}, spec: {username: $u}, status: {state: $s, principal: $k}}'; }
list() { jq -n "{metadata: {name: \"tenant-roles\"}, data: $1}" > "$S/listed.json"; }
{ for u in same both wait left gone read odd shut alien; do ns $u $u ""; done; ns mark mark none; } | items > "$S/namespaces.json"
# same: the listed role only. both: old and new. wait: the old one only, active. left: the old one only, no active Person. gone: no binding at all.
# read: listed as reader. odd: an unknown role. shut: a blocked person. alien: the wanted role is there, for somebody else.
{ role same auditor; role both tenant-admin; role both auditor; role wait tenant-admin; role left tenant-admin; role read tenant-admin; role read tenant-reader read krateo-tenant-reader-binding
  role odd tenant-admin; role shut tenant-admin; role mark tenant-admin; role alien tenant-admin; role alien auditor somebody; } | items > "$S/rolebindings.json"
{ for u in same both wait read odd alien; do act $u; done; act left Inactive; act shut Blocked; pe person-0000000000000000 left Active; } | items > "$S/people.json"
LISTED='{same: "auditor", both: "auditor", wait: "auditor", left: "auditor", gone: "auditor", read: "tenant-reader", odd: "emperor", alien: "auditor"}'; list "$LISTED"
EVER="tenant-mark/$A tenant-shut/$A"; NOW="tenant-both/$A tenant-left/$A tenant-mark/$A tenant-read/$A tenant-shut/$A"
expect "$(run authn-people)" 0 "roles changed: success"; expect "$(who)" "$NOW" "the old one goes where the new one is, where none will come, and where the reader role is enough"
expect "$(line '[.deleted,.waiting,.unknownRoles]')" '[5,2,1]' "the run line counts who waits and the unknown role"
expect "$(grep '"krateo.tenant-access.waiting"' "$S/out" | jq -r '.namespace + "/" + .name + " " + .wanted' | xargs)" "tenant-wait/$A auditor tenant-alien/$A auditor" "who waits is named with the old binding and the wanted role; a binding of somebody else is not the wanted one"
expect "$(grep '"krateo.tenant-access.unknown-role"' "$S/out" | jq -r .namespace)" tenant-odd "an unknown role is named, and changes nothing"
expect "$(grep '"reason":"role"' "$S/out" | jq -r .namespace | xargs)" "tenant-both tenant-left tenant-read" "each of these deletions gives its reason"
expect "$(grep -n '^rolebindings$\|^listed$' "$S/read" | cut -d: -f2 | xargs)" "rolebindings listed" "the list of roles is read after the bindings"
cp "$S/people.json" "$S/keep-pe"; signs='jq -c "(.items[] | select(.metadata.name != \"person-0000000000000000\" and .spec.username == \"left\") | .status.state) |= \"Active\"" "$S/keep-pe" > "$S/people.json"'
echo "$signs" > "$S/then-people"; expect "$(run authn-people)" 0 "somebody signs in after the lists: success"; expect "$(who) $(line .changed)" "tenant-both/$A tenant-mark/$A tenant-read/$A tenant-shut/$A 1" "the old binding stays until the new one is there"
cp "$S/keep-pe" "$S/people.json"; echo "$signs" > "$S/then-people"; REAL="$CHECK"; sed '/|| still_away || continue$/d' "$REAL" > "$S/blind.sh"; CHECK="$S/blind.sh"; run authn-people > /dev/null; CHECK="$REAL"
expect "$(grep -cx "tenant-left/$A" "$S/deleted")" 1 "PLANTED without the last look: it goes, and nothing is there yet"; cp "$S/keep-pe" "$S/people.json"
# Two people without an active Person in one run: each is judged by their own, not by the name that is left over from the one before.
cp "$S/namespaces.json" "$S/keep-ns"; cp "$S/rolebindings.json" "$S/keep-rb"
{ for u in left far; do ns $u $u ""; done; } | items > "$S/namespaces.json"; { role left tenant-admin; role far tenant-admin; } | items > "$S/rolebindings.json"; { act left Inactive; act far Inactive; } | items > "$S/people.json"
list '{left: "auditor", far: "auditor"}'; cp "$S/people.json" "$S/two-pe"
comes() { cp "$S/two-pe" "$S/people.json"; echo "jq -c '(.items[] | select(.spec.username == \"$1\") | .status.state) |= \"Active\"' \"\$S/two-pe\" > \"\$S/people.json\"" > "$S/then-people"; }
comes left; expect "$(run authn-people)" 0 "two people, the first signs in: success"; expect "$(who) $(line .changed)" "tenant-far/$A 1" "only the second one's binding goes"
comes far; expect "$(run authn-people)" 0 "two people, the second signs in: success"; expect "$(who) $(line .changed)" "tenant-left/$A 1" "only the first one's binding goes"
REAL="$CHECK"; sed 's/^named() { want="person-/named() { want="${want:-}"; [ -n "$want" ] || want="person-/' "$REAL" > "$S/stale.sh"; cmp -s "$REAL" "$S/stale.sh"; expect $? 1 "control: the name is left over in a copy"
comes far; CHECK="$S/stale.sh"; run authn-people > /dev/null; CHECK="$REAL"; [ "$(who)" != "tenant-left/$A" ]; expect $? 0 "PLANTED: with the name left over the result is another one ($(who | sed 's/^$/nothing/'))"
cp "$S/keep-ns" "$S/namespaces.json"; cp "$S/keep-rb" "$S/rolebindings.json"; cp "$S/keep-pe" "$S/people.json"; rm -f "$S"/then-*; list "$LISTED"
expect "$(run)" 0 "without Person objects: success"; expect "$(who)" "tenant-both/$A tenant-mark/$A tenant-read/$A" "nobody is known to get no new one, so the old one waits"; expect "$(line .waiting)" 3 "and is counted"
echo 9 > "$S/fail-people"; expect "$(run authn-people)" 1 "Person objects unreadable: the run fails"; expect "$(who)" "tenant-both/$A tenant-mark/$A tenant-read/$A" "that decides nothing about a new one: the old one waits"; rm "$S/fail-people"
echo 9 > "$S/fail-listed"; expect "$(run authn-people)" 1 "the list of roles unreadable: the run fails"; expect "$(who)" "$EVER" "no role is judged, the ended access still is"; expect "$(line '[.unreadable,.waiting]')" '[["tenant-roles"],0]' "and the run line names it"; rm "$S/fail-listed"
echo '{"kind": "Status"}' > "$S/listed.json"; expect "$(run authn-people)" 1 "an answer that is no ConfigMap: the run fails"; expect "$(who)" "$EVER" "and is no empty list"
list "$LISTED"; touch "$S/absent-listed"; expect "$(run authn-people)" 0 "no such ConfigMap: success"; rm "$S/absent-listed"
B="krateo-tenant-auditor"; expect "$(who)" "tenant-alien/$B tenant-both/$B $EVER" "everybody has the default then: the auditor role goes where the default is there"; expect "$(line '[.waiting,.unknownRoles]')" '[1,0]' "and waits where it is not"
list '{}'; expect "$(run authn-people)" 0 "nobody is listed: success"; expect "$(who) $(line .waiting)" "tenant-alien/$B tenant-both/$B $EVER 1" "the same"
echo; echo "== another role than the one of the person's groups =="
LISTED_KEEP="$LISTED_NS"; unset LISTED_NS
export GROUP_ROLES='[{"group":"/auditors","role":"auditor"},{"group":"/operators","role":"operator"},{"group":"/readers","role":"tenant-reader"}]'
# hum <user> <more status> [object name] [state] [principal]: a Person with what authn says about the groups
hum() { jq -nc --arg n "${3:-$(pname "$1")}" --arg u "$1" --arg s "${4:-Active}" --arg k "${5:-human}" --argjson m "$2" '{metadata: {name: $n}, spec: {username: $u}, status: ({state: $s, principal: $k} + $m)}'; }
two() { role "$1" tenant-admin; role "$1" auditor; } # the old binding and the one of a new role
{ for u in same both wait first deflt read twin nolist part idle none alias robot nil shut; do ns $u $u ""; done; ns bare bare ""; ns mark mark none; } | items > "$S/namespaces.json"
# same: the role of the group only. both: old and new. wait: the old one only. first: in two groups, the first entry counts. deflt: in no group of the
# list. read: the reader role is enough. twin: a second object with this username says something else. The next eight are not known: no list, a list
# marked as incomplete, not active, no Person, only an object of another name, a machine, a list that is null. shut: blocked. bare: no binding.
{ role same auditor; two both; role wait tenant-admin; role first auditor; role first operator; role deflt tenant-admin; role deflt operator; role read tenant-admin; role twin operator
  for u in nolist part idle none alias robot nil; do two $u; done; role shut tenant-admin; role mark tenant-admin; } | items > "$S/rolebindings.json"
L='{"issuedGroups": ["/tenants", "/auditors"]}'
{ for u in same both wait alias; do case $u in alias) hum $u "$L" person-0000000000000000;; *) hum $u "$L";; esac; done; hum first '{"issuedGroups": ["/operators", "/auditors"]}'; hum deflt '{"issuedGroups": []}'
  hum read '{"issuedGroups": ["/readers"], "issuedGroupsIncomplete": false}'; hum twin "$L" person-1111111111111111; hum twin '{"issuedGroups": ["/operators"]}'; hum nolist '{}'
  hum part '{"issuedGroups": ["/auditors"], "issuedGroupsIncomplete": true}'; hum idle "$L" "" Inactive; hum robot "$L" "" Active service; hum nil '{"issuedGroups": null}'; hum shut "$L" "" Blocked; } | items > "$S/people.json"
EVER="tenant-mark/$A tenant-shut/$A"; O=krateo-tenant-operator
NOW="tenant-both/$A tenant-deflt/$O tenant-first/$O tenant-mark/$A tenant-read/$A tenant-shut/$A"
expect "$(run authn-people)" 0 "roles from the groups: success"; expect "$(who)" "$NOW" "the old one goes where the new one is, and where the reader role is enough; nobody else loses one"
expect "$(line '[.deleted,.waiting,.unknownRoles,.unknownGroups]')" '[6,1,0,7]' "the run line counts who waits and whose groups are not known"
expect "$(grep '"krateo.tenant-access.waiting"' "$S/out" | jq -r '.namespace + "/" + .name + " " + .wanted' | xargs)" "tenant-wait/$A auditor" "who waits is named with the old binding and the wanted role"
expect "$(grep '"krateo.tenant-access.unknown-groups"' "$S/out" | jq -c '[.count, .namespaces]')" '[7,["tenant-alias","tenant-idle","tenant-nil","tenant-nolist","tenant-none","tenant-part","tenant-robot"]]' "whose groups are not known is named, in one line; not a blocked one, and not one whose own Person is known"
expect "$(grep -n '^rolebindings$\|^people$' "$S/read" | cut -d: -f2 | xargs) $(grep -c '^listed$' "$S/read")" "rolebindings people 0" "the Person objects are read after the bindings, and the list of roles is not read"
echo 9 > "$S/fail-people"; expect "$(run authn-people)" 1 "Person objects unreadable: the run fails"; expect "$(who) $(line '[.unreadable,.waiting,.unknownGroups]')" "tenant-mark/$A [[\"people\"],0,0]" "no role is judged, and the mark still counts"; rm "$S/fail-people"
expect "$(run)" 1 "no namespace of Person objects given: the run fails"; expect "$(who) $(line .unreadable)" "tenant-mark/$A [\"people\"]" "and no role is judged"
cp "$S/people.json" "$S/keep"; echo '{"items": []}' > "$S/people.json"; expect "$(run authn-people)" 0 "no Person at all: success"; expect "$(who) $(line .unknownGroups)" "tenant-mark/$A 15" "nothing is known, so nothing changes"; cp "$S/keep" "$S/people.json"
expect "$(GROUP_ROLES='[{"group":"/auditors","role":"emperor"}]' run authn-people)" 0 "a role the chart does not know: success"; expect "$(line .unknownRoles) $(grep -c "tenant-both\|tenant-wait" "$S/deleted")" "4 0" "counted by the user's own Person, and nothing changes there"
expect "$(GROUP_ROLES='not json' run authn-people)" 1 "PLANTED: groups that are no JSON fail the run"; expect "$(who)" "$EVER" "and no role is judged"
# Faults planted in a copy of the script. Each must delete a binding that stays above; a fault that changes nothing would mean that the rows are blind.
REAL="$CHECK"
fault() { # fault <what> <text> <replacement> <the binding that wrongly goes>
  python3 -I - "$REAL" "$S/faulty.sh" "$2" "$3" <<'PY' || { echo "FAIL  PLANTED $1: the text to change is not there exactly once"; FAILS=$((FAILS+1)); return; }
import sys
text = open(sys.argv[1]).read()
if text.count(sys.argv[3]) != 1: sys.exit(1)
open(sys.argv[2], "w").write(text.replace(sys.argv[3], sys.argv[4]))
PY
  CHECK="$S/faulty.sh"; run authn-people > /dev/null; CHECK="$REAL"; expect "$(grep -cx "$4" "$S/deleted")" 1 "PLANTED $1: seen, $4 goes wrongly"; }
fault "the mark for an incomplete list is ignored" ' and (.status.issuedGroupsIncomplete // false) == false' '' "tenant-part/$A"
fault "a missing list counts as an empty one" 'map(select((.status.issuedGroups | type) == "array"' 'map(.status.issuedGroups //= [] | select(true' "tenant-nolist/krateo-tenant-auditor"
fault "the object's name is not asked" 'if [ -n "$groups" ] && ! named; then' 'if false; then' "tenant-alias/$A"
fault "the order of the entries is turned round" 'first($groups[] |' 'last($groups[] |' "tenant-first/krateo-tenant-auditor"
# The last look at the Person would save this one, so it is taken out as well.
WHOLE="$REAL"; REAL="$S/blind.sh"; sed '/|| still_away || continue$/d' "$WHOLE" > "$REAL"; fault "the new binding is not waited for" 'if [ "$(get .there)" != true ] &&' 'if false &&' "tenant-wait/$A"
REAL="$WHOLE"; CHECK="$WHOLE"
fault "the groups are not looked at" 'if $groups == null then {want' 'if true then {want' "tenant-both/krateo-tenant-auditor"
expect "$(run authn-people)" 0 "control: the script itself again: success"; expect "$(who)" "$NOW" "and the same deletions as before"
export LISTED_NS="$LISTED_KEEP"; unset GROUP_ROLES

echo; echo "== custom roles whose request is gone =="
unset LISTED_NS; P=krateo-custom-role-; export CUSTOM_NS=krateo-custom-roles CUSTOM_PREFIX=$P PROBE=the-probe REFUSAL="krateo: may only delete a custom role"
cr() { jq -nc --arg n "$1" --arg l "$2" '{metadata: {name: $n, uid: ("uid-" + $n), resourceVersion: "3", labels: {($l): "true"}}}'; }
req() { jq -nc --arg n "$1" --arg u "$2" '{metadata: {name: $n, uid: $u}}'; }
{ cr ${P}live-aaaaaaaa krateo.io/custom-role; cr ${P}lost-bbbbbbbb krateo.io/custom-role; cr ${P}again-cccccccc krateo.io/custom-role; cr krateo-role-auditor krateo.io/custom-role; } | items > "$S/customroles.json"
{ cr ${P}live-aaaaaaaa-bind krateo.io/custom-role-bind; cr ${P}lost-bbbbbbbb-bind krateo.io/custom-role-bind; cr ${P}nosuffix krateo.io/custom-role-bind; cr krateo-role-x-bind krateo.io/custom-role-bind; } | items > "$S/custombinds.json"
{ req live aaaaaaaa-1111; req again dddddddd-1111; } | items > "$S/requests.json"; jq -n '{items: [{metadata: {name: "krateo-custom-roles"}}]}' > "$S/requestspace.json"
echo "Error from server (Forbidden): denied request: $REFUSAL" > "$S/say-dry-run"
GONE="cluster/${P}again-cccccccc cluster/${P}lost-bbbbbbbb cluster/${P}lost-bbbbbbbb-bind"
expect "$(run)" 0 "requests gone: success"; expect "$(who)" "$GONE tenant-mark/$A" "the role and its sibling go, also one whose request was made again; not a live one, one without the prefix, or a sibling's label without its suffix"
expect "$(grep '"reason":"request-gone"' "$S/out" | head -1 | jq -c 'has("namespace")')" false "a deletion of a ClusterRole names no namespace"; expect "$(cat "$S/dry")" the-probe "asked once whether the policy holds"
expect "$(grep '^custom\|^request' "$S/read" | xargs)" "customroles custombinds requests requestspace" "the roles are read before the requests, the namespace last"
stops() { expect "$(run)" 1 "$1: the run fails"; expect "$(who)" "tenant-mark/$A" "no custom role is touched, and the other rules go on"; expect "$(line .unreadable)" "[\"$2\"]" "and the run line says why"; }
mv "$S/say-dry-run" "$S/keep-dry"; stops "PLANTED: the dry run is allowed" custom-role-policy
echo 'Error from server (Forbidden): clusterroles "the-probe" is forbidden: User cannot delete' > "$S/say-dry-run"; stops "PLANTED: refused by something else" custom-role-policy
echo 'Error from server (NotFound): clusterroles "the-probe" not found' > "$S/say-dry-run"; stops "nothing to ask about" custom-role-policy; expect "$(grep -c . "$S/dry")" 3 "asked three times"
mv "$S/keep-dry" "$S/say-dry-run"
for kind in customroles:custom-roles custombinds:custom-role-binds requests:custom-role-requests requestspace:custom-role-namespace; do echo 9 > "$S/fail-${kind%:*}"; stops "${kind#*:} unreadable" "${kind#*:}"; rm "$S/fail-${kind%:*}"; done
echo '{"items": []}' > "$S/requestspace.json"; echo '{"items": []}' > "$S/requests.json"; stops "PLANTED: the requests' namespace is gone" custom-role-namespace
jq -n '{items: [{metadata: {name: "krateo-custom-roles", deletionTimestamp: "2026-01-01T00:00:00Z"}}]}' > "$S/requestspace.json"; stops "PLANTED: it is being deleted" custom-role-namespace
jq -n '{items: [{metadata: {name: "krateo-custom-roles"}}]}' > "$S/requestspace.json"; expect "$(run)" 0 "control: it is there and has no request: success"; expect "$(grep -c ^cluster "$S/deleted")" 5 "then every custom role goes"
echo 9 > "$S/fail-namespaces"; expect "$(run)" 1 "the tenant namespaces unreadable: the run fails"; expect "$(grep -c ^cluster "$S/deleted") $(grep -c ^tenant "$S/deleted")" "5 0" "the custom roles are judged all the same"; rm "$S/fail-namespaces"

echo; [ "$FAILS" = 0 ] && { echo "tenant access check: ALL PASS"; exit 0; } || { echo "tenant access check: $FAILS FAILED"; exit 1; }
