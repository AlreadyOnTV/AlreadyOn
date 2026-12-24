package httpapi

import (
	"context"
	"database/sql"
	"net/http"
	"runtime"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/auth"
	"github.com/alreadyonapp/alreadyon/server/internal/logging"
	"github.com/alreadyonapp/alreadyon/server/internal/refresh"
)

type windowsUpdatePolicy struct {
	Enabled     bool   `json:"enabled"`
	WindowStart string `json:"windowStart"`
	WindowEnd   string `json:"windowEnd"`
}

type unattendedGuideUpdater interface {
	guideUpdateInstaller
	guideUpdateReporter
	Busy() (bool, error)
}

func (b guideUpdateBackend) unattendedUpdater() (unattendedGuideUpdater, bool) {
	updater, ok := b.source.(unattendedGuideUpdater)
	return updater, b.installed.InstallationType == "windows" && ok
}

func (p windowsUpdatePolicy) valid() bool {
	_, startErr := time.Parse("15:04", p.WindowStart)
	_, endErr := time.Parse("15:04", p.WindowEnd)
	return len(p.WindowStart) == 5 && len(p.WindowEnd) == 5 && startErr == nil && endErr == nil && p.WindowStart != p.WindowEnd
}

// An overnight window uses its opening date on both sides of midnight.
func (p windowsUpdatePolicy) window(now time.Time) string {
	if !p.Enabled || !p.valid() {
		return ""
	}
	clock := now.Format("15:04")
	if p.WindowStart < p.WindowEnd {
		if clock < p.WindowStart || clock >= p.WindowEnd {
			return ""
		}
	} else if clock < p.WindowStart {
		if clock >= p.WindowEnd {
			return ""
		}
		now = now.AddDate(0, 0, -1)
	}
	return now.Format(time.DateOnly)
}

func readWindowsUpdatePolicy(ctx context.Context, db *sql.DB) (p windowsUpdatePolicy, attempt string, err error) {
	err = db.QueryRowContext(ctx, `SELECT enabled, window_start, window_end, attempted_window FROM windows_update_automation WHERE id=1`).
		Scan(&p.Enabled, &p.WindowStart, &p.WindowEnd, &attempt)
	return
}

func registerWindowsUpdatePolicy(mux *http.ServeMux, db *sql.DB, backend func() guideUpdateBackend) {
	handler := func(w http.ResponseWriter, r *http.Request) {
		owner, ok := auth.UserFrom(r.Context())
		if !ok || !owner.IsOwner() {
			writeJSONError(w, http.StatusForbidden, "server owner required")
			return
		}
		updater, ok := backend().unattendedUpdater()
		if !ok {
			writeJSONError(w, http.StatusNotFound, "automatic updates require a signed native Windows server")
			return
		}
		w.Header().Set("Cache-Control", "no-store")
		available := updater.Available()
		if r.Method == http.MethodPut {
			var body struct {
				Enabled     *bool  `json:"enabled"`
				WindowStart string `json:"windowStart"`
				WindowEnd   string `json:"windowEnd"`
			}
			if !decodeStrict(w, r, &body) {
				return
			}
			if body.Enabled == nil {
				writeJSONError(w, http.StatusBadRequest, "specify whether automatic upgrades are enabled")
				return
			}
			policy := windowsUpdatePolicy{*body.Enabled, body.WindowStart, body.WindowEnd}
			if !policy.valid() {
				writeJSONError(w, http.StatusBadRequest, "enter two different local times in HH:MM format")
				return
			}
			if policy.Enabled && !available {
				writeJSONError(w, http.StatusConflict, "a Windows administrator must enable the native updater first")
				return
			}
			if _, err := db.ExecContext(r.Context(), `UPDATE windows_update_automation SET enabled=?, window_start=?, window_end=? WHERE id=1`, policy.Enabled, policy.WindowStart, policy.WindowEnd); err != nil {
				writeJSONError(w, http.StatusInternalServerError, "could not save the Windows update schedule")
				return
			}
		}
		policy, _, err := readWindowsUpdatePolicy(r.Context(), db)
		if err != nil {
			writeJSONError(w, http.StatusInternalServerError, "could not read the Windows update schedule")
			return
		}
		writeJSON(w, http.StatusOK, struct {
			windowsUpdatePolicy
			Available bool `json:"available"`
		}{policy, available})
	}
	mux.HandleFunc("GET /api/admin/server-updates/automation", handler)
	mux.HandleFunc("PUT /api/admin/server-updates/automation", handler)
}

// RunWindowsUpdateAutomation uses the same signed discovery and SCM service
// as Update Now. Only an installed Windows service can obtain that capability.
func RunWindowsUpdateAutomation(ctx context.Context, db *sql.DB, playback *PlaybackHTTP) {
	if runtime.GOOS != "windows" {
		return
	}
	backend := newGuideUpdateBackend()
	updater, ok := backend.unattendedUpdater()
	if !ok {
		return
	}
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			tryWindowsAutomaticUpdate(ctx, db, backend, updater, playback.reserveUpdateMaintenance, time.Now)
		}
	}
}

func tryWindowsAutomaticUpdate(ctx context.Context, db *sql.DB, backend guideUpdateBackend, updater unattendedGuideUpdater, reserve func() (func(), bool), now func() time.Time) {
	policy, last, err := readWindowsUpdatePolicy(ctx, db)
	if err != nil {
		return
	}
	window := policy.window(now())
	if window == "" || window <= last || !updater.Available() {
		return
	}
	candidate, err := backend.pending(ctx)
	if err != nil || candidate == nil || candidate.ReadOnly {
		return
	}
	release, ok := reserve()
	if !ok {
		return
	}
	defer release()
	if busy, err := updater.Busy(); busy || err != nil || policy.window(now()) != window {
		return
	}
	// Verify the policy again as part of claiming the window. Record the
	// attempt before asking SCM to start so an interruption cannot cause a loop.
	result, err := db.ExecContext(ctx, `UPDATE windows_update_automation SET attempted_window=?
		WHERE id=1 AND enabled=1 AND window_start=? AND window_end=? AND attempted_window < ?`,
		window, policy.WindowStart, policy.WindowEnd, window)
	if err != nil {
		return
	}
	if count, _ := result.RowsAffected(); count != 1 {
		return
	}
	if _, err := updater.Start(ctx, candidate.ID); err != nil {
		logging.Warn("Windows automatic upgrade could not start: %v", err)
		return
	}
	logging.Info("Windows automatic upgrade started for build %d", candidate.BuildNumber)
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if busy, err := updater.Busy(); err == nil && !busy {
				return
			}
		}
	}
}

func (p *PlaybackHTTP) reserveUpdateMaintenance() (func(), bool) {
	if p.Manager == nil || p.Benchmarks == nil || !p.updateMaintenance.TryLock() {
		return nil, false
	}
	releasePlayback := p.updateMaintenance.Unlock
	p.activityMu.Lock()
	p.expireActivity(p.Clock.Now())
	for _, viewer := range p.activityRows {
		if !viewer.ended {
			p.activityMu.Unlock()
			releasePlayback()
			return nil, false
		}
	}
	p.activityMu.Unlock()
	releaseBenchmarks, ok := p.Benchmarks.TryReserveMaintenance()
	if !ok {
		releasePlayback()
		return nil, false
	}
	releaseRefresh, ok := refresh.TryReserveMaintenance()
	if !ok {
		releaseBenchmarks()
		releasePlayback()
		return nil, false
	}
	return func() {
		releaseRefresh()
		releaseBenchmarks()
		releasePlayback()
	}, true
}
