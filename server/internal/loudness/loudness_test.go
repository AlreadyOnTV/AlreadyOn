package loudness

import (
	"context"
	"encoding/json"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/governor"
	"github.com/alreadyonapp/alreadyon/server/internal/storage"
)

func clip(t *testing.T) string {
	t.Helper()
	for _, tool := range []string{"ffmpeg", "ffprobe", "nice", "ionice"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skip(tool + " unavailable")
		}
	}
	path := filepath.Join(t.TempDir(), "quiet.wav")
	cmd := exec.Command("ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3", "-af", "volume=0.1", "-c:a", "pcm_s16le", path)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("%s: %v", out, err)
	}
	return path
}
func TestFullTrackAnalysisAndNormalizedOutput(t *testing.T) {
	path := clip(t)
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	m, state, err := Analyze(ctx, path, 0)
	if err != nil || state != "ready" || m == nil {
		t.Fatalf("%+v %s %v", m, state, err)
	}
	out := filepath.Join(t.TempDir(), "normalized-test-only.wav")
	if raw, err := exec.CommandContext(ctx, "ffmpeg", "-v", "error", "-i", path, "-af", m.Filter(), "-ar", "48000", "-c:a", "pcm_s16le", out).CombinedOutput(); err != nil {
		t.Fatalf("%s %v", raw, err)
	}
	normalized, state, err := Analyze(ctx, out, 0)
	if err != nil || state != "ready" || math.Abs(normalized.Integrated-Target) > 0.5 || normalized.TruePeak > Peak+0.2 {
		t.Fatalf("normalized %+v %s %v", normalized, state, err)
	}
}

// A transient peak should not force the gain to be recalculated when a client
// retunes in the middle of an episode. Exercise encoded stereo and surround.
func TestFixedGainAcrossSourceFormatsAndSeeks(t *testing.T) {
	for _, format := range []struct {
		codec, layout, expression string
	}{
		{"aac", "stereo", "0.02*(1+40*between(t,8,8.01))*sin(2*PI*440*t)|0.02*sin(2*PI*440*t)"},
		{"ac3", "5.1", "0|0|0.03*(1+25*between(t,8,8.01))*sin(2*PI*440*t)|0|0|0"},
	} {
		t.Run(format.codec, func(t *testing.T) {
			input := filepath.Join(t.TempDir(), "source.mkv")
			cmd := exec.Command("ffmpeg", "-v", "error", "-f", "lavfi", "-i",
				"aevalsrc='"+format.expression+"':s=48000:d=16:c="+format.layout,
				"-c:a", format.codec, input)
			if raw, err := cmd.CombinedOutput(); err != nil {
				t.Fatalf("fixture: %s %v", raw, err)
			}
			m, state, err := Analyze(t.Context(), input, 0)
			if err != nil || state != "ready" || m == nil {
				t.Fatal(m, state, err)
			}
			if !strings.Contains(m.Filter(), "alimiter=") {
				t.Fatalf("fixture must require peak limiting: %+v", m)
			}
			var fullLoudness float64
			for _, offset := range []string{"0", "10"} {
				output := filepath.Join(t.TempDir(), "output.m4a")
				cmd := exec.Command("ffmpeg", "-v", "error", "-ss", offset, "-i", input, "-af", m.Filter(), "-ar", "48000", "-ac", "2", "-c:a", "aac", "-b:a", "192k", output)
				if raw, err := cmd.CombinedOutput(); err != nil {
					t.Fatalf("output: %s %v", raw, err)
				}
				n, state, err := Analyze(t.Context(), output, 0)
				if err != nil || state != "ready" || math.Abs(n.Integrated-Target) > 2 || n.TruePeak > Peak+0.2 {
					t.Fatalf("seek %s: %+v %s %v; source %+v", offset, n, state, err, m)
				}
				if offset == "0" {
					fullLoudness = n.Integrated
				} else if math.Abs(n.Integrated-fullLoudness) > 1 {
					t.Fatalf("seek loudness %.1f differs from full output %.1f", n.Integrated, fullLoudness)
				}
			}
		})
	}
}

func summary(integrated, peak string) string {
	return "Summary:\n\n  Integrated loudness:\n    I: " + integrated + " LUFS\n    Threshold: -34.0 LUFS\n\n  Loudness range:\n    LRA: 3.0 LU\n    Threshold: -44.0 LUFS\n\n  True peak:\n    Peak: " + peak + " dBFS\n"
}

func TestMeasurementRejectsSilenceAndInvalidValues(t *testing.T) {
	if m, s, err := parse(summary("-70.0", "-inf")); err != nil || s != "silent" || m != nil {
		t.Fatal(m, s, err)
	}
	for _, raw := range []string{"no summary", "Summary:", summary("NaN", "-20"), summary("-25", "-inf"), summary("-inf", "-20")} {
		if _, _, err := parse(raw); err == nil {
			t.Fatal("accepted invalid measurements", raw)
		}
	}
}

func TestWorkerPersistenceInvalidationAndDisabledDefault(t *testing.T) {
	path := clip(t)
	db, err := storage.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	root, _ := json.Marshal([]string{filepath.Dir(path)})
	if _, err = db.Exec(`UPDATE folder_settings SET tv_paths=?,movie_paths='[]',commercial_paths='[]' WHERE id=1`, string(root)); err != nil {
		t.Fatal(err)
	}
	stat, _ := os.Stat(path)
	if _, err = db.Exec(`INSERT INTO media_files(id,root_kind,path,size_bytes,modified_unix,first_seen_unix,last_seen_unix,status) VALUES(1,'commercial',?,?,?,0,0,'ok')`, path, stat.Size(), stat.ModTime().Unix()); err != nil {
		t.Fatal(err)
	}
	s, err := Get(t.Context(), db.DB)
	if err != nil || s.Enabled || s.Pending != 1 {
		t.Fatal(s, err)
	}
	if err = Request(t.Context(), db.DB); err == nil {
		t.Fatal("Run Now while disabled")
	}
	if err = SetEnabled(t.Context(), db.DB, true); err != nil {
		t.Fatal(err)
	}
	c, err := next(t.Context(), db.DB, 1)
	if err != nil {
		t.Fatal(err)
	}
	process(t.Context(), db.DB, c, 1)
	s, err = Get(t.Context(), db.DB)
	if err != nil || s.Ready != 1 || s.Pending != 0 {
		t.Fatal(s, err)
	}
	m, err := Lookup(t.Context(), db.DB, 1, path, 0)
	if err != nil || m == nil {
		t.Fatal(m, err)
	}
	legacy, _ := json.Marshal(m)
	if _, err = db.Exec(`UPDATE loudness_measurements SET version=2,stream_index=0,measurement=? WHERE media_file_id=1`, legacy); err != nil {
		t.Fatal(err)
	}
	if cached, err := Lookup(t.Context(), db.DB, 1, path, 0); err != nil || cached != nil {
		t.Fatal("opening-sample cache accepted", cached, err)
	}
	s, err = Get(t.Context(), db.DB)
	if err != nil || s.Pending != 1 || s.Ready != 0 {
		t.Fatal("opening sample was not requeued", s, err)
	}
	if _, err = next(t.Context(), db.DB, 2); err != nil {
		t.Fatal("sampled file was not queued", err)
	}
	if _, err = db.Exec(`UPDATE loudness_measurements SET version=? WHERE media_file_id=1`, fullFileVersion); err != nil {
		t.Fatal(err)
	}
	if cached, err := Lookup(t.Context(), db.DB, 1, path, 0); err != nil || cached == nil {
		t.Fatal("full-file cache not reused", cached, err)
	}
	// The worker upgrades the old full-track measurement without decoding it again.
	process(t.Context(), db.DB, c, 2)
	if _, err = next(t.Context(), db.DB, 2); err == nil {
		t.Fatal("valid measurements should not be reanalyzed")
	}
	s, err = Get(t.Context(), db.DB)
	if err != nil || s.Ready != 1 || s.Pending != 0 {
		t.Fatal("legacy full-file measurement was not upgraded", s, err)
	}
	if other, _ := Lookup(t.Context(), db.DB, 1, path, 1); other != nil {
		t.Fatal("wrong track accepted")
	}
	if err = SetEnabled(t.Context(), db.DB, false); err != nil {
		t.Fatal(err)
	}
	if other, _ := Lookup(t.Context(), db.DB, 1, path, 0); other != nil {
		t.Fatal("disabled normalization")
	}
	_ = SetEnabled(t.Context(), db.DB, true)
	if err = os.Chtimes(path, time.Now(), stat.ModTime().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if other, _ := Lookup(t.Context(), db.DB, 1, path, 0); other != nil {
		t.Fatal("stale measurement accepted")
	}
	if _, err = db.Exec(`UPDATE media_files SET modified_unix=modified_unix+1 WHERE id=1`); err != nil {
		t.Fatal(err)
	}
	if _, err = next(t.Context(), db.DB, 2); err != nil {
		t.Fatal("changed file was not queued", err)
	}
}

func TestWorkerMeasuresEntireSelectedAudioTracks(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mixed.mkv")
	// Track 0 has a quiet intro followed by much louder audio; track 1
	// stays quiet. Both must be measured independently over their duration.
	cmd := exec.Command("ffmpeg", "-v", "error", "-f", "lavfi", "-i",
		"aevalsrc='0.01*(1+9*gte(t,3))*sin(2*PI*440*t)':s=48000:d=30",
		"-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=30",
		"-map", "0:a", "-map", "1:a", "-filter:a:1", "volume=0.1", "-c:a", "pcm_s16le", path)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("%s: %v", out, err)
	}
	db, err := storage.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	root, _ := json.Marshal([]string{filepath.Dir(path)})
	if _, err = db.Exec(`UPDATE folder_settings SET tv_paths=?,movie_paths='[]',commercial_paths='[]' WHERE id=1`, string(root)); err != nil {
		t.Fatal(err)
	}
	info, _ := os.Stat(path)
	if _, err = db.Exec(`INSERT INTO media_files(id,root_kind,path,size_bytes,modified_unix,first_seen_unix,last_seen_unix,status) VALUES(1,'media',?,?,?,0,0,'ok')`, path, info.Size(), info.ModTime().Unix()); err != nil {
		t.Fatal(err)
	}
	if err = SetEnabled(t.Context(), db.DB, true); err != nil {
		t.Fatal(err)
	}
	c, err := next(t.Context(), db.DB, 1)
	if err != nil {
		t.Fatal(err)
	}
	// If one track fails, the other is immediately usable. Retry must only
	// measure the missing track; forcing the first to fail again proves reuse.
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Fatal(err)
	}
	wrapper := filepath.Join(t.TempDir(), "ffmpeg")
	writeWrapper := func(failTrack int) {
		t.Helper()
		script := "#!/bin/sh\ncase \" $* \" in *' -map 0:" + strconv.Itoa(failTrack) + " '*) exit 1;; esac\nexec \"" + ffmpeg + "\" \"$@\"\n"
		if err := os.WriteFile(wrapper, []byte(script), 0700); err != nil {
			t.Fatal(err)
		}
	}
	originalPath := os.Getenv("PATH")
	writeWrapper(1)
	t.Setenv("PATH", filepath.Dir(wrapper)+string(os.PathListSeparator)+originalPath)
	process(t.Context(), db.DB, c, 1)
	status, err := Get(t.Context(), db.DB)
	if err != nil || status.Failed != 1 {
		t.Fatal("partial failure not reported", status, err)
	}
	if m, err := Lookup(t.Context(), db.DB, 1, path, 0); err != nil || m == nil {
		t.Fatal("successful track lost", m, err)
	}
	if m, err := Lookup(t.Context(), db.DB, 1, path, 1); err != nil || m != nil {
		t.Fatal("failed track available", m, err)
	}
	writeWrapper(0)
	if err := Request(t.Context(), db.DB); err != nil {
		t.Fatal(err)
	}
	c, err = next(t.Context(), db.DB, 2)
	if err != nil {
		t.Fatal("failed track not queued", err)
	}
	process(t.Context(), db.DB, c, 2)
	status, err = Get(t.Context(), db.DB)
	if err != nil || status.Ready != 1 {
		t.Fatal("retry did not reuse complete track", status, err)
	}
	t.Setenv("PATH", originalPath)
	for _, track := range []int{0, 1} {
		m, err := Lookup(t.Context(), db.DB, 1, path, track)
		if err != nil || m == nil {
			t.Fatal(track, m, err)
		}
		full, state, err := Analyze(t.Context(), path, track)
		if err != nil || state != "ready" || math.Abs(m.Integrated-full.Integrated) > 0.1 {
			t.Fatalf("track %d: stored %+v, full %+v, %s, %v", track, m, full, state, err)
		}
		out := filepath.Join(t.TempDir(), "normalized.wav")
		if raw, err := exec.Command("ffmpeg", "-v", "error", "-i", path, "-map", "0:"+strconv.Itoa(track), "-af", m.Filter(), "-c:a", "pcm_s16le", out).CombinedOutput(); err != nil {
			t.Fatalf("%s: %v", raw, err)
		}
		normalized, state, err := Analyze(t.Context(), out, 0)
		if err != nil || state != "ready" || math.Abs(normalized.Integrated-Target) > 0.5 {
			t.Fatalf("track %d: normalized %+v, %s, %v", track, normalized, state, err)
		}
	}
	a, _ := Lookup(t.Context(), db.DB, 1, path, 0)
	b, _ := Lookup(t.Context(), db.DB, 1, path, 1)
	if math.Abs(a.Integrated-b.Integrated) < 10 {
		t.Fatal("distinct tracks measured alike", a, b)
	}
}

func TestDisablingCancelsActiveAnalysis(t *testing.T) {
	path := clip(t)
	db, err := storage.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	root, _ := json.Marshal([]string{filepath.Dir(path)})
	_, _ = db.Exec(`UPDATE folder_settings SET tv_paths=?,movie_paths='[]',commercial_paths='[]' WHERE id=1`, string(root))
	info, _ := os.Stat(path)
	_, err = db.Exec(`INSERT INTO media_files(id,root_kind,path,size_bytes,modified_unix,first_seen_unix,last_seen_unix,status) VALUES(1,'media',?,?,?,0,0,'ok')`, path, info.Size(), info.ModTime().Unix())
	if err != nil {
		t.Fatal(err)
	}
	tools := t.TempDir()
	started := filepath.Join(tools, "started")
	if err = os.WriteFile(filepath.Join(tools, "ffmpeg"), []byte("#!/bin/sh\ntouch '"+started+"'\nsleep 60\n"), 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", tools+string(os.PathListSeparator)+os.Getenv("PATH"))
	_ = SetEnabled(t.Context(), db.DB, true)
	c, _ := next(t.Context(), db.DB, 1)
	done := make(chan struct{})
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	go func() { process(ctx, db.DB, c, 1); close(done) }()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, err = os.Stat(started); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("analysis did not start")
		}
		time.Sleep(20 * time.Millisecond)
	}
	if err = SetEnabled(t.Context(), db.DB, false); err != nil {
		t.Fatal(err)
	}
	select {
	case <-done:
	case <-time.After(4 * time.Second):
		t.Fatal("disabled analysis did not cancel")
	}
	s, err := Get(t.Context(), db.DB)
	if err != nil || s.Running || s.Failed != 0 || s.Pending != 1 {
		t.Fatal(s, err)
	}
}

// measureQueue measures eight files through p and returns the most analyses seen at once.
func measureQueue(t *testing.T, p pool) int {
	path := clip(t)
	dir := filepath.Dir(path)
	db, err := storage.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	root, _ := json.Marshal([]string{dir})
	_, _ = db.Exec(`UPDATE folder_settings SET tv_paths=?,movie_paths='[]',commercial_paths='[]' WHERE id=1`, string(root))
	const files = 8
	data, _ := os.ReadFile(path)
	for i := 1; i <= files; i++ {
		copyPath := filepath.Join(dir, "copy"+strconv.Itoa(i)+".wav")
		if err = os.WriteFile(copyPath, data, 0600); err != nil {
			t.Fatal(err)
		}
		info, _ := os.Stat(copyPath)
		if _, err = db.Exec(`INSERT INTO media_files(id,root_kind,path,size_bytes,modified_unix,first_seen_unix,last_seen_unix,status) VALUES(?,'media',?,?,?,0,0,'ok')`, i, copyPath, info.Size(), info.ModTime().Unix()); err != nil {
			t.Fatal(err)
		}
	}
	tools, log := t.TempDir(), t.TempDir()
	script := "#!/bin/sh\n" +
		"d='" + log + "'\n" +
		"echo \"$*\" >> \"$d/started\"\n" +
		"touch \"$d/run.$$\"\n" +
		"ls \"$d\" | grep -c '^run\\.' >> \"$d/counts\"\n" +
		"sleep 0.3\n" +
		"rm \"$d/run.$$\"\n" +
		"printf '%s' '" + summary("-20.0", "-3.0") + "' >&2\n"
	if err = os.WriteFile(filepath.Join(tools, "ffmpeg"), []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", tools+string(os.PathListSeparator)+os.Getenv("PATH"))
	_ = SetEnabled(t.Context(), db.DB, true)
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan struct{})
	go func() { run(ctx, db.DB, p); close(done) }()
	deadline := time.Now().Add(30 * time.Second)
	for {
		s, err := Get(t.Context(), db.DB)
		if err == nil && s.Ready == files {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("not all files were measured", s, err)
		}
		time.Sleep(50 * time.Millisecond)
	}
	for deadline = time.Now().Add(3 * time.Second); ; time.Sleep(50 * time.Millisecond) {
		if s, _ := Get(t.Context(), db.DB); !s.Running {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("status still running after the queue emptied")
		}
	}
	cancel()
	<-done
	started, _ := os.ReadFile(filepath.Join(log, "started"))
	lines := strings.Split(strings.TrimSpace(string(started)), "\n")
	seen := map[string]bool{}
	for _, l := range lines {
		if seen[l] {
			t.Fatalf("file analyzed twice: %s", l)
		}
		seen[l] = true
	}
	if len(lines) != files {
		t.Fatalf("analyses = %d, want %d", len(lines), files)
	}
	counts, _ := os.ReadFile(filepath.Join(log, "counts"))
	peak := 0
	for _, f := range strings.Fields(string(counts)) {
		if n, _ := strconv.Atoi(f); n > peak {
			peak = n
		}
	}
	return peak
}

func TestWorkersShareTheQueueWithoutRepeats(t *testing.T) {
	if peak := measureQueue(t, governor.Fixed(4)); peak < 2 || peak > 4 {
		t.Fatalf("peak concurrency = %d, want 2..4", peak)
	}
}

// A governor that has not been run stays at one job, as a loaded host would.
func TestJobsBeyondTheTargetWait(t *testing.T) {
	if peak := measureQueue(t, governor.New(4)); peak != 1 {
		t.Fatalf("peak concurrency = %d, want 1 with a target of one", peak)
	}
}

func TestSaveMeasurementDiscardsObsoleteCandidates(t *testing.T) {
	for _, mutation := range []string{
		`DELETE FROM media_files WHERE id=1`,
		`UPDATE media_files SET size_bytes=20 WHERE id=1`,
		`UPDATE media_files SET modified_unix=30 WHERE id=1`,
		`UPDATE media_files SET path='/replacement.wav' WHERE id=1`,
		`UPDATE media_files SET status='missing' WHERE id=1`,
	} {
		t.Run(mutation, func(t *testing.T) {
			db, err := storage.Open(t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			if _, err = db.Exec(`INSERT INTO media_files(id,root_kind,path,size_bytes,modified_unix,first_seen_unix,last_seen_unix,status) VALUES(1,'media','/sample.wav',10,15,0,0,'ok')`); err != nil {
				t.Fatal(err)
			}
			c := candidate{id: 1, size: 10, modified: 15, path: "/sample.wav"}
			save := func(raw string) error {
				return saveMeasurement(t.Context(), db.DB, c, 15000000000, 0, "ready", raw, "", 1)
			}
			if err = save(`{"original":true}`); err != nil {
				t.Fatal(err)
			}
			if err = save(`{"original":true}`); err != nil {
				t.Fatal(err)
			}
			var saved int
			if err = db.QueryRow(`SELECT COUNT(*) FROM loudness_measurements WHERE measurement='{"original":true}'`).Scan(&saved); err != nil || saved != 1 {
				t.Fatalf("matching cache not saved: count=%d err=%v", saved, err)
			}
			if _, err = db.Exec(mutation); err != nil {
				t.Fatal(err)
			}
			if err = save(`{"obsolete":true}`); err != nil {
				t.Fatalf("obsolete analysis should be silently discarded: %v", err)
			}
			var count int
			if err = db.QueryRow(`SELECT COUNT(*) FROM loudness_measurements WHERE measurement='{"obsolete":true}'`).Scan(&count); err != nil || count != 0 {
				t.Fatalf("obsolete cache stored: count=%d err=%v", count, err)
			}
			if err = db.QueryRow(`SELECT COUNT(*) FROM loudness_measurements lm LEFT JOIN media_files mf ON mf.id=lm.media_file_id WHERE mf.id IS NULL`).Scan(&count); err != nil || count != 0 {
				t.Fatalf("orphan cache: count=%d err=%v", count, err)
			}
		})
	}
}
