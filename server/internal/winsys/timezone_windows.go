//go:build windows

// Platform: Windows time-zone identity mapped to IANA through the system ICU library.
package winsys

import (
	"fmt"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	procGetDynamicTimeZoneInformation = kernel32.NewProc("GetDynamicTimeZoneInformation")
	procTimeZoneIDForWindowsID        = windows.NewLazySystemDLL("icu.dll").NewProc("ucal_getTimeZoneIDForWindowsID")
)

type dynamicTimeZoneInformation struct {
	windows.Timezoneinformation
	TimeZoneKeyName             [128]uint16
	DynamicDaylightTimeDisabled uint8
}

// TimeZone returns the host's IANA zone name (for example America/Chicago)
// using the ICU library shipped with Windows 10 1903 and later.
func TimeZone() (string, error) {
	var info dynamicTimeZoneInformation
	if r, _, e := procGetDynamicTimeZoneInformation.Call(uintptr(unsafe.Pointer(&info))); r == 0xFFFFFFFF {
		return "", fmt.Errorf("GetDynamicTimeZoneInformation: %w", e)
	}
	key := windows.UTF16ToString(info.TimeZoneKeyName[:])
	if key == "" {
		return "", fmt.Errorf("windows time zone has no key name")
	}
	if err := procTimeZoneIDForWindowsID.Find(); err != nil {
		return "", err
	}
	id := make([]uint16, 128)
	var status int32
	winID, _ := windows.UTF16FromString(key)
	n, _, _ := procTimeZoneIDForWindowsID.Call(uintptr(unsafe.Pointer(&winID[0])), uintptr(len(winID)-1), 0, uintptr(unsafe.Pointer(&id[0])), uintptr(len(id)), uintptr(unsafe.Pointer(&status)))
	if status > 0 || int32(n) <= 0 || int(int32(n)) > len(id) {
		return "", fmt.Errorf("no IANA zone for Windows zone %q", key)
	}
	return windows.UTF16ToString(id[:n]), nil
}
