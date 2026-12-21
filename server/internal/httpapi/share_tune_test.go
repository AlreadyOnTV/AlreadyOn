package httpapi

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/auth"
	"github.com/alreadyonapp/alreadyon/server/internal/library"
	"github.com/alreadyonapp/alreadyon/server/internal/logging"
	"github.com/alreadyonapp/alreadyon/server/internal/playback"
)

type blockingWorker struct{}

func (blockingWorker) Run(ctx context.Context, _ playback.Job) error {
	<-ctx.Done()
	return ctx.Err()
}

type shareFixture struct {
	p       *PlaybackHTTP
	manager *playback.Manager
	handler http.Handler
	keys    []string
}

// newShareFixture serves channel 999 from a 1080p HEVC file that every test
// device must convert; each API key is a separate device.
func newShareFixture(t *testing.T, devices int) shareFixture {
	t.Helper()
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
	f := shareFixture{}
	for i := range devices {
		raw, _, err := auth.GenerateAPIKey(context.Background(), db, testOwnerID(t, db), "device "+strconv.Itoa(i))
		if err != nil {
			t.Fatal(err)
		}
		f.keys = append(f.keys, raw)
	}
	manager, err := playback.NewManager(t.TempDir(), clock, blockingWorker{}, playback.DefaultSettings())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = manager.Close() })
	f.manager = manager
	f.p = NewPlaybackHTTP(db, playback.NewSessions(clock), manager)
	f.p.Clock = clock
	f.handler = auth.RequireAuth(db, NewRouter(t.TempDir(), t.TempDir(), db, f.p))
	return f
}

// post sends body to path as device and returns the status and response.
func (f shareFixture) post(device int, path, body string) (int, []byte) {
	r := httptest.NewRequest("POST", "http://localhost:19900"+path, strings.NewReader(body))
	r.Header.Set("Authorization", "Bearer "+f.keys[device])
	w := httptest.NewRecorder()
	f.handler.ServeHTTP(w, r)
	return w.Code, w.Body.Bytes()
}

func (f shareFixture) tune(t *testing.T, device int, body string) tuneResponse {
	t.Helper()
	code, raw := f.post(device, "/api/channels/999/tune", body)
	var result tuneResponse
	if code != 201 || json.Unmarshal(raw, &result) != nil {
		t.Fatalf("tune: %d %s", code, raw)
	}
	return result
}

func shareDevice(kind string, width, height int, extra string) string {
	return `{` + extra + `"capabilities":{"clientKind":"` + kind + `","hls":true,"mbps":50,"containers":["mp4"],"video":[{"codec":"h264","profile":"High","level":42,"width":` +
		strconv.Itoa(width) + `,"height":` + strconv.Itoa(height) + `,"fps":60,"bitrate":20000000,"pixelFormat":"yuv420p"}],"audio":[{"codec":"aac","channels":2,"sampleRate":48000,"bitrate":320000}]}}`
}

func TestSameChannelViewersShareACompatibleConversion(t *testing.T) {
	f := newShareFixture(t, 1)
	manager := f.manager
	tune := func(body string) tuneResponse { t.Helper(); return f.tune(t, 0, body) }
	device := shareDevice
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

func TestNewViewerWaitsWhileAnotherLowersItsQuality(t *testing.T) {
	f := newShareFixture(t, 2)
	// Room for 1440 rungs of conversion: one 1080p stream, or two at 720p.
	f.manager.SetAdmissionPolicy(func(active []playback.Job, candidate playback.Job) error {
		total := playback.PlanQualityHeight(candidate.Plan)
		for _, job := range active {
			total += playback.PlanQualityHeight(job.Plan)
		}
		if total > 1440 {
			return playback.ErrBusy
		}
		return nil
	})
	tv := f.tune(t, 0, shareDevice("tv", 1920, 1080, `"maxHeight":1080,`))
	tvSession, err := f.p.Sessions.Validate(tv.Token, 999)
	if err != nil || tv.Plan.Height != 1080 || tv.ServerCeiling != 0 {
		t.Fatalf("tv = %+v, %v", tv.Plan, err)
	}
	// A 720p-only phone cannot share the 1080p conversion.
	phone := shareDevice("phone", 1280, 720, `"maxHeight":720,`)
	code, raw := f.post(1, "/api/channels/999/tune", phone)
	if code != 503 || !strings.Contains(string(raw), `"makingRoom":true`) || !strings.Contains(string(raw), `"code":"stream_capacity"`) {
		t.Fatalf("phone = %d %s", code, raw)
	}
	status := func() tuneResponse {
		t.Helper()
		code, raw := f.post(0, "/api/playback/status", `{"token":"`+tv.Token+`","channelId":999}`)
		var result tuneResponse
		if code != 200 || json.Unmarshal(raw, &result) != nil {
			t.Fatalf("status = %d %s", code, raw)
		}
		return result
	}
	if ceiling := status().ServerCeiling; ceiling != 720 {
		t.Fatalf("tv ceiling = %d", ceiling)
	}
	if code, raw = f.post(1, "/api/channels/999/tune", phone); code != 503 || !strings.Contains(string(raw), `"makingRoom":true`) {
		t.Fatalf("phone retry before the TV lowered = %d %s", code, raw)
	}
	// The TV's replacement is held to the ceiling even when it asks for more.
	lowered := f.tune(t, 0, shareDevice("tv", 1920, 1080, `"maxHeight":1080,"replacementToken":"`+tv.Token+`",`))
	if lowered.Plan.Height != 720 || lowered.ServerCeiling != 720 {
		t.Fatalf("replacement = %dp ceiling %d", lowered.Plan.Height, lowered.ServerCeiling)
	}
	f.manager.Release(tvSession.StreamKey, tvSession.ID)
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		if processes, _, _ := f.manager.Counts(); processes == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("old TV conversion did not stop")
		}
	}
	if admitted := f.tune(t, 1, phone); admitted.Plan.Height != 720 || admitted.ServerCeiling != 0 {
		t.Fatalf("phone = %dp ceiling %d", admitted.Plan.Height, admitted.ServerCeiling)
	}
}

func TestRefusedQualityStepUpIsNotLoggedAsAFailure(t *testing.T) {
	f := newShareFixture(t, 1)
	f.manager.SetAdmissionPolicy(func(_ []playback.Job, candidate playback.Job) error {
		if playback.PlanQualityHeight(candidate.Plan) > 720 {
			return playback.ErrBusy
		}
		return nil
	})
	auto := func(height int, extra, caps string) string {
		return strings.Replace(shareDevice("web", 1920, 1080, extra), `"capabilities":{`,
			`"capabilities":{`+caps+`"autoMaxHeight":`+strconv.Itoa(height)+`,`, 1)
	}
	web := f.tune(t, 0, auto(720, "", ""))
	// The retained log is a bounded buffer, so select this request's entries by time.
	before := time.Now()
	code, _ := f.post(0, "/api/channels/999/tune", auto(1080, `"replacementToken":"`+web.Token+`",`, `"autoReplacement":true,`))
	if code != http.StatusServiceUnavailable {
		t.Fatalf("step up = %d", code)
	}
	declined := false
	for _, entry := range logging.Default.Entries(nil, 0) {
		if entry.Time.Before(before) {
			continue
		}
		if strings.Contains(entry.Message, "stream failed") {
			t.Fatalf("refused step up logged as a failure: %+v", entry)
		}
		declined = declined || entry.Level == logging.LevelInfo && strings.Contains(entry.Message, "quality change declined")
	}
	if !declined {
		t.Fatal("refused step up was not logged")
	}
}

func TestAutoStepUpThatPlansNoHigherIsRefused(t *testing.T) {
	f := newShareFixture(t, 1)
	auto := func(height int, replacing string) string {
		extra, caps := "", ""
		if replacing != "" {
			extra, caps = `"replacementToken":"`+replacing+`",`, `"autoReplacement":true,`
		}
		return strings.Replace(shareDevice("tv", 3840, 2160, extra), `"capabilities":{`,
			`"capabilities":{`+caps+`"autoMaxHeight":`+strconv.Itoa(height)+`,`, 1)
	}
	tv := f.tune(t, 0, auto(1080, ""))
	session, err := f.p.Sessions.Validate(tv.Token, 999)
	if err != nil || tv.Plan.Height != 1080 {
		t.Fatalf("tv = %+v, %v", tv.Plan, err)
	}
	// The source is 1080p, so a 4K step up would only duplicate the conversion.
	code, raw := f.post(0, "/api/channels/999/tune", auto(2160, tv.Token))
	if code != http.StatusUnprocessableEntity || !strings.Contains(string(raw), `"code":"quality_unavailable"`) {
		t.Fatalf("step up = %d %s", code, raw)
	}
	stream, err := f.manager.Inspect(session.StreamKey, session.ID)
	if processes, renditions, _ := f.manager.Counts(); err != nil || processes != 1 || renditions != 1 || stream.Job.AttainableHeight != 1080 {
		t.Fatalf("processes=%d renditions=%d attainable=%d err=%v", processes, renditions, stream.Job.AttainableHeight, err)
	}
}

func TestSharedViewersFollowALoweredConversionTogether(t *testing.T) {
	f := newShareFixture(t, 3)
	f.manager.SetAdmissionPolicy(func(active []playback.Job, candidate playback.Job) error {
		total := playback.PlanQualityHeight(candidate.Plan)
		for _, job := range active {
			total += playback.PlanQualityHeight(job.Plan)
		}
		if total > 1440 {
			return playback.ErrBusy
		}
		return nil
	})
	tvDevice := shareDevice("tv", 1920, 1080, `"maxHeight":1080,`)
	tv := f.tune(t, 0, tvDevice)
	phone := f.tune(t, 1, shareDevice("phone", 1920, 1080, ""))
	if _, renditions, viewers := f.manager.Counts(); renditions != 1 || viewers != 2 {
		t.Fatalf("phone did not share: renditions=%d viewers=%d", renditions, viewers)
	}
	// A 720p-only newcomer asks the shared 1080p conversion to step down.
	if code, raw := f.post(2, "/api/channels/999/tune", shareDevice("web", 1280, 720, `"maxHeight":720,`)); code != 503 || !strings.Contains(string(raw), `"makingRoom":true`) {
		t.Fatalf("newcomer = %d %s", code, raw)
	}
	lowered := f.tune(t, 0, shareDevice("tv", 1920, 1080, `"maxHeight":1080,"replacementToken":"`+tv.Token+`",`))
	if lowered.Plan.Height != 720 {
		t.Fatalf("tv replacement = %dp", lowered.Plan.Height)
	}
	// The phone joins the TV's replacement instead of starting a third conversion.
	followed := f.tune(t, 1, shareDevice("phone", 1920, 1080, `"replacementToken":"`+phone.Token+`",`))
	if processes, renditions, _ := f.manager.Counts(); followed.Plan.Height != 720 || processes != 2 || renditions != 2 {
		t.Fatalf("phone = %dp, processes=%d renditions=%d", followed.Plan.Height, processes, renditions)
	}
}

func TestNextProgrammeCreditsTheViewersEndingConversion(t *testing.T) {
	f := newShareFixture(t, 1)
	// The playing programme ends in five seconds, when the next is prepared.
	end := time.Date(2026, 9, 29, 12, 0, 5, 0, time.UTC)
	if _, err := f.p.DB.Exec(`UPDATE schedule_entries SET duration_seconds=15,ends_at_unix=? WHERE channel_id=999`, end.Unix()); err != nil {
		t.Fatal(err)
	}
	if _, err := f.p.DB.Exec(`INSERT INTO schedule_entries(channel_id,media_file_id,kind,source_offset_seconds,duration_seconds,starts_at_unix,ends_at_unix) VALUES(999,999,'program',0,600,?,?)`,
		end.Unix(), end.Add(600*time.Second).Unix()); err != nil {
		t.Fatal(err)
	}
	// Room for one 1080p conversion.
	f.manager.SetAdmissionPolicy(func(active []playback.Job, candidate playback.Job) error {
		total := playback.PlanQualityHeight(candidate.Plan)
		for _, job := range active {
			total += playback.PlanQualityHeight(job.Plan)
		}
		if total > 1080 {
			return playback.ErrBusy
		}
		return nil
	})
	web := f.tune(t, 0, shareDevice("web", 1920, 1080, `"maxHeight":1080,`))
	next := `"maxHeight":1080,"entryStartsAt":"` + end.Format(time.RFC3339) + `",`
	// Without the credit the server would ask this viewer's own stream to make room.
	prepared := f.tune(t, 0, shareDevice("web", 1920, 1080, next+`"previousProgramToken":"`+web.Token+`",`))
	if _, renditions, _ := f.manager.Counts(); prepared.Plan.Height != 1080 || renditions != 2 {
		t.Fatalf("next programme = %dp with %d renditions, want 1080p overlapping the ending one", prepared.Plan.Height, renditions)
	}
}
