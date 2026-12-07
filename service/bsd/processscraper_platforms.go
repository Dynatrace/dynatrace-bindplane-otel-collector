// Copyright  Dynatrace LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

//go:build openbsd || netbsd || dragonfly

// This file is copied next to main.go by `make agent` for the OpenBSD, NetBSD
// and DragonFly builds only.
//
// The hostmetrics process scraper refuses to start on these systems because its
// private supportedPlatforms list names only linux, windows, darwin, freebsd,
// aix and android. The Bindplane gopsutil fork implements the process data for
// all three, so this adds the running OS to that list before the receiver is
// built. It relies on an unexported upstream variable: if contrib renames it,
// the link fails rather than silently dropping the scraper. Remove it once
// upstream lists these platforms.

package main

import (
	"runtime"
	_ "unsafe" // for go:linkname
)

//go:linkname processScraperPlatforms github.com/open-telemetry/opentelemetry-collector-contrib/receiver/hostmetricsreceiver/internal/scraper/processscraper.supportedPlatforms
var processScraperPlatforms []string

func init() {
	processScraperPlatforms = append(processScraperPlatforms, runtime.GOOS)
}
