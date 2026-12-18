// Copyright  Dynatrace LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

package hostmetricsshim

import (
	"context"
	"math"
	"slices"
	"testing"
	"time"

	"github.com/shirou/gopsutil/v4/cpu"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"go.opentelemetry.io/collector/component"
	"go.opentelemetry.io/collector/component/componenttest"
	"go.opentelemetry.io/collector/confmap"
	"go.opentelemetry.io/collector/pdata/pcommon"
	"go.opentelemetry.io/collector/pdata/pmetric"
	"go.opentelemetry.io/collector/scraper"
	"go.opentelemetry.io/collector/scraper/scrapertest"
)

// fakeClock is advanced by the tests; the decorators read time only through sources.now.
type fakeClock struct{ t time.Time }

func (c *fakeClock) now() time.Time          { return c.t }
func (c *fakeClock) advance(d time.Duration) { c.t = c.t.Add(d) }

// startScraper creates and starts a decorated scraper, for tests that scrape more than once.
func startScraper(t *testing.T, f scraper.Factory, overrides map[string]any) scraper.Metrics {
	t.Helper()
	cfg := f.CreateDefaultConfig()
	if overrides != nil {
		require.NoError(t, confmap.NewFromStringMap(overrides).Unmarshal(cfg))
	}
	s, err := f.CreateMetrics(context.Background(), scrapertest.NewNopSettings(f.Type()), cfg)
	require.NoError(t, err)
	require.NoError(t, s.Start(context.Background(), componenttest.NewNopHost()))
	t.Cleanup(func() { require.NoError(t, s.Shutdown(context.Background())) })
	return s
}

func enable(names ...string) map[string]any {
	m := map[string]any{}
	for _, n := range names {
		m[n] = map[string]any{"enabled": true}
	}
	return map[string]any{"metrics": m}
}

// gaugeByAttrs maps "<attr1>/<attr2>" to each double point of a gauge or sum.
func doublesByAttrs(t *testing.T, m pmetric.Metric, keys ...string) map[string]float64 {
	t.Helper()
	var dps pmetric.NumberDataPointSlice
	switch m.Type() {
	case pmetric.MetricTypeGauge:
		dps = m.Gauge().DataPoints()
	case pmetric.MetricTypeSum:
		dps = m.Sum().DataPoints()
	default:
		t.Fatalf("unexpected type %v", m.Type())
	}
	out := map[string]float64{}
	for i := 0; i < dps.Len(); i++ {
		k := ""
		for j, key := range keys {
			v, ok := dps.At(i).Attributes().Get(key)
			require.True(t, ok, "data point without %q", key)
			if j > 0 {
				k += "/"
			}
			k += v.Str()
		}
		out[k] = dps.At(i).DoubleValue()
	}
	return out
}

func cpuEmitter(withUtil bool) func() pmetric.Metrics {
	return func() pmetric.Metrics {
		md := pmetric.NewMetrics()
		ms := md.ResourceMetrics().AppendEmpty().ScopeMetrics().AppendEmpty().Metrics()
		m := ms.AppendEmpty()
		m.SetName("system.cpu.time")
		dps := m.SetEmptySum().DataPoints()
		for _, st := range []string{"user", "system", "idle", "interrupt"} {
			dp := dps.AppendEmpty()
			dp.SetStartTimestamp(11)
			dp.SetTimestamp(22)
			dp.SetDoubleValue(1)
			dp.Attributes().PutStr("cpu", "cpu0")
			dp.Attributes().PutStr("state", st)
		}
		if withUtil {
			u := ms.AppendEmpty()
			u.SetName("system.cpu.utilization")
			dp := u.SetEmptyGauge().DataPoints().AppendEmpty()
			dp.SetTimestamp(22)
			dp.Attributes().PutStr("cpu", "cpu0")
			dp.Attributes().PutStr("state", "user")
		}
		return md
	}
}

func TestCPUFrequencyAppendedAfterContribDisablesIt(t *testing.T) {
	src := fakeSources()
	inner := fakeFactory("cpu", map[string]bool{"system.cpu.time": true, "system.cpu.frequency": false},
		[]string{"system.cpu.frequency"}, cpuEmitter(false))
	f := decorateCPU(inner, true, false, src)

	md, _ := scrapeOnce(t, f, enable("system.cpu.frequency"))
	freq := findMetrics(md, "system.cpu.frequency")
	require.Len(t, freq, 1)
	assert.Equal(t, "Hz", freq[0].Unit())
	assert.Equal(t, map[string]float64{"cpu0": 2.5e9, "cpu1": 2.5e9}, doublesByAttrs(t, freq[0], "cpu"))

	md, _ = scrapeOnce(t, f, nil)
	assert.Empty(t, findMetrics(md, "system.cpu.frequency"), "off by default")

	src.cpuInfo = func(context.Context) ([]cpu.InfoStat, error) { return []cpu.InfoStat{{Mhz: 0}}, nil }
	md, _ = scrapeOnce(t, decorateCPU(inner, true, false, src), enable("system.cpu.frequency"))
	assert.Empty(t, findMetrics(md, "system.cpu.frequency"), "no frequency reported, no metric")
}

func TestCPUNiceTimeAndUtilizationAppended(t *testing.T) {
	src := fakeSources()
	nice, total := 3.0, 100.0
	src.cpuTimes = func(context.Context) ([]cpu.TimesStat, error) {
		return []cpu.TimesStat{{CPU: "cpu0", Nice: nice, Idle: total - nice}}, nil
	}
	inner := fakeFactory("cpu", map[string]bool{"system.cpu.time": true, "system.cpu.utilization": false}, nil, cpuEmitter(true))
	s := startScraper(t, decorateCPU(inner, false, true, src), enable("system.cpu.utilization"))

	md, err := s.ScrapeMetrics(context.Background())
	require.NoError(t, err)
	times := findMetrics(md, "system.cpu.time")
	require.Len(t, times, 1)
	assert.Equal(t, 3.0, doublesByAttrs(t, times[0], "cpu", "state")["cpu0/nice"])
	dp := times[0].Sum().DataPoints().At(times[0].Sum().DataPoints().Len() - 1)
	assert.Equal(t, pcommon.Timestamp(11), dp.StartTimestamp(), "contrib's own start time")
	assert.Equal(t, pcommon.Timestamp(22), dp.Timestamp(), "contrib's own timestamp")
	_, ok := doublesByAttrs(t, findMetrics(md, "system.cpu.utilization")[0], "cpu", "state")["cpu0/nice"]
	assert.False(t, ok, "no utilization before a second read")

	nice, total = 5.0, 110.0 // 2 of 10 seconds nice
	md, err = s.ScrapeMetrics(context.Background())
	require.NoError(t, err)
	assert.InDelta(t, 0.2, doublesByAttrs(t, findMetrics(md, "system.cpu.utilization")[0], "cpu", "state")["cpu0/nice"], 1e-9)
	assert.Equal(t, 5.0, doublesByAttrs(t, findMetrics(md, "system.cpu.time")[0], "cpu", "state")["cpu0/nice"])
}

// Contrib's default config leaves out the opt-in cpu attribute, so it aggregates its points per
// state (time summed, utilization averaged); the nice points must take the same shape.
func TestCPUNiceAggregatedLikeContrib(t *testing.T) {
	src := fakeSources()
	n0, n1, total := 3.0, 5.0, 100.0
	src.cpuTimes = func(context.Context) ([]cpu.TimesStat, error) {
		return []cpu.TimesStat{{CPU: "cpu0", Nice: n0, Idle: total - n0}, {CPU: "cpu1", Nice: n1, Idle: total - n1}}, nil
	}
	emit := func() pmetric.Metrics {
		md := cpuEmitter(true)()
		for _, n := range []string{"system.cpu.time", "system.cpu.utilization"} {
			m := findMetrics(md, n)[0]
			var dps pmetric.NumberDataPointSlice
			if m.Type() == pmetric.MetricTypeSum {
				dps = m.Sum().DataPoints()
			} else {
				dps = m.Gauge().DataPoints()
			}
			for i := 0; i < dps.Len(); i++ {
				dps.At(i).Attributes().Remove("cpu")
			}
		}
		return md
	}
	inner := fakeFactory("cpu", map[string]bool{"system.cpu.time": true, "system.cpu.utilization": false}, nil, emit)
	s := startScraper(t, decorateCPU(inner, false, true, src), enable("system.cpu.utilization"))

	md, err := s.ScrapeMetrics(context.Background())
	require.NoError(t, err)
	assert.Equal(t, map[string]float64{"user": 1, "system": 1, "idle": 1, "interrupt": 1, "nice": 8}, doublesByAttrs(t, findMetrics(md, "system.cpu.time")[0], "state"))

	n0, n1, total = 5.0, 6.0, 110.0 // cpu0 2 of 10 s nice, cpu1 1 of 10 s
	md, err = s.ScrapeMetrics(context.Background())
	require.NoError(t, err)
	assert.InDelta(t, 0.15, doublesByAttrs(t, findMetrics(md, "system.cpu.utilization")[0], "state")["nice"], 1e-9)
}

func TestCPUNiceNotDuplicated(t *testing.T) {
	emit := func() pmetric.Metrics {
		md := cpuEmitter(false)()
		dp := findMetrics(md, "system.cpu.time")[0].Sum().DataPoints().AppendEmpty()
		dp.Attributes().PutStr("cpu", "cpu0")
		dp.Attributes().PutStr("state", "nice")
		return md
	}
	inner := fakeFactory("cpu", map[string]bool{"system.cpu.time": true}, nil, emit)
	md, _ := scrapeOnce(t, decorateCPU(inner, false, true, fakeSources()), nil)
	assert.Equal(t, 5, findMetrics(md, "system.cpu.time")[0].Sum().DataPoints().Len())
}

func processEmitter(pid int64) func() pmetric.Metrics {
	return func() pmetric.Metrics {
		md := pmetric.NewMetrics()
		rm := md.ResourceMetrics().AppendEmpty()
		rm.Resource().Attributes().PutInt("process.pid", pid)
		m := rm.ScopeMetrics().AppendEmpty().Metrics().AppendEmpty()
		m.SetName("process.memory.usage")
		m.SetEmptySum().DataPoints().AppendEmpty().SetIntValue(1)
		return md
	}
}

func TestProcessCPUUtilizationAppended(t *testing.T) {
	src := fakeSources()
	clock := &fakeClock{t: time.Unix(5000, 0)}
	src.now = clock.now
	user, system, created := 1.5, 0.5, int64(2000)
	base := src.proc
	src.proc = func(ctx context.Context, pid int32) (procData, error) {
		d, err := base(ctx, pid)
		d.times = &cpu.TimesStat{User: user, System: system}
		d.createTimeMs = created
		return d, err
	}
	inner := fakeFactory("process", map[string]bool{"process.cpu.time": true, "process.cpu.utilization": false}, nil, processEmitter(42))
	s := startScraper(t, decorateProcess(inner, true, false, true, src), enable("process.cpu.utilization"))

	md, err := s.ScrapeMetrics(context.Background())
	require.NoError(t, err)
	assert.Empty(t, findMetrics(md, "process.cpu.utilization"), "no utilization before a second read")

	clock.advance(10 * time.Second)
	user, system = 3.5, 1.5 // 2 s user and 1 s system over 10 s on 2 logical CPUs
	md, err = s.ScrapeMetrics(context.Background())
	require.NoError(t, err)
	util := findMetrics(md, "process.cpu.utilization")
	require.Len(t, util, 1)
	assert.Equal(t, "1", util[0].Unit())
	got := doublesByAttrs(t, util[0], "state")
	assert.InDelta(t, 0.1, got["user"], 1e-9)
	assert.InDelta(t, 0.05, got["system"], 1e-9)

	clock.advance(10 * time.Second)
	created = 9000 // the pid was reused by a new process
	md, err = s.ScrapeMetrics(context.Background())
	require.NoError(t, err)
	assert.Empty(t, findMetrics(md, "process.cpu.utilization"), "a reused pid starts over")
}

func TestProcessCPUUtilizationOffByDefault(t *testing.T) {
	inner := fakeFactory("process", map[string]bool{"process.cpu.time": true, "process.cpu.utilization": false}, nil, processEmitter(42))
	s := startScraper(t, decorateProcess(inner, true, false, true, fakeSources()), nil)
	for range 2 {
		md, err := s.ScrapeMetrics(context.Background())
		require.NoError(t, err)
		assert.Empty(t, findMetrics(md, "process.cpu.utilization"))
	}
}

// pagingEmitter emits contrib's output on the non-Linux UNIX builds: usage per state for device ""
// and utilization divided by a zero total.
func pagingEmitter(usage bool, used, free, cached int64) func() pmetric.Metrics {
	return func() pmetric.Metrics {
		md := pmetric.NewMetrics()
		ms := md.ResourceMetrics().AppendEmpty().ScopeMetrics().AppendEmpty().Metrics()
		vals := map[string]int64{"used": used, "free": free, "cached": cached}
		if usage {
			m := ms.AppendEmpty()
			m.SetName("system.paging.usage")
			udps := m.SetEmptySum().DataPoints()
			for _, st := range []string{"used", "free", "cached"} {
				dp := udps.AppendEmpty()
				dp.SetIntValue(vals[st])
				dp.Attributes().PutStr("device", "")
				dp.Attributes().PutStr("state", st)
			}
		}
		u := ms.AppendEmpty()
		u.SetName("system.paging.utilization")
		dps := u.SetEmptyGauge().DataPoints()
		for _, st := range []string{"used", "free", "cached"} {
			dp := dps.AppendEmpty()
			dp.SetDoubleValue(float64(vals[st]) / 0)
			dp.Attributes().PutStr("device", "")
			dp.Attributes().PutStr("state", st)
		}
		return md
	}
}

func TestPagingUtilizationFromContribUsage(t *testing.T) {
	inner := fakeFactory("paging", map[string]bool{"system.paging.usage": true, "system.paging.utilization": true}, nil,
		pagingEmitter(true, 300, 600, 100))
	md, _ := scrapeOnce(t, decoratePaging(inner, fakeSources()), nil)
	util := findMetrics(md, "system.paging.utilization")
	require.Len(t, util, 1)
	assert.Equal(t, map[string]float64{"/used": 0.3, "/free": 0.6, "/cached": 0.1}, doublesByAttrs(t, util[0], "device", "state"))
}

func TestPagingUtilizationFromSwapWhenUsageDisabled(t *testing.T) {
	inner := fakeFactory("paging", map[string]bool{"system.paging.utilization": true}, nil, pagingEmitter(false, 0, 0, 0))
	md, _ := scrapeOnce(t, decoratePaging(inner, fakeSources()), nil)
	util := findMetrics(md, "system.paging.utilization")
	require.Len(t, util, 1)
	// fakeSources: 1000 total, 250 free, 50 cached, so 700 used.
	assert.Equal(t, map[string]float64{"/used": 0.7, "/free": 0.25, "/cached": 0.05}, doublesByAttrs(t, util[0], "device", "state"))
}

func TestPagingUtilizationDroppedWithoutSwap(t *testing.T) {
	inner := fakeFactory("paging", map[string]bool{"system.paging.usage": true, "system.paging.utilization": true}, nil,
		pagingEmitter(true, 0, 0, 0))
	md, _ := scrapeOnce(t, decoratePaging(inner, fakeSources()), nil)
	assert.Empty(t, findMetrics(md, "system.paging.utilization"), "no swap configured, nothing to divide by")
	assert.Len(t, findMetrics(md, "system.paging.usage"), 1, "contrib's usage stays")
}

func TestPagingUtilizationLeftAloneWhenFinite(t *testing.T) {
	emit := func() pmetric.Metrics {
		md := pagingEmitter(true, 300, 600, 100)()
		dps := findMetrics(md, "system.paging.utilization")[0].Gauge().DataPoints()
		for i := 0; i < dps.Len(); i++ {
			dps.At(i).SetDoubleValue(0.42) // contrib fixed upstream
		}
		return md
	}
	inner := fakeFactory("paging", map[string]bool{"system.paging.usage": true, "system.paging.utilization": true}, nil, emit)
	md, _ := scrapeOnce(t, decoratePaging(inner, fakeSources()), nil)
	for _, v := range doublesByAttrs(t, findMetrics(md, "system.paging.utilization")[0], "device", "state") {
		assert.Equal(t, 0.42, v)
		assert.False(t, math.IsNaN(v))
	}
}

func TestApplySunOSAndPagingWrapping(t *testing.T) {
	savedProcess := slices.Clone(processSupportedPlatforms)
	savedFactories := saveFactories()
	t.Cleanup(func() {
		processSupportedPlatforms = savedProcess
		restoreFactories(savedFactories)
	})
	typ := func(s string) component.Type { return component.MustNewType(s) }

	for _, goos := range []string{"solaris", "illumos"} {
		restoreFactories(savedFactories)
		processSupportedPlatforms = slices.Clone(savedProcess)
		apply(goos, fakeSources())
		assert.Contains(t, processSupportedPlatforms, goos)
		for _, s := range []string{"processes", "process", "paging"} {
			assert.NotSame(t, savedFactories[typ(s)], scraperFactories[typ(s)], "%s on %s", s, goos)
		}
	}
	for _, goos := range []string{"freebsd", "openbsd", "netbsd", "dragonfly", "aix"} {
		restoreFactories(savedFactories)
		apply(goos, fakeSources())
		assert.NotSame(t, savedFactories[typ("paging")], scraperFactories[typ("paging")], goos)
	}
	for _, goos := range []string{"netbsd", "dragonfly"} {
		restoreFactories(savedFactories)
		apply(goos, fakeSources())
		assert.NotSame(t, savedFactories[typ("cpu")], scraperFactories[typ("cpu")], goos)
	}
	restoreFactories(savedFactories)
	processSupportedPlatforms = slices.Clone(savedProcess)
	apply("linux", fakeSources())
	for _, s := range []string{"processes", "process", "paging", "cpu"} {
		assert.Same(t, savedFactories[typ(s)], scraperFactories[typ(s)], "linux must be left alone: %s", s)
	}
}

// Solaris and illumos count no page faults per process (prusage_t pr_minf and pr_majf stay 0), so contrib's
// warn-and-disable stands there rather than reporting zeros.
func TestProcessPagingFaultsLeftDisabled(t *testing.T) {
	inner := fakeFactory("process", map[string]bool{"process.paging.faults": false}, []string{"process.paging.faults"}, processEmitter(42))
	_, cfg := scrapeOnce(t, decorateProcess(inner, true, true, false, fakeSources()), enable("process.paging.faults"))
	assert.False(t, cfg.(*fakeConfig).Metrics["process.paging.faults"].Enabled)
}
