// These isolated fixtures verify TV pairing permissions and brute-force limits.
package httpapi

import (
	"crypto/tls"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/alreadyonapp/alreadyon/server/internal/auth"
)

func TestTVPairingTrustedNetworks(t *testing.T) {
	db := openTestDB(t)
	handler := auth.RequireAuth(db, NewRouter(t.TempDir(), t.TempDir(), db))
	owner := newAuthClientForHandler(t, db, handler)
	if rec := owner.do("POST", "/api/auth/setup", `{"username":"owner","password":"synthetic-owner-pass"}`); rec.Code != http.StatusCreated {
		t.Fatalf("setup: %d %s", rec.Code, rec.Body.String())
	}
	if rec := owner.do("PUT", "/api/auth/tv-pin", `{"pin":"123456"}`); rec.Code != http.StatusOK {
		t.Fatalf("set PIN: %d %s", rec.Code, rec.Body.String())
	}
	check := func(peer string, secure bool, forwardHeader string, want int) []*http.Cookie {
		t.Helper()
		var cookies []*http.Cookie
		for _, endpoint := range []struct{ method, path, body string }{
			{"GET", "/api/tv/server", ""},
			{"POST", "/api/auth/tv-login", `{"username":"owner","pin":"123456"}`},
		} {
			r := httptest.NewRequest(endpoint.method, endpoint.path, strings.NewReader(endpoint.body))
			r.RemoteAddr = peer
			r.Header.Set("User-Agent", "AlreadyOn-Android/TV")
			if secure {
				r.TLS = &tls.ConnectionState{}
			}
			if forwardHeader != "" {
				r.Header.Set(forwardHeader, "for=192.168.50.31")
			}
			rec := httptest.NewRecorder()
			handler.ServeHTTP(rec, r)
			if rec.Code != want {
				t.Fatalf("%s from %s (TLS %t, header %q): got %d, want %d: %s", endpoint.path, peer, secure, forwardHeader, rec.Code, want, rec.Body.String())
			}
			cookies = append(cookies, rec.Result().Cookies()...)
		}
		return cookies
	}
	for _, peer := range []string{"192.168.70.42:1234", "127.0.0.1:1234", "169.254.1.1:1234", "[fe80::10]:1234"} {
		check(peer, true, "", http.StatusOK)
	}
	if rec := owner.do("PUT", "/api/settings/server", `{"tvPairingNetworkMode":"allowlist","tvPairingAllowedSubnets":["192.168.50.0/24","192.168.60.0/24","fd12::/64"]}`); rec.Code != http.StatusOK {
		t.Fatalf("save allowlist: %d %s", rec.Code, rec.Body.String())
	}
	check("192.168.50.42:1234", true, "", http.StatusOK)
	durableCookies := check("192.168.60.42:1234", true, "", http.StatusOK)
	check("[::ffff:192.168.60.42]:1234", true, "", http.StatusOK)
	check("[fd12::42]:1234", true, "", http.StatusOK)
	for _, peer := range []string{"192.168.70.42:1234", "127.0.0.1:1234", "169.254.1.1:1234", "[fe80::10]:1234", "[fd13::42]:1234", "8.8.8.8:1234"} {
		check(peer, true, "", http.StatusForbidden)
	}
	check("192.168.50.42:1234", false, "", http.StatusForbidden)
	check("192.168.50.42:1234", true, "Forwarded", http.StatusForbidden)
	check("192.168.50.42:1234", true, "X-Forwarded-For", http.StatusForbidden)
	if rec := owner.do("PUT", "/api/settings/server", `{"tvPairingAllowedSubnets":["192.168.50.0/24"]}`); rec.Code != http.StatusOK {
		t.Fatalf("remove subnet: %d %s", rec.Code, rec.Body.String())
	}
	check("192.168.60.42:1234", true, "", http.StatusForbidden)
	if len(durableCookies) != 1 || !durableCookies[0].Secure || durableCookies[0].Expires.Year() != 9999 {
		t.Fatalf("expected a durable secure session cookie, got %v", durableCookies)
	}
	r := httptest.NewRequest("GET", "/api/auth/status", nil)
	r.RemoteAddr = "192.168.60.42:1234"
	r.TLS = &tls.ConnectionState{}
	r.AddCookie(durableCookies[0])
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, r)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"authenticated":true`) {
		t.Fatalf("session should survive removing its original subnet: %d %s", rec.Code, rec.Body.String())
	}
}

func TestTVPairingAccountIsolationAndLocalBoundary(t *testing.T) {
	db := openTestDB(t)
	owner, err := auth.CreateAccount(t.Context(), db, "owner", "synthetic-owner-pass")
	if err != nil {
		t.Fatal(err)
	}
	viewer, err := auth.CreateUser(t.Context(), db, auth.NewUser{Username: "viewer", Password: "synthetic-viewer-pass", Role: auth.RoleViewer})
	if err != nil {
		t.Fatal(err)
	}
	if err := auth.SetTVPIN(t.Context(), db, owner.ID, "123456"); err != nil {
		t.Fatal(err)
	}
	if err := auth.SetTVPIN(t.Context(), db, viewer.ID, "654321"); err != nil {
		t.Fatal(err)
	}
	handler := auth.RequireAuth(db, NewRouter(t.TempDir(), t.TempDir(), db))
	request := func(pin, peer string, secure bool) *httptest.ResponseRecorder {
		r := httptest.NewRequest("POST", "/api/auth/tv-login", strings.NewReader(`{"username":"viewer","pin":"`+pin+`"}`))
		r.Header.Set("User-Agent", "AlreadyOn-Android/TV")
		r.RemoteAddr = peer
		r.Header.Set("X-Forwarded-For", "192.168.1.2")
		if strings.HasPrefix(peer, "192.168.") {
			r.Header.Del("X-Forwarded-For")
		}
		if secure {
			r.TLS = &tls.ConnectionState{}
		}
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		return w
	}
	for _, boundary := range []struct {
		peer   string
		secure bool
	}{{"8.8.8.8:1234", true}, {"192.168.1.2:1234", false}} {
		if w := request("654321", boundary.peer, boundary.secure); w.Code != 403 {
			t.Fatalf("boundary: %d %s", w.Code, w.Body.String())
		}
	}
	forwarded := httptest.NewRequest("POST", "/api/auth/tv-login", strings.NewReader(`{"username":"viewer","pin":"654321"}`))
	forwarded.TLS = &tls.ConnectionState{}
	forwarded.RemoteAddr = "192.168.1.2:1234"
	forwarded.Header.Set("X-Forwarded-For", "8.8.8.8")
	rejected := httptest.NewRecorder()
	handler.ServeHTTP(rejected, forwarded)
	if rejected.Code != 403 {
		t.Fatal("proxied internet peer allowed to pair")
	}
	wrongUser := httptest.NewRequest("POST", "/api/auth/tv-login", strings.NewReader(`{"username":"owner","pin":"654321"}`))
	wrongUser.RemoteAddr = "192.168.1.2:1234"
	wrongUser.TLS = &tls.ConnectionState{}
	denied := httptest.NewRecorder()
	handler.ServeHTTP(denied, wrongUser)
	if denied.Code != 401 {
		t.Fatal("PIN accepted with another account's username")
	}
	w := request("654321", "192.168.1.2:1234", true)
	if w.Code != 200 || !strings.Contains(w.Body.String(), `"username":"viewer"`) {
		t.Fatalf("viewer pairing: %d %s", w.Code, w.Body.String())
	}
	cookies := w.Result().Cookies()
	if len(cookies) == 0 || !cookies[0].Secure || cookies[0].Expires.Year() != 9999 {
		t.Fatal("missing secure TV session")
	}
	var expiry int64
	if err := db.QueryRow("SELECT expires_at_unix FROM browser_sessions WHERE user_id=?", viewer.ID).Scan(&expiry); err != nil || expiry != auth.NeverExpiresUnix {
		t.Fatal("PIN-paired sessions must remain signed in until revoked")
	}
	// Status refresh upgrades a saved legacy cookie only while its session is authenticated.
	statusRequest := httptest.NewRequest("GET", "/api/auth/status", nil)
	statusRequest.TLS = &tls.ConnectionState{}
	statusRequest.AddCookie(cookies[0])
	statusResponse := httptest.NewRecorder()
	handler.ServeHTTP(statusResponse, statusRequest)
	refreshed := statusResponse.Result().Cookies()
	if statusResponse.Code != 200 || len(refreshed) != 1 || refreshed[0].Expires.Year() != 9999 || !refreshed[0].Secure {
		t.Fatal("native status must refresh its durable secure cookie")
	}
	r := httptest.NewRequest("GET", "/api/auth/tv-pin", nil)
	r.AddCookie(cookies[0])
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, r)
	if rec.Code != 200 || strings.Contains(rec.Body.String(), "654321") {
		t.Fatalf("own status: %d %s", rec.Code, rec.Body.String())
	}
	r = httptest.NewRequest("DELETE", "/api/auth/tv-pin", nil)
	r.AddCookie(cookies[0])
	rec = httptest.NewRecorder()
	handler.ServeHTTP(rec, r)
	if rec.Code != 204 {
		t.Fatalf("delete: %d", rec.Code)
	}
	if enabled, _ := auth.HasTVPIN(t.Context(), db, owner.ID); !enabled {
		t.Fatal("viewer removed owner's PIN")
	}
	if w := request("654321", "192.168.1.2:1234", true); w.Code != 401 {
		t.Fatal("removed PIN still pairs")
	}
}

func TestTVPINCanBeSharedWithoutSharingAccountSessions(t *testing.T) {
	db := openTestDB(t)
	handler := auth.RequireAuth(db, NewRouter(t.TempDir(), t.TempDir(), db))
	owner := newAuthClientForHandler(t, db, handler)
	if w := owner.do("POST", "/api/auth/setup", `{"username":"owner","password":"synthetic-owner-pass"}`); w.Code != http.StatusCreated {
		t.Fatalf("setup: %d %s", w.Code, w.Body.String())
	}
	if _, err := auth.CreateUser(t.Context(), db, auth.NewUser{Username: "viewer", Password: "synthetic-viewer-pass", Role: auth.RoleViewer}); err != nil {
		t.Fatal(err)
	}
	viewer := newAuthClientForHandler(t, db, handler)
	if w := viewer.do("POST", "/api/auth/login", `{"username":"viewer","password":"synthetic-viewer-pass"}`); w.Code != http.StatusOK {
		t.Fatalf("viewer login: %d %s", w.Code, w.Body.String())
	}
	for _, account := range []*authClient{owner, viewer} {
		if w := account.do("PUT", "/api/auth/tv-pin", `{"pin":"001234"}`); w.Code != http.StatusOK {
			t.Fatalf("save shared PIN: %d %s", w.Code, w.Body.String())
		}
	}

	pair := func(username string, want int) *authClient {
		t.Helper()
		r := httptest.NewRequest("POST", "https://media.test:19900/api/auth/tv-login", strings.NewReader(fmt.Sprintf(`{"username":%q,"pin":"001234"}`, username)))
		r.RemoteAddr = "192.168.1.2:1234"
		r.Header.Set("User-Agent", "AlreadyOn-Apple/1 (Apple TV; tvOS)")
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		if w.Code != want {
			t.Fatalf("pair %s: got %d, want %d: %s", username, w.Code, want, w.Body.String())
		}
		if want != http.StatusOK {
			return nil
		}
		cookies := w.Result().Cookies()
		if len(cookies) != 1 || !cookies[0].Secure || cookies[0].Expires.Year() != 9999 {
			t.Fatalf("pair %s: missing durable secure cookie", username)
		}
		client := newAuthClientForHandler(t, db, handler)
		client.cookie = cookies[0]
		if got := authStatus(t, client); !got.Authenticated || got.Username != username {
			t.Fatalf("pair %s: session belongs to %q", username, got.Username)
		}
		return client
	}
	ownerTV := pair("owner", http.StatusOK)
	viewerTV := pair("viewer", http.StatusOK)

	viewerCookie := viewerTV.cookie
	if w := viewerTV.do("POST", "/api/auth/logout", ""); w.Code != http.StatusNoContent {
		t.Fatalf("viewer TV logout: %d %s", w.Code, w.Body.String())
	}
	viewerTV.cookie = viewerCookie
	if authStatus(t, viewerTV).Authenticated || !authStatus(t, ownerTV).Authenticated {
		t.Fatal("logging out of one account's TV must revoke only that session")
	}
	if w := viewer.do("DELETE", "/api/auth/tv-pin", ""); w.Code != http.StatusNoContent {
		t.Fatalf("remove viewer PIN: %d %s", w.Code, w.Body.String())
	}
	pair("viewer", http.StatusUnauthorized)
	pair("owner", http.StatusOK)
}

func TestTVPINValidationDisabledAndThrottling(t *testing.T) {
	db := openTestDB(t)
	owner, _ := auth.CreateAccount(t.Context(), db, "owner", "synthetic-owner-pass")
	for _, pin := range []string{"12345", "1234567890123", "12345a", "１２３４５６"} {
		if err := auth.SetTVPIN(t.Context(), db, owner.ID, pin); err != auth.ErrInvalidTVPIN {
			t.Fatalf("invalid PIN accepted: %v", err)
		}
	}
	if err := auth.SetTVPIN(t.Context(), db, owner.ID, "001234"); err != nil {
		t.Fatal(err)
	}
	if _, ok, err := auth.AuthenticateTVPIN(t.Context(), db, "owner", "001234"); err != nil || !ok {
		t.Fatalf("leading zeros: %v %v", ok, err)
	}
	_, _ = db.Exec(`UPDATE users SET must_change_password = 1 WHERE id = ?`, owner.ID)
	if _, ok, _ := auth.AuthenticateTVPIN(t.Context(), db, "owner", "001234"); ok {
		t.Fatal("forced password change bypassed")
	}
	_, _ = db.Exec(`UPDATE users SET disabled = 1, must_change_password = 0 WHERE id = ?`, owner.ID)
	if _, ok, _ := auth.AuthenticateTVPIN(t.Context(), db, "owner", "001234"); ok {
		t.Fatal("disabled account paired")
	}
	handler := auth.RequireAuth(db, NewRouter(t.TempDir(), t.TempDir(), db))
	for i := 0; i < 6; i++ {
		r := httptest.NewRequest("POST", "/api/auth/tv-login", strings.NewReader(`{"username":"owner","pin":"999999"}`))
		r.TLS = &tls.ConnectionState{}
		r.RemoteAddr = "192.168.1.4:1234"
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		expected := 401
		if i == 5 {
			expected = 429
		}
		if w.Code != expected {
			t.Fatalf("attempt %d: %d", i, w.Code)
		}
	}
}

// The Apple viewer checks a saved native session through public auth status at
// startup and receives a Bearer challenge on protected calls during playback.
func TestAppleNativeSessionRevocation(t *testing.T) {
	db := openTestDB(t)
	handler := auth.RequireAuth(db, NewRouter(t.TempDir(), t.TempDir(), db))
	owner := newAuthClientForHandler(t, db, handler)
	if w := owner.do("POST", "/api/auth/setup", `{"username":"owner","password":"synthetic-owner-pass"}`); w.Code != http.StatusCreated {
		t.Fatalf("setup: %d", w.Code)
	}
	if w := owner.do("PUT", "/api/auth/tv-pin", `{"pin":"123456"}`); w.Code != http.StatusOK {
		t.Fatalf("set PIN: %d", w.Code)
	}
	for _, device := range []string{"iPhone; iOS", "Apple TV; tvOS"} {
		t.Run(device, func(t *testing.T) {
			r := httptest.NewRequest("POST", "https://media.test:19900/api/auth/tv-login", strings.NewReader(`{"username":"owner","pin":"123456"}`))
			r.RemoteAddr = "192.168.1.2:1234"
			r.Header.Set("Origin", "https://media.test:19900")
			r.Header.Set("User-Agent", "AlreadyOn-Apple/1 ("+device+")")
			w := httptest.NewRecorder()
			handler.ServeHTTP(w, r)
			cookies := w.Result().Cookies()
			if w.Code != http.StatusOK || len(cookies) != 1 || !cookies[0].Secure || cookies[0].Expires.Year() != 9999 {
				t.Fatalf("expected a durable native session, status %d", w.Code)
			}
			viewer := newAuthClientForHandler(t, db, handler)
			viewer.cookie = cookies[0]
			if !authStatus(t, viewer).Authenticated {
				t.Fatal("saved session rejected before revocation")
			}
			if result := owner.do("POST", "/api/auth/sessions/revoke", `{"scope":"others"}`); result.Code != http.StatusOK {
				t.Fatalf("revoke: %d", result.Code)
			}
			if authStatus(t, viewer).Authenticated || !authStatus(t, owner).Authenticated {
				t.Fatal("revocation must sign out only the native session")
			}
			if result := viewer.do("POST", "/api/playback/status", "{}"); result.Code != http.StatusUnauthorized || result.Header().Get("WWW-Authenticate") != "Bearer" {
				t.Fatalf("expected account challenge on playback status, got %d", result.Code)
			}
		})
	}
}
