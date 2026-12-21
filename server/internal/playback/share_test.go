package playback

import (
	"context"
	"errors"
	"os"
	"testing"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/loudness"
	"github.com/alreadyonapp/alreadyon/server/internal/schedule"
)

func sharedPlan(width, height int, bitrate int64) Plan {
	return Plan{AudioTrackIndex: 1, Mode: "transcode", Width: width, Height: height, FPS: 24, VideoBitrate: bitrate,
		Profile: "high", AudioBitrate: 192000, AudioChannels: 2, ToneMap: true}
}

func TestCanJoinChecksTheConversionOutputAgainstTheDevice(t *testing.T) {
	phone := clientCaps()
	phone.Mbps = 50
	own := sharedPlan(854, 480, 2500000)
	hd, uhd := sharedPlan(1920, 1080, 12000000), sharedPlan(3840, 2160, 25000000)
	if !CanJoin(hd, own, sourceInfo(), phone) {
		t.Fatal("1080p phone could not join a 1080p conversion")
	}
	if CanJoin(uhd, own, sourceInfo(), phone) {
		t.Fatal("1080p phone joined a 4K conversion")
	}
	slow := phone
	slow.Mbps = 5
	if CanJoin(hd, own, sourceInfo(), slow) {
		t.Fatal("joined a conversion beyond the connection budget")
	}
	mainOnly := phone
	mainOnly.Video = []VideoCapability{phone.Video[0]}
	mainOnly.Video[0].Profile = "Main"
	if CanJoin(hd, own, sourceInfo(), mainOnly) {
		t.Fatal("Main-profile decoder joined a High-profile conversion")
	}
	surround := hd
	surround.AudioChannels, surround.AudioBitrate = 6, 512000
	if CanJoin(surround, own, sourceInfo(), phone) {
		t.Fatal("stereo-only device joined 5.1 audio")
	}
	otherTrack := own
	otherTrack.AudioTrackIndex = 2
	if CanJoin(hd, otherTrack, sourceInfo(), phone) {
		t.Fatal("joined a conversion of a different audio track")
	}
	normalized := own
	normalized.Normalization = &loudness.Measurement{Integrated: -20}
	if CanJoin(hd, normalized, sourceInfo(), phone) {
		t.Fatal("joined a conversion with different loudness processing")
	}
}

func TestBestSharedPrefersTheHighestCompatibleRenditionWithinLimits(t *testing.T) {
	caps := clientCaps()
	caps.Mbps = 50
	own := sharedPlan(854, 480, 2500000)
	shared := []SharedRendition{
		{Key: "uhd", Plan: sharedPlan(3840, 2160, 25000000)},
		{Key: "hd", Plan: sharedPlan(1920, 1080, 12000000)},
		{Key: "sd", Plan: sharedPlan(1280, 720, 5000000)},
	}
	if best, ok := BestShared(shared, own, sourceInfo(), caps, 480, 1080); !ok || best.Key != "hd" {
		t.Fatalf("best = %+v %t", best, ok)
	}
	if best, ok := BestShared(shared, own, sourceInfo(), caps, 480, 720); !ok || best.Key != "sd" {
		t.Fatalf("manual 720p ceiling chose %+v %t", best, ok)
	}
	if _, ok := BestShared(shared, own, sourceInfo(), caps, 2160, 0); ok {
		t.Fatal("joined a rendition below the minimum")
	}
}

func TestManagerJoinsOnlyLiveRenditionsOfTheSameAiring(t *testing.T) {
	now := time.Now()
	settings := DefaultSettings()
	settings.MaxProcesses = 4
	m, err := NewManager(t.TempDir(), &testClock{now: now}, workerFunc(func(ctx context.Context, _ Job) error {
		<-ctx.Done()
		return ctx.Err()
	}), settings)
	if err != nil {
		t.Fatal(err)
	}
	defer m.Close()
	airing := schedule.Entry{ChannelID: 7, MediaFileID: 3, StartsAt: now.Add(-time.Minute), EndsAt: now.Add(time.Hour)}
	job := Job{Entry: airing, Path: "/media/a.mkv", Plan: sharedPlan(1920, 1080, 12000000)}
	if _, err := m.Acquire(t.Context(), "tv", "viewer-tv", job); err != nil {
		t.Fatal(err)
	}
	// A quality replacement starts a few seconds ahead of the presented moment.
	ahead := job
	ahead.Offset = 4 * time.Second
	if _, err := m.Acquire(t.Context(), "tv"+ReplacementKeySuffix, "viewer-ahead", ahead); err != nil {
		t.Fatal(err)
	}
	other := job
	other.Entry.ChannelID = 8
	if _, err := m.Acquire(t.Context(), "other", "viewer-other", other); err != nil {
		t.Fatal(err)
	}
	// The same instant in another location is still the same airing.
	sameAiring := schedule.Entry{ChannelID: 7, MediaFileID: 3, StartsAt: airing.StartsAt.In(time.FixedZone("x", 3600)), EndsAt: airing.EndsAt}
	shared := m.Shareable(sameAiring, "/media/a.mkv", 2*time.Second)
	if len(shared) != 1 || shared[0].Key != "tv" || shared[0].Viewers != 1 {
		t.Fatalf("shareable = %+v", shared)
	}
	// Once the presented moment reaches it, the replacement can be shared too.
	if shared := m.Shareable(sameAiring, "/media/a.mkv", 5*time.Second); len(shared) != 2 {
		t.Fatalf("shareable after the replacement's start = %+v", shared)
	}
	if _, err := m.Join("tv", "phone", 0); err != nil {
		t.Fatal(err)
	}
	if _, renditions, viewers := m.Counts(); renditions != 3 || viewers != 4 {
		t.Fatalf("join started a conversion: renditions=%d viewers=%d", renditions, viewers)
	}
	m.Release("tv", "viewer-tv")
	if _, err := m.Inspect("tv", "phone"); err != nil {
		t.Fatalf("owner leaving stopped the joined viewer: %v", err)
	}
	if _, err := m.Join("missing", "phone", 0); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("join of a vanished rendition = %v", err)
	}
	if _, renditions, _ := m.Counts(); renditions != 3 {
		t.Fatalf("join of a vanished rendition started one: %d", renditions)
	}
}
