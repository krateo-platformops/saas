# krateo-secret-stores

Renders External Secrets Operator `ClusterSecretStore` objects (`external-secrets.io/v1`)
from values, so a secret store is declared as a pinned component instead of being applied
by hand. It refuses to render until `stores` has an entry: with `stores` empty (the default)
`helm template` and `helm install` fail rather than succeed with nothing. To turn the component off,
disable its feature or leave the chart uninstalled; do not empty `stores`.

Supported provider: `gcpsm` (Google Secret Manager) with GKE Workload Identity auth. The
`stores` schema is closed and selects by `provider`, so another provider is a new branch of
that schema and template rather than a new chart.

## Values

| Field | Required | Notes |
|---|---|---|
| `stores[].name` | yes | ClusterSecretStore name (DNS subdomain) |
| `stores[].provider` | yes | `gcpsm` |
| `stores[].gcpsm.projectID` | yes | project holding the secrets |
| `stores[].gcpsm.auth.workloadIdentity.serviceAccountRef.{name,namespace}` | yes | the ServiceAccount ESO runs as |
| `stores[].gcpsm.auth.workloadIdentity.clusterLocation` / `clusterName` | yes | the GKE cluster |
| `stores[].gcpsm.auth.workloadIdentity.clusterProjectID` | no | the GKE cluster's project |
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

## Tests

`python tests/test_render.py` (needs `helm`, PyYAML): the default render fails with the
empty-`stores` message, one store
renders one ClusterSecretStore, and each schema refusal is checked against a valid control.
