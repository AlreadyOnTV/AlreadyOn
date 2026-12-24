// Platform: Windows native installer identity.
package winsys

import (
	"os"
	"path/filepath"

	"golang.org/x/sys/windows/registry"
	"golang.org/x/sys/windows/svc"
)

// IsInstalledServer recognizes the running Windows service and the machine-wide
// installer record. A portable build or preview must not be treated as an
// installed server merely because a different copy is registered on the host.
func IsInstalledServer(executable, version string) bool {
	isService, err := svc.IsWindowsService()
	if err != nil || !isService {
		return false
	}
	key, err := registry.OpenKey(registry.LOCAL_MACHINE, `Software\Microsoft\Windows\CurrentVersion\Uninstall\AlreadyOn`, registry.QUERY_VALUE|registry.WOW64_64KEY)
	if err != nil {
		return false
	}
	defer key.Close()
	location, _, locationErr := key.GetStringValue("InstallLocation")
	installedVersion, _, versionErr := key.GetStringValue("DisplayVersion")
	if locationErr != nil || versionErr != nil || location == "" || installedVersion != version {
		return false
	}
	current, currentErr := os.Stat(executable)
	registered, registeredErr := os.Stat(filepath.Join(location, "alreadyon-server.exe"))
	return currentErr == nil && registeredErr == nil && os.SameFile(current, registered)
}
