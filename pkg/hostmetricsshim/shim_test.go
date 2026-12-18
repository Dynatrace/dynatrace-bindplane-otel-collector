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
	"slices"
	"testing"
	"time"

	"github.com/shirou/gopsutil/v4/cpu"
	"github.com/shirou/gopsutil/v4/disk"
	"github.com/shirou/gopsutil/v4/load"
	"github.com/shirou/gopsutil/v4/mem"
	"github.com/shirou/gopsutil/v4/process"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"go.opentelemetry.io/collector/component"
	"go.opentelemetry.io/collector/component/componenttest"
	"go.opentelemetry.io/collector/confmap"
	"go.opentelemetry.io/collector/consumer/consumertest"
	"go.opentelemetry.io/collector/pdata/pcommon"
	"go.opentelemetry.io/collector/pdata/pmetric"
	"go.opentelemetry.io/collector/receiver/receivertest"
	"go.opentelemetry.io/collector/scraper"
	"go.opentelemetry.io/collector/scraper/scrapertest"

	hm "github.com/open-telemetry/opentelemetry-collector-contrib/receiver/hostmetricsreceiver"
)

// fakeConfig has the shape of contrib's scraper configs that the shim reads: metrics::<name>::enabled.
type fakeConfig struct {
	Metrics            map[string]fakeToggle `mapstructure:"metrics"`
	ResourceAttributes map[string]fakeToggle `mapstructure:"resource_attributes"`
}

type fakeToggle struct {
	Enabled bool `mapstructure:"enabled"`
}

// fakeFactory stands in for a contrib scraper factory. Like contrib's warn-and-disable, it turns
// off the metrics in disable at create time, and it emits emit from its scrape.
func fakeFactory(typ string, defaults map[string]bool, disable []string, emit func() pmetric.Metrics) scraper.Factory {
	t := component.MustNewType(typ)
	return scraper.NewFactory(t, func() component.Config {
		c := &fakeConfig{Metrics: map[string]fakeToggle{}}
		for k, v := range defaults {
			c.Metrics[k] = fakeToggle{Enabled: v}
		}
		return c
	}, scraper.WithMetrics(func(_ context.Context, _ scraper.Settings, cfg component.Config) (scraper.Metrics, error) {
		c := cfg.(*fakeConfig)
		for _, name := range disable {
			c.Metrics[name] = fakeToggle{Enabled: false}
		}
		return scraper.NewMetrics(func(context.Context) (pmetric.Metrics, error) { return emit(), nil })
	}, component.StabilityLevelDevelopment))
}

func fakeSources() sources {
	return sources{
		bootTime: func(context.Context) (uint64, error) { return 1000, nil },
		statuses: func(context.Context) ([]string, error) {
			return []string{process.Sleep, process.Sleep, process.Zombie, process.Running, "?"}, nil
		},
		misc: func(context.Context) (*load.MiscStat, error) {
			return &load.MiscStat{ProcsTotal: 7, ProcsRunning: 2, ProcsBlocked: 1, ProcsCreated: 1234}, nil
		},
		usage: func(_ context.Context, path string) (*disk.UsageStat, error) {
			return &disk.UsageStat{Path: path, InodesUsed: 5, InodesFree: 7}, nil
		},
		proc: func(context.Context, int32) (procData, error) {
			return procData{
				createTimeMs: 2000,
				times:        &cpu.TimesStat{User: 1.5, System: 0.5},
				name:         "sshd",
				exe:          "/usr/sbin/sshd",
				cmdline:      "/usr/sbin/sshd -D",
				ctxSwitches:  &process.NumCtxSwitchesStat{Voluntary: 10, Involuntary: 3},
			}, nil
		},
		cpuTimes: func(context.Context) ([]cpu.TimesStat, error) {
			return []cpu.TimesStat{{CPU: "cpu0", Nice: 3}}, nil
		},
		cpuInfo:     func(context.Context) ([]cpu.InfoStat, error) { return []cpu.InfoStat{{Mhz: 2500}}, nil },
		logicalCPUs: func(context.Context) (int, error) { return 2, nil },
		swap: func(context.Context) (*mem.VirtualMemoryStat, error) {
			return &mem.VirtualMemoryStat{SwapTotal: 1000, SwapFree: 250, SwapCached: 50}, nil
		},
		now: time.Now,
	}
}

func scrapeOnce(t *testing.T, f scraper.Factory, overrides map[string]any) (pmetric.Metrics, component.Config) {
	t.Helper()
	cfg := f.CreateDefaultConfig()
	if overrides != nil {
		require.NoError(t, confmap.NewFromStringMap(overrides).Unmarshal(cfg))
	}
	s, err := f.CreateMetrics(context.Background(), scrapertest.NewNopSettings(f.Type()), cfg)
	require.NoError(t, err)
	require.NoError(t, s.Start(context.Background(), componenttest.NewNopHost()))
	defer func() { require.NoError(t, s.Shutdown(context.Background())) }()
	md, err := s.ScrapeMetrics(context.Background())
	require.NoError(t, err)
	return md, cfg
}

func findMetrics(md pmetric.Metrics, name string) []pmetric.Metric {
	var out []pmetric.Metric
	for i := 0; i < md.ResourceMetrics().Len(); i++ {
		sms := md.ResourceMetrics().At(i).ScopeMetrics()
		for j := 0; j < sms.Len(); j++ {
			for k := 0; k < sms.At(j).Metrics().Len(); k++ {
				if m := sms.At(j).Metrics().At(k); m.Name() == name {
					out = append(out, m)
				}
			}
		}
	}
	return out
}

func sumByAttr(t *testing.T, m pmetric.Metric, key string) map[string]int64 {
	t.Helper()
	out := map[string]int64{}
	dps := m.Sum().DataPoints()
	for i := 0; i < dps.Len(); i++ {
		v, ok := dps.At(i).Attributes().Get(key)
		require.True(t, ok, "data point without %q", key)
		out[v.Str()] = dps.At(i).IntValue()
	}
	return out
}

func TestApplyFlipsPlatformGates(t *testing.T) {
	savedSystem, savedCPU, savedProcess := systemSupportedOS, cpuSupportedOS, slices.Clone(processSupportedPlatforms)
	savedFactories := saveFactories()
	t.Cleanup(func() {
		systemSupportedOS, cpuSupportedOS, processSupportedPlatforms = savedSystem, savedCPU, savedProcess
		restoreFactories(savedFactories)
	})

	systemSupportedOS, cpuSupportedOS = false, false
	processSupportedPlatforms = slices.DeleteFunc(slices.Clone(savedProcess), func(s string) bool { return s == "dragonfly" })
	apply("dragonfly", fakeSources())
	assert.True(t, systemSupportedOS)
	assert.True(t, cpuSupportedOS)
	assert.Contains(t, processSupportedPlatforms, "dragonfly")

	for _, goos := range []string{"solaris", "illumos"} {
		systemSupportedOS = false
		apply(goos, fakeSources())
		assert.True(t, systemSupportedOS, goos)
	}

	systemSupportedOS, cpuSupportedOS = false, false
	processSupportedPlatforms = slices.Clone(savedProcess)
	apply("linux", fakeSources())
	assert.False(t, systemSupportedOS, "linux must be left alone")
	assert.False(t, cpuSupportedOS, "linux must be left alone")
	assert.Equal(t, savedProcess, processSupportedPlatforms)
}

func TestProcessesAppendedWhenContribOmitsThem(t *testing.T) {
	inner := fakeFactory("processes", map[string]bool{"system.processes.count": true, "system.processes.created": true},
		[]string{"system.processes.count", "system.processes.created"}, pmetric.NewMetrics)
	f := decorateProcesses(inner, true, true, fakeSources())

	md, _ := scrapeOnce(t, f, nil)

	counts := findMetrics(md, "system.processes.count")
	require.Len(t, counts, 1)
	assert.False(t, counts[0].Sum().IsMonotonic())
	assert.Equal(t, "{processes}", counts[0].Unit())
	// 2 sleeping and 1 zombie from the process list; running and blocked from the kernel counters;
	// the unknown "?" status plus the processes the list missed (7 total - 6 known = 1) are unknown.
	assert.Equal(t, map[string]int64{"sleeping": 2, "zombies": 1, "running": 2, "blocked": 1, "unknown": 1}, sumByAttr(t, counts[0], "status"))
	assert.Equal(t, pcommon.Timestamp(1000*1e9), counts[0].Sum().DataPoints().At(0).StartTimestamp())

	created := findMetrics(md, "system.processes.created")
	require.Len(t, created, 1)
	assert.True(t, created[0].Sum().IsMonotonic())
	assert.Equal(t, int64(1234), created[0].Sum().DataPoints().At(0).IntValue())
}

func TestProcessesNotDuplicatedAndUserTogglesHonored(t *testing.T) {
	emitCount := func() pmetric.Metrics {
		md := pmetric.NewMetrics()
		m := md.ResourceMetrics().AppendEmpty().ScopeMetrics().AppendEmpty().Metrics().AppendEmpty()
		m.SetName("system.processes.count")
		m.SetEmptySum().DataPoints().AppendEmpty().SetIntValue(42)
		return md
	}
	inner := fakeFactory("processes", map[string]bool{"system.processes.count": true, "system.processes.created": true},
		[]string{"system.processes.created"}, emitCount)
	f := decorateProcesses(inner, true, true, fakeSources())

	md, _ := scrapeOnce(t, f, map[string]any{"metrics": map[string]any{"system.processes.created": map[string]any{"enabled": false}}})

	counts := findMetrics(md, "system.processes.count")
	require.Len(t, counts, 1, "contrib's own count must not be duplicated")
	assert.Equal(t, int64(42), counts[0].Sum().DataPoints().At(0).IntValue())
	assert.Empty(t, findMetrics(md, "system.processes.created"), "disabled by the user")
}

func TestToggleRestoredAfterContribDisablesIt(t *testing.T) {
	inner := fakeFactory("cpu", map[string]bool{"system.cpu.time": true, "system.cpu.utilization": false},
		[]string{"system.cpu.time", "system.cpu.utilization"}, pmetric.NewMetrics)
	f := restoreToggles(inner, "system.cpu.time", "system.cpu.utilization")

	_, cfg := scrapeOnce(t, f, nil)

	c := cfg.(*fakeConfig)
	assert.True(t, c.Metrics["system.cpu.time"].Enabled, "re-enabled after contrib disabled it")
	assert.False(t, c.Metrics["system.cpu.utilization"].Enabled, "off by default, so it stays off")
}

func TestFilesystemInodesAppendedPerMountpoint(t *testing.T) {
	emitUsage := func() pmetric.Metrics {
		md := pmetric.NewMetrics()
		m := md.ResourceMetrics().AppendEmpty().ScopeMetrics().AppendEmpty().Metrics().AppendEmpty()
		m.SetName("system.filesystem.usage")
		dps := m.SetEmptySum().DataPoints()
		for _, state := range []string{"used", "free"} {
			dp := dps.AppendEmpty()
			dp.Attributes().PutStr("device", "/dev/ad0s1a")
			dp.Attributes().PutStr("mode", "rw")
			dp.Attributes().PutStr("mountpoint", "/")
			dp.Attributes().PutStr("type", "hammer2")
			dp.Attributes().PutStr("state", state)
		}
		return md
	}
	inner := fakeFactory("filesystem", map[string]bool{"system.filesystem.inodes.usage": true}, nil, emitUsage)
	f := decorateFilesystem(inner, fakeSources())

	md, _ := scrapeOnce(t, f, nil)

	inodes := findMetrics(md, "system.filesystem.inodes.usage")
	require.Len(t, inodes, 1)
	assert.Equal(t, "{inodes}", inodes[0].Unit())
	assert.Equal(t, map[string]int64{"used": 5, "free": 7}, sumByAttr(t, inodes[0], "state"))
	mp, _ := inodes[0].Sum().DataPoints().At(0).Attributes().Get("mountpoint")
	assert.Equal(t, "/", mp.Str())
}

func TestProcessCPUTimeNamesAndContextSwitchesAppended(t *testing.T) {
	emitProcess := func() pmetric.Metrics {
		md := pmetric.NewMetrics()
		rm := md.ResourceMetrics().AppendEmpty()
		rm.Resource().Attributes().PutInt("process.pid", 42)
		rm.Resource().Attributes().PutStr("process.executable.name", "")
		m := rm.ScopeMetrics().AppendEmpty().Metrics().AppendEmpty()
		m.SetName("process.memory.usage")
		m.SetEmptySum().DataPoints().AppendEmpty().SetIntValue(1)
		return md
	}
	inner := fakeFactory("process", map[string]bool{"process.cpu.time": true, "process.context_switches": false, "process.paging.faults": false},
		[]string{"process.context_switches", "process.paging.faults"}, emitProcess)
	f := decorateProcess(inner, true, true, true, fakeSources())

	md, cfg := scrapeOnce(t, f, map[string]any{
		"metrics": map[string]any{
			"process.context_switches": map[string]any{"enabled": true},
			"process.paging.faults":    map[string]any{"enabled": true},
		},
		"resource_attributes": map[string]any{
			"process.executable.name": map[string]any{"enabled": true},
			"process.command_line":    map[string]any{"enabled": true},
			"process.command":         map[string]any{"enabled": false},
		},
	})

	rm := md.ResourceMetrics().At(0)
	name, _ := rm.Resource().Attributes().Get("process.executable.name")
	assert.Equal(t, "sshd", name.Str())
	cmd, _ := rm.Resource().Attributes().Get("process.command_line")
	assert.Equal(t, "/usr/sbin/sshd -D", cmd.Str())
	_, ok := rm.Resource().Attributes().Get("process.command")
	assert.False(t, ok, "disabled by the user")

	cpuTime := findMetrics(md, "process.cpu.time")
	require.Len(t, cpuTime, 1)
	dps := cpuTime[0].Sum().DataPoints()
	got := map[string]float64{}
	for i := 0; i < dps.Len(); i++ {
		st, _ := dps.At(i).Attributes().Get("state")
		got[st.Str()] = dps.At(i).DoubleValue()
		assert.Equal(t, pcommon.Timestamp(2000*1e6), dps.At(i).StartTimestamp())
	}
	assert.Equal(t, map[string]float64{"user": 1.5, "system": 0.5}, got)

	cs := findMetrics(md, "process.context_switches")
	require.Len(t, cs, 1)
	assert.Equal(t, map[string]int64{"voluntary": 10, "involuntary": 3}, sumByAttr(t, cs[0], "type"))

	assert.True(t, cfg.(*fakeConfig).Metrics["process.paging.faults"].Enabled, "contrib reads page faults itself once re-enabled")
}

// The decorators wrap contrib's real factories in the receiver's own map, and the receiver keeps
// emitting contrib's metrics through them.
func TestDecoratedContribFactoryInReceiver(t *testing.T) {
	saved := saveFactories()
	t.Cleanup(func() { restoreFactories(saved) })
	typ := component.MustNewType("processes")
	scraperFactories[typ] = decorateProcesses(scraperFactories[typ], true, true, fakeSources())

	f := hm.NewFactory()
	cfg := f.CreateDefaultConfig()
	require.NoError(t, confmap.NewFromStringMap(map[string]any{
		"collection_interval": "100ms",
		"scrapers":            map[string]any{"processes": map[string]any{}},
	}).Unmarshal(cfg))
	sink := new(consumertest.MetricsSink)
	r, err := f.CreateMetrics(context.Background(), receivertest.NewNopSettings(f.Type()), cfg, sink)
	require.NoError(t, err)
	require.NoError(t, r.Start(context.Background(), componenttest.NewNopHost()))
	defer func() { require.NoError(t, r.Shutdown(context.Background())) }()

	require.Eventually(t, func() bool {
		for _, md := range sink.AllMetrics() {
			// On Linux contrib reports both itself, so the shim must add nothing.
			if len(findMetrics(md, "system.processes.count")) == 1 && len(findMetrics(md, "system.processes.created")) == 1 {
				return true
			}
		}
		return false
	}, 5*time.Second, 50*time.Millisecond)
}
