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

//go:build linux

package service

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/dynatrace/dynatrace-bindplane-otel-collector/updater/internal/path"
	"github.com/stretchr/testify/require"
	"go.uber.org/zap/zaptest"
)

// The packaged service name. The updater gets the same name at build time,
// from PRODUCT_NAME in the Makefile (UPDATER_LDFLAGS stamps it into
// distro.Name()). Tests run unstamped, so path.SystemdFilePath can't be used.
const packagedServiceName = "dynatrace-bindplane-otel-collector.service"

func TestSudoCommand(t *testing.T) {
	testCases := []struct {
		name         string
		unprivileged bool
		expected     []string
	}{
		{
			// sudo must be invoked non-interactively (-n) so a missing or
			// non-NOPASSWD sudoers rule fails fast instead of blocking on a
			// password prompt the updater has no TTY to answer.
			name:         "Unprivileged runs sudo non-interactively",
			unprivileged: true,
			expected:     []string{"sudo", "-n", "systemctl", "start", packagedServiceName},
		},
		{
			name:         "Root runs the command directly",
			unprivileged: false,
			expected:     []string{"systemctl", "start", packagedServiceName},
		},
	}

	for _, tc := range testCases {
		t.Run(tc.name, func(t *testing.T) {
			cmd := sudoCommand(tc.unprivileged, "systemctl", "start", packagedServiceName)
			require.Equal(t, tc.expected, cmd.Args)
		})
	}
}

// useSystemctlPaths swaps systemctlPaths for the rest of the test.
func useSystemctlPaths(t *testing.T, paths ...string) {
	t.Helper()
	old := systemctlPaths
	systemctlPaths = paths
	t.Cleanup(func() { systemctlPaths = old })
}

func TestSystemctlCommand(t *testing.T) {
	dir := t.TempDir()
	writeFile := func(name string, mode os.FileMode) string {
		path := filepath.Join(dir, name)
		require.NoError(t, os.MkdirAll(filepath.Dir(path), 0o700))
		require.NoError(t, os.WriteFile(path, []byte("#!/bin/sh\n"), 0o600))
		require.NoError(t, os.Chmod(path, mode))
		return path
	}

	first := writeFile(filepath.Join("first", "systemctl"), 0o755)
	second := writeFile(filepath.Join("second", "systemctl"), 0o755)
	notExecutable := writeFile(filepath.Join("noexec", "systemctl"), 0o644)
	missing := filepath.Join(dir, "missing", "systemctl")
	directory := filepath.Join(dir, "directory", "systemctl")
	require.NoError(t, os.MkdirAll(directory, 0o755))
	link := filepath.Join(dir, "link", "systemctl")
	require.NoError(t, os.MkdirAll(filepath.Dir(link), 0o700))
	require.NoError(t, os.Symlink(first, link))

	testCases := []struct {
		name         string
		unprivileged bool
		paths        []string
		action       string
		expected     []string
	}{
		{
			name:         "Unprivileged start uses the first path",
			unprivileged: true,
			paths:        []string{first, second},
			action:       "start",
			expected:     []string{"sudo", "-n", first, "start", packagedServiceName},
		},
		{
			name:         "Unprivileged stop uses the first path",
			unprivileged: true,
			paths:        []string{first, second},
			action:       "stop",
			expected:     []string{"sudo", "-n", first, "stop", packagedServiceName},
		},
		{
			name:         "Missing path is skipped",
			unprivileged: true,
			paths:        []string{missing, second},
			action:       "stop",
			expected:     []string{"sudo", "-n", second, "stop", packagedServiceName},
		},
		{
			name:         "File that is not executable is skipped",
			unprivileged: true,
			paths:        []string{notExecutable, second},
			action:       "stop",
			expected:     []string{"sudo", "-n", second, "stop", packagedServiceName},
		},
		{
			name:         "Directory is skipped",
			unprivileged: true,
			paths:        []string{directory, second},
			action:       "stop",
			expected:     []string{"sudo", "-n", second, "stop", packagedServiceName},
		},
		{
			name:         "Link is passed as listed",
			unprivileged: true,
			paths:        []string{link, second},
			action:       "stop",
			expected:     []string{"sudo", "-n", link, "stop", packagedServiceName},
		},
		{
			name:         "No path found leaves the lookup to sudo",
			unprivileged: true,
			paths:        []string{missing, notExecutable, directory},
			action:       "stop",
			expected:     []string{"sudo", "-n", "systemctl", "stop", packagedServiceName},
		},
		{
			name:         "Root runs systemctl directly",
			unprivileged: false,
			paths:        []string{first, second},
			action:       "start",
			expected:     []string{"systemctl", "start", packagedServiceName},
		},
	}

	for _, tc := range testCases {
		t.Run(tc.name, func(t *testing.T) {
			useSystemctlPaths(t, tc.paths...)
			l := linuxSystemdService{serviceName: packagedServiceName, unprivileged: tc.unprivileged}
			require.Equal(t, tc.expected, l.systemctlCommand(tc.action).Args)
		})
	}
}

// TestStartStopRunSystemctlCommand runs Start and Stop against a fake sudo
// that records its arguments.
func TestStartStopRunSystemctlCommand(t *testing.T) {
	dir := t.TempDir()
	argsFile := filepath.Join(dir, "args")
	sudo := filepath.Join(dir, "sudo")
	require.NoError(t, os.WriteFile(sudo, []byte("#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$SUDO_ARGS_FILE\"\n"), 0o600))
	require.NoError(t, os.Chmod(sudo, 0o755))
	systemctl := filepath.Join(dir, "systemctl")
	require.NoError(t, os.WriteFile(systemctl, []byte("#!/bin/sh\n"), 0o600))
	require.NoError(t, os.Chmod(systemctl, 0o755))

	t.Setenv("PATH", dir)
	t.Setenv("SUDO_ARGS_FILE", argsFile)
	useSystemctlPaths(t, systemctl)

	l := linuxSystemdService{serviceName: packagedServiceName, unprivileged: true}
	testCases := []struct {
		action string
		run    func() error
	}{
		{action: "start", run: l.Start},
		{action: "stop", run: l.Stop},
	}
	for _, tc := range testCases {
		t.Run(tc.action, func(t *testing.T) {
			require.NoError(t, tc.run())

			args, err := os.ReadFile(argsFile)
			require.NoError(t, err)
			expected := []string{"-n", systemctl, tc.action, packagedServiceName}
			require.Equal(t, strings.Join(expected, "\n")+"\n", string(args))
		})
	}
}

func TestRunWithOutput(t *testing.T) {
	t.Run("Success returns nil", func(t *testing.T) {
		require.NoError(t, runWithOutput(exec.Command("sh", "-c", "echo started")))
	})

	t.Run("Failure includes the output", func(t *testing.T) {
		// sudo writes the reason it refused a command to stderr.
		err := runWithOutput(exec.Command("sh", "-c", "echo 'sudo: a password is required' >&2; exit 1"))
		require.EqualError(t, err, "exit status 1: sudo: a password is required")

		var exitErr *exec.ExitError
		require.True(t, errors.As(err, &exitErr))
	})

	t.Run("Failure without output", func(t *testing.T) {
		err := runWithOutput(exec.Command("sh", "-c", "exit 1"))
		require.EqualError(t, err, "exit status 1")
	})
}

func TestLinuxSystemdServiceUnprivileged(t *testing.T) {
	// The unprivileged field is set directly, so this runs the same for any uid.
	installDir := t.TempDir()
	installedServiceFilePath := filepath.Join(t.TempDir(), packagedServiceName)
	installedContent := []byte("[Unit]\nDescription=installed unit\n")
	require.NoError(t, os.WriteFile(installedServiceFilePath, installedContent, 0600))

	l := &linuxSystemdService{
		newServiceFilePath:       filepath.Join(t.TempDir(), "missing.service"),
		serviceName:              "dbdot-nonexistent-test.service",
		installedServiceFilePath: installedServiceFilePath,
		installDir:               installDir,
		logger:                   zaptest.NewLogger(t),
		unprivileged:             true,
	}

	t.Run("Update does nothing", func(t *testing.T) {
		require.NoError(t, l.Update())

		content, err := os.ReadFile(installedServiceFilePath)
		require.NoError(t, err)
		require.Equal(t, installedContent, content)
	})

	t.Run("Backup does nothing", func(t *testing.T) {
		require.NoError(t, l.Backup())
		require.NoFileExists(t, path.BackupServiceFile(installDir))
	})
}

// sudoersHeredocStart is the line in install_sudoers (postinstall.sh) that
// starts the heredoc holding the sudoers drop-in.
const sudoersHeredocStart = `cat << EOF > "$tmp_file"`

// sudoersHeredoc returns the lines of the sudoers drop-in heredoc in script.
func sudoersHeredoc(script string) ([]string, error) {
	lines := strings.Split(script, "\n")
	start := -1
	for i, line := range lines {
		if strings.TrimSpace(line) != sudoersHeredocStart {
			continue
		}
		if start != -1 {
			return nil, fmt.Errorf("%q appears more than once", sudoersHeredocStart)
		}
		start = i
	}
	if start == -1 {
		return nil, fmt.Errorf("%q not found", sudoersHeredocStart)
	}
	for i := start + 1; i < len(lines); i++ {
		// An unquoted heredoc ends only at a line that is exactly EOF.
		if lines[i] == "EOF" {
			return lines[start+1 : i], nil
		}
	}
	return nil, errors.New("sudoers heredoc has no EOF line")
}

// sudoersSystemctlSelection is the code in postinstall.sh that chooses the
// systemctl path for the sudoers rule.
const sudoersSystemctlSelection = `  systemctl_paths="/usr/bin/systemctl /bin/systemctl"
  systemctl_path=""
  for candidate in $systemctl_paths; do
    if [ -f "$candidate" ] && [ -x "$candidate" ]; then
      systemctl_path="$candidate"
      break
    fi
  done
`

// checkSystemctlSelection returns an error when script doesn't contain
// sudoersSystemctlSelection exactly once, or mentions its variables a
// different number of times, since a new mention may overwrite the path.
func checkSystemctlSelection(script string) error {
	if n := strings.Count(script, sudoersSystemctlSelection); n != 1 {
		return fmt.Errorf("the code that chooses systemctl_path appears %d times, expected once", n)
	}
	mentions := []struct {
		name     string
		expected int
	}{
		// systemctl_paths counts as a mention of systemctl_path too.
		{name: "systemctl_path", expected: 10},
		{name: "candidate", expected: 4},
	}
	for _, m := range mentions {
		if n := strings.Count(script, m.name); n != m.expected {
			return fmt.Errorf("%q appears %d times, expected %d", m.name, n, m.expected)
		}
	}
	return nil
}

// TestSudoersMatchesUpdaterCommands pins the whole sudoers drop-in written by
// postinstall, comment lines included, because sudoers reads some # lines
// (#include, #includedir, #<uid>) as syntax. A failure means the grant changed.
// The runtime user must not be able to escape to root, so the grant stays at
// systemctl start and stop of the collector service. The only Defaults line
// allowed is the one that turns off requiretty, which grants no commands.
// Any update to expected needs a security review.
func TestSudoersMatchesUpdaterCommands(t *testing.T) {
	content, err := os.ReadFile(filepath.Join("..", "..", "..", "scripts", "package", "postinstall.sh"))
	require.NoError(t, err)
	script := string(content)

	expected := []string{
		`# Sudoers drop-in for the Dynatrace Bindplane Distribution of OpenTelemetry Collector.`,
		`# Generated by the package for runtime user "${DBDOT_USER}". It lets the updater`,
		`# stop and start the collector service while it replaces the collector's files.`,
		`# Any process running as "${DBDOT_USER}" can run these commands. Don't add others.`,
		`# The updater has no TTY, so requiretty is off for this user. It grants nothing.`,
		`Defaults:${DBDOT_USER} !requiretty`,
		`${DBDOT_USER} ALL=(root) NOPASSWD: ${systemctl_path} start ` + packagedServiceName,
		`${DBDOT_USER} ALL=(root) NOPASSWD: ${systemctl_path} stop ` + packagedServiceName,
	}

	got, err := sudoersHeredoc(script)
	require.NoError(t, err)
	require.Equal(t, expected, got)

	// Catches a grant written outside the heredoc, such as an appended echo.
	require.Equal(t, 2, strings.Count(script, "NOPASSWD"))
	// Catches a Defaults line written outside the heredoc.
	require.Equal(t, 1, strings.Count(script, "Defaults:"))

	// The package and the updater must choose systemctl from the same list,
	// or sudo refuses the updater.
	expectedPaths := []string{"/usr/bin/systemctl", "/bin/systemctl"}
	require.Equal(t, expectedPaths, systemctlPaths)
	require.Contains(t, sudoersSystemctlSelection, `systemctl_paths="`+strings.Join(expectedPaths, " ")+"\"\n")
	require.NoError(t, checkSystemctlSelection(script))

	t.Run("detects widened grants", func(t *testing.T) {
		mutations := []struct {
			name     string
			old, new string
		}{
			{
				name: "SETENV on start",
				old:  "NOPASSWD: ${systemctl_path} start",
				new:  "NOPASSWD:SETENV: ${systemctl_path} start",
			},
			{
				name: "SETENV on stop",
				old:  "NOPASSWD: ${systemctl_path} stop",
				new:  "NOPASSWD:SETENV: ${systemctl_path} stop",
			},
			{
				name: "broader run-as list",
				old:  "ALL=(root)",
				new:  "ALL=(ALL)",
			},
			{
				name: "Defaults line",
				old:  "stop " + packagedServiceName + "\nEOF",
				new:  "stop " + packagedServiceName + "\nDefaults:${DBDOT_USER} !env_reset\nEOF",
			},
			{
				name: "changed Defaults line",
				old:  "!requiretty",
				new:  "!env_reset",
			},
			{
				name: "include line",
				old:  sudoersHeredocStart + "\n",
				new:  sudoersHeredocStart + "\n#includedir /etc/dbdot-sudoers.d\n",
			},
		}
		for _, m := range mutations {
			t.Run(m.name, func(t *testing.T) {
				mutated := strings.Replace(script, m.old, m.new, 1)
				require.NotEqual(t, script, mutated, "mutation did not apply")

				got, err := sudoersHeredoc(mutated)
				require.NoError(t, err)
				require.NotEqual(t, expected, got)
			})
		}
	})

	t.Run("detects a changed systemctl path", func(t *testing.T) {
		list := `systemctl_paths="/usr/bin/systemctl /bin/systemctl"`
		mutations := []struct {
			name     string
			old, new string
		}{
			{
				name: "other order",
				old:  list,
				new:  `systemctl_paths="/bin/systemctl /usr/bin/systemctl"`,
			},
			{
				name: "added path",
				old:  list,
				new:  `systemctl_paths="/usr/local/bin/systemctl /usr/bin/systemctl /bin/systemctl"`,
			},
			{
				name: "list from PATH",
				old:  list,
				new:  `systemctl_paths="$(command -v systemctl)"`,
			},
			{
				name: "list that an override file can replace",
				old:  list,
				new:  `: "${systemctl_paths:=/usr/bin/systemctl /bin/systemctl}"`,
			},
			{
				name: "fallback to PATH after the loop",
				old:  sudoersSystemctlSelection,
				new:  sudoersSystemctlSelection + `  : "${systemctl_path:=$(command -v systemctl)}"` + "\n",
			},
			{
				name: "path read from a file",
				old:  sudoersSystemctlSelection,
				new:  sudoersSystemctlSelection + `  read -r systemctl_path < "${DBDOT_CONFIG_HOME}/systemctl_path"` + "\n",
			},
			{
				name: "candidate replaced in the loop",
				old:  `    if [ -f "$candidate" ] && [ -x "$candidate" ]; then`,
				new:  `    candidate="$(command -v systemctl)"` + "\n" + `    if [ -f "$candidate" ] && [ -x "$candidate" ]; then`,
			},
			{
				name: "weaker file test",
				old:  `[ -f "$candidate" ] && [ -x "$candidate" ]`,
				new:  `[ -e "$candidate" ]`,
			},
		}
		for _, m := range mutations {
			t.Run(m.name, func(t *testing.T) {
				mutated := strings.Replace(script, m.old, m.new, 1)
				require.NotEqual(t, script, mutated, "mutation did not apply")
				require.Error(t, checkSystemctlSelection(mutated))
			})
		}
	})
}
