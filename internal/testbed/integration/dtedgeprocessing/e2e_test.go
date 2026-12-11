// Copyright Dynatrace LLC
// SPDX-License-Identifier: Apache-2.0

// Package dtedgeprocessing tests the dynatrace exporter (dtedgeprocessingexporter) end to end.
// The exporter is in both the full and the slim Collector. The Collector runs the
// self-monitoring (SFM) config of the Dynatrace Operator and exports BIRB bulks to a mock
// endpoint, which decodes them for the assertions. CI runs it against the full build; set
// DBDOT_COLLECTOR_BIN to test another binary.
//
// This is its own Go module because decoding BIRB needs the private dt-protocols-go module,
// which the other e2e tests must not depend on.
package dtedgeprocessing

import (
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"sync"
	"testing"
	"time"

	"github.com/Dynatrace/dt-protocols-go/birb"
	"github.com/Dynatrace/dt-protocols-go/nobex"
	"github.com/open-telemetry/opentelemetry-collector-contrib/cmd/telemetrygen/pkg/logs"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"go.opentelemetry.io/collector/pdata/pcommon"
	"go.opentelemetry.io/collector/pdata/pmetric"

	"github.com/dynatrace/dynatrace-bindplane-otel-collector/internal/testcommon/oteltest"
	"github.com/dynatrace/dynatrace-bindplane-otel-collector/internal/testcommon/testutil"
)

// Test data is synthetic on purpose: no real tenant, endpoint or token may enter this repo.
const (
	tenantUUID    = "abcd1234"
	platformToken = "e2e-synthetic-platform-token"
	clusterName   = "e2e-cluster"
	birbPath      = "/v3/birb"

	sfmMetric     = "e2e.sfm.metric"
	genericMetric = "e2e.generic.metric"
	logBody       = "e2e log line from telemetrygen"
)

// request is what the mock BIRB endpoint received in one request.
type request struct {
	path   string
	header http.Header
	body   []byte
}

// birbEndpoint is a mock of the Dynatrace BIRB ingest endpoint.
type birbEndpoint struct {
	server *httptest.Server

	mu       sync.Mutex
	requests []request
}

func startBirbEndpoint(t *testing.T) *birbEndpoint {
	e := &birbEndpoint{}
	e.server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		e.mu.Lock()
		e.requests = append(e.requests, request{path: r.URL.Path, header: r.Header.Clone(), body: body})
		e.mu.Unlock()
		w.WriteHeader(http.StatusAccepted)
	}))
	t.Cleanup(e.server.Close)
	return e
}

func (e *birbEndpoint) received() []request {
	e.mu.Lock()
	defer e.mu.Unlock()
	return append([]request(nil), e.requests...)
}

// record is a decoded ingest record with the IRB it came from.
type record struct {
	domain birb.IngestDomainType
	tenant string
	// fields holds the string fields of the record payload, the value is in value.
	fields map[string]string
	value  float64
	// otherFields holds the type of each payload field that is neither a string nor
	// summary stats, so a failed value assertion shows how the value was encoded.
	otherFields map[string]nobex.Type
}

// decodeBulk returns the records of all IRBs in a BIRB bulk.
func decodeBulk(data []byte) ([]record, error) {
	bulk, err := birb.ReadBulk(data)
	if err != nil {
		return nil, fmt.Errorf("read bulk: %w", err)
	}
	var records []record
	for _, entry := range bulk.TOC.Entries {
		rs, err := decodeIRB(bulk, entry)
		if err != nil {
			return nil, err
		}
		records = append(records, rs...)
	}
	return records, nil
}

func decodeAll(reqs []request) ([]record, error) {
	var records []record
	for _, req := range reqs {
		rs, err := decodeBulk(req.body)
		if err != nil {
			return nil, err
		}
		records = append(records, rs...)
	}
	return records, nil
}

func decodeIRB(bulk *birb.BulkOfIngestRecordBatch, entry birb.TableOfContentsEntry) ([]record, error) {
	reader, err := bulk.OpenIRBEntry(entry)
	if err != nil {
		return nil, fmt.Errorf("open IRB: %w", err)
	}
	defer func() { _ = reader.Close() }()

	var records []record
	for reader.HasNext() {
		// Every record is a metadata object followed by the payload object. The
		// deserializer reuses one ref per depth, so the metadata must be read first.
		if _, err := reader.Next(); err != nil {
			return nil, fmt.Errorf("read record metadata: %w", err)
		}
		if !reader.HasNext() {
			return nil, errors.New("record without payload")
		}
		payload, err := reader.Next()
		if err != nil {
			return nil, fmt.Errorf("read record payload: %w", err)
		}
		r, err := decodePayload(reader.Metadata, payload)
		if err != nil {
			return nil, err
		}
		records = append(records, r)
	}
	return records, nil
}

func decodePayload(md birb.IngestRecordBatchMetadata, payload *nobex.NxRef) (record, error) {
	if payload.Type() != nobex.TypeObject {
		return record{}, fmt.Errorf("payload is %v, not an object", payload.Type())
	}
	r := record{domain: md.RecordType, tenant: md.Tenant.UUID(), fields: map[string]string{}, otherFields: map[string]nobex.Type{}}
	for it := payload.Object(); it.HasNext(); {
		if err := it.Next(); err != nil {
			return record{}, fmt.Errorf("read payload field: %w", err)
		}
		v := it.Value()
		switch v.Type() {
		case nobex.TypeString:
			r.fields[it.Key()] = v.Str()
		case nobex.TypeSummaryStats:
			_, _, sum, _ := v.SummaryStats()
			r.value = sum
		default:
			r.otherFields[it.Key()] = v.Type()
		}
	}
	return r, nil
}

// metrics returns two delta sums from two senders. Only the SFM one carries the
// dt.managed_by=bindplane data point attribute, which routes it to SYSTEM_METRICS.
// The resource and data point attributes are shaped like the ones the Operator's
// transform processors rewrite.
func metrics() pmetric.Metrics {
	md := pmetric.NewMetrics()
	add := func(service, pod, name string, value int64, sfm bool) {
		rm := md.ResourceMetrics().AppendEmpty()
		res := rm.Resource().Attributes()
		res.PutStr("service.name", service)
		res.PutStr("k8s.replicaset.name", service+"-5d4f7")
		res.PutStr("metadata.dynatrace.com", `{"dt.cost.costcenter":"cc-e2e"}`)

		m := rm.ScopeMetrics().AppendEmpty().Metrics().AppendEmpty()
		m.SetName(name)
		sum := m.SetEmptySum()
		sum.SetIsMonotonic(true)
		sum.SetAggregationTemporality(pmetric.AggregationTemporalityDelta)
		dp := sum.DataPoints().AppendEmpty()
		now := time.Now()
		dp.SetStartTimestamp(pcommon.NewTimestampFromTime(now.Add(-time.Minute)))
		dp.SetTimestamp(pcommon.NewTimestampFromTime(now))
		dp.SetIntValue(value)
		dp.Attributes().PutStr("k8s_pod_name", pod)
		if sfm {
			dp.Attributes().PutStr("dt.managed_by", "bindplane")
		}
	}
	add("sfm-sender", "sfm-pod", sfmMetric, 42, true)
	add("generic-sender", "generic-pod", genericMetric, 7, false)
	return md
}

// isLog reports whether r came from a logs IRB.
func isLog(r record) bool {
	return r.domain == birb.IngestDomainTypeLogsGeneric
}

// sendLogs sends one log record with telemetrygen to the OTLP/HTTP receiver on port.
func sendLogs(t *testing.T, port int) {
	t.Helper()
	cfg := logs.NewConfig()
	cfg.UseHTTP = true
	cfg.Insecure = true
	cfg.CustomEndpoint = "127.0.0.1:" + strconv.Itoa(port)
	cfg.ServiceName = "logs-sender"
	cfg.NumLogs = 1
	cfg.Body = logBody
	require.NoError(t, logs.Start(cfg))
}

// TestE2E_DynatraceExporter_OperatorSelfMonitoringConfig sends an SFM metric, a generic metric and
// a log (generated by telemetrygen) through the Collector and verifies the BIRB requests at
// the mock endpoint: headers, ingest domain, tenant, metric values, the log content and the
// resource attributes set by the Operator's processors.
func TestE2E_DynatraceExporter_OperatorSelfMonitoringConfig(t *testing.T) {
	endpoint := startBirbEndpoint(t)

	tokenFile := filepath.Join(t.TempDir(), "platform-token")
	require.NoError(t, os.WriteFile(tokenFile, []byte(platformToken), 0o600))

	httpPort := testutil.GetAvailablePort(t)
	healthPort := testutil.GetAvailablePort(t)
	cfg := testutil.LoadConfig(t, "../../../../config_examples/dynatrace-exporter-self-monitoring.yaml").
		Replace("http receiver port", func(s string) string { return testutil.ReplaceOtlpHTTPReceiverPort(s, httpPort) }).
		Replace("health_check port", func(s string) string { return testutil.ReplaceHealthCheckPort(s, healthPort) }).
		ReplaceString("/var/lib/dynatrace/secrets/tokens/platform-token", tokenFile).
		// k8s_attributes needs the Kubernetes API, the test runs the binary outside a cluster. It is
		// taken out of the pipeline only, so its config is still validated.
		ReplaceString("                - k8s_attributes\n", "")

	testutil.StartCollector(t, testutil.CollectorParams{
		Name:      "dtedgeprocessing",
		Config:    cfg.String(),
		ReadyPort: httpPort,
		Env: map[string]string{
			"MY_POD_IP":        "127.0.0.1",
			"K8S_CLUSTER_NAME": clusterName,
			"DT_BIRB_ENDPOINT": endpoint.server.URL + birbPath,
		},
	})

	oteltest.ExportMetricsHTTP(t, httpPort, metrics())
	sendLogs(t, httpPort)

	// The sending queue flushes after 10s (flush_timeout of the Operator config).
	// The condition keeps its records local: on timeout its goroutine can still
	// be running, so it must not write a variable the test reads afterwards.
	require.EventuallyWithT(t, func(c *assert.CollectT) {
		records, err := decodeAll(endpoint.received())
		require.NoError(c, err)
		var names []string
		for _, r := range records {
			names = append(names, r.fields["metric.key"])
		}
		assert.Contains(c, names, sfmMetric)
		assert.Contains(c, names, genericMetric)
		assert.True(c, slices.ContainsFunc(records, isLog), "no log record")
	}, time.Minute, time.Second, "the mock BIRB endpoint did not receive the metrics and the log")
	records, err := decodeAll(endpoint.received())
	require.NoError(t, err)

	byName := map[string]record{}
	var logRecords []record
	for _, r := range records {
		if isLog(r) {
			logRecords = append(logRecords, r)
			continue
		}
		name := r.fields["metric.key"]
		if prev, seen := byName[name]; seen {
			assert.Equal(t, prev.domain, r.domain, "metric %s was sent to two ingest domains", name)
		}
		byName[name] = r
	}

	t.Run("request", func(t *testing.T) {
		for _, req := range endpoint.received() {
			assert.Equal(t, birbPath, req.path)
			assert.Equal(t, "Bearer "+platformToken, req.header.Get("Authorization"))
			assert.Equal(t, tenantUUID, req.header.Get("Dt-Tenant"))
			assert.Equal(t, "application/nobex+bulk+irb", req.header.Get("Content-Type"))
		}
	})

	tests := []struct {
		name    string
		domain  birb.IngestDomainType
		service string
		pod     string
		value   float64
		sfm     bool
	}{
		{sfmMetric, birb.IngestDomainTypeMetricsSystemMetrics, "sfm-sender", "sfm-pod", 42, true},
		{genericMetric, birb.IngestDomainTypeMetricsGeneric, "generic-sender", "generic-pod", 7, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			r := byName[tt.name]
			assert.Equal(t, tt.domain, r.domain, "ingest domain")
			assert.Equal(t, tenantUUID, r.tenant)
			assert.InDelta(t, tt.value, r.value, 0, "value (read from the summary stats field); other non-string fields: %v", r.otherFields)

			// The exporter keeps the routing attribute as a dimension.
			if tt.sfm {
				assert.Equal(t, "bindplane", r.fields["dt.managed_by"], "dimension dt.managed_by")
			} else {
				assert.NotContains(t, r.fields, "dt.managed_by")
			}

			// Resource attributes become dimensions, after the Operator's transform processors.
			for k, v := range map[string]string{
				"service.name":       tt.service,
				"k8s.pod.name":       tt.pod,
				"k8s.workload.kind":  "replicaset",
				"k8s.workload.name":  tt.service + "-5d4f7",
				"k8s.cluster.name":   clusterName,
				"dt.cost.costcenter": "cc-e2e",
			} {
				assert.Equal(t, v, r.fields[k], "dimension %s", k)
			}
			for _, k := range []string{"k8s.replicaset.name", "metadata.dynatrace.com"} {
				assert.NotContains(t, r.fields, k, "dimension %s should have been removed by the transform processor", k)
			}
		})
	}
	assert.Len(t, byName, len(tests), "unexpected metrics: %v", byName)

	t.Run("logs", func(t *testing.T) {
		require.NotEmpty(t, logRecords)
		for _, r := range logRecords {
			assert.Equal(t, tenantUUID, r.tenant)
			assert.Equal(t, logBody, r.fields["content"])
			// Resource attributes become record attributes.
			assert.Equal(t, "logs-sender", r.fields["service.name"])
		}
	})
}
