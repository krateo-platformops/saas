# krateo-secret-stores

Renders External Secrets Operator `ClusterSecretStore` objects (`external-secrets.io/v1`)
from values, so a secret store is declared as a pinned component instead of being applied
by hand. It refuses to render until `stores` has an entry: with `stores` empty (the default)
`helm template` and `helm install` fail rather than succeed with nothing. To turn the component off,
disable its feature or leave the chart uninstalled; do not empty `stores`.

Supported providers: `gcpsm` (Google Secret Manager) with GKE Workload Identity auth, and `ovh`
(OVHcloud Secret Manager, OKMS) with token or mTLS auth. The
`stores` schema is closed and selects by `provider`, so another provider is a new branch of
that schema and template rather than a new chart.

## Values

| Field | Required | Notes |
|---|---|---|
| `stores[].name` | yes | ClusterSecretStore name (DNS subdomain) |
| `stores[].provider` | yes | `gcpsm` or `ovh` |
| `stores[].gcpsm.projectID` | yes | project holding the secrets |
| `stores[].gcpsm.auth.workloadIdentity.serviceAccountRef.{name,namespace}` | yes | the ServiceAccount ESO runs as |
| `stores[].gcpsm.auth.workloadIdentity.clusterLocation` / `clusterName` | yes | the GKE cluster |
| `stores[].gcpsm.auth.workloadIdentity.clusterProjectID` | no | the GKE cluster's project |
| `stores[].ovh.server` / `okmsid` | yes (ovh) | OKMS endpoint and OKMS ID |
| `stores[].ovh.auth` | yes (ovh) | exactly one of `token.tokenSecretRef` or `mtls.{certSecretRef,keySecretRef}` (+ optional `caBundle` / `caProvider`); each ref is `{name, key, namespace}` |
| `stores[].ovh.casRequired` / `okmsTimeout` | no | passed through; ESO defaults apply when unset (false / 30 s) |
| `stores[].conditions` | no | passed through to `spec.conditions` (namespaces, namespaceRegexes, namespaceSelector) |

## Example: Google Secret Manager

```yaml
stores:
  - name: gcp-secret-manager
    provider: gcpsm
    gcpsm:
      projectID: my-project
      auth:
        workloadIdentity:
          serviceAccountRef:
            name: external-secrets
            namespace: external-secrets
          clusterLocation: europe-west1-b
          clusterName: my-cluster
```

The Google identity behind that ServiceAccount (for example a direct principal on the
Workload Identity pool) needs `roles/secretmanager.secretAccessor` on the secrets the store
should serve, and the Secret Manager API must be enabled. Neither is managed by this chart.
An `ExternalSecret` then refers to the store with
`secretStoreRef: {kind: ClusterSecretStore, name: gcp-secret-manager}`.

## Example: OVHcloud Secret Manager (OKMS)

The block under `ovh` is passed through to `spec.provider.ovh` as ESO declares it (the
`ClusterSecretStore` CRD at ESO chart 2.15.0). Credentials are never values here: the store
only references an existing Secret by name, key and namespace. The Secret is not managed by this chart.

```yaml
stores:
  - name: ovh-secret-manager
    provider: ovh
    ovh:
      server: https://eu-west-rbx.okms.example
      okmsid: 00000000-0000-0000-0000-000000000000
      auth:
        token:
          tokenSecretRef: {name: ovh-token, key: token, namespace: external-secrets}
        # or, instead of token:
        # mtls:
        #   certSecretRef: {name: ovh-mtls, key: tls.crt, namespace: external-secrets}
        #   keySecretRef:  {name: ovh-mtls, key: tls.key, namespace: external-secrets}
```

Exactly one of `token` or `mtls` is accepted. The CRD does not require either, but the ESO
provider uses the token when both are set and builds no authenticated client when neither is.

## Tests

`python tests/test_render.py` (needs `helm`, PyYAML): the default render fails with the
empty-`stores` message, one store
renders one ClusterSecretStore, and each schema refusal is checked against a valid control.
