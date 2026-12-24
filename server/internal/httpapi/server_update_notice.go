package httpapi

import (
	"context"
	"database/sql"
	"errors"
	"net/http"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/auth"
)

type guideUpdateCandidate struct {
	ID          string `json:"id"`
	Version     string `json:"version"`
	BuildNumber uint64 `json:"buildNumber,omitempty"`
	ReleaseURL  string `json:"releaseUrl,omitempty"`
	ReadOnly    bool   `json:"readOnly,omitempty"`
	Simulated   bool   `json:"simulated,omitempty"`
}

// Discovery and installation are independent capabilities. A production
// source authenticates the candidate even when installation is unavailable.
type guideUpdateSource interface {
	Pending(context.Context) (*guideUpdateCandidate, error)
}

type guideUpdateInstaller interface {
	// Start must revalidate the exact candidate before accepting it.
	Start(context.Context, string) (guideUpdateStart, error)
}

type guideUpdateProgress struct {
	Phase       string `json:"phase"`
	Message     string `json:"message"`
	BuildNumber uint64 `json:"buildNumber"`
}

type guideUpdateReporter interface {
	Available() bool
	Status(context.Context) (*guideUpdateProgress, error)
}

type guideUpdateStart struct {
	Message   string `json:"message"`
	Simulated bool   `json:"simulated,omitempty"`
}

type guideUpdateBackend struct {
	installed installedServerBuild
	source    guideUpdateSource
}

func (b guideUpdateBackend) pending(ctx context.Context) (*guideUpdateCandidate, error) {
	switch b.installed.InstallationType {
	case "deb", "rpm", "windows":
		if b.installed.ReleaseChannel != "" && b.source != nil {
			candidate, err := b.source.Pending(ctx)
			if candidate == nil || err != nil {
				return nil, err
			}
			copy := *candidate
			_, installs := b.source.(guideUpdateInstaller)
			if reporter, ok := b.source.(guideUpdateReporter); ok {
				installs = installs && reporter.Available()
			}
			copy.ReadOnly = !installs
			return &copy, nil
		}
	}
	return nil, nil
}

func visibleGuideUpdate(ctx context.Context, db *sql.DB, candidate *guideUpdateCandidate, userID int64, now time.Time) (*guideUpdateCandidate, error) {
	if candidate == nil {
		return nil, nil
	}
	var until int64
	err := db.QueryRowContext(ctx, `SELECT snoozed_until FROM server_update_notices WHERE user_id=?`, userID).Scan(&until)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return nil, err
	}
	if until > now.Unix() {
		return nil, nil
	}
	return candidate, nil
}

func registerGuideUpdateNotice(mux *http.ServeMux, db *sql.DB, backend func() guideUpdateBackend, now func() time.Time) {
	action := func(operation string) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			owner, ok := auth.UserFrom(r.Context())
			if !ok || !owner.IsOwner() {
				writeJSONError(w, http.StatusForbidden, "server owner required")
				return
			}
			w.Header().Set("Cache-Control", "no-store")
			var body struct {
				ID string `json:"id"`
			}
			if r.Method == http.MethodPost && !decodeStrict(w, r, &body) {
				return
			}
			b := backend()
			if operation == "status" {
				var progress *guideUpdateProgress
				if reporter, ok := b.source.(guideUpdateReporter); ok && reporter.Available() {
					var err error
					progress, err = reporter.Status(r.Context())
					if err != nil {
						writeJSONError(w, http.StatusServiceUnavailable, "could not check the upgrade status")
						return
					}
				}
				writeJSON(w, http.StatusOK, progress)
				return
			}
			candidate, err := b.pending(r.Context())
			if err == nil {
				candidate, err = visibleGuideUpdate(r.Context(), db, candidate, owner.ID, now())
			}
			if err != nil {
				writeJSONError(w, http.StatusServiceUnavailable, "could not check for a server upgrade")
				return
			}
			if operation == "notice" {
				writeJSON(w, http.StatusOK, struct {
					Update *guideUpdateCandidate `json:"update"`
				}{candidate})
				return
			}
			if candidate == nil || candidate.ID != body.ID {
				writeJSONError(w, http.StatusConflict, "this server upgrade is no longer available")
				return
			}
			if operation == "apply" {
				installer, ok := b.source.(guideUpdateInstaller)
				if !ok || candidate.ReadOnly {
					writeJSONError(w, http.StatusConflict, "in-app installation is not available for this server upgrade")
					return
				}
				result, err := installer.Start(r.Context(), candidate.ID)
				if err != nil {
					writeJSONError(w, http.StatusConflict, "could not start this server upgrade; check that the candidate is current and no upgrade is running")
					return
				}
				writeJSON(w, http.StatusAccepted, result)
				return
			}
			// Store an absolute interval so devices in different time zones agree.
			_, err = db.ExecContext(r.Context(), `INSERT INTO server_update_notices (user_id, snoozed_until) VALUES (?, ?) ON CONFLICT(user_id) DO UPDATE SET snoozed_until=excluded.snoozed_until`, owner.ID, now().Add(30*24*time.Hour).Unix())
			if err != nil {
				writeJSONError(w, http.StatusInternalServerError, "could not save your update preference")
				return
			}
			w.WriteHeader(http.StatusNoContent)
		}
	}
	mux.HandleFunc("GET /api/admin/server-updates/notice", action("notice"))
	mux.HandleFunc("GET /api/admin/server-updates/status", action("status"))
	mux.HandleFunc("POST /api/admin/server-updates/snooze", action("snooze"))
	mux.HandleFunc("POST /api/admin/server-updates/apply", action("apply"))
}
