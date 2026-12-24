// Platform: Linux process storage attribution for native and Docker servers.
package governor

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

func processDiskRead(pid int) (uint64, string, bool) {
	base := fmt.Sprintf("/proc/%d", pid)
	raw, err := os.ReadFile(filepath.Join(base, "io"))
	if err != nil {
		return 0, "", false
	}
	bytes, ok := parseReadBytes(string(raw))
	if !ok {
		return 0, "", false
	}
	// Inspect open regular files, excluding pipes, sockets and /dev/null.
	// Multiple distinct backing devices cannot be attributed to one counter.
	entries, err := os.ReadDir(filepath.Join(base, "fd"))
	if err != nil {
		return bytes, "", true
	}
	group := ""
	for _, entry := range entries {
		info, err := os.Stat(filepath.Join(base, "fd", entry.Name()))
		if err != nil || !info.Mode().IsRegular() {
			continue
		}
		st, ok := info.Sys().(*syscall.Stat_t)
		if !ok {
			return bytes, "", true
		}
		device := fmt.Sprintf("%d:%d", unix.Major(uint64(st.Dev)), unix.Minor(uint64(st.Dev)))
		names, ok := physicalBackingDisks(filepath.Join("/sys/dev/block", device), 0)
		if !ok {
			return bytes, "", true
		}
		sort.Strings(names)
		candidate := strings.Join(names, ",")
		if group != "" && candidate != group {
			return bytes, "", true
		}
		group = candidate
	}
	return bytes, group, true
}

func parseReadBytes(raw string) (uint64, bool) {
	for _, line := range strings.Split(raw, "\n") {
		if v, ok := strings.CutPrefix(line, "read_bytes:"); ok {
			n, err := strconv.ParseUint(strings.TrimSpace(v), 10, 64)
			return n, err == nil
		}
	}
	return 0, false
}

// Walk device-mapper, md RAID and partitions down to physical whole disks.
// A network filesystem or unknown virtual device has no usable mapping.
func physicalBackingDisks(path string, depth int) ([]string, bool) {
	if depth >= 16 {
		return nil, false
	}
	real, err := filepath.EvalSymlinks(path)
	if err != nil {
		return nil, false
	}
	if _, err := os.Stat(filepath.Join(real, "partition")); err == nil {
		return physicalBackingDisks(filepath.Dir(real), depth+1)
	}
	children, err := os.ReadDir(filepath.Join(real, "slaves"))
	if err != nil {
		return nil, false
	}
	if len(children) == 0 {
		if _, err := os.Stat(filepath.Join(real, "device")); err != nil {
			return nil, false
		}
		return []string{filepath.Base(real)}, true
	}
	unique := map[string]bool{}
	for _, child := range children {
		names, ok := physicalBackingDisks(filepath.Join(real, "slaves", child.Name()), depth+1)
		if !ok {
			return nil, false
		}
		for _, name := range names {
			unique[name] = true
		}
	}
	names := make([]string, 0, len(unique))
	for name := range unique {
		names = append(names, name)
	}
	return names, true
}
