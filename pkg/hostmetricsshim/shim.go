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
	"fmt"
	"maps"
	"math"
	"runtime"
	"slices"
	"strings"
	"sync"
	"time"
	_ "unsafe" // for go:linkname

	"github.com/shirou/gopsutil/v4/cpu"
	"github.com/shirou/gopsutil/v4/disk"
	"github.com/shirou/gopsutil/v4/host"
	"github.com/shirou/gopsutil/v4/load"
	"github.com/shirou/gopsutil/v4/mem"
	"github.com/shirou/gopsutil/v4/process"
	"go.opentelemetry.io/collector/component"
	"go.opentelemetry.io/collector/confmap"
	"go.opentelemetry.io/collector/pdata/pcommon"
	"go.opentelemetry.io/collector/pdata/pmetric"
	"go.opentelemetry.io/collector/scraper"

	_ "github.com/open-telemetry/opentelemetry-collector-contrib/receiver/hostmetricsreceiver" // initialized before this package
)

// The receiver's map of scraper factories. Config unmarshalling and scraper creation both read it,
// so a factory swapped in here is the one the receiver uses.
//
//go:linkname scraperFactories github.com/open-telemetry/opentelemetry-collector-contrib/receiver/hostmetricsreceiver.scraperFactories
var scraperFactories map[component.Type]scraper.Factory

//go:linkname systemSupportedOS github.com/open-telemetry/opentelemetry-collector-contrib/receiver/hostmetricsreceiver/internal/scraper/systemscraper.supportedOS
var systemSupportedOS bool

//go:linkname cpuSupportedOS github.com/open-telemetry/opentelemetry-collector-contrib/receiver/hostmetricsreceiver/internal/scraper/cpuscraper.supportedOS
var cpuSupportedOS bool

//go:linkname processSupportedPlatforms github.com/open-telemetry/opentelemetry-collector-contrib/receiver/hostmetricsreceiver/internal/scraper/processscraper.supportedPlatforms
var processSupportedPlatforms []string

func init() {
	apply(runtime.GOOS, gopsutilSources())
}

// sources are the gopsutil reads the decorators make, swappable in tests.
type sources struct {
	bootTime func(context.Context) (uint64, error)
	statuses func(context.Context) ([]string, error)
	misc     func(context.Context) (*load.MiscStat, error)
	usage    func(context.Context, string) (*disk.UsageStat, error)
	proc     func(context.Context, int32) (procData, error)

	cpuTimes    func(context.Context) ([]cpu.TimesStat, error) // per CPU
	cpuInfo     func(context.Context) ([]cpu.InfoStat, error)
	logicalCPUs func(context.Context) (int, error)
	swap        func(context.Context) (*mem.VirtualMemoryStat, error)
	now         func() time.Time
}

type procData struct {
	createTimeMs int64
	times        *cpu.TimesStat
	name         string
	exe          string
	cmdline      string
	ctxSwitches  *process.NumCtxSwitchesStat
}

func gopsutilSources() sources {
	return sources{
		bootTime: host.BootTimeWithContext,
		statuses: func(ctx context.Context) ([]string, error) {
			procs, err := process.ProcessesWithContext(ctx)
			if err != nil {
				return nil, err
			}
			out := make([]string, 0, len(procs))
			for _, p := range procs {
				st, err := p.StatusWithContext(ctx)
				if err != nil || len(st) == 0 {
					continue // the process exited while we read it
				}
				out = append(out, st[0])
			}
			return out, nil
		},
		misc:  load.MiscWithContext,
		usage: disk.UsageWithContext,
		proc: func(ctx context.Context, pid int32) (procData, error) {
			p, err := process.NewProcessWithContext(ctx, pid)
			if err != nil {
				return procData{}, err
			}
			var d procData
			d.createTimeMs, _ = p.CreateTimeWithContext(ctx)
			d.times, _ = p.TimesWithContext(ctx)
			d.name, _ = p.NameWithContext(ctx)
			d.exe, _ = p.ExeWithContext(ctx)
			d.cmdline, _ = p.CmdlineWithContext(ctx)
			d.ctxSwitches, _ = p.NumCtxSwitchesWithContext(ctx)
			return d, nil
		},
		cpuTimes:    func(ctx context.Context) ([]cpu.TimesStat, error) { return cpu.TimesWithContext(ctx, true) },
		cpuInfo:     cpu.InfoWithContext,
		logicalCPUs: func(ctx context.Context) (int, error) { return cpu.CountsWithContext(ctx, true) },
		swap:        mem.VirtualMemoryWithContext,
		now:         time.Now,
	}
}

// apply flips contrib's platform gates and swaps in the decorated factories for goos.
func apply(goos string, src sources) {
	is := func(oses ...string) bool { return slices.Contains(oses, goos) }

	if is("dragonfly", "solaris", "illumos") {
		systemSupportedOS = true // host.BootTime and Uptime: fork on DragonFly, kstat on Solaris and illumos
	}
	if is("dragonfly") {
		cpuSupportedOS = true // host.BootTime from the fork
	}
	if is("openbsd", "netbsd", "dragonfly", "solaris", "illumos") && !slices.Contains(processSupportedPlatforms, goos) {
		processSupportedPlatforms = append(processSupportedPlatforms, goos)
	}

	wrap := func(typ string, f func(scraper.Factory) scraper.Factory) {
		t := component.MustNewType(typ)
		if inner, ok := scraperFactories[t]; ok {
			scraperFactories[t] = f(inner)
		}
	}
	if is("aix") {
		// Contrib disables these on AIX without cgo because upstream gopsutil reads sar percentages
		// there; the fork reads cumulative seconds from libperfstat without cgo.
		wrap("cpu", func(f scraper.Factory) scraper.Factory {
			return restoreToggles(f, "system.cpu.time", "system.cpu.utilization")
		})
	}
	if is("netbsd", "dragonfly") {
		wrap("cpu", func(f scraper.Factory) scraper.Factory { return decorateCPU(f, true, is("dragonfly"), src) })
	}
	sunos := is("solaris", "illumos")
	count := is("netbsd", "dragonfly", "aix") || sunos
	created := is("freebsd", "netbsd", "dragonfly", "aix") || sunos
	if count || created {
		wrap("processes", func(f scraper.Factory) scraper.Factory { return decorateProcesses(f, count, created, src) })
	}
	if is("dragonfly") {
		wrap("filesystem", func(f scraper.Factory) scraper.Factory { return decorateFilesystem(f, src) })
	}
	if is("freebsd", "openbsd", "netbsd", "dragonfly") || sunos {
		cpuAndNames := is("openbsd", "netbsd", "dragonfly") || sunos
		// Solaris and illumos keep prusage_t's page fault counters at 0, so contrib's warn-and-disable stands there.
		wrap("process", func(f scraper.Factory) scraper.Factory { return decorateProcess(f, cpuAndNames, true, !sunos, src) })
	}
	if is("freebsd", "openbsd", "netbsd", "dragonfly", "aix") || sunos {
		wrap("paging", func(f scraper.Factory) scraper.Factory { return decoratePaging(f, src) })
	}
}

func saveFactories() map[component.Type]scraper.Factory { return maps.Clone(scraperFactories) }

func restoreFactories(saved map[component.Type]scraper.Factory) {
	maps.Copy(scraperFactories, saved)
}

// toggles reads metrics::<name>::enabled from contrib's config without importing its internal type.
func toggles(cfg component.Config, names ...string) (map[string]bool, error) {
	cm := confmap.New()
	if err := cm.Marshal(cfg); err != nil {
		return nil, err
	}
	out := make(map[string]bool, len(names))
	for _, n := range names {
		path := "metrics::" + n
		if strings.Contains(n, "::") {
			path = n // a full path, such as resource_attributes::<name>
		}
		v, _ := cm.Get(path + "::enabled").(bool)
		out[n] = v
	}
	return out, nil
}

// scrapeFunc runs after contrib's own scrape and adds to its output.
type scrapeFunc func(ctx context.Context, md pmetric.Metrics, enabled map[string]bool) error

// stateless is for a scrapeFunc that keeps nothing between scrapes, so every scraper can share it.
func stateless(f scrapeFunc) func(component.Config) scrapeFunc {
	return func(component.Config) scrapeFunc { return f }
}

// decorate wraps a contrib factory: the user's toggles for watch are read before contrib's
// warn-and-disable runs, the ones in restore are switched back on after it (contrib builds its
// metrics builder in Start, so it records them itself), and the scrapeFunc newAfter makes from each
// created scraper's config runs on each of its scrapes.
func decorate(inner scraper.Factory, watch, restore []string, newAfter func(component.Config) scrapeFunc) scraper.Factory {
	return scraper.NewFactory(inner.Type(), inner.CreateDefaultConfig,
		scraper.WithMetrics(func(ctx context.Context, set scraper.Settings, cfg component.Config) (scraper.Metrics, error) {
			enabled, err := toggles(cfg, append(slices.Clone(watch), restore...)...)
			if err != nil {
				return nil, err
			}
			in, err := inner.CreateMetrics(ctx, set, cfg)
			if err != nil {
				return nil, err
			}
			back := map[string]any{}
			for _, n := range restore {
				if enabled[n] {
					back[n] = map[string]any{"enabled": true}
				}
			}
			if len(back) > 0 {
				if err := confmap.NewFromStringMap(map[string]any{"metrics": back}).Unmarshal(cfg); err != nil {
					return nil, err
				}
			}
			if newAfter == nil {
				return in, nil
			}
			after := newAfter(cfg)
			return scraper.NewMetrics(func(ctx context.Context) (pmetric.Metrics, error) {
				md, err := in.ScrapeMetrics(ctx)
				if aerr := after(ctx, md, enabled); err == nil {
					err = aerr
				}
				return md, err
			}, scraper.WithStart(in.Start), scraper.WithShutdown(in.Shutdown))
		}, inner.MetricsStability()))
}

func restoreToggles(inner scraper.Factory, names ...string) scraper.Factory {
	return decorate(inner, nil, names, nil)
}

func has(md pmetric.Metrics, name string) bool {
	rms := md.ResourceMetrics()
	for i := 0; i < rms.Len(); i++ {
		sms := rms.At(i).ScopeMetrics()
		for j := 0; j < sms.Len(); j++ {
			ms := sms.At(j).Metrics()
			for k := 0; k < ms.Len(); k++ {
				if ms.At(k).Name() == name {
					return true
				}
			}
		}
	}
	return false
}

// firstScope is where a system scraper's metrics go: contrib's own scope, or a new one if contrib
// emitted nothing.
func firstScope(md pmetric.Metrics, scope string) pmetric.MetricSlice {
	if md.ResourceMetrics().Len() == 0 {
		md.ResourceMetrics().AppendEmpty()
	}
	sms := md.ResourceMetrics().At(0).ScopeMetrics()
	if sms.Len() == 0 {
		sms.AppendEmpty().Scope().SetName(scope)
	}
	return sms.At(0).Metrics()
}

func newSum(ms pmetric.MetricSlice, name, desc, unit string, monotonic bool) pmetric.NumberDataPointSlice {
	m := ms.AppendEmpty()
	m.SetName(name)
	m.SetDescription(desc)
	m.SetUnit(unit)
	s := m.SetEmptySum()
	s.SetIsMonotonic(monotonic)
	s.SetAggregationTemporality(pmetric.AggregationTemporalityCumulative)
	return s.DataPoints()
}

const scopePrefix = "github.com/open-telemetry/opentelemetry-collector-contrib/receiver/hostmetricsreceiver/internal/scraper/"

// gopsutil process status to contrib's status attribute values.
var statusNames = map[string]string{
	process.Running:  "running",
	process.Blocked:  "blocked",
	process.Daemon:   "daemon",
	process.Detached: "detached",
	process.Idle:     "idle",
	process.Lock:     "locked",
	process.Orphan:   "orphan",
	process.Sleep:    "sleeping",
	process.Stop:     "stopped",
	process.System:   "system",
	process.Wait:     "paging",
	process.Zombie:   "zombies",
}

// decorateProcesses appends system.processes.count and system.processes.created where contrib's
// build for this OS omits them (count: NetBSD, DragonFly, AIX; created: FreeBSD, NetBSD, DragonFly,
// AIX). The fork implements process.Processes and Status there, and load.Misc with ProcsCreated.
func decorateProcesses(inner scraper.Factory, count, created bool, src sources) scraper.Factory {
	const countName, createdName = "system.processes.count", "system.processes.created"
	return decorate(inner, []string{countName, createdName}, nil, stateless(func(ctx context.Context, md pmetric.Metrics, enabled map[string]bool) error {
		wantCount := count && enabled[countName] && !has(md, countName)
		wantCreated := created && enabled[createdName] && !has(md, createdName)
		if !wantCount && !wantCreated {
			return nil
		}
		boot, err := src.bootTime(ctx)
		if err != nil {
			return err
		}
		misc, err := src.misc(ctx)
		if err != nil {
			return err
		}
		start, now := pcommon.Timestamp(boot*1e9), pcommon.NewTimestampFromTime(time.Now())
		ms := firstScope(md, scopePrefix+"processesscraper")
		if wantCount {
			statuses, err := src.statuses(ctx)
			if err != nil {
				return err
			}
			byStatus := map[string]int64{}
			for _, st := range statuses {
				name, ok := statusNames[st]
				if !ok {
					name = "unknown"
				}
				byStatus[name]++
			}
			// The process list races with processes starting and exiting; the kernel's counters
			// are one read, so they win for running, blocked and the total.
			byStatus["running"] = int64(misc.ProcsRunning)
			byStatus["blocked"] = int64(misc.ProcsBlocked)
			var known int64
			for _, n := range byStatus {
				known += n
			}
			if total := int64(misc.ProcsTotal); total > known {
				byStatus["unknown"] += total - known
			}
			dps := newSum(ms, countName, "Total number of processes in each state.", "{processes}", false)
			for _, st := range slices.Sorted(maps.Keys(byStatus)) {
				dp := dps.AppendEmpty()
				dp.SetStartTimestamp(start)
				dp.SetTimestamp(now)
				dp.SetIntValue(byStatus[st])
				dp.Attributes().PutStr("status", st)
			}
		}
		if wantCreated {
			dp := newSum(ms, createdName, "Total number of created processes.", "{processes}", true).AppendEmpty()
			dp.SetStartTimestamp(start)
			dp.SetTimestamp(now)
			dp.SetIntValue(int64(misc.ProcsCreated))
		}
		return nil
	}))
}

// decorateFilesystem appends system.filesystem.inodes.usage on DragonFly, where contrib's build
// has no inode metric but the fork's disk.Usage reports inodes. It covers the filesystems in
// contrib's own output, which its include and exclude filters already applied to.
func decorateFilesystem(inner scraper.Factory, src sources) scraper.Factory {
	const name = "system.filesystem.inodes.usage"
	return decorate(inner, []string{name}, nil, stateless(func(ctx context.Context, md pmetric.Metrics, enabled map[string]bool) error {
		if !enabled[name] || has(md, name) {
			return nil
		}
		type fs struct{ device, mode, mountpoint, fstype string }
		var seen []fs
		var ms pmetric.MetricSlice
		rms := md.ResourceMetrics()
		for i := 0; i < rms.Len(); i++ {
			sms := rms.At(i).ScopeMetrics()
			for j := 0; j < sms.Len(); j++ {
				for k := 0; k < sms.At(j).Metrics().Len(); k++ {
					m := sms.At(j).Metrics().At(k)
					if m.Name() != "system.filesystem.usage" || m.Type() != pmetric.MetricTypeSum {
						continue
					}
					ms = sms.At(j).Metrics()
					dps := m.Sum().DataPoints()
					for d := 0; d < dps.Len(); d++ {
						a := dps.At(d).Attributes()
						get := func(k string) string { v, _ := a.Get(k); return v.Str() }
						f := fs{get("device"), get("mode"), get("mountpoint"), get("type")}
						if !slices.Contains(seen, f) {
							seen = append(seen, f)
						}
					}
				}
			}
		}
		if len(seen) == 0 {
			return nil
		}
		now := pcommon.NewTimestampFromTime(time.Now())
		dps := newSum(ms, name, "FileSystem inodes used.", "{inodes}", false)
		for _, f := range seen {
			u, err := src.usage(ctx, f.mountpoint)
			if err != nil {
				continue // unmounted since contrib's read
			}
			for _, st := range []struct {
				state string
				v     uint64
			}{{"used", u.InodesUsed}, {"free", u.InodesFree}} {
				dp := dps.AppendEmpty()
				dp.SetTimestamp(now)
				dp.SetIntValue(clampInt64(st.v))
				a := dp.Attributes()
				a.PutStr("device", f.device)
				a.PutStr("mode", f.mode)
				a.PutStr("mountpoint", f.mountpoint)
				a.PutStr("type", f.fstype)
				a.PutStr("state", st.state)
			}
		}
		return nil
	}))
}

// decorateProcess fills in, per process in contrib's output (keyed on process.pid):
//   - cpuAndNames (OpenBSD, NetBSD, DragonFly, Solaris, illumos): process.cpu.time,
//     process.cpu.utilization and the empty or missing name, path and command resource attributes
//     the user enabled, which contrib's build there leaves as no-ops though the fork reads them.
//     Contrib's include and exclude name filters still see empty names.
//   - ctxSwitches: process.context_switches, which contrib reads per thread on Linux only; the fork
//     reports the process's own counters (rusage on the BSDs, prusage on Solaris and illumos).
//
// With pagingFaults, process.paging.faults is re-enabled after contrib's Linux-only warn-and-disable,
// since contrib's own generic read works with the fork's rusage page faults on the BSDs.
func decorateProcess(inner scraper.Factory, cpuAndNames, ctxSwitches, pagingFaults bool, src sources) scraper.Factory {
	const cpuName, utilName, csName, pfName = "process.cpu.time", "process.cpu.utilization", "process.context_switches", "process.paging.faults"
	const ra = "resource_attributes::"
	names := []string{"process.executable.name", "process.executable.path", "process.command", "process.command_line"}
	watch := []string{cpuName, utilName, csName}
	for _, n := range names {
		watch = append(watch, ra+n)
	}
	var restore []string
	if pagingFaults {
		restore = []string{pfName}
	}
	return decorate(inner, watch, restore, func(component.Config) scrapeFunc {
		// The previous cpu times of each process, for utilization. Keyed on pid, and reset when the
		// pid's create time changes (pid reuse).
		type sample struct {
			createTimeMs int64
			times        cpu.TimesStat
			at           time.Time
		}
		var mu sync.Mutex
		prev := map[int64]sample{}
		return func(ctx context.Context, md pmetric.Metrics, enabled map[string]bool) error {
			wantCPU := cpuAndNames && enabled[cpuName]
			wantUtil := cpuAndNames && enabled[utilName]
			wantCS := ctxSwitches && enabled[csName]
			if !cpuAndNames && !wantCS {
				return nil
			}
			mu.Lock()
			defer mu.Unlock()
			var logical int
			if wantUtil {
				n, err := src.logicalCPUs(ctx)
				if err != nil || n < 1 {
					wantUtil = false
				}
				logical = n
			}
			nowTime := src.now()
			now := pcommon.NewTimestampFromTime(nowTime)
			seen := map[int64]bool{}
			rms := md.ResourceMetrics()
			for i := 0; i < rms.Len(); i++ {
				rm := rms.At(i)
				pidVal, ok := rm.Resource().Attributes().Get("process.pid")
				if !ok {
					continue
				}
				pid := pidVal.Int()
				if pid < 0 || pid > math.MaxInt32 {
					continue
				}
				d, err := src.proc(ctx, int32(pid))
				if err != nil {
					continue // the process exited since contrib's read
				}
				if cpuAndNames {
					attrs := rm.Resource().Attributes()
					for k, v := range map[string]string{
						"process.executable.name": d.name,
						"process.executable.path": d.exe,
						"process.command":         d.cmdline,
						"process.command_line":    d.cmdline,
					} {
						if cur, ok := attrs.Get(k); enabled[ra+k] && (!ok || cur.Str() == "") && v != "" {
							attrs.PutStr(k, v)
						}
					}
				}
				if rm.ScopeMetrics().Len() == 0 {
					rm.ScopeMetrics().AppendEmpty().Scope().SetName(scopePrefix + "processscraper")
				}
				ms := rm.ScopeMetrics().At(0).Metrics()
				var start pcommon.Timestamp
				if d.createTimeMs > 0 {
					start = pcommon.NewTimestampFromTime(time.UnixMilli(d.createTimeMs))
				}
				if wantCPU && d.times != nil && !rmHas(rm, cpuName) {
					dps := newSum(ms, cpuName, "Total CPU seconds broken down by different states.", "s", true)
					for _, st := range []struct {
						state string
						v     float64
					}{{"user", d.times.User}, {"system", d.times.System}} {
						dp := dps.AppendEmpty()
						dp.SetStartTimestamp(start)
						dp.SetTimestamp(now)
						dp.SetDoubleValue(st.v)
						dp.Attributes().PutStr("state", st.state)
					}
				}
				if wantUtil && d.times != nil {
					seen[pid] = true
					last, ok := prev[pid]
					prev[pid] = sample{createTimeMs: d.createTimeMs, times: *d.times, at: nowTime}
					elapsed := nowTime.Sub(last.at).Seconds()
					if ok && last.createTimeMs == d.createTimeMs && elapsed > 0 && !rmHas(rm, utilName) {
						dps := newGauge(ms, utilName, "Percentage of total CPU time used by the process since last scrape, expressed as a value between 0 and 1.", "1")
						for _, st := range []struct {
							state     string
							cur, last float64
						}{{"user", d.times.User, last.times.User}, {"system", d.times.System, last.times.System}} {
							dp := dps.AppendEmpty()
							dp.SetTimestamp(now)
							dp.SetDoubleValue((st.cur - st.last) / elapsed / float64(logical))
							dp.Attributes().PutStr("state", st.state)
						}
					}
				}
				if wantCS && d.ctxSwitches != nil && !rmHas(rm, csName) {
					dps := newSum(ms, csName, "Number of times the process has been context switched.", "{count}", true)
					for _, st := range []struct {
						kind string
						v    int64
					}{{"involuntary", d.ctxSwitches.Involuntary}, {"voluntary", d.ctxSwitches.Voluntary}} {
						dp := dps.AppendEmpty()
						dp.SetStartTimestamp(start)
						dp.SetTimestamp(now)
						dp.SetIntValue(st.v)
						dp.Attributes().PutStr("type", st.kind)
					}
				}
			}
			for pid := range prev {
				if !seen[pid] {
					delete(prev, pid)
				}
			}
			return nil
		}
	})
}

// decorateCPU fills in what contrib's cpu scraper build for this OS leaves out:
//   - freq (NetBSD, DragonFly): system.cpu.frequency, which contrib reports only where upstream
//     gopsutil's cpu.Info has a clock rate. The fork reads machdep.tsc_freq (NetBSD x86) and
//     hw.clockrate (DragonFly). Like contrib on FreeBSD and OpenBSD, every logical CPU gets the
//     one system rate.
//   - nice (DragonFly): the nice state of system.cpu.time and system.cpu.utilization, which the
//     fork reads from kern.cp_time but contrib's DragonFly build does not record.
func decorateCPU(inner scraper.Factory, freq, nice bool, src sources) scraper.Factory {
	const timeName, utilName, freqName = "system.cpu.time", "system.cpu.utilization", "system.cpu.frequency"
	return decorate(inner, []string{timeName, utilName, freqName}, nil, func(cfg component.Config) scrapeFunc {
		// Contrib leaves out the opt-in cpu attribute by default and aggregates its points per state;
		// the nice points follow the same strategy whenever contrib's points carry no cpu attribute.
		timeAgg := configString(cfg, "metrics::"+timeName+"::aggregation_strategy", "sum")
		utilAgg := configString(cfg, "metrics::"+utilName+"::aggregation_strategy", "avg")
		var mu sync.Mutex
		var prev map[string]cpu.TimesStat
		return func(ctx context.Context, md pmetric.Metrics, enabled map[string]bool) error {
			if freq && enabled[freqName] && !has(md, freqName) {
				if err := appendCPUFrequency(ctx, md, src); err != nil {
					return err
				}
			}
			if !nice || (!enabled[timeName] && !enabled[utilName]) {
				return nil
			}
			times, err := src.cpuTimes(ctx)
			if err != nil {
				return err
			}
			mu.Lock()
			last := prev
			prev = make(map[string]cpu.TimesStat, len(times))
			for _, t := range times {
				prev[t.CPU] = t
			}
			mu.Unlock()
			if m, ok := findMetric(md, timeName); ok && m.Type() == pmetric.MetricTypeSum && !hasState(m.Sum().DataPoints(), "nice") {
				appendNice(m.Sum().DataPoints(), times, timeAgg, func(t cpu.TimesStat) (float64, bool) { return t.Nice, true })
			}
			if m, ok := findMetric(md, utilName); ok && last != nil && m.Type() == pmetric.MetricTypeGauge && !hasState(m.Gauge().DataPoints(), "nice") {
				appendNice(m.Gauge().DataPoints(), times, utilAgg, func(t cpu.TimesStat) (float64, bool) {
					p, ok := last[t.CPU]
					elapsed := t.Total() - p.Total()
					if !ok || elapsed <= 0 {
						return 0, false
					}
					return (t.Nice - p.Nice) / elapsed, true
				})
			}
			return nil
		}
	})
}

func appendCPUFrequency(ctx context.Context, md pmetric.Metrics, src sources) error {
	info, err := src.cpuInfo(ctx)
	if err != nil {
		return err
	}
	if len(info) == 0 || info[0].Mhz <= 0 {
		return nil // no clock rate on this host
	}
	logical, err := src.logicalCPUs(ctx)
	if err != nil {
		return err
	}
	now := pcommon.NewTimestampFromTime(src.now())
	dps := newGauge(firstScope(md, scopePrefix+"cpuscraper"), "system.cpu.frequency", "Current frequency of the CPU core in Hz.", "Hz")
	for i := range logical {
		dp := dps.AppendEmpty()
		dp.SetTimestamp(now)
		dp.SetDoubleValue(info[0].Mhz * 1e6)
		dp.Attributes().PutStr("cpu", fmt.Sprintf("cpu%d", i))
	}
	return nil
}

// appendNice adds the nice points, with the timestamps of contrib's own points: one per CPU when
// contrib's points carry the cpu attribute, otherwise one aggregated with strategy (sum, avg, min,
// max), as contrib aggregates its own.
func appendNice(dps pmetric.NumberDataPointSlice, times []cpu.TimesStat, strategy string, value func(cpu.TimesStat) (float64, bool)) {
	if dps.Len() == 0 {
		return
	}
	first := dps.At(0)
	startTs, ts := first.StartTimestamp(), first.Timestamp()
	add := func(v float64, cpuName string) {
		dp := dps.AppendEmpty()
		dp.SetStartTimestamp(startTs)
		dp.SetTimestamp(ts)
		dp.SetDoubleValue(v)
		if cpuName != "" {
			dp.Attributes().PutStr("cpu", cpuName)
		}
		dp.Attributes().PutStr("state", "nice")
	}
	_, perCPU := first.Attributes().Get("cpu")
	var vals []float64
	for _, t := range times {
		v, ok := value(t)
		if !ok {
			continue
		}
		if perCPU {
			add(v, t.CPU)
			continue
		}
		vals = append(vals, v)
	}
	if perCPU || len(vals) == 0 {
		return
	}
	agg := vals[0]
	for _, v := range vals[1:] {
		switch strategy {
		case "min":
			agg = math.Min(agg, v)
		case "max":
			agg = math.Max(agg, v)
		default: // sum and avg
			agg += v
		}
	}
	if strategy == "avg" {
		agg /= float64(len(vals))
	}
	add(agg, "")
}

// configString reads a string setting from contrib's config, or returns def.
func configString(cfg component.Config, path, def string) string {
	cm := confmap.New()
	if err := cm.Marshal(cfg); err != nil {
		return def
	}
	if v, ok := cm.Get(path).(string); ok && v != "" {
		return v
	}
	return def
}

func hasState(dps pmetric.NumberDataPointSlice, state string) bool {
	for i := 0; i < dps.Len(); i++ {
		if v, ok := dps.At(i).Attributes().Get("state"); ok && v.Str() == state {
			return true
		}
	}
	return false
}

// decoratePaging repairs system.paging.utilization where contrib divides by a swap total it never
// read: its non-Linux, non-Windows build leaves the total at zero, so every point is +Inf or NaN.
// The values are recomputed from contrib's own system.paging.usage points of the same scrape, or,
// when the user turned usage off, from the fork's swap totals. With no swap configured the metric
// is dropped, since there is nothing to divide by. Points that are already finite are left alone,
// so a contrib with the fix turns this into a no-op.
func decoratePaging(inner scraper.Factory, src sources) scraper.Factory {
	const usageName, utilName = "system.paging.usage", "system.paging.utilization"
	return decorate(inner, nil, nil, stateless(func(ctx context.Context, md pmetric.Metrics, _ map[string]bool) error {
		util, ok := findMetric(md, utilName)
		if !ok || util.Type() != pmetric.MetricTypeGauge {
			return nil
		}
		dps := util.Gauge().DataPoints()
		finite := true
		for i := 0; i < dps.Len(); i++ {
			if v := dps.At(i).DoubleValue(); math.IsNaN(v) || math.IsInf(v, 0) {
				finite = false
			}
		}
		if finite {
			return nil
		}
		attr := func(a pcommon.Map, k string) string { v, _ := a.Get(k); return v.Str() }
		byDevice := map[string]map[string]float64{}
		if usage, ok := findMetric(md, usageName); ok && usage.Type() == pmetric.MetricTypeSum {
			udps := usage.Sum().DataPoints()
			for i := 0; i < udps.Len(); i++ {
				a := udps.At(i).Attributes()
				dev := attr(a, "device")
				if byDevice[dev] == nil {
					byDevice[dev] = map[string]float64{}
				}
				byDevice[dev][attr(a, "state")] = float64(udps.At(i).IntValue())
			}
		}
		var readErr error
		dps.RemoveIf(func(dp pmetric.NumberDataPoint) bool {
			dev := attr(dp.Attributes(), "device")
			states, ok := byDevice[dev]
			if !ok {
				if readErr != nil {
					return false
				}
				vm, err := src.swap(ctx)
				if err != nil {
					readErr = err
					return false
				}
				used := uint64(0)
				if vm.SwapTotal > vm.SwapFree+vm.SwapCached {
					used = vm.SwapTotal - vm.SwapFree - vm.SwapCached
				}
				states = map[string]float64{"used": float64(used), "free": float64(vm.SwapFree), "cached": float64(vm.SwapCached)}
				byDevice[dev] = states
			}
			var total float64
			for _, v := range states {
				total += v
			}
			if total <= 0 {
				return true
			}
			dp.SetDoubleValue(states[attr(dp.Attributes(), "state")] / total)
			return false
		})
		if dps.Len() == 0 {
			removeMetric(md, utilName)
		}
		return readErr
	}))
}

func findMetric(md pmetric.Metrics, name string) (pmetric.Metric, bool) {
	rms := md.ResourceMetrics()
	for i := 0; i < rms.Len(); i++ {
		sms := rms.At(i).ScopeMetrics()
		for j := 0; j < sms.Len(); j++ {
			ms := sms.At(j).Metrics()
			for k := 0; k < ms.Len(); k++ {
				if ms.At(k).Name() == name {
					return ms.At(k), true
				}
			}
		}
	}
	return pmetric.Metric{}, false
}

func removeMetric(md pmetric.Metrics, name string) {
	rms := md.ResourceMetrics()
	for i := 0; i < rms.Len(); i++ {
		sms := rms.At(i).ScopeMetrics()
		for j := 0; j < sms.Len(); j++ {
			sms.At(j).Metrics().RemoveIf(func(m pmetric.Metric) bool { return m.Name() == name })
		}
	}
}

func newGauge(ms pmetric.MetricSlice, name, desc, unit string) pmetric.NumberDataPointSlice {
	m := ms.AppendEmpty()
	m.SetName(name)
	m.SetDescription(desc)
	m.SetUnit(unit)
	return m.SetEmptyGauge().DataPoints()
}

func rmHas(rm pmetric.ResourceMetrics, name string) bool {
	md := pmetric.NewMetrics()
	rm.CopyTo(md.ResourceMetrics().AppendEmpty())
	return has(md, name)
}

func clampInt64(v uint64) int64 {
	if v > math.MaxInt64 {
		return math.MaxInt64
	}
	return int64(v)
}
