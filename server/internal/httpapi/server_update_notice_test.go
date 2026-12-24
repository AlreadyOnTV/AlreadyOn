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

// The fixture records accepted requests without touching a package manager.
type noticeTestSource struct {
	candidate guideUpdateCandidate
	started   int
}

func (s *noticeTestSource) Pending(context.Context) (*guideUpdateCandidate, error) {
	return &s.candidate, nil
}

func (s *noticeTestSource) Start(context.Context, string) (guideUpdateStart, error) {
	s.started++
	return guideUpdateStart{Message: "Simulation complete", Simulated: true}, nil
}

func TestGuideUpdateNoticeOwnerActions(t *testing.T) {
	db := openTestDB(t)
	owner := testOwnerID(t, db)
	source := &noticeTestSource{candidate: guideUpdateCandidate{ID: "candidate-1", Version: "26.12.24-nightly"}}
	backend := guideUpdateBackend{installed: installedServerBuild{InstallationType: "deb", ReleaseChannel: "nightly"}, source: source}
	mux := http.NewServeMux()
	registerGuideUpdateNotice(mux, db, func() guideUpdateBackend { return backend }, time.Now)
	request := func(method, op, body string, role auth.Role) *httptest.ResponseRecorder {
		t.Helper()
		r := httptest.NewRequest(method, "/api/admin/server-updates/"+op, strings.NewReader(body))
		r = r.WithContext(auth.WithUser(r.Context(), auth.User{ID: owner, Role: role}))
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, r)
		return w
	}
	if w := request("GET", "notice", "", auth.RoleOwner); w.Code != 200 || !strings.Contains(w.Body.String(), source.candidate.ID) {
		t.Fatal(w.Code, w.Body.String())
	}
	for _, op := range []string{"notice", "dismiss", "apply"} {
		method := "POST"
		if op == "notice" {
			method = "GET"
		}
		if w := request(method, op, `{"id":"candidate-1"}`, auth.RoleViewer); w.Code != http.StatusForbidden {
			t.Fatal(op, w.Code)
		}
	}
	if w := request("POST", "apply", `{"id":"stale"}`, auth.RoleOwner); w.Code != http.StatusConflict || source.started != 0 {
		t.Fatal(w.Code, source.started)
	}
	if w := request("POST", "apply", `{"id":"candidate-1"}`, auth.RoleOwner); w.Code != http.StatusAccepted || source.started != 1 {
		t.Fatal(w.Code, source.started)
	}
	if w := request("POST", "dismiss", `{"id":"candidate-1"}`, auth.RoleOwner); w.Code != http.StatusNoContent {
		t.Fatal(w.Code, w.Body.String())
	}
	if w := request("GET", "notice", "", auth.RoleOwner); !strings.Contains(w.Body.String(), `"update":null`) {
		t.Fatal(w.Body.String())
	}
	source.candidate.ID = "candidate-2"
	if w := request("GET", "notice", "", auth.RoleOwner); !strings.Contains(w.Body.String(), "candidate-2") {
		t.Fatal(w.Body.String())
	}
	// Even a configured candidate source cannot activate a Docker install.
	backend.installed.InstallationType = "docker"
	if w := request("GET", "notice", "", auth.RoleOwner); !strings.Contains(w.Body.String(), `"update":null`) {
		t.Fatal(w.Body.String())
	}
	if w := request("POST", "apply", `{"id":"candidate-2"}`, auth.RoleOwner); w.Code != http.StatusConflict || source.started != 1 {
		t.Fatal(w.Code, source.started)
	}
}
