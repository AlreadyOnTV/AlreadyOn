package playback

import (
	"slices"
	"time"
)

// ShareFloorHeight is the lowest quality the server lowers a conversion to
// when making room for another viewer. A stream already at or below it, for
// example a manual 360p choice, is never lowered further.
const ShareFloorHeight = 480

// PlannedStream is one running (or candidate) conversion in a capacity plan.
type PlannedStream struct {
	Key string
	// Height is the conversion's quality rung (one of QualityHeights).
	Height int
	// Ceiling is the highest rung its viewers asked for: a manual selection or
	// the Auto limit. Redistribution never exceeds it.
	Ceiling int
	// Since is when its longest-watching viewer started; earlier is served first.
	Since time.Time
	// Client is the viewer's app kind; see raisePriority.
	Client string
}

// raisePriority orders viewers for spare capacity: TVs first, then web
// browsers, then phones, then unknown clients.
func raisePriority(client string) int {
	switch client {
	case "tv":
		return 0
	case "web":
		return 1
	case "phone":
		return 2
	}
	return 3
}

// FitsFunc reports whether a set of conversions can run together within the
// server's measured capacity. It must not depend on the order of streams.
type FitsFunc func([]PlannedStream) bool

type AdmitDecision int

const (
	AdmitFits AdmitDecision = iota
	AdmitDowngrade
	AdmitRefuse
)

// AdmitResult is the outcome of Admit. Ceilings holds each active stream that
// must be lowered, with its new Height, in the order of active; it is empty
// unless Decision is AdmitDowngrade. Candidate is the admitted rung.
type AdmitResult struct {
	Decision  AdmitDecision
	Ceilings  []PlannedStream
	Candidate int
}

// Admit decides how a candidate conversion can join the active ones. It
// lowers the highest stream above ShareFloorHeight one rung at a time,
// newest first on ties and including the candidate, until everything fits.
// When the set still does not fit with every lowerable stream at the floor,
// it refuses and nothing changes.
func Admit(active []PlannedStream, candidate PlannedStream, fits FitsFunc) AdmitResult {
	streams := append(slices.Clone(active), candidate)
	last := len(streams) - 1
	for !fits(streams) {
		pick := -1
		for i, s := range streams {
			if s.Height <= ShareFloorHeight {
				continue
			}
			if pick < 0 || s.Height > streams[pick].Height ||
				(s.Height == streams[pick].Height && newer(i, pick, streams, last)) {
				pick = i
			}
		}
		if pick < 0 {
			return AdmitResult{Decision: AdmitRefuse}
		}
		streams[pick].Height = max(ShareFloorHeight, lowerRung(streams[pick].Height))
	}
	result := AdmitResult{Decision: AdmitFits, Candidate: streams[last].Height}
	for i, s := range streams[:last] {
		if s.Height != active[i].Height {
			result.Ceilings = append(result.Ceilings, s)
		}
	}
	if len(result.Ceilings) > 0 {
		result.Decision = AdmitDowngrade
	}
	return result
}

// newer reports whether streams[i] started watching after streams[j]. The
// candidate is always the newest.
func newer(i, j int, streams []PlannedStream, candidate int) bool {
	if i == candidate || j == candidate {
		return i == candidate
	}
	return streams[i].Since.After(streams[j].Since)
}

// Redistribute raises streams after capacity is released. While it fits,
// every stream below its ceiling rises one rung together. Otherwise each
// stream gets at most one more rung if it still fits, TVs first, then web
// browsers, then phones, and longest watching first within each kind. It
// returns the streams whose rung changed, with their new Height.
func Redistribute(active []PlannedStream, fits FitsFunc) []PlannedStream {
	streams := slices.Clone(active)
	raisable := func(s PlannedStream) bool {
		return higherRung(s.Height) <= s.Ceiling && higherRung(s.Height) > s.Height
	}
	for {
		next := slices.Clone(streams)
		raised := false
		for i := range next {
			if raisable(next[i]) {
				next[i].Height, raised = higherRung(next[i].Height), true
			}
		}
		if !raised || !fits(next) {
			break
		}
		streams = next
	}
	order := make([]int, len(streams))
	for i := range order {
		order[i] = i
	}
	slices.SortStableFunc(order, func(a, b int) int {
		if c := raisePriority(streams[a].Client) - raisePriority(streams[b].Client); c != 0 {
			return c
		}
		return streams[a].Since.Compare(streams[b].Since)
	})
	for _, i := range order {
		if !raisable(streams[i]) {
			continue
		}
		previous := streams[i].Height
		streams[i].Height = higherRung(previous)
		if !fits(streams) {
			streams[i].Height = previous
		}
	}
	var changed []PlannedStream
	for i, s := range streams {
		if s.Height != active[i].Height {
			changed = append(changed, s)
		}
	}
	return changed
}

// lowerRung returns the next quality rung below height, or height when none.
func lowerRung(height int) int {
	for i := len(QualityHeights) - 1; i >= 0; i-- {
		if QualityHeights[i] < height {
			return QualityHeights[i]
		}
	}
	return height
}

// higherRung returns the next quality rung above height, or height when none.
func higherRung(height int) int {
	for _, rung := range QualityHeights {
		if rung > height {
			return rung
		}
	}
	return height
}
