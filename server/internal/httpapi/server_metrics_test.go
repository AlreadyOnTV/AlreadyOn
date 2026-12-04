package httpapi

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"runtime"
	"testing"

	"github.com/alreadyonapp/alreadyon/server/internal/metrics"
)

// A Linux browser can monitor Windows, and vice versa; never infer platform from its agent.
func TestServerMetricsIdentifiesServerPlatform(t *testing.T) {
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/api/server/metrics", nil)
	req.Header.Set("User-Agent", "Windows browser on a different host")
	handleServerMetrics(openTestDB(t)).ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatal(rec.Code, rec.Body.String())
	}
	var history metrics.History
	if err := json.Unmarshal(rec.Body.Bytes(), &history); err != nil {
		t.Fatal(err)
	}
	if history.Platform != runtime.GOOS {
		t.Fatalf("platform = %q, want server OS %q", history.Platform, runtime.GOOS)
	}
}
