//go:build windows

// Platform: Windows physical-disk counters and volume capacity.
package winsys

import (
	"fmt"
	"path/filepath"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

// diskPerformance mirrors DISK_PERFORMANCE. Times are in 100 ns units.
type diskPerformance struct {
	BytesRead, BytesWritten       int64
	ReadTime, WriteTime, IdleTime int64
	ReadCount, WriteCount         uint32
	QueueDepth, SplitCount        uint32
	QueryTime                     int64
	StorageDeviceNumber           uint32
	StorageManagerName            [8]uint16
}

// Disk is one physical drive's cumulative counters. Busy and Query are in
// 100 ns units, so utilization is the busy share of elapsed query time.
type Disk struct {
	Name, Identity string
	Read, Write    uint64
	Busy, Query    uint64
}

// Disks reads IOCTL_DISK_PERFORMANCE from \\.\PhysicalDrive0..maxDrives-1.
// The query needs no read access, so it also works for a service account.
// Drives that are absent or have counters disabled are skipped.
func Disks(maxDrives int) []Disk {
	const ioctlDiskPerformance = 0x70020
	var out []Disk
	for i := range maxDrives {
		name := fmt.Sprintf(`\\.\PhysicalDrive%d`, i)
		path, _ := windows.UTF16PtrFromString(name)
		h, err := windows.CreateFile(path, 0, windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE, nil, windows.OPEN_EXISTING, 0, 0)
		if err != nil {
			continue
		}
		var perf diskPerformance
		var n uint32
		err = windows.DeviceIoControl(h, ioctlDiskPerformance, nil, 0, (*byte)(unsafe.Pointer(&perf)), uint32(unsafe.Sizeof(perf)), &n, nil)
		windows.CloseHandle(h)
		if err != nil || perf.QueryTime <= 0 {
			continue
		}
		busy := uint64(0)
		if perf.IdleTime >= 0 && perf.IdleTime <= perf.QueryTime {
			busy = uint64(perf.QueryTime - perf.IdleTime)
		}
		out = append(out, Disk{
			Name:     fmt.Sprintf("PhysicalDrive%d", i),
			Identity: fmt.Sprintf("%d:%s", perf.StorageDeviceNumber, windows.UTF16ToString(perf.StorageManagerName[:])),
			Read:     uint64(max(perf.BytesRead, 0)),
			Write:    uint64(max(perf.BytesWritten, 0)),
			Busy:     busy,
			Query:    uint64(perf.QueryTime),
		})
	}
	return out
}

// Capacity reports used and caller-available bytes for the volume containing
// path, matching df semantics, plus a volume serial that identifies the
// filesystem so folders sharing one volume are counted once. UNC shares work.
func Capacity(path string) (used, total int64, volume uint64, ok bool) {
	abs, err := filepath.Abs(path)
	if path == "" || err != nil {
		return 0, 0, 0, false
	}
	p, err := windows.UTF16PtrFromString(abs)
	if err != nil {
		return 0, 0, 0, false
	}
	var available, size, free uint64
	if windows.GetDiskFreeSpaceEx(p, &available, &size, &free) != nil || size == 0 {
		return 0, 0, 0, false
	}
	root := make([]uint16, windows.MAX_PATH+1)
	if windows.GetVolumePathName(p, &root[0], uint32(len(root))) != nil {
		return 0, 0, 0, false
	}
	var serial uint32
	if windows.GetVolumeInformation(&root[0], nil, 0, &serial, nil, nil, nil, 0) != nil {
		// Some network shares hide the serial; fall back to the volume root.
		serial = hash(strings.ToLower(windows.UTF16ToString(root)))
	}
	used = int64(size - free)
	return used, used + int64(available), uint64(serial), true
}

func hash(s string) uint32 {
	h := uint32(2166136261)
	for i := 0; i < len(s); i++ {
		h = (h ^ uint32(s[i])) * 16777619
	}
	return h
}
