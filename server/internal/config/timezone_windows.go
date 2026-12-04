//go:build windows

// Platform: Windows.

package config

import "github.com/alreadyonapp/alreadyon/server/internal/winsys"

// hostTimeZone follows the Windows time zone setting, since Windows services
// have no TZ. Linux and Docker keep TZ/DefaultTimeZone (timezone_unix.go).
func hostTimeZone() string {
	zone, _ := winsys.TimeZone()
	return zone
}
