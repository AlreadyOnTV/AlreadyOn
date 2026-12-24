// Platform: Windows. The updater runs from a separate protected directory so
// the running helper never locks files that the installer needs to replace.
package httpapi

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"
)

const (
	windowsServerService  = "AlreadyOn"
	windowsUpdaterService = "AlreadyOnUpdater"
	windowsServerExe      = "alreadyon-server.exe"
	windowsWorkerArg      = "native-update-worker"
)

func windowsUpdatePaths() (install, work string, err error) {
	programs, err := windows.KnownFolderPath(windows.FOLDERID_ProgramFiles, 0)
	if err != nil {
		return "", "", err
	}
	return filepath.Join(programs, "AlreadyOn"), filepath.Join(programs, "AlreadyOnUpdater"), nil
}

func registeredWindowsUpdate() (string, string, error) {
	key, err := registry.OpenKey(registry.LOCAL_MACHINE, `Software\Microsoft\Windows\CurrentVersion\Uninstall\AlreadyOn`, registry.QUERY_VALUE|registry.WOW64_64KEY)
	if err != nil {
		return "", "", err
	}
	defer key.Close()
	location, _, err := key.GetStringValue("InstallLocation")
	if err != nil || !validWindowsInstallLocation(location) {
		return "", "", errors.New("Windows Update Now requires a registered installation on a local drive")
	}
	version, _, err := key.GetStringValue("DisplayVersion")
	return location, version, err
}

// Require a canonical DOS path. Device namespaces, alternate streams and
// ambiguous DOS path spellings must never reach the elevated installer.
func validWindowsInstallLocation(path string) bool {
	volume := filepath.VolumeName(path)
	if len(volume) != 2 || volume[1] != ':' || !filepath.IsAbs(path) ||
		path != filepath.Clean(path) || len(path) <= 3 || strings.ContainsAny(path[2:], "/:\"<>|?*") {
		return false
	}
	for _, part := range strings.Split(path[3:], `\`) {
		if !filepath.IsLocal(part) || strings.TrimRight(part, ". ") != part || strings.ContainsFunc(part, func(r rune) bool { return r < 32 }) {
			return false
		}
	}
	return true
}

func trustedUpdateSID(sid *windows.SID) bool {
	return sid.IsWellKnown(windows.WinBuiltinAdministratorsSid) || sid.IsWellKnown(windows.WinLocalSystemSid) ||
		sid.String() == "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464" // TrustedInstaller
}

// Refuse reparse points and paths that a non-administrator can alter. NSIS
// replaces the web tree and launches server code from the registered directory.
func protectedUpdatePath(path string) error {
	const writeAccess = windows.FILE_WRITE_DATA | windows.FILE_APPEND_DATA | windows.FILE_WRITE_EA | windows.FILE_WRITE_ATTRIBUTES |
		windows.DELETE | windows.WRITE_DAC | windows.WRITE_OWNER | windows.GENERIC_ALL | windows.GENERIC_WRITE | 0x40 // FILE_DELETE_CHILD
	return checkUpdatePathAccess(path, writeAccess)
}

func checkUpdatePathAccess(path string, forbidden windows.ACCESS_MASK) error {
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return err
	}
	attributes, err := windows.GetFileAttributes(name)
	if err != nil {
		return err
	}
	if attributes&windows.FILE_ATTRIBUTE_REPARSE_POINT != 0 {
		return fmt.Errorf("update path is a reparse point: %s", path)
	}
	sd, err := windows.GetNamedSecurityInfo(path, windows.SE_FILE_OBJECT, windows.OWNER_SECURITY_INFORMATION|windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		return err
	}
	owner, _, err := sd.Owner()
	if err != nil || owner == nil || !trustedUpdateSID(owner) {
		return fmt.Errorf("update path owner is not trusted: %s", path)
	}
	dacl, _, err := sd.DACL()
	if err != nil || dacl == nil {
		return fmt.Errorf("update path has no usable DACL: %s", path)
	}
	for i := range uint32(dacl.AceCount) {
		var ace *windows.ACCESS_ALLOWED_ACE
		if err := windows.GetAce(dacl, i, &ace); err != nil {
			return err
		}
		if ace.Header.AceFlags&windows.INHERIT_ONLY_ACE != 0 || ace.Header.AceType == windows.ACCESS_DENIED_ACE_TYPE {
			continue
		}
		if ace.Header.AceType != windows.ACCESS_ALLOWED_ACE_TYPE {
			return fmt.Errorf("unexpected update path permission: %s", path)
		}
		sid := (*windows.SID)(unsafe.Pointer(&ace.SidStart))
		if ace.Mask&forbidden != 0 && !trustedUpdateSID(sid) {
			return fmt.Errorf("update path is writable by an unprivileged account: %s", path)
		}
	}
	return nil
}

func inspectWindowsInstall(root string) error {
	drive := filepath.VolumeName(root) + `\`
	driveName, err := windows.UTF16PtrFromString(drive)
	if err != nil || windows.GetDriveType(driveName) != windows.DRIVE_FIXED {
		return errors.New("Windows Update Now requires a fixed local drive")
	}
	// Creating a sibling at the volume root is harmless. Replacing or
	// changing permissions on an existing, protected ancestor is not.
	const replaceChild = windows.WRITE_DAC | windows.WRITE_OWNER | windows.GENERIC_ALL | 0x40 // FILE_DELETE_CHILD
	if err := checkUpdatePathAccess(drive, replaceChild); err != nil {
		return err
	}
	var parents []string
	for path := filepath.Dir(root); path != drive; path = filepath.Dir(path) {
		parents = append(parents, path)
	}
	for i := len(parents) - 1; i >= 0; i-- {
		if err := protectedUpdatePath(parents[i]); err != nil {
			return err
		}
	}
	return filepath.WalkDir(root, func(path string, _ os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		return protectedUpdatePath(path)
	})
}

func createWindowsWorkerDir(dir string, sid *windows.SID) error {
	if err := protectedUpdatePath(filepath.Dir(dir)); err != nil {
		return err
	}
	sd, err := windows.SecurityDescriptorFromString("O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;GRGX;;;" + sid.String() + ")")
	if err != nil {
		return err
	}
	path, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return err
	}
	sa := &windows.SecurityAttributes{Length: uint32(unsafe.Sizeof(windows.SecurityAttributes{})), SecurityDescriptor: sd}
	if err := windows.CreateDirectory(path, sa); err != nil && !errors.Is(err, windows.ERROR_ALREADY_EXISTS) {
		return err
	}
	return protectedUpdatePath(dir)
}

func copyWindowsWorker(work, executable string) (string, error) {
	if err := protectedUpdatePath(work); err != nil {
		return "", err
	}
	source, err := os.Open(executable)
	if err != nil {
		return "", err
	}
	defer source.Close()
	file, err := os.CreateTemp(work, "worker-*.exe")
	if err != nil {
		return "", err
	}
	path := file.Name()
	_, copyErr := io.Copy(file, source)
	if err := errors.Join(copyErr, file.Close()); err != nil {
		_ = os.Remove(path)
		return "", err
	}
	return path, nil
}

// ConfigureNativeUpdateWorker runs only after explicit OS administrator
// authorization. The application service receives SCM start and query rights.
func ConfigureNativeUpdateWorker(enable bool) error {
	if !windows.GetCurrentProcessToken().IsElevated() {
		return errors.New("run this command in an administrator terminal")
	}
	manager, err := mgr.Connect()
	if err != nil {
		return err
	}
	defer manager.Disconnect()
	service, err := manager.OpenService(windowsUpdaterService)
	if err == nil {
		defer service.Close()
		status, err := service.Query()
		if err != nil || status.State != svc.Stopped {
			return errors.New("wait until the Windows updater stops")
		}
	} else if !errors.Is(err, windows.ERROR_SERVICE_DOES_NOT_EXIST) {
		return err
	}
	if !enable {
		if service != nil {
			return service.Delete()
		}
		return nil
	}
	root, _, err := registeredWindowsUpdate()
	if err != nil {
		return err
	}
	exe, err := os.Executable()
	if err != nil || !strings.EqualFold(exe, filepath.Join(root, windowsServerExe)) {
		return errors.New("run the installed AlreadyOn executable to enable updates")
	}
	if _, ok := newSignedGuideUpdates(installedServerBuild{BuildNumber: windowsLinkedUpdateBuild()}); !ok {
		return errors.New("the installer lacks a native update trust stamp")
	}
	if err := inspectWindowsInstall(root); err != nil {
		return err
	}
	appSID, _, _, err := windows.LookupSID("", `NT SERVICE\AlreadyOn`)
	if err != nil {
		return err
	}
	_, work, err := windowsUpdatePaths()
	if err != nil {
		return err
	}
	if err := createWindowsWorkerDir(work, appSID); err != nil {
		return err
	}
	path, err := copyWindowsWorker(work, exe)
	if err != nil {
		return err
	}
	keep := false
	defer func() {
		if !keep {
			_ = os.Remove(path)
		}
	}()
	if service != nil {
		if err := setWindowsWorkerExecutable(service, path); err != nil {
			return err
		}
		keep = true
		return nil
	}
	service, err = manager.CreateService(windowsUpdaterService, path, mgr.Config{
		DisplayName: "AlreadyOn native updater", StartType: mgr.StartManual, ServiceStartName: "LocalSystem",
	}, windowsWorkerArg)
	if err != nil {
		return err
	}
	defer service.Close()
	descriptor, err := windows.SecurityDescriptorFromString("D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;LCRP;;;" + appSID.String() + ")")
	if err == nil {
		dacl, _, daclErr := descriptor.DACL()
		if daclErr != nil {
			err = daclErr
		} else {
			err = windows.SetSecurityInfo(service.Handle, windows.SE_SERVICE, windows.DACL_SECURITY_INFORMATION, nil, nil, dacl, nil)
		}
	}
	if err != nil {
		_ = service.Delete()
		return err
	}
	keep = true
	return nil
}

func setWindowsWorkerExecutable(service *mgr.Service, path string) error {
	config, err := service.Config()
	if err != nil {
		return err
	}
	config.BinaryPathName = windows.ComposeCommandLine([]string{path, windowsWorkerArg})
	return service.UpdateConfig(config)
}
