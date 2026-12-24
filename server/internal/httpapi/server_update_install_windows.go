// Platform: Windows. SCM authenticates activation of the independent updater.
package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/serverupdate"
	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc"
	"golang.org/x/sys/windows/svc/mgr"
)

type windowsGuideUpdates struct{ signedGuideUpdates }

func nativeGuideUpdateSource(source signedGuideUpdates) guideUpdateSource {
	if _, _, err := registeredWindowsUpdate(); err != nil {
		return source
	}
	return windowsGuideUpdates{source}
}

func openWindowsUpdater(access uint32) (*mgr.Service, error) {
	scm, err := windows.OpenSCManager(nil, nil, windows.SC_MANAGER_CONNECT)
	if err != nil {
		return nil, err
	}
	defer windows.CloseServiceHandle(scm)
	handle, err := windows.OpenService(scm, windows.StringToUTF16Ptr(windowsUpdaterService), access)
	if err != nil {
		return nil, err
	}
	return &mgr.Service{Name: windowsUpdaterService, Handle: handle}, nil
}

func (p windowsGuideUpdates) Available() bool {
	service, err := openWindowsUpdater(windows.SERVICE_QUERY_STATUS | windows.SERVICE_START)
	if err != nil {
		return false
	}
	service.Close()
	return true
}

func (p windowsGuideUpdates) Start(_ context.Context, id string) (guideUpdateStart, error) {
	service, err := openWindowsUpdater(windows.SERVICE_START)
	if err != nil {
		return guideUpdateStart{}, err
	}
	defer service.Close()
	if err := service.Start(id); err != nil {
		return guideUpdateStart{}, err
	}
	return guideUpdateStart{Message: "Verifying the Windows upgrade."}, nil
}

func (p windowsGuideUpdates) Busy() (bool, error) {
	service, err := openWindowsUpdater(windows.SERVICE_QUERY_STATUS)
	if err != nil {
		return false, err
	}
	defer service.Close()
	state, err := service.Query()
	return state.State != svc.Stopped, err
}

func (p windowsGuideUpdates) Status(context.Context) (*guideUpdateProgress, error) {
	_, dir, err := windowsUpdatePaths()
	if err != nil {
		return nil, err
	}
	var progress guideUpdateProgress
	if err := readWindowsUpdateJSON(filepath.Join(dir, "status.json"), &progress); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, nil
		}
		return nil, err
	}
	if progress.Phase == "running" {
		busy, err := p.Busy()
		if err != nil {
			return nil, err
		}
		if !busy {
			progress.Phase = "failed"
			progress.Message = "The Windows upgrade was interrupted. Check the updater log before retrying."
		}
	}
	return &progress, nil
}

type windowsUpdateStamp struct {
	Version  string `json:"version"`
	Build    uint64 `json:"update_build"`
	Revision string `json:"source_revision"`
}

var windowsSourceSHA = regexp.MustCompile(`^[a-f0-9]{40}$`)

func readWindowsUpdateJSON(path string, dest any) error {
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	defer file.Close()
	return json.NewDecoder(io.LimitReader(file, 4096)).Decode(dest)
}

func readWindowsUpdateStamp(root, version string) (windowsUpdateStamp, error) {
	var stamp windowsUpdateStamp
	err := readWindowsUpdateJSON(filepath.Join(root, "build.json"), &stamp)
	if err != nil || stamp.Version != version || stamp.Build == 0 || stamp.Build > serverupdate.MaxBuildNumber || !windowsSourceSHA.MatchString(stamp.Revision) {
		return stamp, errors.New("Windows installer registration and build stamp disagree")
	}
	return stamp, nil
}

func windowsLinkedUpdateBuild() uint64 {
	value, _ := strconv.ParseUint(nativeUpdateBuild, 10, 53)
	return value
}

func RunNativeUpdateWorker() error {
	token := windows.GetCurrentProcessToken()
	user, err := token.GetTokenUser()
	if err != nil {
		return err
	}
	isService, err := svc.IsWindowsService()
	if err != nil || !isService || !user.User.Sid.IsWellKnown(windows.WinLocalSystemSid) {
		return errors.New("the Windows updater must run as its LocalSystem service")
	}
	return svc.Run(windowsUpdaterService, windowsUpdateWorker{})
}

type windowsUpdateWorker struct{}

func (windowsUpdateWorker) Execute(args []string, requests <-chan svc.ChangeRequest, status chan<- svc.Status) (bool, uint32) {
	status <- svc.Status{State: svc.Running}
	result := make(chan error, 1)
	go func() {
		if len(args) != 2 {
			result <- errors.New("expected a signed candidate ID")
			return
		}
		result <- applyWindowsUpdate(args[1])
	}()
	for {
		select {
		case err := <-result:
			status <- svc.Status{State: svc.StopPending}
			if err != nil {
				return true, 1
			}
			return false, 0
		case request := <-requests:
			if request.Cmd == svc.Interrogate {
				status <- svc.Status{State: svc.Running}
			}
		}
	}
}

func writeWindowsUpdateProgress(work string, progress guideUpdateProgress) error {
	file, err := os.CreateTemp(work, "status-*.tmp")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	err = json.NewEncoder(file).Encode(progress)
	if err := errors.Join(err, file.Close()); err != nil {
		return err
	}
	return os.Rename(file.Name(), filepath.Join(work, "status.json"))
}

func applyWindowsUpdate(id string) error {
	_, work, err := windowsUpdatePaths()
	if err != nil {
		return err
	}
	if err := protectedUpdatePath(work); err != nil {
		return err
	}
	// Use only the candidate identity from SCM. The protected worker resolves
	// the download, checkout identity and installer arguments itself.
	parts := strings.Split(id, ":")
	if len(parts) != 3 {
		return errors.New("invalid native update candidate")
	}
	build, err := strconv.ParseUint(parts[1], 10, 53)
	if err != nil || build == 0 {
		return errors.New("invalid native update build")
	}
	if err := writeWindowsUpdateProgress(work, guideUpdateProgress{"running", "Verifying Windows build " + parts[1] + ".", build}); err != nil {
		return err
	}
	err = installWindowsRelease(work, id)
	if err != nil {
		logPath := filepath.Join(work, "updater.log")
		_ = os.WriteFile(logPath, []byte(time.Now().Format(time.RFC3339)+" "+err.Error()+"\r\n"), 0600)
		return errors.Join(err, writeWindowsUpdateProgress(work, guideUpdateProgress{"failed", "Windows could not complete the upgrade. Check the updater log before retrying.", build}))
	}
	return writeWindowsUpdateProgress(work, guideUpdateProgress{"restarted", "Server restarted on build " + parts[1] + ".", build})
}

func installWindowsRelease(work, id string) error {
	root, version, err := registeredWindowsUpdate()
	if err != nil {
		return err
	}
	if err := inspectWindowsInstall(root); err != nil {
		return err
	}
	stamp, err := readWindowsUpdateStamp(root, version)
	if err != nil {
		return err
	}
	tag := stamp.Version + "_" + stamp.Revision[:7]
	_, channel := nativePackageIdentity(tag)
	source, ok := newSignedGuideUpdates(installedServerBuild{
		BuildVersion: tag, BuildNumber: stamp.Build, InstallationType: "windows", Architecture: runtime.GOARCH, ReleaseChannel: channel,
	})
	if !ok || channel == "" {
		return errors.New("Windows update trust or channel is unavailable")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Minute)
	defer cancel()
	m, asset, ok, err := source.release(ctx)
	if err != nil {
		return err
	}
	if !ok || id != candidateID(m, asset) {
		return errors.New("the signed Windows upgrade is no longer available")
	}
	directory, err := os.MkdirTemp(work, "package-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(directory)
	path := filepath.Join(directory, asset.Name)
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	err = serverupdate.Download(ctx, asset, file)
	if err := errors.Join(err, file.Close()); err != nil {
		return err
	}
	// A concurrent manual installation or an expired feed invalidates the request.
	currentRoot, currentVersion, err := registeredWindowsUpdate()
	if err != nil {
		return err
	}
	current, err := readWindowsUpdateStamp(root, currentVersion)
	if err != nil || !strings.EqualFold(root, currentRoot) || stamp != current || !time.Now().Before(m.ExpiresAt) {
		return errors.New("the installed Windows build or feed changed during download")
	}
	if err := inspectWindowsInstall(root); err != nil {
		return err
	}
	manager, err := mgr.Connect()
	if err != nil {
		return err
	}
	defer manager.Disconnect()
	app, err := manager.OpenService(windowsServerService)
	if err != nil {
		return err
	}
	defer app.Close()
	before, err := app.Query()
	if err != nil {
		return err
	}
	programData, pinnedData, err := pinWindowsUpdateDataDirectory()
	if err != nil {
		return err
	}
	defer windows.CloseHandle(pinnedData)
	// NSIS consumes an unquoted /D value as the final part of the command
	// line. Only the validated HKLM installation path is used here.
	installCtx, stopInstall := context.WithTimeout(context.Background(), 10*time.Minute)
	defer stopInstall()
	cmd := exec.CommandContext(installCtx, path, "/S")
	cmd.SysProcAttr = &syscall.SysProcAttr{CmdLine: windows.ComposeCommandLine([]string{path, "/S"}) + " /D=" + root}
	cmd.Dir = directory
	cmd.Env = append(os.Environ(), "ProgramData="+programData)
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("Windows installer: %w", err)
	}
	if err := verifyWindowsRestart(app, before.ProcessId, root, m); err != nil {
		return err
	}
	exe := filepath.Join(root, windowsServerExe)
	if err := protectedUpdatePath(exe); err != nil {
		return err
	}
	worker, err := manager.OpenService(windowsUpdaterService)
	if err != nil {
		return err
	}
	defer worker.Close()
	replacement, err := copyWindowsWorker(work, exe)
	if err != nil {
		return err
	}
	if err := setWindowsWorkerExecutable(worker, replacement); err != nil {
		_ = os.Remove(replacement)
		return err
	}
	// Windows retains the active worker file until it exits. Remove any
	// older unlocked copies without touching the newly registered executable.
	copies, _ := filepath.Glob(filepath.Join(work, "worker-*.exe"))
	for _, existing := range copies {
		if !strings.EqualFold(existing, replacement) {
			_ = os.Remove(existing)
		}
	}
	return nil
}

func pinWindowsUpdateDataDirectory() (string, windows.Handle, error) {
	programData, err := windows.KnownFolderPath(windows.FOLDERID_ProgramData, 0)
	if err != nil {
		return "", 0, err
	}
	path, err := windows.UTF16PtrFromString(filepath.Join(programData, "AlreadyOn"))
	if err != nil {
		return "", 0, err
	}
	// The application service can write its data. Hold the real directory
	// open without delete sharing so it cannot be substituted while NSIS
	// stops the service and sets the directory's permissions.
	handle, err := windows.CreateFile(path, windows.FILE_READ_ATTRIBUTES, windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE,
		nil, windows.OPEN_EXISTING, windows.FILE_FLAG_BACKUP_SEMANTICS|windows.FILE_FLAG_OPEN_REPARSE_POINT, 0)
	if err != nil {
		return "", 0, err
	}
	var info windows.ByHandleFileInformation
	if err := windows.GetFileInformationByHandle(handle, &info); err != nil ||
		info.FileAttributes&(windows.FILE_ATTRIBUTE_DIRECTORY|windows.FILE_ATTRIBUTE_REPARSE_POINT) != windows.FILE_ATTRIBUTE_DIRECTORY {
		windows.CloseHandle(handle)
		return "", 0, errors.New("the existing Windows data directory is not a regular directory")
	}
	return programData, handle, nil
}

func verifyWindowsRestart(app *mgr.Service, previousPID uint32, root string, m serverupdate.Manifest) error {
	installedRoot, version, err := registeredWindowsUpdate()
	if err != nil {
		return err
	}
	stamp, err := readWindowsUpdateStamp(root, version)
	if err != nil || !strings.EqualFold(root, installedRoot) || stamp.Version != m.Version || stamp.Build != m.Build || stamp.Revision != m.Revision {
		return errors.New("the registered Windows installation does not match the signed update")
	}
	deadline := time.Now().Add(45 * time.Second)
	for time.Now().Before(deadline) {
		status, err := app.Query()
		if err == nil && status.State == svc.Running && status.ProcessId != 0 && status.ProcessId != previousPID {
			handle, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, status.ProcessId)
			if err == nil {
				image := make([]uint16, 1024)
				length := uint32(len(image))
				err = windows.QueryFullProcessImageName(handle, 0, &image[0], &length)
				windows.CloseHandle(handle)
				if err == nil && strings.EqualFold(windows.UTF16ToString(image[:length]), filepath.Join(root, windowsServerExe)) {
					return nil
				}
			}
		}
		time.Sleep(time.Second)
	}
	return errors.New("the upgraded Windows service did not restart")
}
