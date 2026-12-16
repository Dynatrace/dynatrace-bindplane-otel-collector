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

// Package updater handles all aspects of updating the collector from a provided archive
package updater

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"runtime"
	"text/template"
	"time"

	"path/filepath"

	"github.com/dynatrace/dynatrace-bindplane-otel-collector/extension/opampconnectionextension/packagestate"
	"github.com/dynatrace/dynatrace-bindplane-otel-collector/updater/internal/action"
	"github.com/dynatrace/dynatrace-bindplane-otel-collector/updater/internal/distro"
	"github.com/dynatrace/dynatrace-bindplane-otel-collector/updater/internal/install"
	"github.com/dynatrace/dynatrace-bindplane-otel-collector/updater/internal/path"
	"github.com/dynatrace/dynatrace-bindplane-otel-collector/updater/internal/rollback"
	"github.com/dynatrace/dynatrace-bindplane-otel-collector/updater/internal/service"
	"github.com/dynatrace/dynatrace-bindplane-otel-collector/updater/internal/state"
	"github.com/open-telemetry/opamp-go/protobufs"
	"go.uber.org/zap"
)

// Updater is a struct that can be used to perform a collector update
type Updater struct {
	installDir string
	installer  install.Installer
	svc        service.Service
	rollbacker rollback.Rollbacker
	monitor    state.Monitor
	logger     *zap.Logger
	// unprivileged is true when the updater runs as a non-root user. Only read
	// on Linux, where only a root updater generates the init script.
	unprivileged bool
}

// NewUpdater creates a new updater which can be used to update the installation based at
// installDir
func NewUpdater(logger *zap.Logger, installDir string) (*Updater, error) {
	monitor, err := state.NewCollectorMonitor(logger, installDir)
	if err != nil {
		return nil, fmt.Errorf("failed to create monitor: %w", err)
	}

	svc := service.NewService(logger, installDir)
	return &Updater{
		installDir: installDir,
		installer:  install.NewInstaller(logger, installDir, svc),
		svc:        svc,
		rollbacker: rollback.NewRollbacker(logger, installDir),
		monitor:    monitor,
		logger:     logger,
		// Only read on Linux. On Windows, os.Getuid returns -1.
		unprivileged: os.Getuid() != 0,
	}, nil
}

// generateInitScript writes the SysV init script to the install directory
// to be copied to its final location by the updater. The updater never writes
// the systemd unit file, which the package owns.
func (u *Updater) generateInitScript() error {
	initServiceFilePath := filepath.Join(u.installDir, "install", distro.Name())

	// Install dir needs to be pre-created if it does not exist already.
	if err := os.MkdirAll(filepath.Dir(initServiceFilePath), 0750); err != nil {
		return fmt.Errorf("create install directory: %w", err)
	}

	// Use the updater's install directory directly. This was already resolved
	// from the config override files when the updater was created.
	installDir := u.installDir

	params := map[string]string{
		"InstallDir":  installDir,
		"Name":        distro.Name(),
		"Description": distro.DisplayName(),
	}

	initScriptContent, err := renderTemplate(initScriptTemplate, params)
	if err != nil {
		return fmt.Errorf("render init.d script template: %w", err)
	}

	// #nosec G306 - init.d service file should have 0755 permissions
	if err := os.WriteFile(initServiceFilePath, initScriptContent, 0755); err != nil {
		return fmt.Errorf("write init.d script file: %w", err)
	}

	return nil
}

// renderTemplate renders a service file template with params.
func renderTemplate(text string, params map[string]string) ([]byte, error) {
	tmpl, err := template.New("").Option("missingkey=error").Parse(text)
	if err != nil {
		return nil, fmt.Errorf("parse: %w", err)
	}
	var buf bytes.Buffer
	if err := tmpl.Execute(&buf, params); err != nil {
		return nil, fmt.Errorf("execute: %w", err)
	}
	return buf.Bytes(), nil
}

// Update performs the update of the collector binary
func (u *Updater) Update() error {
	// Generate the SysV init script before stopping the service. If
	// this fails, the collector will still be running.
	// Only SysV installs use it, and they run as root, so skip it when
	// unprivileged.
	if runtime.GOOS == "linux" {
		if u.unprivileged {
			u.logger.Info("Skipping init script generation: the updater is not running as root")
		} else if err := u.generateInitScript(); err != nil {
			return fmt.Errorf("failed to generate init script: %w", err)
		}
	}

	// Stop the service before backing up the install directory;
	// We want to stop as early as possible so that we don't hit the collector's timeout
	// while it waits to be shutdown.
	if err := u.svc.Stop(); err != nil {
		return fmt.Errorf("failed to stop service: %w", err)
	}
	// Record that we stopped the service
	u.rollbacker.AppendAction(action.NewServiceStopAction(u.svc))

	// Now that we stopped the service, it will be our responsibility to cleanup the tmp dir.
	// We will do this regardless of whether we succeed or fail after this point.
	defer u.removeTmpDir()

	u.logger.Debug("Stopped the service")

	// Create the backup
	if err := u.rollbacker.Backup(); err != nil {
		u.logger.Error("Failed to backup", zap.Error(err))

		// Set the state to failed before rollback so collector knows it failed
		if setErr := u.monitor.SetState(packagestate.CollectorPackageName(), protobufs.PackageStatusEnum_PackageStatusEnum_InstallFailed, err); setErr != nil {
			u.logger.Error("Failed to set state on backup failure", zap.Error(setErr))
		}

		u.rollbacker.Rollback()

		u.logger.Error("Rollback complete")
		return fmt.Errorf("failed to backup: %w", err)
	}

	// Install artifacts
	if err := u.installer.Install(u.rollbacker); err != nil {
		u.logger.Error("Failed to install", zap.Error(err))

		// Set the state to failed before rollback so collector knows it failed
		if setErr := u.monitor.SetState(packagestate.CollectorPackageName(), protobufs.PackageStatusEnum_PackageStatusEnum_InstallFailed, err); setErr != nil {
			u.logger.Error("Failed to set state on install failure", zap.Error(setErr))
		}

		u.rollbacker.Rollback()

		u.logger.Error("Rollback complete")
		return fmt.Errorf("failed to install: %w", err)
	}

	// Create a context with timeout to wait for a success or failed status
	checkCtx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	u.logger.Debug("Installation successful, begin monitor for success")

	// Monitor the install state
	if err := u.monitor.MonitorForSuccess(checkCtx, packagestate.CollectorPackageName()); err != nil {
		u.logger.Error("Failed to install", zap.Error(err))

		// If this is not an error due to the collector setting a failed status we need to set a failed status
		if !errors.Is(err, state.ErrFailedStatus) {
			// Set the state to failed before rollback so collector knows it failed
			if setErr := u.monitor.SetState(packagestate.CollectorPackageName(), protobufs.PackageStatusEnum_PackageStatusEnum_InstallFailed, err); setErr != nil {
				u.logger.Error("Failed to set state on install failure", zap.Error(setErr))
			}
		}

		u.rollbacker.Rollback()

		u.logger.Error("Rollback complete")
		return fmt.Errorf("failed while monitoring for success: %w", err)
	}

	// Remove package status artifact
	if err := os.Remove(filepath.Join(u.installDir, packagestate.DefaultFileName)); err != nil {
		u.logger.Error("Failed to remove package status artifact", zap.Error(err))
	} else {
		u.logger.Debug("Package status artifact removed")
	}

	u.logger.Info("Update Complete")
	return nil
}

// removeTmpDir removes the temporary directory that holds the update artifacts.
func (u *Updater) removeTmpDir() {
	err := os.RemoveAll(path.TempDir(u.installDir))
	if err != nil {
		u.logger.Error("failed to remove temporary directory", zap.Error(err))
	}
}
