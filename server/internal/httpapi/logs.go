package httpapi

import (
	"encoding/json"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/logging"
)

const (
	defaultLogsLimit = 100
	maxLogsLimit     = 1000
)

type logEntryResponse struct {
	Time    string `json:"time"`
	Level   string `json:"level"`
	Message string `json:"message"`
}

type logsResponse struct {
	// TimeZone is the server's IANA zone; the viewer shows entries in it.
	TimeZone string             `json:"timeZone"`
	Through  string             `json:"through"`
	Entries  []logEntryResponse `json:"entries"`
}

// handleLogs applies the selected levels and optional pause cutoff before taking
// the newest entries, so older matching entries can fill the viewer's window.
func handleLogs(w http.ResponseWriter, r *http.Request) {
	query := r.URL.Query()
	levels := parseLevels(query.Get("levels"))
	limit := parseLimit(query.Get("limit"))
	var through time.Time
	if raw := query.Get("through"); raw != "" {
		var err error
		through, err = time.Parse(time.RFC3339Nano, raw)
		if err != nil || through.IsZero() {
			http.Error(w, "invalid log cutoff", http.StatusBadRequest)
			return
		}
	}

	entries, through := logging.Default.EntriesThrough(levels, limit, through)
	resp := logsResponse{
		TimeZone: time.Local.String(),
		Through:  through.UTC().Format(time.RFC3339Nano),
		Entries:  make([]logEntryResponse, 0, len(entries)),
	}
	for _, e := range entries {
		resp.Entries = append(resp.Entries, logEntryResponse{
			Time:    e.Time.In(time.Local).Format(time.RFC3339Nano),
			Level:   string(e.Level),
			Message: e.Message,
		})
	}

	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(resp)
}

func parseLevels(raw string) []logging.Level {
	if raw == "" {
		return nil
	}
	var levels []logging.Level
	for _, part := range strings.Split(raw, ",") {
		l := logging.Level(strings.ToLower(strings.TrimSpace(part)))
		if l.IsValid() {
			levels = append(levels, l)
		}
	}
	return levels
}

func parseLimit(raw string) int {
	if raw == "" {
		return defaultLogsLimit
	}
	n, err := strconv.Atoi(raw)
	if err != nil || n <= 0 {
		return defaultLogsLimit
	}
	if n > maxLogsLimit {
		return maxLogsLimit
	}
	return n
}
