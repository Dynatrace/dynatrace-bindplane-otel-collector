# dynatrace exporter e2e test

Tests the `dynatrace` exporter (`dtedgeprocessingexporter`) end to end. The exporter is in both the full and the slim
Collector; CI runs the test against the full build.

The Collector runs the self-monitoring (SFM) config of the Dynatrace Operator
([source](https://github.com/Dynatrace/dynatrace-operator/blob/main/pkg/controllers/dynakube/selfmonitoring/testdata/configmap.yaml))
with the `dynatrace` exporter in place of `otlp_http`, see [config_examples/dynatrace-exporter-self-monitoring.yaml](../../../../config_examples/dynatrace-exporter-self-monitoring.yaml)
for the differences. The test takes the `k8s_attributes` processor out of the pipeline because it
runs the binary outside Kubernetes.

The test sends two delta sums over OTLP/HTTP. One carries the `dt.managed_by=bindplane` data
point attribute, which routes it to the `METRICS/SYSTEM_METRICS` ingest domain; the other goes
to `METRICS/generic`. telemetrygen also sends one log record through the logs pipeline of the
example config. A mock BIRB endpoint decodes the bulks and the test checks:

- the request: path, `Authorization: Bearer <platform token>`, `Dt-Tenant`, `Content-Type`
- the ingest domain and tenant of each IRB
- the metric values and the dimensions set by the Operator's transform processors, and that
  `dt.managed_by` stays a dimension of the SFM metric only
- the log content and its resource attributes in `LOGS/generic`

All test data is synthetic.

## Running

This is a separate Go module because decoding BIRB needs the private
`github.com/Dynatrace/dt-protocols-go` module, so you need access to it.

```sh
make agent
cd internal/testbed/integration/dtedgeprocessing
GOPRIVATE='github.com/Dynatrace/*' go test -v
```

To test the slim build instead, run `make agent DISTRO=slim` and set
`DBDOT_COLLECTOR_BIN=../../../../dist/collector-slim_$(go env GOOS)_$(go env GOARCH)`.
