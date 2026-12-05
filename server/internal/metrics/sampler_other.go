//go:build !linux && !windows

// Platform: unsupported fallback. Missing sensors stay NULL.

package metrics

import "time"

func (s *Sampler) Read(now time.Time) Sample {
	out := Sample{At: now.Unix(), NetworkScope: "server", DiskScope: "server"}
	s.readCapacity(&out)
	return out
}

func (d *diskCounter) read(time.Time) []DiskSample { return nil }

func (n *networkCounter) read(time.Time) (string, *float64, *float64) { return "", nil, nil }
