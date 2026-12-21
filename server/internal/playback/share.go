package playback

import (
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/library"
	"github.com/alreadyonapp/alreadyon/server/internal/schedule"
)

// SharedRendition is a running conversion another viewer of the same airing
// may join instead of starting its own.
type SharedRendition struct {
	Key     string
	Plan    Plan
	Viewers int
}

// ReplacementKeySuffix marks renditions started ahead of the presented moment
// for one viewer's quality change, so a fresh viewer's Acquire never attaches
// to one by key. Shareable offers them once the presented moment catches up.
const ReplacementKeySuffix = ":replacement"

// Shareable lists live conversions of exactly this airing and file that begin
// at or before offset, the source position a fresh viewer would start from.
// Direct play costs no conversion, so it is never offered for sharing.
func (m *Manager) Shareable(entry schedule.Entry, path string, offset time.Duration) []SharedRendition {
	m.mu.Lock()
	defer m.mu.Unlock()
	var shared []SharedRendition
	for key, s := range m.streams {
		if s.closing || s.Err != nil || s.Done || s.replacement != nil || s.Job.Plan.Mode == "direct" ||
			s.Job.Offset > offset || s.Job.Path != path || !sameAiring(s.Job.Entry, entry) {
			continue
		}
		shared = append(shared, SharedRendition{Key: key, Plan: s.Job.Plan, Viewers: len(s.leases)})
	}
	return shared
}

// MovesTogether reports whether the stream under key has several viewers or
// is a shared conversion the server asked to change quality. Such viewers
// should join the first one's quality replacement rather than each starting
// their own.
func (m *Manager) MovesTogether(key string) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	s := m.streams[key]
	return s != nil && (s.moving || len(s.leases) > 1)
}

// Join leases an existing live rendition to viewer. Unlike Acquire it never
// starts a conversion, so a rendition that ended since Shareable is reported
// as os.ErrNotExist rather than restarted under a mismatched key. limit is
// the highest rung the viewer can follow when the server raises the
// rendition (0 = no limit).
func (m *Manager) Join(key, viewer string, limit int) (ManagedStream, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		return ManagedStream{}, ErrClosed
	}
	s := m.streams[key]
	if s == nil || viewer == "" || s.closing || s.Err != nil || s.Done || s.replacement != nil {
		return ManagedStream{}, os.ErrNotExist
	}
	if _, exists := s.leases[viewer]; !exists && m.viewerCount() >= m.settings.MaxViewers {
		return ManagedStream{}, ErrBusy
	}
	s.leases[viewer] = streamLease{expires: m.clock.Now().Add(m.settings.Lease()), limit: limit}
	return s.ManagedStream, nil
}

func sameAiring(a, b schedule.Entry) bool {
	return a.ChannelID == b.ChannelID && a.MediaFileID == b.MediaFileID && a.StartsAt.Equal(b.StartsAt) &&
		a.EndsAt.Equal(b.EndsAt) && a.SourceOffsetSeconds == b.SourceOffsetSeconds
}

// BestShared picks the highest-quality rendition in shared that this device
// can play, at or above minHeight and at or below maxHeight (0 = no ceiling).
// own is the plan the device would otherwise start; it fixes the audio track,
// loudness processing and whether the device accepts the source's own tracks.
func BestShared(shared []SharedRendition, own Plan, source library.ProbeResult, caps Capabilities, minHeight, maxHeight int) (SharedRendition, bool) {
	var best SharedRendition
	found := false
	for _, candidate := range shared {
		height := PlanQualityHeight(candidate.Plan)
		if height < minHeight || (maxHeight > 0 && height > maxHeight) || !CanJoin(candidate.Plan, own, source, caps) {
			continue
		}
		if !found || height > PlanQualityHeight(best.Plan) || (height == PlanQualityHeight(best.Plan) && candidate.Viewers > best.Viewers) {
			best, found = candidate, true
		}
	}
	return best, found
}

// CanJoin reports whether a device can decode running's output within its
// connection budget. It checks the output the conversion produces, not the
// source, so a 1080p phone can join a 1080p conversion of a 4K source but
// not a 4K one.
func CanJoin(running, own Plan, source library.ProbeResult, caps Capabilities) bool {
	return JoinMismatch(running, own, source, caps) == ""
}

// JoinMismatch explains why a device cannot join running, or returns "".
func JoinMismatch(running, own Plan, source library.ProbeResult, caps Capabilities) string {
	if running.Mode == "direct" || !caps.HLS {
		return "direct play or no HLS"
	}
	if running.AudioTrackIndex != own.AudioTrackIndex {
		return fmt.Sprintf("audio track %d, device wants %d", running.AudioTrackIndex, own.AudioTrackIndex)
	}
	if running.VolumeOffsetDB != own.VolumeOffsetDB ||
		(running.Normalization == nil) != (own.Normalization == nil) ||
		(running.Normalization != nil && *running.Normalization != *own.Normalization) {
		return "different loudness processing"
	}
	_, audio := Tracks(source)
	audioRate := running.AudioBitrate
	if running.AudioCopy {
		// The device must accept the source audio as-is, exactly as its own plan would.
		if audio.Index >= 0 && !own.AudioCopy {
			return "device cannot accept the copied source audio"
		}
		audioRate = audio.BitRate
	} else if !supportsHLSAudio(library.StreamInfo{Index: 0, Codec: "aac", Profile: "LC", Channels: running.AudioChannels,
		SampleRate: 48000, BitRate: running.AudioBitrate}, caps.Audio) {
		return fmt.Sprintf("device cannot decode %d-channel AAC", running.AudioChannels)
	}
	if running.VideoCopy {
		if own.VideoCopy {
			return ""
		}
		return "device cannot accept the copied source video"
	}
	available := int64(float64(Budget(caps.Mbps))/1.1) - audioRate*2
	if running.VideoBitrate <= 0 || running.VideoBitrate > available {
		return fmt.Sprintf("video %d bit/s exceeds the device budget %d bit/s", running.VideoBitrate, available)
	}
	for _, c := range caps.Video {
		if c.Codec == "h264" && c.PixelFormat == "yuv420p" && h264ProfileRank(c.Profile) >= h264ProfileRank(running.Profile) &&
			h264ProfileRank(running.Profile) > 0 && c.Width >= running.Width && c.Height >= running.Height &&
			c.FPS+0.01 >= running.FPS && c.Bitrate >= running.VideoBitrate && h264LevelFits(c.Level, running) {
			return ""
		}
	}
	return fmt.Sprintf("no H.264 decoder for %s %dx%d@%.3g %d bit/s", running.Profile, running.Width, running.Height, running.FPS, running.VideoBitrate)
}

// h264ProfileRank orders a capability's profile name or a plan's encoder
// profile so a High decoder also accepts Main and Constrained Baseline.
func h264ProfileRank(profile string) int {
	switch strings.ToLower(strings.ReplaceAll(profile, " ", "_")) {
	case "high":
		return 3
	case "main":
		return 2
	case "constrained_baseline", "baseline":
		return 1
	}
	return 0
}

// h264LevelFits mirrors the level limits the planner applies to its own output.
func h264LevelFits(level int, p Plan) bool {
	if level < 30 || (level < 40 && (p.Width > 1280 || p.Height > 720)) || (level < 42 && p.FPS > 30+0.01) {
		return false
	}
	return level >= 50 || (p.Width <= 1920 && p.Height <= 1080)
}
