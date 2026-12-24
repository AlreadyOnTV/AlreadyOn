//go:build windows

// Platform: Windows service (installed builds). Console runs, such as the
// development VM task, use the ordinary run path in main.go.

package main

import (
	"context"
	"os"
	"path/filepath"
	"runtime/debug"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/config"
	"github.com/alreadyonapp/alreadyon/server/internal/logging"
	"golang.org/x/sys/windows/svc"
)

const (
	// serviceName must match the name the installer registers.
	serviceName = "AlreadyOn"
	// restartExitCode is reported as a service-specific error after an
	// in-app restart; the installer enables recovery for non-crash failures
	// so the Service Control Manager starts the server again.
	restartExitCode = 3
	maxLogBytes     = 16 << 20
)

// runAsService runs under the Service Control Manager when started as a
// service and reports whether it did.
func runAsService() bool {
	isService, err := svc.IsWindowsService()
	if err != nil {
		logging.Fatal("service detection: %v", err)
	}
	if !isService {
		return false
	}
	if err := openServiceLog(); err != nil {
		logging.Fatal("service log: %v", err)
	}
	if err := svc.Run(serviceName, windowsService{}); err != nil {
		logging.Fatal("service: %v", err)
	}
	return true
}

// openServiceLog sends logs and crash output to <data dir>\logs\alreadyon.log
// because services have no console. The previous file is kept once it grows
// past maxLogBytes.
func openServiceLog() error {
	cfg, err := config.Load()
	if err != nil {
		return err
	}
	dir := filepath.Join(cfg.DataDir, "logs")
	if err := os.MkdirAll(dir, 0o750); err != nil {
		return err
	}
	path := filepath.Join(dir, "alreadyon.log")
	if info, err := os.Stat(path); err == nil && info.Size() > maxLogBytes {
		_ = os.Rename(path, path+".1")
	}
	file, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o640)
	if err != nil {
		return err
	}
	logging.Default.SetOutput(file)
	return debug.SetCrashOutput(file, debug.CrashOptions{})
}

type windowsService struct{}

func (windowsService) Execute(_ []string, requests <-chan svc.ChangeRequest, status chan<- svc.Status) (bool, uint32) {
	pending := svc.Status{State: svc.StartPending, WaitHint: 10000, CheckPoint: 1}
	status <- pending
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan bool, 1)
	ready := make(chan struct{})
	go func() { done <- run(ctx, func() { close(ready) }) }()
	ticker := time.NewTicker(2 * time.Second)
	defer ticker.Stop()
	startup := ticker.C
	for {
		select {
		case <-ready:
			// The updater uses SCM readiness only after the new process has
			// opened its database and bound the HTTPS listener.
			ready, startup = nil, nil
			status <- svc.Status{State: svc.Running, Accepts: svc.AcceptStop | svc.AcceptShutdown}
		case <-startup:
			pending.CheckPoint++
			status <- pending
		case restart := <-done:
			if restart {
				logging.Info("exiting for the Service Control Manager to restart AlreadyOn")
				return true, restartExitCode
			}
			return false, 0
		case request := <-requests:
			switch request.Cmd {
			case svc.Interrogate:
				status <- request.CurrentStatus
			case svc.Stop, svc.Shutdown:
				status <- svc.Status{State: svc.StopPending, WaitHint: 15000}
				cancel()
				<-done
				return false, 0
			}
		}
	}
}
