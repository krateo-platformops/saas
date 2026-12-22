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
{{- fail "governance.remediation.targets: Namespace is not listed by hand; set governance.remediation.namespaces.enabled=true, which renders the grant (one ClusterRole) together with its admission guard" -}}
{{- end -}}
{{- $t = append $t . -}}
{{- end -}}
{{- if .Values.governance.remediation.namespaces.enabled -}}
{{- $t = append $t (dict "group" "" "kind" "Namespace" "resource" "namespaces" "clusterScoped" true) -}}
{{- end -}}
{{- toJson $t -}}
{{- end -}}

{{- /* "true" when the Namespace guard (and the one patch-namespaces grant) is rendered: namespaceGuard.enabled, or Apply tag on a Namespace. */ -}}
{{- define "krateo-tag-governance.guardOn" -}}
{{- if or .Values.governance.namespaceGuard.enabled .Values.governance.remediation.namespaces.enabled }}true{{ end -}}
{{- end -}}

{{- /* The groups the guard applies to and the grant is bound to, as JSON: namespaceGuard.groups, else rbac.groups. Platform administrator groups only. */ -}}
{{- define "krateo-tag-governance.guardGroups" -}}
{{- $groups := .Values.governance.namespaceGuard.groups | default .Values.rbac.groups -}}
{{- if not $groups -}}
{{- fail "the namespace guard needs groups: set governance.namespaceGuard.groups or rbac.groups" -}}
{{- end -}}
{{- range $groups -}}
{{- if or (hasPrefix "system:" .) (eq . "*") -}}
{{- fail (printf "governance.namespaceGuard.groups: %q is not a platform administrator group" .) -}}
{{- end -}}
{{- end -}}
{{- toJson $groups -}}
{{- end -}}

{{- /* Label keys never allowed beyond the fixed prefixes: the tenant label and namespaceGuard.neverAllowedKeys, lower-cased, as a JSON list. Used by the guard policy and the tag-policy form. */ -}}
{{- define "krateo-tag-governance.neverKeys" -}}
{{- $k := list (lower .Values.governance.scope.tenantLabel.key) -}}
{{- range .Values.governance.namespaceGuard.neverAllowedKeys }}{{ $k = append $k (lower .) }}{{ end -}}
{{- toJson $k -}}
{{- end -}}
