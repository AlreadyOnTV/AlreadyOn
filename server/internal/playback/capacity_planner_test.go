package playback

import (
	"maps"
	"slices"
	"testing"
	"time"
)

// budget is a synthetic fit oracle: each rung has a cost and the server has
// a fixed total, roughly how calibrated software encodes scale.
func budget(total int) FitsFunc {
	cost := map[int]int{240: 1, 360: 1, 480: 1, 720: 2, 1080: 4, 2160: 8}
	return func(streams []PlannedStream) bool {
		used := 0
		for _, s := range streams {
			used += cost[s.Height]
		}
		return used <= total
	}
}

var epoch = time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)

func planned(key string, height, ceiling, minute int) PlannedStream {
	return PlannedStream{Key: key, Height: height, Ceiling: ceiling, Since: epoch.Add(time.Duration(minute) * time.Minute)}
}

func heights(streams []PlannedStream) map[string]int {
	out := map[string]int{}
	for _, s := range streams {
		out[s.Key] = s.Height
	}
	return out
}

func TestAdmitSharesCapacityDownToTheFloor(t *testing.T) {
	// 4K HDR tone mapping on catbug cannot share with anything at any rung.
	hdrAlone := func(streams []PlannedStream) bool {
		return len(streams) == 1 || !slices.ContainsFunc(streams, func(s PlannedStream) bool { return s.Key == "hdr" })
	}
	for _, tc := range []struct {
		name      string
		active    []PlannedStream
		candidate PlannedStream
		fits      FitsFunc
		decision  AdmitDecision
		lowered   map[string]int
		admitted  int
	}{
		{"fits unchanged", []PlannedStream{planned("a", 720, 1080, 0)}, planned("new", 720, 720, 9), budget(8), AdmitFits, map[string]int{}, 720},
		{"second viewer lowers 4K", []PlannedStream{planned("a", 2160, 2160, 0)}, planned("new", 1080, 1080, 9), budget(8), AdmitDowngrade, map[string]int{"a": 1080}, 1080},
		{"third viewer lowers newest first on ties", []PlannedStream{planned("a", 1080, 1080, 0), planned("b", 1080, 1080, 1)}, planned("new", 1080, 1080, 9),
			budget(8), AdmitDowngrade, map[string]int{"b": 720}, 720},
		{"never below 480p", []PlannedStream{planned("a", 1080, 1080, 0), planned("b", 720, 1080, 1)}, planned("new", 720, 720, 9),
			budget(3), AdmitDowngrade, map[string]int{"a": 480, "b": 480}, 480},
		{"manual 360p is never lowered", []PlannedStream{planned("low", 360, 360, 0), planned("a", 1080, 1080, 1)}, planned("new", 480, 1080, 9),
			budget(3), AdmitDowngrade, map[string]int{"a": 480}, 480},
		{"refuses when all lowerable streams are at 480p", []PlannedStream{planned("a", 720, 1080, 0), planned("b", 480, 1080, 1)}, planned("new", 720, 720, 9),
			budget(2), AdmitRefuse, map[string]int{}, 0},
		{"catbug 4K HDR tone map cannot share", []PlannedStream{planned("hdr", 1080, 1080, 0)}, planned("new", 720, 720, 9),
			hdrAlone, AdmitRefuse, map[string]int{}, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			result := Admit(tc.active, tc.candidate, tc.fits)
			if result.Decision != tc.decision || result.Candidate != tc.admitted || !maps.Equal(heights(result.Ceilings), tc.lowered) {
				t.Fatalf("got %+v; want decision %d, lowered %v, candidate %d", result, tc.decision, tc.lowered, tc.admitted)
			}
		})
	}
}

func TestRedistributeRaisesTogetherThenLongestWatchingFirst(t *testing.T) {
	for _, tc := range []struct {
		name   string
		active []PlannedStream
		total  int
		raised map[string]int
	}{
		{"equal bumps while they fit", []PlannedStream{planned("a", 480, 1080, 0), planned("b", 480, 1080, 1)}, 8, map[string]int{"a": 1080, "b": 1080}},
		{"one rung each, oldest first", []PlannedStream{planned("c", 480, 1080, 2), planned("a", 720, 1080, 0), planned("b", 720, 1080, 1)}, 9,
			map[string]int{"a": 1080, "b": 1080}},
		{"TVs, then browsers, then phones before age", []PlannedStream{
			client(planned("phone", 720, 1080, 0), "phone"), client(planned("web", 720, 1080, 1), "web"),
			client(planned("tv", 720, 1080, 2), "tv"), client(planned("oldtv", 720, 1080, 1), "tv")}, 13,
			map[string]int{"oldtv": 1080, "tv": 1080}},
		{"respects each viewer's ceiling", []PlannedStream{planned("manual", 360, 360, 0), planned("auto", 480, 720, 1)}, 16, map[string]int{"auto": 720}},
		{"nothing spare", []PlannedStream{planned("a", 720, 1080, 0), planned("b", 720, 1080, 1)}, 4, map[string]int{}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := heights(Redistribute(tc.active, budget(tc.total))); !maps.Equal(got, tc.raised) {
				t.Fatalf("raised %v, want %v", got, tc.raised)
			}
		})
	}
}

func client(s PlannedStream, kind string) PlannedStream {
	s.Client = kind
	return s
}
