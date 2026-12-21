package httpapi

import (
	"context"
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/auth"
	"github.com/alreadyonapp/alreadyon/server/internal/library"
	"github.com/alreadyonapp/alreadyon/server/internal/playback"
)

type blockingWorker struct{}

func (blockingWorker) Run(ctx context.Context, _ playback.Job) error {
	<-ctx.Done()
	return ctx.Err()
}

func TestSameChannelViewersShareACompatibleConversion(t *testing.T) {
	db := openTestDB(t)
	root := t.TempDir()
	path := filepath.Join(root, "sample.mkv")
	if err := os.WriteFile(path, []byte("synthetic"), 0600); err != nil {
		t.Fatal(err)
	}
	clock := &httpClock{time.Date(2026, 9, 29, 12, 0, 0, 0, time.UTC)}
	source := library.ProbeResult{MetadataVersion: 3, Container: "matroska,webm", DurationSeconds: 600, BitRate: 9000000, Streams: []library.StreamInfo{
		{Index: 0, Kind: library.StreamVideo, Codec: "hevc", Profile: "Main", Level: 120, Width: 1920, Height: 1080, PixelFormat: "yuv420p", FrameRate: 24, BitRate: 8000000},
		{Index: 1, Kind: library.StreamAudio, Codec: "aac", Profile: "LC", Channels: 2, SampleRate: 48000, BitRate: 192000}}}
	probe, _ := json.Marshal(source)
	roots, _ := json.Marshal([]string{root})
	for _, q := range []struct {
		sql  string
		args []any
	}{
		{`UPDATE folder_settings SET tv_paths=?,movie_paths='[]',commercial_paths='[]' WHERE id=1`, []any{string(roots)}},
		{`UPDATE playback_settings SET max_processes=4,ladder=0 WHERE id=1`, nil},
		{`INSERT INTO channels(id,number,name) VALUES(999,999,'test')`, nil},
		{`INSERT INTO media_files(id,root_kind,path,size_bytes,modified_unix,first_seen_unix,last_seen_unix,duration_seconds,status,probe_json) VALUES(999,'media',?,9,0,0,0,600,'ok',?)`, []any{path, string(probe)}},
		{`INSERT INTO schedule_entries(channel_id,media_file_id,kind,source_offset_seconds,duration_seconds,starts_at_unix,ends_at_unix) VALUES(999,999,'program',0,600,?,?)`, []any{clock.now.Add(-10 * time.Second).Unix(), clock.now.Add(590 * time.Second).Unix()}},
	} {
		if _, err := db.Exec(q.sql, q.args...); err != nil {
			t.Fatal(err)
		}
	}
	raw, _, err := auth.GenerateAPIKey(context.Background(), db, testOwnerID(t, db), "test")
	if err != nil {
		t.Fatal(err)
	}
	manager, err := playback.NewManager(t.TempDir(), clock, blockingWorker{}, playback.DefaultSettings())
	if err != nil {
		t.Fatal(err)
	}
	defer manager.Close()
	p := NewPlaybackHTTP(db, playback.NewSessions(clock), manager)
	p.Clock = clock
	handler := auth.RequireAuth(db, NewRouter(t.TempDir(), t.TempDir(), db, p))
	tune := func(body string) tuneResponse {
		t.Helper()
		r := httptest.NewRequest("POST", "http://localhost:19900/api/channels/999/tune", strings.NewReader(body))
		r.Header.Set("Authorization", "Bearer "+raw)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		var result tuneResponse
		if w.Code != 201 || json.Unmarshal(w.Body.Bytes(), &result) != nil {
			t.Fatalf("tune: %d %s", w.Code, w.Body.String())
		}
		return result
	}
	device := func(kind string, width, height int, extra string) string {
		return `{` + extra + `"capabilities":{"clientKind":"` + kind + `","hls":true,"mbps":50,"containers":["mp4"],"video":[{"codec":"h264","profile":"High","level":42,"width":` +
			strconv.Itoa(width) + `,"height":` + strconv.Itoa(height) + `,"fps":60,"bitrate":20000000,"pixelFormat":"yuv420p"}],"audio":[{"codec":"aac","channels":2,"sampleRate":48000,"bitrate":320000}]}}`
	}
	tv := tune(device("tv", 1920, 1080, `"maxHeight":1080,`))
	if tv.Plan.Height != 1080 {
		t.Fatalf("tv plan = %+v", tv.Plan)
	}
	// Phone Auto would start at 480p, but the running 1080p conversion is decodable and costs nothing.
	phone := tune(device("phone", 1920, 1080, ""))
	if _, renditions, viewers := manager.Counts(); phone.Plan.Height != 1080 || renditions != 1 || viewers != 2 {
		t.Fatalf("phone did not share: plan=%dp renditions=%d viewers=%d", phone.Plan.Height, renditions, viewers)
	}
	// A 720p-only decoder cannot use the 1080p output and starts its own conversion.
	small := tune(device("phone", 1280, 720, ""))
	if _, renditions, _ := manager.Counts(); small.Plan.Height > 720 || renditions != 2 {
		t.Fatalf("incompatible device: plan=%dp renditions=%d", small.Plan.Height, renditions)
	}
}
