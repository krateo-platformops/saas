{{- /*
Name segment for a Kubernetes object derived from a group string. Canonical definition, identical
in every Krateo chart that names an object after a group (audit with: grep -rn "groupName").
  - A group without "/" is returned unchanged ("admins"), so existing renders stay byte-identical.
  - A group with "/" (a full path such as "/acme/dev") becomes <sanitised>-<first 8 hex of sha256 of
    the ORIGINAL string>: lower-cased, runs of characters outside [a-z0-9-] replaced by "-", trimmed,
    cut to 40 characters ("g" when nothing is left). At most 49 characters. The subject keeps the
    exact string.
Argument: the group string.
*/ -}}
{{- define "krateo-capability-roles.groupName" -}}
{{- $g := . -}}
{{- if not (contains "/" $g) -}}
{{- $g -}}
{{- else -}}
{{- $s := regexReplaceAll "[^a-z0-9-]+" (lower $g) "-" | trimAll "-" | trunc 40 | trimSuffix "-" -}}
{{- printf "%s-%s" (default "g" $s) (sha256sum $g | trunc 8) -}}
{{- end -}}
{{- end -}}

{{- /*
jq definitions shared by the grant check (restaction.grant-check) and the preview of a picked role (restaction.grant-pick).
  ruleRows        a role's rules as table rows, with marks for what deserves a second look
                  (the marks follow the table of privileged rights the break-glass chart uses; tests/fixtures/role-risks.json is its test
                  table. Two differences: a right that only deletes is not marked as handing out rights or starting programs, and a rule
                  for addresses gets no other mark, because it has no effect through a RoleBinding)
  plan            the questions of the check; input: the RESTAction's dict (.binding, .role, .mayask)
  spec / specKey  a question's SubjectAccessReview spec, and the text two specs share when they ask the same
Free of single quotes: a stage's one-line iterator may sit in a single-quoted scalar.
*/ -}}
{{- define "krateo-capability-roles.ruleDefs" -}}
def has1($l; $x): any(($l // [])[]; . == "*" or . == $x);
def ruleRows:
  [ (.rules // [])[]
    | { verbs: (.verbs // []), groups: (.apiGroups // []), resources: (.resources // []), names: (.resourceNames // []), urls: (.nonResourceURLs // []) }
    | . as $r
    | def verb($v): any($r.verbs[]; . == "*" or IN($v[]));
      def grp($v): any($r.groups[]; . == "*" or IN($v[]));
      def res($v): any($r.resources[]; . == "*" or IN($v[]) or (startswith("*/") and (.[1:] as $sub | any($v[]; endswith($sub)))));
      def change: ["create", "update", "patch"];
      def write: change + ["delete", "deletecollection"];
      . + { marks: (if (.resources | length) == 0 then [ (if (.urls | length) > 0 then "url" else empty end) ] else
        [ (if any(($r.verbs + $r.groups + $r.resources)[]; . == "*") then "wildcard" else empty end),
          (if grp(["rbac.authorization.k8s.io"]) and verb(change + ["bind", "escalate"]) then "rights" else empty end),
          (if verb(["impersonate"]) or (grp([""]) and res(["serviceaccounts/token"]) and verb(["create"])) then "impersonate" else empty end),
          (if grp([""]) and res(["secrets"]) and verb(write + ["get", "list", "watch"]) then "secrets" else empty end),
          (if (grp([""]) and ((res(["pods", "pods/exec", "pods/attach", "pods/portforward", "pods/proxy", "services/proxy", "nodes/proxy", "pods/ephemeralcontainers"]) and verb(change))
                or (res(["pods/exec", "pods/attach", "pods/portforward", "pods/proxy", "services/proxy", "nodes/proxy"]) and verb(["get"]))))
              or (grp(["", "apps", "batch"]) and res(["deployments", "statefulsets", "daemonsets", "jobs", "cronjobs", "replicasets", "replicationcontrollers"]) and verb(change))
              or (any($r.groups[]; . == "*" or . == "core.krateo.io" or endswith("composition.krateo.io")) and verb(change)) then "programs" else empty end),
          (if grp(["admissionregistration.k8s.io", "policies.kyverno.io", "kyverno.io", "apiextensions.k8s.io", "certificates.k8s.io"]) and verb(write) then "platform" else empty end) ] end) } ];
{{- end -}}
{{- define "krateo-capability-roles.checkDefs" -}}
{{ include "krateo-capability-roles.ruleDefs" . }}
def covered($rules; $q):
  any($rules[]; . as $r
    | has1($r.verbs; $q.verb) and has1($r.apiGroups; $q.group)
      and any(($r.resources // [])[]; . == "*" or . == ($q.resource + (if $q.sub == "" then "" else "/" + $q.sub end)) or ($q.sub != "" and . == ("*/" + $q.sub)))
      and ((($r.resourceNames // []) | length) == 0 or any($r.resourceNames[]; . == $q.name)));
def spec:
  { user: .subject.user, groups: .subject.groups,
    resourceAttributes: ({ verb: .verb, group: .group, resource: .resource }
      + (if .ns != "" then { namespace: .ns } else {} end) + (if .sub != "" then { subresource: .sub } else {} end) + (if .name != "" then { name: .name } else {} end)) };
def specKey:
  [ (.user // ""), ((.groups // []) | sort), (.resourceAttributes | [ .namespace, .verb, .group, .resource, .subresource, .name ] | map(. // "")) ] | tojson;
def plan:
  ((.mayask | arrays | first | .allowed) // false) as $may
  | ((.role | objects | .rules) // []) as $rules
  | ((.binding | objects | .metadata.namespace) // "") as $ns
  | ([ ((.binding | objects | .subjects) // [])[]
      | (if .kind == "ServiceAccount" then "system:serviceaccount:" + (.namespace // $ns) + ":" + .name elif .kind == "Group" then "" else .name end) as $user
      | ($user | split(":")) as $p
      | (($p | length) == 4 and $p[0] == "system" and $p[1] == "serviceaccount") as $sa
      | { user: $user, kind: .kind, name: .name, sa: $sa,
          groups: ((if .kind == "Group" then [ .name ] + (if .name | startswith("system:serviceaccounts:") then [ "system:serviceaccounts" ] else [] end)
                    elif $sa then [ "system:serviceaccounts", "system:serviceaccounts:" + $p[2] ] else [] end)
                   + (if .kind == "Group" and .name == "system:unauthenticated" then [] else [ "system:authenticated" ] end) | unique) } ]
     | unique_by([ .user, .groups ])) as $subjects
  | ([ $rules[] | . as $r | ($r.apiGroups // [])[] as $g | ($r.resources // [])[] as $x | ($r.verbs // [])[] as $v
       | (if (($r.resourceNames // []) | length) == 0 then "" else $r.resourceNames[] end) as $n
       | ($x | split("/")) as $p | { verb: $v, group: $g, resource: $p[0], sub: ($p[1:] | join("/")), name: $n } ] | unique) as $given
  | ([ {{ range $i, $s := .Values.composer.check.sensitive }}{{ if $i }}, {{ end }}{ verb: {{ $s.verb | quote }}, group: {{ $s.group | default "" | quote }}, resource: {{ $s.resource | quote }}, sub: {{ $s.subresource | default "" | quote }}, name: "" }{{ end }} ]
     | map(select(covered($rules; .) | not))) as $sensitive
  | ([ ($given | map({ group, resource, sub }) | unique)[] | . as $k | select($k.resource != "*" and $k.group != "*")
       | ( ("get", "list", "watch", "create", "update", "patch", "delete", "deletecollection") as $v | $k + { verb: $v, name: "" } ),
         ( $given[] | select(.name != "" and .group == $k.group and .resource == $k.resource and .sub == $k.sub) | . + { name: {{ .Values.composer.check.otherObjectName | quote }} } ) ]
     | unique | map(select(covered($rules; .) | not)) | map(select(. as $q | any($sensitive[]; . == $q) | not))) as $beyond
  | {{ .Values.composer.check.maxQuestions | int }} as $limit
  | (if (.role | type) != "object" then [] else [ ($sensitive[] | . + { part: "sensitive", ns: $ns }), ($given[] | . + { part: "given", ns: $ns }),
      ($given[] | . + { part: "outside", ns: "" }), ($beyond[] | . + { part: "beyond", ns: $ns }) ] end) as $each
  | [ range($each | length) as $i | $subjects[] | $each[$i] + { subject: . } ] as $all
  | { may: $may, subjects: $subjects, rules: ((.role | objects | ruleRows) // []), planned: ($all | length), limit: $limit,
      send: (if $may then $all[0:$limit] else [] end),
      unasked: (if $may and ($each | length) > 0 then $subjects[$limit:] else [] end) };
def checkState($p):
  (if ((.mayask | arrays | first | .allowed) // false) | not then (if .mayaskError != null then "unread" else "may-not-ask" end)
   elif (.binding | type) != "object" then (if ([ .bindingError[]? | (.code? // 0) ] | any(. == 404)) then "no-binding" else "unread" end)
   elif (.role | type) != "object" then (if ([ .roleError[]? | (.code? // 0) ] | any(. == 404)) then "no-role" else "unread" end)
   elif ($p.subjects | length) == 0 then "no-subject"
   else "asked" end);
{{- end -}}
{{- /* The three reads of the grant check, AS THE SIGNED-IN USER: may the caller ask about others, the RoleBinding, its role. */ -}}
{{- define "krateo-capability-roles.checkReads" -}}
- name: mayask
  access:
    verb: create
    group: authorization.k8s.io
    resource: subjectaccessreviews
  errorKey: mayaskError
  continueOnError: true
- name: binding
  dependsOn:
    name: mayask
    iterator: '[ { ns: ((.ns // "") | tostring), name: ((.grant // "") | tostring) } | select(.ns != "" and .name != "") ]'
  path: ${ "/apis/rbac.authorization.k8s.io/v1/namespaces/" + .ns + "/rolebindings/" + .name }
  verb: GET
  headers:
    - 'Accept: application/json'
  continueOnError: true
  errorKey: bindingError
- name: role
  dependsOn:
    name: binding
    iterator: '[ .binding | objects | select(.roleRef != null) | { inns: (.roleRef.kind == "Role"), ns: .metadata.namespace, name: .roleRef.name } ]'
  path: ${ if .inns then "/apis/rbac.authorization.k8s.io/v1/namespaces/" + .ns + "/roles/" + .name else "/apis/rbac.authorization.k8s.io/v1/clusterroles/" + .name end }
  verb: GET
  headers:
    - 'Accept: application/json'
  continueOnError: true
  errorKey: roleError
{{- end -}}

{{- /*
The rules of a role as a card with a table, from a RESTAction whose answer has `rules` (ruleRows). Used on the check page and beside
the grant form, so a role reads the same before and after it is granted.
Arguments: root, name (<release>-<name>-card and <release>-<name>), ra (RESTAction without the release prefix), extras (keyExtras).
*/ -}}
{{- define "krateo-capability-roles.rulesCard" -}}
{{- $r := .root.Release.Name }}
{{- $ns := .root.Values.portal.namespace }}
apiVersion: widgets.templates.krateo.io/v1beta1
kind: Card
metadata:
  name: {{ $r }}-{{ .name }}-card
  namespace: {{ $ns }}
spec:
  keyExtras: [{{ .extras }}]
  widgetData:
    title: What the role gives
    titleKey: app.capabilities.cards.role-rules
    titleVariant: eyebrow
    variant: outlined
    allowedResources: [tables]
    items:
    - resourceRefId: {{ .name }}
  resourcesRefs:
    items:
    - {id: {{ .name }}, apiVersion: widgets.templates.krateo.io/v1beta1, resource: tables, verb: GET, name: {{ $r }}-{{ .name }}, namespace: {{ $ns }}}
---
apiVersion: widgets.templates.krateo.io/v1beta1
kind: Table
metadata:
  name: {{ $r }}-{{ .name }}
  namespace: {{ $ns }}
spec:
  keyExtras: [{{ .extras }}]
  apiRef:
    name: {{ $r }}-{{ .ra }}
    namespace: {{ $ns }}
  widgetData:
    fitContent: true
    exportable: false
    allowedResources: []
    bordered: false
    size: small
    emptyText: "This role has no rules: it gives nothing."
    emptyTextKey: app.capabilities.role-rules.empty
    columns:
    - valueKey: verbs
      title: May
      titleKey: app.capabilities.rules-columns.verbs
      wrap: true
    - valueKey: resources
      title: "On"
      titleKey: app.capabilities.rules-columns.resources
      wrap: true
    - valueKey: names
      title: Limited to
      titleKey: app.capabilities.rules-columns.names
      wrap: true
    - valueKey: marks
      title: Look closely
      titleKey: app.capabilities.rules-columns.marks
      wrap: true
    dataSource: []
    pagination:
      defaultPageSize: 50
  widgetDataTemplate:
  - forPath: dataSource
    expression: >
      ${ def cell(k; v): { valueKey: k, kind: "jsonSchemaType", type: "string", stringValue: v };
         [ (.rules // [])[] | . as $rule | [
            cell("verbs"; (.verbs | join(", "))),
            cell("resources"; (if (.urls | length) > 0 then (.urls | join(", ")) else ([ .groups[] as $g | .resources[] | . + (if $g == "" then "" else "." + $g end) ] | join(", ")) end)),
            (if (.names | length) > 0 then cell("names"; (.names | join(", "))) else cell("names"; "any object") + { stringValueKey: "app.capabilities.role-rules.any-object" } end),
            (([ .marks[] | if . == "wildcard" then { text: "Everything of a kind (*)", textKey: "app.capabilities.rule-marks.wildcard" }
                 elif . == "rights" then { text: "Can hand out rights", textKey: "app.capabilities.rule-marks.rights" }
                 elif . == "impersonate" then { text: "Can act as somebody else", textKey: "app.capabilities.rule-marks.impersonate" }
                 elif . == "secrets" then { text: "Reaches Secrets", textKey: "app.capabilities.rule-marks.secrets" }
                 elif . == "programs" then { text: "Can start programs or get into them, and so reach the Secrets and accounts of the namespace", textKey: "app.capabilities.rule-marks.programs" }
                 elif . == "platform" then { text: "Can change policies, definitions or certificates of the platform", textKey: "app.capabilities.rule-marks.platform" }
                 else { text: "No effect in a namespace", textKey: "app.capabilities.rule-marks.url" } end ]) as $m
            | (if ($m | length) == 0 then cell("marks"; "")
               else cell("marks"; $m[0].text) + { stringValueKey: $m[0].textKey, color: (if .marks == [ "url" ] then "gray" else "red" end) }
                 + (if ($m | length) > 1 then { secondaryLines: $m[1:] } else {} end) end))
         ] ] }
  resourcesRefs:
    items: []
{{- end -}}

{{- /*
Whether the scheduled check is rendered ("true" or nothing): it then also removes the custom roles whose request is gone, and the DeletingPolicy
that does it otherwise is not rendered. Never both, never neither.
*/ -}}
{{- define "krateo-capability-roles.scheduledCheck" -}}
{{- if and .Values.tenantAccessCleanup.enabled (or .Values.tenantAdmin.enabled .Values.tenantReader.enabled) }}true{{ end }}
{{- end }}

{{- /*
Whether the access to a tenant namespace has ended: the ONE place for the tenant role binding, the tenant reader binding and the report.
Another reason is one more line here, and one in files/tenant-access-check.sh, which asks the same with jq. Arguments: person (true where the
variables of krateo-capability-roles.personVariables are defined).
*/ -}}
{{- define "krateo-capability-roles.accessEnded" -}}
object.metadata.?labels[?"identity.krateo.io/access"].orValue("") == "none"
{{- if .person }} || variables.isBlockedPerson{{ end }}
{{- end }}

{{- /*
The Person of a tenant user, as CEL variables of a Kyverno policy. authn names the object "person-" and the first 16 hex characters of
the SHA-256 of the exact username. Arguments: namespace (of the Person objects), user (CEL: the username).
*/ -}}
{{- define "krateo-capability-roles.personVariables" -}}
- name: personUser
  expression: '{{ .user }}'
# null when there is no Person; an error (and no change) when it cannot be read.
- name: person
  expression: 'dyn(resource.Get("person.authn.krateo.io/v1alpha1", "people", {{ .namespace | toJson }}, "person-" + sha256(variables.personUser).substring(0, 16)))'
# The name is a shortened hash, so the Person counts only when it names this very user.
- name: isRecorded
  expression: 'variables.person != null && string(variables.person.spec.username) == variables.personUser'
- name: isActivePerson
  expression: >-
    variables.isRecorded && has(variables.person.status) &&
    variables.person.status.?state.orValue("") == "Active" &&
    variables.person.status.?principal.orValue("") == "human"
- name: isBlockedPerson
  expression: >-
    variables.isRecorded && has(variables.person.status) && variables.person.status.?state.orValue("") == "Blocked"
{{- end }}

{{- /*
The groups of an active Person, as CEL variables; they need krateo-capability-roles.personVariables. Known means: authn wrote the list (an
empty one too) and did not mark it as incomplete. Anything else is not an empty list, and nothing may follow from it.
*/ -}}
{{- define "krateo-capability-roles.groupVariables" -}}
- name: areGroupsKnown
  expression: >-
    variables.isActivePerson && has(variables.person.status.issuedGroups) &&
    variables.person.status.?issuedGroupsIncomplete.orValue(false) == false
- name: issuedGroups
  expression: 'variables.areGroupsKnown ? variables.person.status.issuedGroups : dyn([])'
{{- end }}

{{- /*
Whether a policy's RoleBinding for the Person's user is in the tenant namespace (CEL). Arguments: policy (its name), role (CEL: which role, with
`b` the binding). The label alone is no proof: who may create a RoleBinding in the namespace may also label it.
*/ -}}
{{- define "krateo-capability-roles.isBound" -}}
dyn(resource.List("rbac.authorization.k8s.io/v1", "rolebindings", object.metadata.name, {"generate.kyverno.io/policy-name": {{ .policy | toJson }}}).items)
.exists(b, b.roleRef.kind == "ClusterRole" && {{ .role }} && has(b.subjects) && b.subjects.exists(s, s.kind == "User" && s.name == variables.personUser))
{{- end }}
