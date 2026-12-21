# krateo-secret-stores

Renders External Secrets Operator (ESO) `ClusterSecretStore` objects (`external-secrets.io/v1`)
from values, so a secret store is declared as a pinned component instead of being applied
by hand. It refuses to render until `stores` has an entry: with `stores` empty (the default)
`helm template` and `helm install` fail rather than succeed with nothing. To turn the component off,
disable its feature or leave the chart uninstalled; do not empty `stores`.

The chart is provider-neutral. It knows no list of providers: each store carries a generic
`provider` block, an object with **exactly one key, the ESO provider name**, whose value is
passed through verbatim to the store's `spec.provider`. Anything ESO's `ClusterSecretStore`
CRD accepts for that provider works, with no chart change. The chart ships no provider in its
defaults and assumes no ambient credentials: what a store authenticates with is whatever you
declare in the block.

## Values

| Field | Required | Notes |
|---|---|---|
| `stores[].name` | yes | ClusterSecretStore name (DNS subdomain), unique across `stores` |
| `stores[].provider` | yes | object with exactly one key (the ESO provider name, for example `vault`, `ovh`, `gcpsm`, `aws`) whose value is a non-empty object, passed to `spec.provider` unchanged |
| `stores[].conditions` | no | passed through to `spec.conditions` (namespaces, namespaceRegexes, namespaceSelector): limits which namespaces may use the store |

A store accepts no other keys. Refusals at render time: empty `stores`, a `provider` that is not
an object or has zero or several keys, an empty provider value, an unknown store key, a duplicate
name, the removed shape (below) and inline credentials (below).

## Examples

Each of these is a CI golden (`tests/golden/`), rendered and validated against the ESO 2.15.0 CRD.

Google Secret Manager (Workload Identity, no key material):

```yaml
stores:
  - name: gcp-secret-manager
    provider:
      gcpsm:
        projectID: my-project
        auth:
          workloadIdentity:
            serviceAccountRef: {name: external-secrets, namespace: external-secrets}
            clusterLocation: europe-west1-b
            clusterName: my-cluster
```

OVHcloud Secret Manager (OKMS), token or mTLS by Secret reference:

```yaml
stores:
  - name: ovh-secret-manager
    provider:
      ovh:
        server: https://eu-west-rbx.okms.example
        okmsid: 00000000-0000-0000-0000-000000000000
        auth:
          token:
            tokenSecretRef: {name: ovh-token, key: token, namespace: external-secrets}
```

Vault API, which also serves OpenBao:

```yaml
stores:
  - name: openbao
    provider:
      vault:
        server: https://openbao.example.internal:8200
        path: secret
        version: v2
        auth:
          appRole:
            path: approle
            roleId: 00000000-0000-0000-0000-000000000000
            secretRef: {name: openbao-approle, key: secret-id, namespace: external-secrets}
```

AWS Secrets Manager (service account token, no key material): see `tests/golden/aws.values.yaml`.

The Secrets referenced are created out of band; this chart does not manage them. A `ClusterSecretStore`
reference must name its `namespace`. An `ExternalSecret` then uses a store with
`secretStoreRef: {kind: ClusterSecretStore, name: <name>}`.

## Inline credentials are refused

ESO providers take secret **references**, never values. Because the chart cannot know every
provider's fields, the refusal is a shape-and-name check over everything under `spec.provider`:

- a key ending in `Ref` must hold an object (a reference such as `{name, key, namespace}`), never a string;
- a non-empty string under a credential-named key (`password`, `secret`, `token`, `apiKey`, `privateKey`,
  `accessKey`, `credential`, `jwt`, `bearer`, `passphrase`; for a `value` key, its parent's name counts)
  is refused, except inside a `*Ref` object;
- a string that looks like credential material (PEM block, JWT, `hvs.`/`hvb.`/`hvr.` Vault tokens, AWS access key
  IDs, GitHub and GitLab tokens, `sk-` keys) is refused anywhere.

This is a heuristic, not a proof. It does **not** catch: a literal secret under a key with an unremarkable
name; high-entropy strings without a known prefix; secret material split across fields; a secret stored in a
Secret that the reference points at (that is the point of references). It can also refuse a legitimate value
that happens to match, for example a non-secret field named like a credential; use the provider's reference
form instead. Review store values like any other secret-adjacent change. The chart cannot stop a provider
using ambient identity (a node or pod identity) if the block you declare asks for it.

## Migration from the provider-specific shape (breaking)

Earlier versions selected the provider with a string and a sibling block. That shape is removed. It is not
ignored: the values schema refuses it, in Helm and in the custom resource definition generated from it, with
`/stores/0/provider: got string, want object` (Helm) or the equivalent admission error. The provider block moves
under `provider`.

Old (`gcpsm` or `ovh`):

```yaml
stores:
  - name: gcp-secret-manager
    provider: gcpsm
    gcpsm:
      projectID: my-project
      auth:
        workloadIdentity:
          serviceAccountRef: {name: external-secrets, namespace: external-secrets}
          clusterLocation: europe-west1-b
          clusterName: my-cluster
```

New:

```yaml
stores:
  - name: gcp-secret-manager
    provider:
      gcpsm:
        projectID: my-project
        auth:
          workloadIdentity:
            serviceAccountRef: {name: external-secrets, namespace: external-secrets}
            clusterLocation: europe-west1-b
            clusterName: my-cluster
```

The rendered `ClusterSecretStore` is semantically identical to the old one (only YAML key order and quoting
differ), so no store is recreated or changed on upgrade; CI compares the two.

## Tests

`tests/e2e-crd-roundtrip.sh` (CI job `chart-crd-roundtrip-secret-stores`): the chart can be installed as a Krateo
composition, where the values travel through a CRD generated from `values.schema.json`. The job generates that CRD
with core-provider's own generator, applies it on kind, and requires deep `ovh`, `vault` and `aws` provider blocks to
read back identical, and the removed shape, two providers, an empty provider and a scalar provider value to be refused.

`python tests/test_render.py` (needs `helm`, PyYAML, jsonschema): defaults fail; each golden in `tests/golden/`
(`gcpsm`, `ovh`, `vault`, `aws`) matches byte for byte and validates against the real ESO `ClusterSecretStore`
CRD (`helm pull` of the ESO chart 2.15.0, or an unpacked chart in `ESO_CHART_DIR`); the gcpsm render equals the
pre-rework render; the removed shape, provider-shape errors and inline credentials are refused, each paired with
a control and with false-positive controls. To refresh a golden after an intended change, render the matching
`*.values.yaml` and replace the chart version with `CHART_VERSION`.
