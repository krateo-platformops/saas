{{- /*
Name segment for a Kubernetes object derived from a group string (the same convention in every
Krateo chart that names an object after a group). Arguments: a dict with "group" and "reserve"
(the length of what the caller appends after the segment, so the whole name fits 63 characters).
  - A group that is already a legal DNS-1123 name and fits is returned UNCHANGED, so the render for
    plain group names ("admins") is byte-identical to what it was before.
  - Anything else (a path such as "/acme/dev", upper case, "/" ...) becomes
    <sanitised>-<first 8 hex of sha256 of the full string>: lower-cased, every character outside
    [a-z0-9-] replaced by "-", trimmed of "-", truncated so the whole name fits. The hash keeps
    "/a/b" and "/a-b" apart.
*/ -}}
{{- define "krateo-capability-roles.groupName" -}}
{{- $g := .group -}}
{{- $reserve := int .reserve -}}
{{- if and (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" $g) (le (add (len $g) $reserve) 63) -}}
{{- $g -}}
{{- else -}}
{{- $hash := sha256sum $g | trunc 8 -}}
{{- $s := regexReplaceAll "[^a-z0-9-]" (lower $g) "-" | trimAll "-" | trunc (int (sub 54 $reserve)) | trimAll "-" -}}
{{- if $s -}}{{ $s }}-{{ $hash }}{{- else -}}{{ $hash }}{{- end -}}
{{- end -}}
{{- end -}}
