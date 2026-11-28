"""Build the Mac app's audio tools from pinned upstream sources."""

import hashlib
import os
import shutil
import subprocess
import tarfile
import urllib.request

SOURCES = {
    "ffmpeg": (
        "https://ffmpeg.org/releases/ffmpeg-8.1.3.tar.xz",
        "7138d28c96d9d3e3af4ee3d8cad72741f8ffb40da90c1112235dea3ecd3178a3",
    ),
    "libcdio": (
        "https://github.com/libcdio/libcdio/releases/download/2.4.0/libcdio-2.4.0.tar.gz",
        "bf7cde63762bb12db7755c395c441e49406fde7e1d9f9a9be7e3b940b1f405d7",
    ),
    "libcdio-paranoia": (
        "https://ftp.gnu.org/gnu/libcdio/libcdio-paranoia-10.2+2.0.2.tar.bz2",
        "186892539dedd661276014d71318c8c8f97ecb1250a86625256abd4defbf0d0c",
    ),
    "libdiscid": (
        "https://github.com/metabrainz/libdiscid/releases/download/v0.6.5/libdiscid-0.6.5.tar.gz",
        "72dbb493e07336418fe2056f0ebc7ce544eedb500bb896cc1cc04bd078c2d530",
    ),
}


def source_archive(cache, url, digest):
    cache.mkdir(parents=True, exist_ok=True)
    archive = cache / url.rsplit("/", 1)[1]
    if archive.exists() and hashlib.sha256(archive.read_bytes()).hexdigest() == digest:
        return archive
    with urllib.request.urlopen(url, timeout=90) as response:
        data = response.read()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"Checksum mismatch for {archive.name}")
    archive.write_bytes(data)
    return archive


def build_tools(work, cache, licenses):
    prefix = work / "native"
    env = {
        **os.environ,
        "PKG_CONFIG_LIBDIR": str(prefix / "lib/pkgconfig"),
        "PKG_CONFIG_PATH": "",
        "MACOSX_DEPLOYMENT_TARGET": "13.0",
    }
    options = {
        "ffmpeg": [
            "--disable-autodetect",
            "--disable-everything",
            "--disable-network",
            "--disable-doc",
            "--disable-debug",
            "--disable-x86asm",
            "--enable-protocol=file,pipe",
            "--enable-demuxer=wav,mov,flac",
            "--enable-muxer=wav,ipod,flac,hash,null",
            "--enable-parser=flac,aac",
            "--enable-decoder=pcm_s16le,alac,aac,flac",
            "--enable-encoder=pcm_s16le,alac,aac,flac",
            "--enable-filter=aformat,anull,aresample,atrim",
        ],
        "libcdio": [
            "--disable-shared",
            "--enable-static",
            "--disable-cxx",
            "--disable-example-progs",
            "--disable-cddb",
            "--disable-vcd-info",
        ],
        "libcdio-paranoia": ["--disable-shared", "--enable-static", "--disable-cxx"],
        "libdiscid": ["--disable-static", "--enable-shared"],
    }
    for name, (url, digest) in SOURCES.items():
        archive = source_archive(cache, url, digest)
        dest = work / name
        dest.mkdir()
        with tarfile.open(archive) as tar:
            tar.extractall(dest, filter="data")
        (src,) = dest.iterdir()
        for notice in src.glob("COPYING*"):
            shutil.copy2(notice, licenses / f"{name}-{notice.name}")
        subprocess.run(
            ["./configure", f"--prefix={prefix}", *options[name]], cwd=src, env=env, check=True
        )
        # Only the driver, headers and pkg-config file are used by cd-paranoia.
        if name == "libcdio":
            for location in ("include", "lib/driver"):
                subprocess.run(["make", "-C", location, "install"], cwd=src, env=env, check=True)
            pc = prefix / "lib/pkgconfig"
            pc.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src / "libcdio.pc", pc)
        else:
            subprocess.run(
                ["make", f"-j{min(8, os.cpu_count() or 2)}", "install"],
                cwd=src,
                env=env,
                check=True,
            )
    return prefix


def check_native_links(binary):
    """Each native helper must work without any third-party dylibs on the target Mac."""
    lines = subprocess.check_output(["otool", "-L", binary], text=True).splitlines()[1:]
    for line in lines:
        dependency = line.strip().split(" (", 1)[0]
        if dependency == "@rpath/libdiscid.dylib" and binary.name == "libdiscid.dylib":
            continue
        if not dependency.startswith(("/usr/lib/", "/System/Library/")):
            raise RuntimeError(f"{binary.name} depends on external library {dependency}")
