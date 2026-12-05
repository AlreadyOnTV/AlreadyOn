#!/usr/bin/env python3
"""Build and verify paired Windows media binaries and complete corresponding source.

Platform: Windows payload, built in a disposable Linux cross-compilation container.
The exported source archive is also a self-contained container build context.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request
import zipfile

RECIPE = Path(__file__).resolve().parent
RECIPE_FILES = ("Dockerfile", "mingw.ini", "sources.json", "windows_media.py")
MANIFEST = "windows-media.json"
CROSS = "x86_64-w64-mingw32-"


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def recipe_digest():
    return hashlib.sha256("".join(
        name + ":" + digest(RECIPE / name) + "\n" for name in RECIPE_FILES).encode()).hexdigest()


def sources():
    return json.loads((RECIPE / "sources.json").read_text())


def run(command, cwd=None, **kwargs):
    print("+", " ".join(str(part) for part in command), flush=True)
    subprocess.run(command, cwd=cwd, check=True, **kwargs)


def fetch():
    cache = RECIPE / "sources"
    cache.mkdir(exist_ok=True)
    for package in sources().values():
        target = cache / package["archive"]
        if not target.exists():
            with urllib.request.urlopen(package["url"], timeout=120) as response, target.open("wb") as stream:
                shutil.copyfileobj(response, stream)
        if digest(target) != package["sha256"]:
            raise ValueError(f"Source checksum mismatch: {target.name}")


def verify_source(path, binary_sha256, expected_recipe):
    """Verify source contents and their binding to the actual compiled binary archive."""
    with tarfile.open(path) as archive:
        def contents(name):
            member = archive.getmember(name)
            if not member.isfile():
                raise ValueError(f"Expected regular source member: {name}")
            with archive.extractfile(member) as stream:
                return stream.read()
        info = json.loads(contents("build-info.json"))
        if info["binary"]["sha256"] != binary_sha256 or info["recipe_sha256"] != expected_recipe:
            raise ValueError("Corresponding source does not match the binary and recipe")
        for name in RECIPE_FILES:
            if hashlib.sha256(contents(name)).hexdigest() != digest(RECIPE / name):
                raise ValueError(f"Corresponding source recipe mismatch: {name}")
        if info["components"] != sources():
            raise ValueError("Corresponding source dependency inventory mismatch")
        for package in sources().values():
            if hashlib.sha256(contents("sources/" + package["archive"])).hexdigest() != package["sha256"]:
                raise ValueError("Corresponding source dependency checksum mismatch")
        return info


def verify(directory):
    document = json.loads((directory / MANIFEST).read_text())
    if document.get("schema") != 1 or document.get("recipe_sha256") != recipe_digest():
        raise ValueError("Windows media bundle does not match the reviewed recipe")
    for kind in ("binary", "source"):
        entry = document[kind]
        name = entry["file"]
        if not re.fullmatch(r"[A-Za-z0-9.-]+", name) or entry["sha256"] != digest(directory / name):
            raise ValueError("Invalid Windows media artifact identity")
    info = verify_source(directory / document["source"]["file"],
                         document["binary"]["sha256"], document["recipe_sha256"])
    if info != {key: value for key, value in document.items() if key != "source"}:
        raise ValueError("Windows media inventory differs from its corresponding source")
    if set(document["executables"]) != {"ffmpeg.exe", "ffprobe.exe"}:
        raise ValueError("Windows media bundle must include both executables")
    with zipfile.ZipFile(directory / document["binary"]["file"]) as bundle:
        for name, checksum in document["executables"].items():
            if hashlib.sha256(bundle.read(name)).hexdigest() != checksum:
                raise ValueError("Windows media executable checksum mismatch")
    return document


def compile_media(output):
    prefix = Path("/opt/windows-media")
    prefix.mkdir(parents=True, exist_ok=True)
    work = Path("/build")
    work.mkdir(exist_ok=True)
    trees = {}
    for name, package in sources().items():
        target = work / name
        target.mkdir()
        with tarfile.open(RECIPE / "sources" / package["archive"]) as archive:
            archive.extractall(target, filter="data")
        roots = list(target.iterdir())
        if len(roots) != 1 or not roots[0].is_dir():
            raise ValueError("Expected one source root")
        trees[name] = roots[0]
    os.environ.update({
        "PKG_CONFIG_LIBDIR": str(prefix / "lib/pkgconfig"),
        "PKG_CONFIG_PATH": str(prefix / "lib/pkgconfig"),
        "CFLAGS": "-O2",
        "CXXFLAGS": "-O2",
    })
    for name in ("include", "lib/pkgconfig"):
        (prefix / name).mkdir(parents=True, exist_ok=True)
    run(["make", "-j2", "-f", "win32/Makefile.gcc", "PREFIX=" + CROSS, "libz.a"], trees["zlib"])
    for name in ("zlib.h", "zconf.h"):
        shutil.copy2(trees["zlib"] / name, prefix / "include" / name)
    shutil.copy2(trees["zlib"] / "libz.a", prefix / "lib/libz.a")
    (prefix / "lib/pkgconfig/zlib.pc").write_text(
        f"prefix={prefix}\nName: zlib\nDescription: zlib\nVersion: {sources()['zlib']['version']}\n"
        f"Libs: -L{prefix}/lib -lz\nCflags: -I{prefix}/include\n")

    run(["./configure", "--host=x86_64-w64-mingw32", "--cross-prefix=" + CROSS,
         "--prefix=" + str(prefix), "--enable-static", "--disable-cli", "--disable-opencl"], trees["x264"])
    run(["make", "-j2"], trees["x264"])
    run(["make", "install"], trees["x264"])

    cmake = ["cmake", "-DCMAKE_SYSTEM_NAME=Windows", "-DCMAKE_SYSTEM_PROCESSOR=AMD64",
             "-DCMAKE_C_COMPILER=" + CROSS + "gcc", "-DCMAKE_CXX_COMPILER=" + CROSS + "g++",
             # Set these before compiler detection so x265.pc does not export libgcc_s.
             "-DCMAKE_C_FLAGS=-static-libgcc", "-DCMAKE_CXX_FLAGS=-static-libgcc -static-libstdc++",
             "-DCMAKE_RC_COMPILER=" + CROSS + "windres", "-DCMAKE_POLICY_VERSION_MINIMUM=3.5",
             "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_INSTALL_PREFIX=" + str(prefix),
             "-DENABLE_SHARED=OFF", "-DENABLE_CLI=OFF", "-DSTATIC_LINK_CRT=ON"]
    # Keep 8/10/12-bit HEVC in one archive, including HDR benchmark generation.
    for depth in (10, 12, 8):
        target = work / f"x265-{depth}"
        options = ["-DHIGH_BIT_DEPTH=" + ("OFF" if depth == 8 else "ON"),
                   "-DMAIN12=" + ("ON" if depth == 12 else "OFF"),
                   "-DEXPORT_C_API=" + ("ON" if depth == 8 else "OFF")]
        if depth == 8:
            options += ["-DLINKED_10BIT=ON", "-DLINKED_12BIT=ON",
                        "-DEXTRA_LIB=x265_main10.a;x265_main12.a",
                        "-DEXTRA_LINK_FLAGS=-L" + str(prefix / "lib")]
        run([*cmake, "-S", str(trees["x265"] / "source"), "-B", str(target), *options])
        run(["cmake", "--build", str(target), "-j2"])
        if depth != 8:
            shutil.copy2(target / "libx265.a", prefix / f"lib/x265_main{depth}.a")
        else:
            run(["cmake", "--install", str(target)])
    original = prefix / "lib/libx265-main.a"
    shutil.copy2(prefix / "lib/libx265.a", original)
    run([CROSS + "ar", "-M"], input=(
        f"CREATE {prefix}/lib/libx265.a\nADDLIB {original}\n"
        f"ADDLIB {prefix}/lib/x265_main10.a\nADDLIB {prefix}/lib/x265_main12.a\nSAVE\nEND\n").encode())

    run(["./autogen.sh"], trees["zimg"])
    run(["./configure", "--host=x86_64-w64-mingw32", "--prefix=" + str(prefix),
         "--disable-shared", "--enable-static"], trees["zimg"])
    run(["make", "-j2"], trees["zimg"])
    run(["make", "install"], trees["zimg"])
    run(["meson", "setup", str(work / "dav1d-build"), str(trees["dav1d"]),
         "--cross-file", str(RECIPE / "mingw.ini"), "--prefix", str(prefix),
         "--libdir", "lib", "--default-library=static", "--buildtype=release",
         "-Denable_tools=false", "-Denable_tests=false"])
    run(["meson", "compile", "-C", str(work / "dav1d-build"), "-j2"])
    run(["meson", "install", "-C", str(work / "dav1d-build")])

    run(["./configure", "--prefix=" + str(prefix), "--target-os=mingw32", "--arch=x86_64",
         "--cpu=x86-64", "--enable-cross-compile", "--cross-prefix=" + CROSS,
         "--pkg-config=pkg-config", "--pkg-config-flags=--static", "--disable-autodetect",
         "--disable-shared", "--enable-static", "--disable-debug", "--disable-doc",
         "--disable-ffplay", "--disable-devices", "--enable-indev=lavfi",
         "--enable-gpl", "--enable-version3", "--enable-libx264",
         "--enable-libx265", "--enable-libzimg", "--enable-libdav1d", "--enable-zlib",
         "--enable-schannel", "--extra-cflags=-I" + str(prefix / "include"),
         "--extra-ldflags=-L" + str(prefix / "lib") + " -static -static-libgcc -static-libstdc++",
         "--extra-libs=-lstdc++ -lpthread"], trees["ffmpeg"])
    run(["make", "-j2"], trees["ffmpeg"])
    run(["make", "install"], trees["ffmpeg"])
    output.mkdir(parents=True, exist_ok=True)
    payload = work / "payload"
    payload.mkdir()
    executables = {}
    imports = {}
    for name in ("ffmpeg.exe", "ffprobe.exe"):
        target = payload / name
        shutil.copy2(prefix / "bin" / name, target)
        run([CROSS + "strip", str(target)])
        headers = subprocess.check_output([CROSS + "objdump", "-p", str(target)], text=True)
        imports[name] = sorted(set(re.findall(r"DLL Name:\s*(\S+)", headers)))
        system_dlls = {"kernel32.dll", "msvcrt.dll", "user32.dll", "advapi32.dll", "ws2_32.dll",
                       "secur32.dll", "crypt32.dll", "bcrypt.dll", "shell32.dll", "ole32.dll",
                       "ntdll.dll", "userenv.dll", "shlwapi.dll", "ncrypt.dll"}
        if not imports[name] or any(dll.lower() not in system_dlls for dll in imports[name]):
            raise ValueError(f"Unexpected prerequisite DLLs: {imports[name]}")
        executables[name] = digest(target)
    for name, tree in trees.items():
        notices = [path for path in tree.iterdir()
                   if path.is_file() and (path.name.startswith(("COPYING", "LICENSE")) or path.name == "zlib.h")]
        if not notices:
            raise ValueError(f"Missing redistribution notices for {name}")
        directory = payload / "licenses" / name
        directory.mkdir(parents=True)
        for notice in notices:
            shutil.copy2(notice, directory / notice.name)
    # MinGW/GCC runtime exceptions and notices accompany their static runtime code.
    toolchain_notices = sorted(Path("/usr/share/doc").glob("*mingw*/copyright"))
    if not toolchain_notices:
        raise ValueError("Missing MinGW runtime redistribution notices")
    for notice in toolchain_notices:
        target = payload / "licenses/toolchain" / (notice.parent.name + "-copyright.txt")
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(notice, target)
    binary = output / "ffmpeg-windows-x64.zip"
    with zipfile.ZipFile(binary, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for path in sorted(payload.rglob("*")):
            if path.is_file():
                archive.write(path, path.relative_to(payload))
    info = {
        "schema": 1, "recipe_sha256": recipe_digest(), "components": sources(),
        "version": sources()["ffmpeg"]["version"], "executables": executables, "imports": imports,
        "binary": {"file": binary.name, "sha256": digest(binary)},
        "toolchain": subprocess.check_output(["dpkg-query", "-W"], text=True).splitlines(),
    }
    (work / "build-info.json").write_text(json.dumps(info, indent=2) + "\n")
    source = output / f"ffmpeg-{info['version']}-{info['recipe_sha256'][:12]}-source.tar.xz"
    with tarfile.open(source, "w:xz") as archive:
        for name in RECIPE_FILES:
            archive.add(RECIPE / name, arcname=name)
        for package in sources().values():
            name = "sources/" + package["archive"]
            archive.add(RECIPE / name, arcname=name)
        archive.add(work / "build-info.json", arcname="build-info.json")
        archive.add(trees["ffmpeg"] / "ffbuild/config.mak", arcname="ffmpeg-config.mak")
        archive.add(payload / "licenses", arcname="licenses")
    info["source"] = {"file": source.name, "sha256": digest(source)}
    (output / MANIFEST).write_text(json.dumps(info, indent=2) + "\n")
    verify(output)


def build(output, engine):
    output.mkdir(parents=True, exist_ok=True)
    # A disposable context excludes workstation files and optional source downloads.
    with tempfile.TemporaryDirectory(prefix="alreadyon-windows-media-") as directory:
        context = Path(directory)
        for name in RECIPE_FILES:
            shutil.copy2(RECIPE / name, context / name)
        image = "localhost/alreadyon-windows-media:" + recipe_digest()[:16]
        run([engine, "build", "--tag", image, str(context)])
        container = subprocess.check_output([engine, "create", image, "/unused"], text=True).strip()
        try:
            run([engine, "cp", container + ":/.", str(output)])
        finally:
            run([engine, "rm", container])
    verify(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("build", "fetch", "compile", "verify"))
    parser.add_argument("--output", type=Path, default=Path("dist/windows-media"))
    parser.add_argument("--engine", choices=("podman", "docker"), default="podman")
    args = parser.parse_args()
    if args.operation == "fetch":
        fetch()
    elif args.operation == "compile":
        compile_media(args.output)
    elif args.operation == "build":
        build(args.output, args.engine)
    else:
        verify(args.output)


if __name__ == "__main__":
    main()
