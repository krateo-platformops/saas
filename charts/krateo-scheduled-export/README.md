# krateo-scheduled-export

Scheduled exports. Runs snowplow's `GET /export` on a schedule and uploads each
file to an S3-compatible bucket (AWS S3, Hetzner Object Storage, …). Every run
records a Kubernetes Event on its CronJob.

## How a run works

Each entry of `exports` renders one CronJob and its own **service identity**:

1. **Log in, with no stored token.** The CronJob's ServiceAccount gets a projected
   token bound to authn's audience. It is exchanged at authn
   `POST /serviceaccount/login`, which accepts it because the chart also renders an
   authn **ServiceAccount mapping** (`serviceaccounts.serviceaccount.authn.krateo.io`,
   authn's intra-service allowlist). The identity is the Krateo user
   `scheduled-export-<name>` in group `krateo:services`.
2. **Export as that identity.** snowplow runs `/export` through the same RBAC lane as
   `/call`, so the file holds exactly what that identity may read. The chart grants it
   only what you declare in `read` (one entry per namespace) and, if declared,
   `clusterRead`. Secrets, wildcards and anything other than `get`/`list`/`watch` are
   rejected by the values schema.
3. **Upload only complete results.** A non-200 status, or `X-Export-Truncated: true`
   (the 50,000-row bound), fails the run and uploads nothing.
4. **Upload** with a SigV4-signed `PUT` to `<bucket>/<prefix><name>/<UTC timestamp>.<format>`.
5. **Notify** with an Event on the CronJob: `ExportUploaded` (Normal) or `ExportFailed`
   (Warning), with the object key or the reason. Alerting can pick these up.

Credentials never reach disk, logs, or the process list:
- authn's login response (it carries a client key) is piped straight into jq, and
  only `accessToken` is kept;
- the bearer token and the S3 keys reach curl on stdin (`-K -`);
- the exported file lives in a memory-backed `emptyDir`.

The job uses two official images, both pinned by digest:
- `quay.io/curl/curl`;
- jq from `ghcr.io/jqlang/jq`, which is distroless (no shell). It is mounted read-only
  into the curl container as a Kubernetes **image volume**, which needs Kubernetes
  1.35 or later.

## Sink Secret from External Secrets Operator

By default you create the sink Secret yourself. To have External Secrets Operator (ESO) create it
instead, enable `sink.externalSecret`. The chart then renders an `external-secrets.io/v1`
ExternalSecret whose target is `sink.secretName`, with all five `S3_*` keys. The two credentials
come from the secret store; endpoint, region and bucket are not secrets, so they are plain values.
Nothing is rendered unless `enabled: true`. ESO and a (Cluster)SecretStore must already exist.

```yaml
sink:
  secretName: scheduled-export-s3
  endpoint: https://storage.googleapis.com   # Google Cloud Storage, S3 interoperability
  region: auto
  bucket: example-export-bucket
  externalSecret:
    enabled: true
    refreshInterval: 1h
    secretStoreRef: {name: example-secret-store, kind: ClusterSecretStore}   # or SecretStore
    remoteRefs:                          # one remote key per credential; version, property optional
      accessKey: {key: example-export-access-key}
      secretKey: {key: example-export-secret-key}
```

With `enabled: true`, `endpoint`, `region`, `bucket`, `secretStoreRef` and both `remoteRefs` are
required (the values schema refuses the install otherwise).

### Google Cloud Storage

GCS accepts the exporter's upload as is: `curl --aws-sigv4 aws:amz:auto:s3`, a path-style
`PUT https://storage.googleapis.com/<bucket>/<key>`, signed with an HMAC key of a service account
(`roles/storage.objectCreator` on the bucket is enough, since keys are never overwritten). Use
region `auto`. curl signs a `-T` upload with `x-amz-content-sha256: UNSIGNED-PAYLOAD`
(checked against a local listener), which GCS's SigV4 documentation lists as valid. The exporter
needed no change.

## Configure

```yaml
sink:
  secretName: scheduled-export-s3   # you create it: S3_ENDPOINT, S3_REGION, S3_BUCKET, S3_ACCESS_KEY, S3_SECRET_KEY
  prefix: exports/
exports:
  - name: tag-compliance            # DNS-1123, max 32 characters
    schedule: "0 6 * * *"
    format: csv                     # csv | json | pdf
    target:                         # any /call-resolvable list: a RESTAction or a widget
      apiVersion: templates.krateo.io/v1
      resource: restactions
      name: tg-tag-compliance
      namespace: krateo-system
    path: .status.violations        # optional jq row selector
    columns:                        # optional: fields in order, with header labels
      - {field: policy, header: Policy}
      - {field: resourceName, header: Resource}
    title: Tag compliance           # pdf only
    read:                           # namespaced grants, one entry per namespace
      - rules: [{apiGroups: [templates.krateo.io], resources: [restactions], verbs: [get]}]
    clusterRead:                    # only if the target reads cluster-wide
      - {apiGroups: [wgpolicyk8s.io], resources: [policyreports, clusterpolicyreports], verbs: [list]}
```

Column labels go to `/export` as one repeated `header` parameter per field. They are
the CSV and PDF header row (duplicates allowed). With labels, JSON is an envelope,
`{"columns":[{"field","label"}],"rows":[…]}`; without labels it is a bare array.
Labels and `format: pdf` need snowplow 1.12.62 or later.

Exporting a widget (for example a Table) works the same way:
- `target` is the widget (`resource: tables`);
- `path` maps its `widgetData.dataSource` cells to objects keyed by `valueKey`;
- `columns` comes from the widget's `columns`.

## Requirements

- authn with `/serviceaccount/login` (0.23 or later) and snowplow with `/export`.
- Kubernetes 1.35 or later, for the jq image volume.
- An S3-compatible bucket and the sink Secret.
- **Tenant onboarding:** on platforms still running the legacy `tenant-namespace-on-login`
  policy, each export identity's first login also creates a `tenant-scheduled-export-<name>`
  namespace. The GeneratingPolicy `policies/kyverno/tenant-onboarding.yaml` excludes
  service identities.

## Empty `exports` is refused

The chart fails closed: with no entry in `exports` (including the defaults) `helm template` and
`helm install` stop with "exports is empty, so krateo-scheduled-export would install nothing. List at
least one export, or leave the chart uninstalled." To keep the feature off, do not install the chart.

## Proof

`tests/e2e-kind.sh` runs the real path on kind with authn 0.78.0 and snowplow
1.12.95 (the versions the platform installer pins), an S3-compatible store (rclone) and a RESTAction that lists ConfigMaps in two
namespaces. The export identity may read only one of them. All checks pass:
- the uploaded CSV holds only the granted namespace's rows;
- an `ExportUploaded` Event is recorded;
- a broken target uploads nothing and records `ExportFailed`;
- no token, key or S3 secret appears in the job logs.

CI runs it as the job `chart-e2e-scheduled-export` on every pull request; on a failure the job prints the
pods, Events, and the logs of authn, snowplow, the store and the export Jobs (never Secret contents). To run it by
hand, point `KUBECONFIG` at a disposable kind cluster. `AUTHN_VERSION` and `SNOWPLOW_VERSION` override the
two versions.

`tests/test_render.py` (CI) checks what the chart renders and what the schema rejects.
