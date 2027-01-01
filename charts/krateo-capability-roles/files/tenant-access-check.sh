#!/bin/sh
# Deletes the generated role bindings of tenant namespaces whose access has ended (tenantAccessCleanup; see the README). One run, nothing kept
# between runs. Needs kubectl, jq, timeout and sha256sum. The same rule as in the two binding policies (krateo-capability-roles.accessEnded):
#   marked   the namespace carries identity.krateo.io/access=none
#   blocked  PEOPLE_NS set: authn's Person of exactly the namespace's user is Blocked. A missing Person means nothing.
# What cannot be read decides nothing: without the Persons the mark still counts; without the namespaces or the bindings nothing is deleted.
# Writes one JSON line per deletion and always exactly one run line. Exit status 1 when something could not be read or deleted.
# Environment: TENANT_LABEL, USER_LABEL, USER_ANNOTATION, POLICIES and NAMES (JSON lists), PEOPLE_NS, WORK_DIR, KUBECTL_TIMEOUT, RETRY_SLEEP.
set -u
W="${WORK_DIR:-/work}"; T="${KUBECTL_TIMEOUT:-30}"; PAUSE="${RETRY_SLEEP:-5}"
areas=0; bindings=0; deleted=0; changed=0; failed=0; unreadable=""; written=""

finish() { # finish <result>: the run line, then the exit status that fits
  written=yes
  jq -nc --arg r "$1" --argjson a "$areas" --argjson b "$bindings" --argjson d "$deleted" --argjson c "$changed" --argjson f "$failed" --arg u "$unreadable" \
    '{event: "krateo.tenant-access.run", result: $r, namespaces: $a, bindings: $b, deleted: $d, changed: $c, failed: $f, unreadable: ($u | split(" ") | map(select(. != "")))}'
  [ "$1" = success ]; exit $?
}
trap '[ -n "$written" ] || finish failed' EXIT
trap 'exit 1' TERM INT
why() { printf '%s: %s\n' "$1" "$(head -c 300 "$W/err" 2>/dev/null | tr '\n' ' ')" >&2; }

# list <name> <kubectl get arguments>: the whole list in $W/<name>.json, or the name is noted as unreadable. Three tries.
list() {
  name="$1"; shift
  for n in 1 2 3; do
    timeout "$T" kubectl get "$@" -o json >"$W/$name.json" 2>"$W/err" \
      && jq -e '(.items | type) == "array" and (.metadata.continue // "") == ""' "$W/$name.json" >/dev/null 2>&1 && return 0
    [ "$n" = 3 ] || sleep "$PAUSE"
  done
  why "cannot read $name"; unreadable="$unreadable $name"; echo '{"items": []}' >"$W/$name.json"; return 1
}

list namespaces namespaces -l "$TENANT_LABEL=true" || finish failed
list rolebindings rolebindings.rbac.authorization.k8s.io --all-namespaces -l "generate.kyverno.io/policy-name in ($(printf '%s' "$POLICIES" | jq -r 'join(",")'))" || finish failed
echo '{"items": []}' >"$W/people.json"
[ -z "$PEOPLE_NS" ] || list people people.person.authn.krateo.io -n "$PEOPLE_NS"

areas="$(jq '.items | length' "$W/namespaces.json")"; bindings="$(jq '.items | length' "$W/rolebindings.json")"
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
  get() { printf '%s' "$line" | jq -r "$1"; }
  space="$(get .namespace)"; binding="$(get .name)"; reason="$(get .reason)"
  if [ "$reason" = blocked ]; then # authn names the object after the username: another object that names this user does not count
    want="person-$(get .user | tr -d '\n' | sha256sum | cut -c1-16)"
    [ "$(printf '%s' "$line" | jq --arg p "$want" '.persons | index($p) != null')" = true ] || continue
  fi
  # Only the object that was judged: one that was replaced or written since is left for the next run.
  printf '%s' "$line" | jq -c '{apiVersion: "v1", kind: "DeleteOptions", preconditions: {uid, resourceVersion}}' >"$W/options.json"
  outcome=failed
  for n in 1 2 3; do
    if timeout "$T" kubectl delete --raw "/apis/rbac.authorization.k8s.io/v1/namespaces/$space/rolebindings/$binding" -f "$W/options.json" >/dev/null 2>"$W/err"; then outcome=deleted; break; fi
    if grep -q '(NotFound)' "$W/err"; then outcome=gone; break; fi
    if grep -q '(Conflict)' "$W/err"; then outcome=changed; break; fi
    [ "$n" = 3 ] || sleep "$PAUSE"
  done
  case "$outcome" in
    deleted) deleted=$((deleted + 1)); printf '%s' "$line" | jq -c '{event: "krateo.tenant-access.deleted", namespace, name, uid, reason}' ;;
    changed) changed=$((changed + 1)) ;;
    failed) failed=$((failed + 1)); why "cannot delete $space/$binding" ;;
  esac
done <"$W/ended.json"

if [ "$failed" -gt 0 ] || [ -n "$unreadable" ]; then finish failed; fi
finish success
