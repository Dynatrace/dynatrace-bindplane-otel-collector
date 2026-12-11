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

//go:build freebsd || openbsd || netbsd || dragonfly || solaris || illumos || aix

// TEMPORARY, TEST BUILD ONLY. Copied next to main.go by `make agent` for the UNIX builds, so the
// temporary host metrics shim (pkg/hostmetricsshim) is linked in. Remove with that package.

package main

import _ "github.com/dynatrace/dynatrace-bindplane-otel-collector/pkg/hostmetricsshim"
