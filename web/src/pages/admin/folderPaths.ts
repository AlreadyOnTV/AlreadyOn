// Folder paths are server paths: POSIX on Linux and Docker, drive-letter or
// UNC paths on a Windows server. The browser cannot know which, so it accepts
// either form and the server makes the final decision.

/** True for /posix, C:\ or C:/ drive paths and \\server\share UNC paths. */
export function isAbsoluteServerPath(path: string): boolean {
  return path.startsWith("/") || /^[A-Za-z]:[\\/]/.test(path) || /^\\\\[^\\/]+[\\/][^\\/]+/.test(path);
}

/** Parent of a server path, or "" at a filesystem or drive root. */
export function parentServerPath(path: string): string {
  const trimmed = path.replace(/[\\/]+$/, "");
  const separator = Math.max(trimmed.lastIndexOf("/"), trimmed.lastIndexOf("\\"));
  if (separator < 0) return "";
  const parent = trimmed.slice(0, separator + 1);
  // Keep the separator for "/" and drive roots such as "C:\".
  if (parent === "/" || /^[A-Za-z]:[\\/]$/.test(parent)) return parent === path ? "" : parent;
  return parent.slice(0, -1);
}
