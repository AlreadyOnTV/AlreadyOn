package httpapi

import (
	"database/sql"
	"errors"
	"net/http"
	"net/netip"
	"strconv"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/auth"
	"github.com/alreadyonapp/alreadyon/server/internal/serversettings"
)

// Direct private socket peers only: proxy headers never grant LAN pairing.
func tvLANPeer(w http.ResponseWriter, r *http.Request) netip.Addr {
	peer, _ := netip.ParseAddr(auth.ClientAddress(r))
	if len(r.Header.Values("Forwarded")) != 0 || len(r.Header.Values("X-Forwarded-For")) != 0 || r.TLS == nil || peer.Zone() != "" ||
		!(peer.IsPrivate() || peer.IsLoopback() || peer.IsLinkLocalUnicast()) {
		writeJSONError(w, http.StatusForbidden, "TV pairing requires HTTPS on the local network")
		return netip.Addr{}
	}
	return peer.Unmap()
}

func tvPairingSettings(w http.ResponseWriter, r *http.Request, db *sql.DB) (serversettings.Settings, bool) {
	peer := tvLANPeer(w, r)
	if !peer.IsValid() {
		return serversettings.Settings{}, false
	}
	settings, err := serversettings.Get(r.Context(), db)
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "could not read TV pairing settings")
		return serversettings.Settings{}, false
	}
	if !settings.AllowsTVPairingPeer(peer) {
		writeJSONError(w, http.StatusForbidden, "TV pairing is unavailable on this network")
		return serversettings.Settings{}, false
	}
	return settings, true
}

func handleTVServer(db *sql.DB) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		settings, ok := tvPairingSettings(w, r, db)
		if !ok {
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"name": settings.ServerName, "service": "alreadyon", "pairingEnabled": auth.TVPairingEnabled(r.Context(), db), "protocol": 1})
	}
}

func handleTVPIN(db *sql.DB) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		user, ok := requireUser(w, r)
		if !ok {
			return
		}
		switch r.Method {
		case http.MethodGet:
			enabled, err := auth.HasTVPIN(r.Context(), db, user.ID)
			if err != nil {
				writeJSONError(w, 500, "could not read TV pairing settings")
				return
			}
			writeJSON(w, 200, map[string]bool{"enabled": enabled})
		case http.MethodPut:
			var body struct {
				PIN string `json:"pin"`
			}
			if !decodeStrict(w, r, &body) {
				return
			}
			err := auth.SetTVPIN(r.Context(), db, user.ID, body.PIN)
			switch {
			case errors.Is(err, auth.ErrInvalidTVPIN):
				writeJSONError(w, 400, err.Error())
			case errors.Is(err, auth.ErrTVPINTaken):
				writeJSONError(w, 409, err.Error())
			case err != nil:
				writeJSONError(w, 500, "could not save TV PIN")
			default:
				writeJSON(w, 200, map[string]bool{"enabled": true})
			}
		case http.MethodDelete:
			if err := auth.ClearTVPIN(r.Context(), db, user.ID); err != nil {
				writeJSONError(w, 500, "could not remove TV PIN")
				return
			}
			w.WriteHeader(http.StatusNoContent)
		}
	}
}

func handleTVLogin(db *sql.DB, limiter *auth.Limiter, cookieName string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if _, ok := tvPairingSettings(w, r, db); !ok {
			return
		}
		client := "tv:" + auth.ClientAddress(r)
		for _, bucket := range []string{client, "tv:all"} {
			if ok, wait := limiter.Allow(bucket); !ok {
				w.Header().Set("Retry-After", strconv.Itoa(int(wait.Round(time.Second)/time.Second)))
				writeJSONError(w, 429, "Too many TV pairing attempts. Try again later.")
				return
			}
		}
		var body struct {
			Username string `json:"username"`
			PIN      string `json:"pin"`
		}
		if !decodeStrict(w, r, &body) {
			return
		}
		user, ok, err := auth.AuthenticateTVPIN(r.Context(), db, body.Username, body.PIN)
		if err != nil {
			writeJSONError(w, 500, "could not authenticate TV")
			return
		}
		if !ok {
			limiter.Fail(client)
			limiter.Fail("tv:all")
			writeJSONError(w, 401, "Username or TV PIN was not accepted")
			return
		}
		limiter.Succeed(client)
		signInSession(w, r, db, cookieName, http.StatusOK, user, true)
	}
}
