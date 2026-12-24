package httpapi

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/auth"
)

// Exercise scheduling and provisioning without starting an operating-system service.
type automationFixture struct {
	noticeTestSource
	available, busy bool
}

func (f *automationFixture) Available() bool                                      { return f.available }
func (f *automationFixture) Busy() (bool, error)                                  { return f.busy, nil }
func (f *automationFixture) Status(context.Context) (*guideUpdateProgress, error) { return nil, nil }

func TestWindowsAutomationOwnerAndProvisioning(t *testing.T) {
	db := openTestDB(t)
	source := &automationFixture{}
	backend := guideUpdateBackend{installed: installedServerBuild{InstallationType: "windows"}, source: source}
	mux := http.NewServeMux()
	registerWindowsUpdatePolicy(mux, db, func() guideUpdateBackend { return backend })
	call := func(method string, role auth.Role, body string) *httptest.ResponseRecorder {
		r := httptest.NewRequest(method, "/api/admin/server-updates/automation", strings.NewReader(body))
		r = r.WithContext(auth.WithUser(r.Context(), auth.User{ID: 1, Role: role}))
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, r)
		return w
	}
	w := call("GET", auth.RoleOwner, "")
	if w.Code != 200 || !strings.Contains(w.Body.String(), `"enabled":false`) {
		t.Fatalf("default policy: %d %s", w.Code, w.Body)
	}
	const enable = `{"enabled":true,"windowStart":"23:30","windowEnd":"05:00"}`
	for _, test := range []struct {
		role string
		body string
		want int
	}{
		{string(auth.RoleViewer), enable, 403},
		{string(auth.RoleOwner), enable, 409},
		{string(auth.RoleOwner), `{"enabled":true,"windowStart":"03:00","windowEnd":"03:00"}`, 400},
	} {
		if w := call("PUT", auth.Role(test.role), test.body); w.Code != test.want {
			t.Fatalf("policy status %d, want %d: %s", w.Code, test.want, w.Body)
		}
	}
	source.available = true
	if w := call("PUT", auth.RoleOwner, enable); w.Code != 200 || !strings.Contains(w.Body.String(), `"enabled":true`) {
		t.Fatalf("could not enable: %d %s", w.Code, w.Body)
	}
	backend.installed.InstallationType = "docker"
	if w := call("PUT", auth.RoleOwner, enable); w.Code != 404 {
		t.Fatalf("automation exposed for Docker: %d", w.Code)
	}
}

func TestWindowsAutomationDefersAndClaimsAnOvernightWindowOnce(t *testing.T) {
	db := openTestDB(t)
	fixture := &automationFixture{available: true}
	fixture.candidate = guideUpdateCandidate{ID: "nightly:417:93", BuildNumber: 417}
	backend := guideUpdateBackend{installed: installedServerBuild{InstallationType: "windows", ReleaseChannel: "nightly"}, source: fixture}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	now := time.Date(2026, 12, 23, 22, 0, 0, 0, time.Local)
	reserved := false
	tick := func(ctx context.Context) {
		tryWindowsAutomaticUpdate(ctx, db, backend, fixture, func() (func(), bool) {
			return func() {}, reserved
		}, func() time.Time { return now })
	}
	tick(ctx)
	if _, err := db.Exec(`UPDATE windows_update_automation SET enabled=1, window_start='23:00', window_end='03:00'`); err != nil {
		t.Fatal(err)
	}
	reserved = true
	tick(ctx)
	reserved = false
	now = now.Add(2 * time.Hour)
	tick(ctx)
	reserved, fixture.busy = true, true
	tick(ctx)
	if fixture.started != 0 {
		t.Fatal("automatic update ran before the window or while work was busy")
	}
	fixture.busy = false
	tick(ctx)
	_, attempted, err := readWindowsUpdatePolicy(ctx, db)
	if err != nil || fixture.started != 1 || attempted != "2026-12-23" {
		t.Fatalf("first overnight attempt: starts %d day %q error %v", fixture.started, attempted, err)
	}
	now = now.Add(2 * time.Hour)
	tick(ctx)
	now = now.Add(time.Hour)
	tick(ctx)
	if fixture.started != 1 {
		t.Fatal("automatic update retried in one maintenance window")
	}
}
