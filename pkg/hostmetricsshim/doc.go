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

// Package hostmetricsshim is a wrapper over contrib's host metrics receiver for the UNIX builds
// (FreeBSD, OpenBSD, NetBSD, DragonFly, Solaris, illumos, AIX).
//
// The Bindplane gopsutil fork reports host data that contrib, even with our open upstream PRs,
// still gates off or never reads on these systems. This package fills those gaps without copying
// or patching contrib: through go:linkname it flips contrib's platform gates (system scraper on
// DragonFly, Solaris and illumos; cpu scraper on DragonFly; process scraper on OpenBSD, NetBSD,
// DragonFly, Solaris and illumos) and replaces entries of the receiver's scraper factory map with
// decorators that call contrib's own factory and scraper, then re-enable metrics contrib disabled,
// append the metrics it omits from our own gopsutil reads, or repair values it cannot compute
// (paging utilization). Appended metrics are added only when contrib's output lacks them, and
// repaired values only when contrib's are not finite, so a gap fixed upstream turns the matching
// decorator into a no-op.
//
// Limits: appended metrics use contrib's v0 names and default attribute names (no
// enabled_attributes, aggregation or semconv migration gates), and contrib still logs its
// warn-and-disable warnings for the metrics this package brings back.
//
// The linked names are unexported contrib internals: if contrib renames one, the link fails rather
// than silently dropping a gap, so each contrib bump must build and test this package.
//
// It is linked into a build by `make agent`, which copies service/hostmetricsshim/hostmetricsshim.go
// next to main.go for the UNIX GOOS values. On any other GOOS it changes nothing.
package hostmetricsshim
