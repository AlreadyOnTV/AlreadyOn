package httpapi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/serverupdate"
)

const (
	updaterSocket = "/run/alreadyon-update.sock"
	updaterState  = "/var/lib/alreadyon-update"
)

type linuxGuideUpdates struct{ signedGuideUpdates }

func nativeGuideUpdateSource(source signedGuideUpdates) guideUpdateSource {
	return linuxGuideUpdates{source}
}

func (p linuxGuideUpdates) Available() bool {
	info, err := os.Stat(updaterSocket)
	return err == nil && info.Mode()&os.ModeSocket != 0
}

var workerClient = &http.Client{
	Timeout: 10 * time.Second,
	Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", updaterSocket)
	}},
}

func callWorker(ctx context.Context, method, path string, body io.Reader, result any) error {
	req, err := http.NewRequestWithContext(ctx, method, "http://native-updater"+path, body)
	if err != nil {
		return err
	}
	resp, err := workerClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusAccepted {
		return fmt.Errorf("native updater returned HTTP %d", resp.StatusCode)
	}
	return json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(result)
}

func (p linuxGuideUpdates) Start(ctx context.Context, id string) (guideUpdateStart, error) {
	var result guideUpdateStart
	body, err := json.Marshal(struct {
		ID string `json:"id"`
	}{id})
	if err != nil {
		return result, err
	}
	err = callWorker(ctx, http.MethodPost, "/upgrade", strings.NewReader(string(body)), &result)
	return result, err
}

func (p linuxGuideUpdates) Status(ctx context.Context) (*guideUpdateProgress, error) {
	var result *guideUpdateProgress
	err := callWorker(ctx, http.MethodGet, "/status", nil, &result)
	return result, err
}

// RunNativeUpdateWorker accepts only the activation socket provided by the
// package's root-owned systemd unit. It never reads the application's database.
func RunNativeUpdateWorker() error {
	if os.Geteuid() != 0 || os.Getenv("LISTEN_PID") != strconv.Itoa(os.Getpid()) || os.Getenv("LISTEN_FDS") != "1" {
		return errors.New("systemd root socket activation required")
	}
	f := os.NewFile(3, updaterSocket)
	listener, err := net.FileListener(f)
	_ = f.Close()
	if err != nil {
		return err
	}
	defer listener.Close()
	addr, ok := listener.Addr().(*net.UnixAddr)
	if !ok || addr.Name != updaterSocket {
		return errors.New("unexpected update socket")
	}

	w := &nativeUpdateWorker{}
	if raw, err := os.ReadFile(filepath.Join(updaterState, "status.json")); err == nil {
		_ = json.Unmarshal(raw, &w.progress)
		if w.progress.Phase == "running" {
			if err := w.setProgress("failed", "Upgrade was interrupted. Check the package manager and service logs before retrying.", w.progress.BuildNumber); err != nil {
				return err
			}
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	server := &http.Server{ReadTimeout: 12 * time.Second, WriteTimeout: 12 * time.Second, MaxHeaderBytes: 4096}
	w.stop = func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = server.Shutdown(ctx)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /status", w.status)
	mux.HandleFunc("POST /upgrade", w.start)
	server.Handler = mux
	if err := server.Serve(listener); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

type nativeUpdateWorker struct {
	mu       sync.Mutex
	progress guideUpdateProgress
	stop     func()
}

func (w *nativeUpdateWorker) status(response http.ResponseWriter, _ *http.Request) {
	w.mu.Lock()
	result := w.progress
	w.mu.Unlock()
	if result.Phase == "" {
		writeJSON(response, http.StatusOK, nil)
		return
	}
	writeJSON(response, http.StatusOK, result)
}

func (w *nativeUpdateWorker) start(response http.ResponseWriter, req *http.Request) {
	request := struct {
		ID string `json:"id"`
	}{}
	req.Body = http.MaxBytesReader(response, req.Body, 256)
	if !decodeStrict(response, req, &request) {
		return
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.progress.Phase == "running" {
		writeJSONError(response, http.StatusConflict, "an upgrade is running")
		return
	}
	installed := detectInstalledServerBuild()
	source, ok := newSignedGuideUpdates(installed)
	if !ok {
		writeJSONError(response, http.StatusConflict, "the installed package is not eligible")
		return
	}
	m, asset, ok, err := source.release(req.Context())
	if err != nil || !ok || request.ID != candidateID(m, asset) {
		writeJSONError(response, http.StatusConflict, "this upgrade is no longer available")
		return
	}
	message := "Downloading and verifying build " + strconv.FormatUint(m.Build, 10) + "."
	if err := w.setProgress("running", message, m.Build); err != nil {
		log.Printf("could not save native upgrade status: %v", err)
		writeJSONError(response, http.StatusInternalServerError, "could not record the upgrade")
		return
	}
	writeJSON(response, http.StatusAccepted, guideUpdateStart{Message: message})
	go w.upgrade(installed, m, asset)
}

// setProgress records the transaction independently of the web service. The
// state directory is writable only by the privileged updater.
func (w *nativeUpdateWorker) setProgress(phase, message string, build uint64) error {
	w.progress = guideUpdateProgress{Phase: phase, Message: message, BuildNumber: build}
	data, err := json.Marshal(w.progress)
	if err != nil {
		return err
	}
	pending := filepath.Join(updaterState, "status.tmp")
	if err := os.WriteFile(pending, data, 0600); err != nil {
		return err
	}
	return os.Rename(pending, filepath.Join(updaterState, "status.json"))
}

func (w *nativeUpdateWorker) upgrade(installed installedServerBuild, m serverupdate.Manifest, asset serverupdate.Artifact) {
	err := installLinuxRelease(installed, m, asset)
	w.mu.Lock()
	if err != nil {
		log.Printf("native upgrade to build %d failed: %v", m.Build, err)
		err = w.setProgress("failed", "Upgrade could not be verified. Check the updater service logs before retrying.", m.Build)
	} else {
		err = w.setProgress("restarted", "Server restarted on build "+strconv.FormatUint(m.Build, 10)+".", m.Build)
	}
	if err != nil {
		log.Printf("could not save native upgrade result: %v", err)
	}
	w.mu.Unlock()
	// The next socket activation starts the now-installed executable.
	w.stop()
}

func packageCommand(ctx context.Context, executable string, args ...string) *exec.Cmd {
	cmd := exec.CommandContext(ctx, executable, args...)
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LANG=C", "HOME=/root", "DEBIAN_FRONTEND=noninteractive"}
	return cmd
}

func installLinuxRelease(installed installedServerBuild, m serverupdate.Manifest, asset serverupdate.Artifact) error {
	ctx, cancel := context.WithTimeout(context.Background(), 6*time.Minute)
	defer cancel()
	directory, err := os.MkdirTemp(updaterState, "package-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(directory)
	if err := os.Chmod(directory, 0755); err != nil {
		return err
	}
	// The package contains public bytes. Allow APT's _apt sandbox to read
	// the staged file while reserving write access to the updater.
	path := filepath.Join(directory, asset.Name)
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	err = serverupdate.Download(ctx, asset, file)
	closeErr := file.Close()
	if err := errors.Join(err, closeErr); err != nil {
		return err
	}
	if !time.Now().Before(m.ExpiresAt) || installed != detectInstalledServerBuild() {
		return errors.New("installed build changed or the update feed expired during download")
	}
	version := linuxPackageVersion(asset.Format, m.Version, strconv.FormatUint(m.Build, 10))
	if err := validateLinuxAsset(ctx, asset, version, path); err != nil {
		return err
	}
	if err := os.Chmod(path, 0644); err != nil {
		return err
	}
	// Do not kill dpkg or RPM mid-transaction. Both package managers enforce
	// their normal locking, dependency and administrator policy.
	var cmd *exec.Cmd
	switch asset.Format {
	case "deb":
		// Retain local conffile edits without asking a question in the worker.
		cmd = packageCommand(context.Background(), "/usr/bin/apt-get", "-y", "--no-remove",
			"-o", "Dpkg::Options::=--force-confold", "install", path)
	case "rpm":
		cmd = packageCommand(context.Background(), "/usr/bin/dnf", "-y", "upgrade", path)
	default:
		return errors.New("unexpected native package format")
	}
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("package manager: %w", err)
	}
	return waitForLinuxService(asset.Format, version)
}

func validateLinuxAsset(ctx context.Context, asset serverupdate.Artifact, version, path string) error {
	switch asset.Format {
	case "deb":
		raw, err := packageCommand(ctx, "/usr/bin/dpkg-deb", "-f", path, "Package", "Version", "Architecture").Output()
		fields := strings.Split(strings.TrimSpace(string(raw)), "\n")
		if err == nil && len(fields) == 3 && fields[0] == "Package: alreadyon" && fields[1] == "Version: "+version && fields[2] == "Architecture: "+asset.Arch {
			return nil
		}
	case "rpm":
		raw, err := packageCommand(ctx, "/usr/bin/rpm", "-qp", "--queryformat", "%{NAME}\t%{VERSION}-%{RELEASE}\t%{ARCH}", path).Output()
		fields := strings.Split(string(raw), "\t")
		rpmArch := map[string]string{"amd64": "x86_64", "arm64": "aarch64"}[asset.Arch]
		if err == nil && len(fields) == 3 && fields[2] == rpmArch && matchesInstalledRPM(version, fields[0]+"\t"+fields[1]) {
			return nil
		}
	}
	return errors.New("downloaded package metadata does not match the signed build")
}

func waitForLinuxService(format, version string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	executable := "/usr/bin/alreadyon-server"
	newFile, err := os.Stat(executable)
	if err != nil {
		return err
	}
	// Verify the installed package version and the live service executable,
	// rather than treating a successful package-manager exit as a restart.
	if format == "deb" {
		raw, err := packageCommand(ctx, "/usr/bin/dpkg-query", "-W", "-f=${db:Status-Status}\t${Version}", "alreadyon").Output()
		if err != nil || string(raw) != "installed\t"+version {
			return errors.New("the package database does not report the upgraded Debian build")
		}
	} else {
		raw, err := packageCommand(ctx, "/usr/bin/rpm", "-qf", "--queryformat", "%{NAME}\t%{VERSION}-%{RELEASE}", executable).Output()
		if err != nil || !matchesInstalledRPM(version, string(raw)) {
			return errors.New("the package database does not report the upgraded RPM build")
		}
	}
	for ctx.Err() == nil {
		pid, err := packageCommand(ctx, "/usr/bin/systemctl", "show", "alreadyon.service", "-p", "MainPID", "--value").Output()
		pidNumber, parseErr := strconv.Atoi(strings.TrimSpace(string(pid)))
		if err == nil && parseErr == nil && pidNumber > 1 {
			running, err := os.Stat("/proc/" + strconv.Itoa(pidNumber) + "/exe")
			if err == nil && os.SameFile(newFile, running) && packageCommand(ctx, "/usr/bin/systemctl", "is-active", "--quiet", "alreadyon.service").Run() == nil {
				return nil
			}
		}
		time.Sleep(time.Second)
	}
	return errors.New("the upgraded server service did not restart")
}
