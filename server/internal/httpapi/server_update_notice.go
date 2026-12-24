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
	ID        string `json:"id"`
	Version   string `json:"version"`
	Simulated bool   `json:"simulated,omitempty"`
}

// The source only reports candidates its native installation mechanism can
// verify and apply. Start must revalidate the exact candidate before accepting it.
type guideUpdateSource interface {
	Pending(context.Context) (*guideUpdateCandidate, error)
	Start(context.Context, string) (guideUpdateStart, error)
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
			return b.source.Pending(ctx)
		}
	}
	return nil, nil
}

func visibleGuideUpdate(ctx context.Context, db *sql.DB, candidate *guideUpdateCandidate, userID int64, now time.Time) (*guideUpdateCandidate, error) {
	if candidate == nil {
		return nil, nil
	}
	var dismissed string
	var until int64
	err := db.QueryRowContext(ctx, `SELECT dismissed_candidate, snoozed_until FROM server_update_notices WHERE user_id=?`, userID).Scan(&dismissed, &until)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return nil, err
	}
	if dismissed == candidate.ID || until > now.Unix() {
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
				ID     string `json:"id"`
				Snooze bool   `json:"snooze,omitempty"`
			}
			if operation != "notice" && !decodeStrict(w, r, &body) {
				return
			}
			b := backend()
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
				result, err := b.source.Start(r.Context(), candidate.ID)
				if err != nil {
					writeJSONError(w, http.StatusConflict, "could not start this server upgrade")
					return
				}
				writeJSON(w, http.StatusAccepted, result)
				return
			}
			if body.Snooze {
				// Store an absolute interval so devices in different time zones agree.
				_, err = db.ExecContext(r.Context(), `INSERT INTO server_update_notices (user_id, snoozed_until) VALUES (?, ?) ON CONFLICT(user_id) DO UPDATE SET snoozed_until=excluded.snoozed_until`, owner.ID, now().Add(30*24*time.Hour).Unix())
			} else {
				_, err = db.ExecContext(r.Context(), `INSERT INTO server_update_notices (user_id, dismissed_candidate) VALUES (?, ?) ON CONFLICT(user_id) DO UPDATE SET dismissed_candidate=excluded.dismissed_candidate`, owner.ID, candidate.ID)
			}
			if err != nil {
				writeJSONError(w, http.StatusInternalServerError, "could not save your update preference")
				return
			}
			w.WriteHeader(http.StatusNoContent)
		}
	}
	mux.HandleFunc("GET /api/admin/server-updates/notice", action("notice"))
	mux.HandleFunc("POST /api/admin/server-updates/dismiss", action("dismiss"))
	mux.HandleFunc("POST /api/admin/server-updates/apply", action("apply"))
}
