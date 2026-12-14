package playback

import (
	"encoding/json"
	"errors"
	"os"
	"testing"
)

// The Swift tests compare their encoded TV snapshot with this same fixture.
// Exercise planning with the wire fields rather than a second Go copy.
func TestAppleCapabilities(t *testing.T) {
	data, err := os.ReadFile("testdata/apple-capabilities.json")
	if err != nil {
		t.Fatal(err)
	}
	var caps Capabilities
	if err := json.Unmarshal(data, &caps); err != nil {
		t.Fatal(err)
	}

	t.Run("Auto limits", func(t *testing.T) {
		for _, tc := range []struct {
			kind         string
			floor, start int
		}{{"tv", 360, 720}, {"phone", 240, 480}} {
			c := caps
			c.ClientKind = tc.kind
			floor, start, ceiling := c.ClientQuality()
			if floor != tc.floor || start != tc.start || ceiling != 1080 {
				t.Fatalf("%s quality = %d/%d/%d", tc.kind, floor, start, ceiling)
			}
			c.AutoMaxHeight = start
			plan, err := ChooseScheduled(sourceInfo(), c, false, 0)
			if err != nil || plan.Mode != "transcode" || plan.Height != start || plan.FPS != 30 || plan.Profile != "high" {
				t.Fatalf("%s startup = %+v, %v", tc.kind, plan, err)
			}
		}
	})

	for _, tc := range []struct {
		name, container, mode       string
		force, copyVideo, copyAudio bool
	}{
		{"compatible MP4", "mov,mp4", "direct", false, true, true},
		{"repackage Matroska", "matroska", "remux", false, true, true},
		{"decoder recovery", "mp4", "transcode", true, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			src := sourceInfo()
			src.Container = tc.container
			video := &src.Streams[0]
			video.Width, video.Height, video.Level, video.FrameRate = 1280, 720, 41, 30
			plan, err := ChooseScheduled(src, caps, tc.force, 0)
			if err != nil || plan.Mode != tc.mode || plan.VideoCopy != tc.copyVideo || plan.AudioCopy != tc.copyAudio {
				t.Fatalf("plan = %+v, %v", plan, err)
			}
		})
	}

	t.Run("HDR and surround require SDR stereo", func(t *testing.T) {
		src := sourceInfo()
		video := &src.Streams[0]
		video.Width, video.Height, video.Level, video.FrameRate = 1280, 720, 41, 30
		video.ColorTransfer = "smpte2084"
		src.Streams[1].Channels = 6
		plan, err := ChooseScheduled(src, caps, false, 0)
		if err != nil || plan.Mode != "transcode" || !plan.ToneMap || plan.AudioChannels != 2 || plan.Height != 720 {
			t.Fatalf("plan = %+v, %v", plan, err)
		}
	})

	t.Run("no decoder match", func(t *testing.T) {
		c := caps
		c.Video = nil
		if _, err := ChooseScheduled(sourceInfo(), c, false, 0); !errors.Is(err, ErrUnsupported) {
			t.Fatalf("expected unsupported, got %v", err)
		}
	})
}
