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
