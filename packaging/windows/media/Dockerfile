# Platform: Windows media cross-builder only; no application or live data.
# x265's release recipe requires CMake 3.x. This is not the server runtime base.
FROM ubuntu:24.04 AS build
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates python3 make gcc g++ gcc-mingw-w64-x86-64-posix \
    g++-mingw-w64-x86-64-posix binutils-mingw-w64-x86-64 \
    nasm cmake meson ninja-build pkg-config autoconf automake libtool git \
    && rm -rf /var/lib/apt/lists/*
COPY . /recipe/
RUN python3 /recipe/windows_media.py fetch
RUN python3 /recipe/windows_media.py compile --output /out
FROM scratch
COPY --from=build /out/ /
