// Package loudness measures the playback audio track without modifying media.
package loudness

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"strconv"
	"strings"
)

const Version = 3
const fullFileVersion = 1
const Target = -16.0
const Peak = -1.5
const Downmix = "aformat=sample_rates=48000:channel_layouts=stereo"

type Measurement struct {
	Integrated float64 `json:"integrated"`
	TruePeak   float64 `json:"truePeak"`
	Range      float64 `json:"range"`
	Threshold  float64 `json:"threshold"`
	Offset     float64 `json:"offset"`
	GainDB     float64 `json:"gainDb"`
}

func (m Measurement) Valid() bool {
	for _, v := range []float64{m.Integrated, m.TruePeak, m.Range, m.Threshold, m.Offset, m.GainDB} {
		if math.IsNaN(v) || math.IsInf(v, 0) {
			return false
		}
	}
	return m.Integrated >= -99 && m.Integrated <= 0 && m.TruePeak >= -99 && m.TruePeak <= 99 && m.Range >= 0 && m.Range <= 99 && m.Threshold >= -99 && m.Threshold <= 0 && math.Abs(m.Offset) <= 99
}
func (m Measurement) Filter() string {
	// A fixed full-program gain survives scheduled seeks and quality changes.
	// Limit only peaks, with oversampling and headroom for AAC encoding.
	gain := Target - m.Integrated
	filter := fmt.Sprintf("%s,volume=%.2fdB:precision=double", Downmix, gain)
	const limiterPeak = Peak - 0.5
	if m.TruePeak+gain > limiterPeak {
		filter += fmt.Sprintf(",aresample=192000,alimiter=limit=%.8f:level=false:latency=true,aresample=48000", math.Pow(10, limiterPeak/20))
	}
	return filter
}

func parse(raw string) (*Measurement, string, error) {
	// FFmpeg's EBU R128 scanner measures the input directly. Its final summary
	// contains integrated gated loudness, range and oversampled true peak.
	start := strings.LastIndex(raw, "Summary:")
	if start < 0 {
		return nil, "failed", errors.New("FFmpeg did not return loudness measurements")
	}
	m := &Measurement{}
	var section string
	seen := make(map[*float64]bool)
	for _, line := range strings.Split(raw[start:], "\n") {
		fields := strings.Fields(line)
		if len(fields) == 2 && strings.HasSuffix(fields[1], ":") {
			section = strings.Join(fields, " ")
			continue
		}
		if len(fields) != 3 {
			continue
		}
		var out *float64
		switch {
		case section == "Integrated loudness:" && fields[0] == "I:":
			out = &m.Integrated
		case section == "Integrated loudness:" && fields[0] == "Threshold:":
			out = &m.Threshold
		case section == "Loudness range:" && fields[0] == "LRA:":
			out = &m.Range
		case section == "True peak:" && fields[0] == "Peak:":
			out = &m.TruePeak
		}
		if out == nil || seen[out] {
			continue
		}
		value, err := strconv.ParseFloat(fields[1], 64)
		if err != nil {
			return nil, "failed", fmt.Errorf("invalid loudness field %s", fields[0])
		}
		*out = value
		seen[out] = true
	}
	if len(seen) != 4 {
		return nil, "failed", errors.New("incomplete loudness measurement")
	}
	// Below the absolute R128 gate there is no measurable program loudness.
	if m.Integrated == -70 && (math.IsInf(m.TruePeak, -1) || m.Valid()) {
		return nil, "silent", nil
	}
	m.GainDB = Target - m.Integrated
	if !m.Valid() {
		return nil, "failed", errors.New("invalid or non-finite loudness measurement")
	}
	return m, "ready", nil
}

// Track measurements are keyed by the source stream index. A nil value marks
// a silent track; missing keys are unmeasured or failed and can be retried.
type trackMeasurements map[int]*Measurement

func decodeMeasurements(raw string, version, track int, state string) trackMeasurements {
	measured := make(trackMeasurements)
	switch version {
	case Version:
		if err := json.Unmarshal([]byte(raw), &measured); err != nil || measured == nil {
			return make(trackMeasurements)
		}
		for index, m := range measured {
			if m != nil && !m.Valid() {
				delete(measured, index)
			}
		}
	case fullFileVersion:
		// Version 1 measured the entire first track. Reuse it as a complete
		// measurement of that track; version 2 measured only the opening tenth.
		if state == "ready" {
			var m Measurement
			if json.Unmarshal([]byte(raw), &m) == nil && m.Valid() {
				measured[track] = &m
			}
		} else if state == "silent" {
			measured[track] = nil
		}
	}
	return measured
}

// Lookup rejects stale measurements and only enables normalization for the exact
// track/file analyzed. Missing/failed/silent tracks retain normal playback.
func Lookup(ctx context.Context, db *sql.DB, id int64, path string, track int) (*Measurement, error) {
	if track < 0 {
		return nil, nil
	}
	var raw, state string
	var version, storedTrack int
	var size, ns int64
	err := db.QueryRowContext(ctx, `SELECT lm.measurement,lm.size_bytes,lm.modified_ns,lm.version,lm.stream_index,lm.status FROM loudness_measurements lm JOIN media_files mf ON mf.id=lm.media_file_id JOIN loudness_settings s ON s.id=1 WHERE s.enabled=1 AND lm.media_file_id=? AND lm.version IN (?,?) AND lm.status IN ('ready','failed') AND mf.status='ok' AND mf.size_bytes=lm.size_bytes AND mf.modified_unix=lm.modified_unix`, id, fullFileVersion, Version).Scan(&raw, &size, &ns, &version, &storedTrack, &state)
	if err == sql.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	info, err := os.Stat(path)
	if err != nil || info.Size() != size || info.ModTime().UnixNano() != ns {
		return nil, nil
	}
	return decodeMeasurements(raw, version, storedTrack, state)[track], nil
}

type Status struct {
	Enabled     bool   `json:"enabled"`
	Running     bool   `json:"running"`
	CurrentFile string `json:"currentFile"`
	// Active is how many files are being measured now; Workers is how many the
	// governor currently allows and CPUPercent the host CPU it last read.
	Active     int `json:"active"`
	Workers    int `json:"workers"`
	CPUPercent int `json:"cpuPercent"`
	// LimitedBy reports "cpu", "disk", "ram", "network", "swap", "playback",
	// "recovery", "metrics" or empty.
	LimitedBy string `json:"limitedBy"`
	Ready     int    `json:"ready"`
	Pending   int    `json:"pending"`
	Skipped   int    `json:"skipped"`
	Failed    int    `json:"failed"`
	LastError string `json:"lastError,omitempty"`
}

func Get(ctx context.Context, db *sql.DB) (Status, error) {
	var s Status
	err := db.QueryRowContext(ctx, `SELECT enabled,(enabled=1 AND running=1 AND heartbeat>=unixepoch()-10),CASE WHEN enabled=1 AND heartbeat>=unixepoch()-10 THEN current_file ELSE '' END FROM loudness_settings WHERE id=1`).Scan(&s.Enabled, &s.Running, &s.CurrentFile)
	if err != nil {
		return s, err
	}
	if s.Running {
		inflight.Lock()
		s.Active = len(inflight.files)
		inflight.Unlock()
		if g := governed.Load(); g != nil {
			s.Workers, s.CPUPercent, s.LimitedBy = g.Target(), int(g.CPU()+0.5), g.Limit()
		}
	}
	rows, err := db.QueryContext(ctx, `SELECT CASE WHEN lm.media_file_id IS NULL OR lm.size_bytes!=mf.size_bytes OR lm.modified_unix!=mf.modified_unix OR lm.version!=? THEN 'pending' ELSE lm.status END,COUNT(*) FROM media_files mf LEFT JOIN loudness_measurements lm ON lm.media_file_id=mf.id WHERE mf.status='ok' GROUP BY 1`, Version)
	if err != nil {
		return s, err
	}
	for rows.Next() {
		var state string
		var n int
		if err = rows.Scan(&state, &n); err != nil {
			rows.Close()
			return s, err
		}
		switch state {
		case "ready":
			s.Ready += n
		case "failed":
			s.Failed += n
		case "silent", "no-audio":
			s.Skipped += n
		default:
			s.Pending += n
		}
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return s, err
	}
	_ = db.QueryRowContext(ctx, `SELECT lm.error FROM loudness_measurements lm JOIN media_files mf ON mf.id=lm.media_file_id WHERE lm.status='failed' AND lm.version=? AND mf.status='ok' AND mf.size_bytes=lm.size_bytes AND mf.modified_unix=lm.modified_unix ORDER BY lm.analyzed_at DESC LIMIT 1`, Version).Scan(&s.LastError)
	return s, nil
}
func SetEnabled(ctx context.Context, db *sql.DB, enabled bool) error {
	_, err := db.ExecContext(ctx, `UPDATE loudness_settings SET generation=generation+CASE WHEN enabled!=? THEN 1 ELSE 0 END,enabled=? WHERE id=1`, enabled, enabled)
	return err
}
func Request(ctx context.Context, db *sql.DB) error {
	res, err := db.ExecContext(ctx, `UPDATE loudness_settings SET generation=generation+1 WHERE id=1 AND enabled=1`)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return errors.New("enable Loudness Detection before running analysis")
	}
	return nil
}
