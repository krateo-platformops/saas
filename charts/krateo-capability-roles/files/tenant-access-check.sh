#!/bin/sh
# The scheduled check (tenantAccessCleanup; see the README). One run, nothing kept between runs. Needs kubectl, jq, timeout and sha256sum.
# Three rules, each judged by itself: what one of them cannot read changes nothing there, and the others go on.
#   1. a tenant namespace whose access has ended has no generated role binding. The same rule as in the two binding policies
#      (krateo-capability-roles.accessEnded):
#        marked   the namespace carries identity.krateo.io/access=none
#        blocked  PEOPLE_NS set: authn's Person of exactly the namespace's user is Blocked. A missing Person means nothing.
#   2. LISTED_NS set: a tenant role binding of another role than the listed one (or the default) goes, once the wanted one is there, or when it
#      will not come by itself. Until then it stays and counts as waiting.
#   3. CUSTOM_NS set: a custom role whose request is gone goes, as long as the API server proves that it narrows this account.
# Writes one JSON line per deletion and always exactly one run line. Exit status 1 when something could not be read or deleted.
# Environment: TENANT_LABEL, USER_LABEL, USER_ANNOTATION, POLICIES and NAMES (JSON lists), PEOPLE_NS, WORK_DIR, KUBECTL_TIMEOUT, RETRY_SLEEP;
# rule 2: LISTED_NS, LISTED_NAME, ADMIN_POLICY, ROLE_PREFIX, ROLES (JSON list), DEFAULT_ROLE, READER_ROLE; rule 3: CUSTOM_NS, CUSTOM_PREFIX, PROBE, REFUSAL.
set -u
W="${WORK_DIR:-/work}"; T="${KUBECTL_TIMEOUT:-30}"; PAUSE="${RETRY_SLEEP:-5}"; RBAC=/apis/rbac.authorization.k8s.io/v1
areas=0; bindings=0; deleted=0; changed=0; failed=0; waiting=0; unknown=0; unreadable=""; written=""

finish() { # finish <result>: the run line, then the exit status that fits
  written=yes
  jq -nc --arg r "$1" --argjson a "$areas" --argjson b "$bindings" --argjson d "$deleted" --argjson c "$changed" --argjson f "$failed" --argjson w "$waiting" --argjson k "$unknown" --arg u "$unreadable" \
    '{event: "krateo.tenant-access.run", result: $r, namespaces: $a, bindings: $b, deleted: $d, changed: $c, failed: $f, waiting: $w, unknownRoles: $k, unreadable: ($u | split(" ") | map(select(. != "")))}'
  [ "$1" = success ]; exit $?
}
trap '[ -n "$written" ] || finish failed' EXIT
trap 'exit 1' TERM INT
why() { printf '%s: %s\n' "$1" "$(head -c 300 "$W/err" 2>/dev/null | tr '\n' ' ')" >&2; }
missing() { why "$1"; unreadable="$unreadable $2"; }

# list <name> <kubectl get arguments>: the whole list in $W/<name>.json, or the name is noted as unreadable. Three tries.
list() {
  name="$1"; shift
  for n in 1 2 3; do
    timeout "$T" kubectl get "$@" -o json >"$W/$name.json" 2>"$W/err" \
      && jq -e '(.items | type) == "array" and (.metadata.continue // "") == ""' "$W/$name.json" >/dev/null 2>&1 && return 0
    [ "$n" = 3 ] || sleep "$PAUSE"
  done
  missing "cannot read $name" "$name"; echo '{"items": []}' >"$W/$name.json"; return 1
}

# one <name> <kubectl get arguments>: the same for one object. That there is none is an answer too: {}.
one() {
  name="$1"; shift
  for n in 1 2 3; do
    if timeout "$T" kubectl get "$@" -o json >"$W/$name.json" 2>"$W/err"; then jq -e '(.metadata.name | type) == "string"' "$W/$name.json" >/dev/null 2>&1 && return 0
    elif grep -q '(NotFound)' "$W/err"; then echo '{}' >"$W/$name.json"; return 0; fi
    [ "$n" = 3 ] || sleep "$PAUSE"
  done
  missing "cannot read $name" "$name"; return 1
}

get() { printf '%s' "$line" | jq -r "$1"; }
# authn names the object after the username: another object that names this user does not count.
named() { want="person-$(get .user | tr -d '\n' | sha256sum | cut -c1-16)"; [ "$(printf '%s' "$line" | jq --arg p "$want" '.persons | index($p) != null')" = true ]; }

# remove <path>: deletes the object of $line there. Only the object that was judged: one that was replaced or written since is left for the next run.
remove() {
  printf '%s' "$line" | jq -c '{apiVersion: "v1", kind: "DeleteOptions", preconditions: {uid, resourceVersion}}' >"$W/options.json"
  outcome=failed
  for n in 1 2 3; do
    if timeout "$T" kubectl delete --raw "$1" -f "$W/options.json" >/dev/null 2>"$W/err"; then outcome=deleted; break; fi
    if grep -q '(NotFound)' "$W/err"; then outcome=gone; break; fi
    if grep -q '(Conflict)' "$W/err"; then outcome=changed; break; fi
    [ "$n" = 3 ] || sleep "$PAUSE"
  done
  case "$outcome" in
    deleted) deleted=$((deleted + 1)); printf '%s' "$line" | jq -c '{event: "krateo.tenant-access.deleted", namespace, name, uid, reason} | if .namespace == null then del(.namespace) else . end' ;;
    changed) changed=$((changed + 1)) ;;
    failed) failed=$((failed + 1)); why "cannot delete ${1#"$RBAC/"}" ;;
  esac
}

access_ended() {
  jq -nc --slurpfile ns "$W/namespaces.json" --slurpfile rb "$W/rolebindings.json" --slurpfile pe "$W/people.json" \
    --argjson names "$NAMES" --arg ul "$USER_LABEL" --arg ua "$USER_ANNOTATION" '
    ($ns[0].items | map({key: .metadata.name, value: {
        marked: (.metadata.labels["identity.krateo.io/access"] == "none"),
        user: ((.metadata.annotations[$ua] // "") as $a | if $a != "" then $a else (.metadata.labels[$ul] // "") end)}}) | from_entries) as $area
    | ($pe[0].items | map(select(.status.state == "Blocked") | {user: (.spec.username // ""), person: .metadata.name})) as $blocked
    | $rb[0].items[] | .metadata as $m | select($m.name | IN($names[])) | $area[$m.namespace] | select(. != null)
    | . as $a | {namespace: $m.namespace, name: $m.name, uid: $m.uid, resourceVersion: $m.resourceVersion, user: $a.user}
    + (if $a.marked then {reason: "marked", persons: []} else {reason: "blocked", persons: [$blocked[] | select($a.user != "" and .user == $a.user) | .person]} end)
    | select(.reason == "marked" or (.persons | length) > 0)' >"$W/ended.json" || finish failed
  while IFS= read -r line; do
    [ "$(get .reason)" = marked ] || named || continue
    remove "$RBAC/namespaces/$(get .namespace)/rolebindings/$(get .name)"
  done <"$W/ended.json"
}

# The list of roles is read after the bindings, so a binding made meanwhile for a new entry is never judged by the old one.
other_role() {
  one tenant-roles configmaps "$LISTED_NAME" -n "$LISTED_NS" || return
  jq -nc --slurpfile ns "$W/namespaces.json" --slurpfile rb "$W/rolebindings.json" --slurpfile pe "$W/people.json" --slurpfile cm "$W/tenant-roles.json" \
    --argjson names "$NAMES" --argjson roles "$ROLES" --arg ul "$USER_LABEL" --arg ua "$USER_ANNOTATION" --arg policy "$ADMIN_POLICY" \
    --arg prefix "$ROLE_PREFIX" --arg default "$DEFAULT_ROLE" --arg reader "$READER_ROLE" '
    ($cm[0].data // {}) as $listed
    | (reduce ($pe[0].items[] | select(.status.state == "Active" and .status.principal == "human")) as $p ({}; .[$p.spec.username // ""] += [$p.metadata.name])) as $active
    | ($rb[0].items | map(select(.metadata.labels["generate.kyverno.io/policy-name"] == $policy and (.metadata.name | IN($names[])))) | group_by(.metadata.namespace)
      | map({key: .[0].metadata.namespace, value: .}) | from_entries) as $bound
    | $ns[0].items[] | select(.metadata.labels["identity.krateo.io/access"] != "none") | .metadata.name as $n
    | ((.metadata.annotations[$ua] // "") as $a | if $a != "" then $a else (.metadata.labels[$ul] // "") end) as $user | select($user != "")
    | $bound[$n] | select(. != null) | . as $b
    | (if $listed | has($user) then $listed[$user] else $default end) as $want
    | if $want | IN($roles[]) | not then {namespace: $n, unknown: true} else
        {kind: "ClusterRole", name: ($prefix + $want)} as $ref
        | ($want == $reader or any($b[]; (.roleRef | {kind, name}) == $ref and any(.subjects[]?; .kind == "User" and .name == $user))) as $there
        | $b[] | select((.roleRef | {kind, name}) != $ref)
        | {namespace: $n, name: .metadata.name, uid: .metadata.uid, resourceVersion: .metadata.resourceVersion, user: $user, wanted: $want, there: $there, persons: ($active[$user] // []), reason: "role"}
      end' >"$W/other.json" || finish failed
  held=""
  while IFS= read -r line; do
    space="$(get .namespace)"
    if [ "$(get .unknown)" = true ]; then unknown=$((unknown + 1)); printf '%s' "$line" | jq -c '{event: "krateo.tenant-access.unknown-role", namespace}'; continue; fi
    # The wanted binding is not there. Without an active Person none will be made, so the old one does not wait for it.
    if [ "$(get .there)" != true ] && { [ -z "$people_read" ] || named; }; then
      [ "$held" = "$space" ] || waiting=$((waiting + 1)); held="$space"
      printf '%s' "$line" | jq -c '{event: "krateo.tenant-access.waiting", namespace, name, uid, wanted}'; continue
    fi
    remove "$RBAC/namespaces/$space/rolebindings/$(get .name)"
  done <"$W/other.json"
}

# This account may delete any ClusterRole as far as RBAC goes; the admission policy narrows it. So before the rule does anything it asks, as a dry
# run, for the deletion of a ClusterRole made only for this question. Nothing but the policy's own refusal lets it go on.
narrowed() {
  echo '{"apiVersion": "v1", "kind": "DeleteOptions", "dryRun": ["All"]}' >"$W/options.json"
  for n in 1 2 3; do
    if timeout "$T" kubectl delete --raw "$RBAC/clusterroles/$PROBE" -f "$W/options.json" >/dev/null 2>"$W/err"; then echo "the deletion was allowed" >"$W/err"; break; fi
    grep -qF "$REFUSAL" "$W/err" && return 0
    [ "$n" = 3 ] || sleep "$PAUSE"
  done
  missing "the admission policy does not hold, so no custom role is touched" custom-role-policy; return 1
}

# The roles are read before the requests, so a role made meanwhile is not seen at all. The namespace comes last: a list in a namespace that is
# gone, or going, is empty, and would mean that every request is gone.
custom_roles() {
  narrowed || return
  list custom-roles clusterroles.rbac.authorization.k8s.io -l krateo.io/custom-role=true || return
  list custom-role-binds clusterroles.rbac.authorization.k8s.io -l krateo.io/custom-role-bind=true || return
  list custom-role-requests configmaps -n "$CUSTOM_NS" || return
  list custom-role-namespace namespaces --field-selector "metadata.name=$CUSTOM_NS" || return
  jq -e '(.items | length) == 1 and .items[0].metadata.deletionTimestamp == null' "$W/custom-role-namespace.json" >/dev/null 2>&1 \
    || { echo "missing, or being deleted" >"$W/err"; missing "the namespace of the requests" custom-role-namespace; return; }
  jq -nc --slurpfile r "$W/custom-roles.json" --slurpfile b "$W/custom-role-binds.json" --slurpfile q "$W/custom-role-requests.json" --arg prefix "$CUSTOM_PREFIX" '
    ($q[0].items | map({key: ($prefix + .metadata.name + "-" + .metadata.uid[0:8]), value: true}) | from_entries) as $live
    | [$r[0].items[], $b[0].items[]] | unique_by(.metadata.uid) | .[].metadata | select(.name | startswith($prefix))
    | select(.labels["krateo.io/custom-role"] == "true" or ((.name | endswith("-bind")) and .labels["krateo.io/custom-role-bind"] == "true"))
    | select($live[.name | rtrimstr("-bind")] | not) | {name, uid, resourceVersion, reason: "request-gone"}' >"$W/orphans.json" || finish failed
  while IFS= read -r line; do remove "$RBAC/clusterroles/$(get .name)"; done <"$W/orphans.json"
}

echo '{"items": []}' >"$W/people.json"; people_read=""
if list namespaces namespaces -l "$TENANT_LABEL=true" \
  && list rolebindings rolebindings.rbac.authorization.k8s.io --all-namespaces -l "generate.kyverno.io/policy-name in ($(printf '%s' "$POLICIES" | jq -r 'join(",")'))"; then
  if [ -n "$PEOPLE_NS" ] && list people people.person.authn.krateo.io -n "$PEOPLE_NS"; then people_read=yes; fi
  areas="$(jq '.items | length' "$W/namespaces.json")"; bindings="$(jq '.items | length' "$W/rolebindings.json")"
  access_ended
  [ -z "${LISTED_NS:-}" ] || other_role
fi
[ -z "${CUSTOM_NS:-}" ] || custom_roles

if [ "$failed" -gt 0 ] || [ -n "$unreadable" ]; then finish failed; fi
finish success
