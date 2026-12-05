//go:build linux

// Platform: Linux (native DEB/RPM service and the Docker image).

package playback

import (
	"bufio"
	"os"
	"strconv"
	"strings"
)

// memoryAvailable reads MemAvailable from /proc/meminfo; 0 when unknown.
func memoryAvailable() uint64 {
	f, err := os.Open("/proc/meminfo")
	if err != nil {
		return 0
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		if rest, ok := strings.CutPrefix(sc.Text(), "MemAvailable:"); ok {
			fields := strings.Fields(rest)
			if len(fields) > 0 {
				kb, _ := strconv.ParseUint(fields[0], 10, 64)
				return kb << 10
			}
		}
	}
	return 0
}
