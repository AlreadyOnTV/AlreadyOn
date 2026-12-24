// Platform: Windows native installation detection.
package httpapi

import "github.com/alreadyonapp/alreadyon/server/internal/winsys"

func serverInstallationType(executable, version string) string {
	if version != "" && winsys.IsInstalledServer(executable, version) {
		return "windows"
	}
	return "unsupported"
}
