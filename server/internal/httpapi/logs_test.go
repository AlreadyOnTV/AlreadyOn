package httpapi

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/logging"
)

func TestLogsReportTheServerTimeZone(t *testing.T) {
	saved := time.Local
	t.Cleanup(func() { time.Local = saved })
	loc, err := time.LoadLocation("America/New_York")
	if err != nil {
		t.Skip("no zone data")
	}
	time.Local = loc
	logging.Info("time zone test entry")
	rec := httptest.NewRecorder()
	handleLogs(rec, httptest.NewRequest(http.MethodGet, "/api/logs?limit=5", nil))
	var got struct {
		TimeZone string `json:"timeZone"`
		Entries  []struct{ Time string }
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil || got.TimeZone != "America/New_York" || len(got.Entries) == 0 {
		t.Fatalf("%d %s %v", rec.Code, rec.Body.String(), err)
	}
	parsed, err := time.Parse(time.RFC3339Nano, got.Entries[len(got.Entries)-1].Time)
	if err != nil {
		t.Fatal(err)
	}
	if _, offset := parsed.Zone(); offset != -4*3600 && offset != -5*3600 {
		t.Fatalf("entry time is not in the server zone: %s", got.Entries[len(got.Entries)-1].Time)
	}
}

func TestLogsFindOlderMatchesAtThePausedCutoff(t *testing.T) {
	logging.Warn("log filter fixture warning")
	logging.Error("log filter fixture error")
	// Fill the live window with Info so the warning and error require a server-side search.
	for range 250 {
		logging.Info("log filter fixture info")
	}
	get := func(query string) logsResponse {
		t.Helper()
		rec := httptest.NewRecorder()
		handleLogs(rec, httptest.NewRequest(http.MethodGet, "/api/logs?"+query, nil))
		var result logsResponse
		if err := json.Unmarshal(rec.Body.Bytes(), &result); err != nil || rec.Code != http.StatusOK {
			t.Fatalf("%d %s %v", rec.Code, rec.Body.String(), err)
		}
		return result
	}
	initial := get("limit=250")
	if len(initial.Entries) != 250 || initial.Entries[0].Level != "info" || initial.Through == "" {
		t.Fatal("expected an Info-only window with a pause cutoff")
	}
	logging.Warn("log filter fixture warning after pause")
	query := "levels=warn,error&limit=2"
	paused := get(query + "&through=" + url.QueryEscape(initial.Through))
	if paused.Through != initial.Through || len(paused.Entries) != 2 ||
		paused.Entries[0].Message != "log filter fixture warning" || paused.Entries[1].Message != "log filter fixture error" {
		t.Fatalf("paused response must use older matches in order: %+v", paused)
	}
	live := get(query)
	if len(live.Entries) != 2 || live.Entries[0].Message != "log filter fixture error" ||
		live.Entries[1].Message != "log filter fixture warning after pause" {
		t.Fatalf("live response must use the newest matches in order: %+v", live)
	}
}
