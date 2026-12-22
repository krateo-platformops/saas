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
{{- define "krateo-tag-governance.groupName" -}}
{{- $g := . -}}
{{- if not (contains "/" $g) -}}
{{- $g -}}
{{- else -}}
{{- $s := regexReplaceAll "[^a-z0-9-]+" (lower $g) "-" | trimAll "-" | trunc 40 | trimSuffix "-" -}}
{{- printf "%s-%s" (default "g" $s) (sha256sum $g | trunc 8) -}}
{{- end -}}
{{- end -}}

{{- /*
The resources the remediation forms may patch: governance.remediation.targets, plus Namespace when
governance.remediation.namespaces.enabled. Patching a Namespace is opt-in because the verb also allows
changing pod-security labels, the tenant label and isolation labels, which RBAC cannot limit to one
label; the opt-in renders the admission guard (policy.namespace-guard.yaml) with the grant.
A Namespace listed in targets by hand is refused: it would carry the grant without the guard.
Returns a JSON list.
*/ -}}
{{- define "krateo-tag-governance.targets" -}}
{{- $t := list -}}
{{- range .Values.governance.remediation.targets -}}
{{- if and (eq .kind "Namespace") (eq .group "") -}}
{{- fail "governance.remediation.targets: Namespace is not listed by hand; set governance.remediation.namespaces.enabled=true, which renders the grant together with its admission guard" -}}
{{- end -}}
{{- $t = append $t . -}}
{{- end -}}
{{- if .Values.governance.remediation.namespaces.enabled -}}
{{- $t = append $t (dict "group" "" "kind" "Namespace" "resource" "namespaces" "clusterScoped" true) -}}
{{- end -}}
{{- toJson $t -}}
{{- end -}}
