// Platform: Linux native package and Docker installation detection.
package httpapi

import (
	"context"
	"os"
	"os/exec"
	"regexp"
	"slices"
	"strings"
	"time"
)

func serverInstallationType(executable, version string) string {
	if executable == "/usr/local/bin/alreadyon-server" {
		if _, err := os.Stat("/usr/local/share/alreadyon/build-version"); err == nil {
			return "docker"
		}
	}
	if executable != "/usr/bin/alreadyon-server" || version == "" {
		return "unsupported"
	}
	// Query the local package databases with fixed, read-only operations. The
	// package version must agree with the executable's linked build stamp.
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	deb, err := exec.CommandContext(ctx, "/usr/bin/dpkg-query", "-W", "-f=${db:Status-Status}\t${Version}", "alreadyon").Output()
	if err == nil && (string(deb) == "installed\t"+version || string(deb) == "installed\t"+linuxPackageVersion("deb", version, nativeUpdateBuild)) {
		files, err := exec.CommandContext(ctx, "/usr/bin/dpkg-query", "-L", "alreadyon").Output()
		if err == nil && slices.Contains(strings.Split(string(files), "\n"), executable) {
			return "deb"
		}
	}
	rpm, err := exec.CommandContext(ctx, "/usr/bin/rpm", "-qf", "--queryformat", "%{NAME}\t%{VERSION}-%{RELEASE}", executable).Output()
	if err == nil && (matchesInstalledRPM(version, string(rpm)) || matchesInstalledRPM(linuxPackageVersion("rpm", version, nativeUpdateBuild), string(rpm))) {
		return "rpm"
	}
	return "unsupported"
}

// Keep the executable's date tag separate from the native package revision.
func linuxPackageVersion(format, version, build string) string {
	if build == "" {
		return version
	}
	if format == "deb" {
		return version + "+build." + build
	}
	return version + "." + build
}

var rpmDistributionSuffix = regexp.MustCompile(`^\.(?:fc|el)[0-9]+$`)

// RPM appends a distribution suffix (e.g. .fc45) to the package's release.
// Compare the complete version and release prefix, not the date alone.
func matchesInstalledRPM(version, result string) bool {
	name, actual, ok := strings.Cut(result, "\t")
	if !ok || name != "alreadyon" {
		return false
	}
	if !strings.Contains(version, "-") {
		version += "-1"
	}
	return actual == version || (strings.HasPrefix(actual, version) && rpmDistributionSuffix.MatchString(strings.TrimPrefix(actual, version)))
}
