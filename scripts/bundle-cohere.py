#!/usr/bin/env python3
"""Build-time only: fetch, pin-check, compile and embed the private transcribe.cpp 0.6.0 runtime for iOS.

Run as an Xcode post-build phase (like scripts/bundle-whistle.py). Builds static transcribe.cpp + ggml
archives into the cache (`.tools/cohere`) for arm64 iOS 18.0 (device with embedded Metal shaders + CPU;
simulator with CPU), links them into `Frameworks/ZirmetoCohereRuntime.framework` exporting only the
`transcribe_*` C API symbols, checks `vtool -show-build` for `minos 18.0`, and signs the framework.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tarfile
import tempfile
import time
import urllib.error
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
PINS = json.loads((ROOT / "Cohere/pins.json").read_text())
DEPLOYMENT_TARGET = PINS["deploymentTarget"]
ENGINE_REVISION = PINS["engineRevision"]
ENGINE_VERSION = PINS["engineVersion"]
PATCHES = PINS.get("patches", [])
EXPORTS = [
    "transcribe_model_load_params_init",
    "transcribe_model_load_file",
    "transcribe_model_backend",
    "transcribe_model_free",
    "transcribe_session_params_init",
    "transcribe_session_init",
    "transcribe_session_free",
    "transcribe_run_params_init",
    "transcribe_run",
    "transcribe_full_text",
    "transcribe_n_words",
    "transcribe_word_init",
    "transcribe_get_word",
]


def digest(path: Path) -> str:
    hashed = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            hashed.update(block)
    return hashed.hexdigest()


def verify(path: Path, pin: dict) -> None:
    if not path.is_file() or path.stat().st_size != pin["bytes"] or digest(path) != pin["sha256"]:
        raise ValueError(f"Cohere pinned input differs: {path.name}")


def verified_patches() -> list[tuple[Path, dict]]:
    resolved = []
    for pin in PATCHES:
        path = ROOT / "Cohere" / pin["name"]
        verify(path, pin)
        resolved.append((path, pin))
    return resolved


def source_stamp() -> str:
    hashed = hashlib.sha256()
    hashed.update(ENGINE_REVISION.encode("utf-8"))
    for pin in PATCHES:
        hashed.update(b"\0")
        hashed.update(pin["name"].encode("utf-8"))
        hashed.update(b":")
        hashed.update(pin["sha256"].encode("utf-8"))
    return hashed.hexdigest()[:12]


def open_archive(url: str):
    """Retry a transient gateway failure only while opening the pinned source."""
    deadline = time.monotonic() + 180
    delays = iter((3, 12))
    while True:
        try:
            return urllib.request.urlopen(url, timeout=max(1, deadline - time.monotonic()))
        except urllib.error.HTTPError as error:
            delay = next(delays, None)
            if error.code not in (502, 503, 504) or delay is None:
                raise
            # Respect a short Retry-After. Leave a date or longer wait for a later build.
            requested = (error.headers or {}).get("Retry-After")
            if requested is not None:
                if not re.fullmatch(r"[0-9]{1,2}", requested.strip()):
                    raise
                delay = max(delay, int(requested))
            if delay > 30 or time.monotonic() + delay + 1 >= deadline:
                raise
            error.close()
            print(f"Cohere source HTTP {error.code}, retrying in {delay}s", flush=True)
            time.sleep(delay)


def fetch_source(cache: Path, offline: bool = False) -> Path:
    patches = verified_patches()
    pin = PINS["archive"]
    archive = cache / pin["name"]
    if archive.exists():
        verify(archive, pin)
    else:
        if offline:
            raise FileNotFoundError(f"Cohere offline input absent: {pin['name']}")
        archive.parent.mkdir(parents=True, exist_ok=True)
        temporary = archive.with_suffix(archive.suffix + ".part")
        try:
            with open_archive(pin["url"]) as source, temporary.open("wb") as target:
                copied = 0
                for block in iter(lambda: source.read(1024 * 1024), b""):
                    copied += len(block)
                    if copied > pin["bytes"]:
                        raise ValueError(f"Cohere input exceeds pinned size: {pin['name']}")
                    target.write(block)
            verify(temporary, pin)
            temporary.replace(archive)
        finally:
            temporary.unlink(missing_ok=True)
    stamp = source_stamp()
    source_dir = cache / f"transcribe.cpp-{ENGINE_REVISION[:12]}-{stamp}"
    marker = source_dir / ".extracted"
    expected_marker = f"{ENGINE_REVISION}:{stamp}\n"
    if not marker.is_file() or marker.read_text() != expected_marker:
        with tempfile.TemporaryDirectory(prefix="cohere-extract-", dir=cache) as staging:
            staging_root = Path(staging).resolve()
            with tarfile.open(archive, "r:gz") as tar:
                for member in tar.getmembers():
                    dest = (staging_root / member.name).resolve()
                    if staging_root != dest and staging_root not in dest.parents:
                        raise ValueError(f"Unsafe tar member path: {member.name}")
                tar.extractall(staging)
            extracted = Path(staging) / f"transcribe.cpp-{ENGINE_REVISION}"
            if not extracted.is_dir():
                raise ValueError(f"Unexpected archive root in {archive.name}")
            for patch_path, _ in patches:
                run(["patch", "-p1", "--batch", "--forward", "-d", str(extracted), "-i", str(patch_path)])
            shutil.rmtree(source_dir, ignore_errors=True)
            shutil.move(str(extracted), str(source_dir))
            marker.write_text(expected_marker)
    return source_dir


def find_cmake() -> str:
    for candidate in (shutil.which("cmake"), "/opt/homebrew/bin/cmake", "/usr/local/bin/cmake"):
        if candidate and os.access(candidate, os.X_OK):
            return candidate
    raise FileNotFoundError("cmake not found; install cmake to build ZirmetoCohereRuntime")


def run(command) -> None:
    print("Cohere:", " ".join(map(str, command)), flush=True)
    subprocess.run(list(map(str, command)), check=True)


def check_build_version(kind: str, build: str) -> None:
    expected_platform = "IOSSIMULATOR" if kind == "ios-sim-arm64" else "IOS"
    platforms = re.findall(r"\bplatform\s+(\S+)", build)
    minimums = re.findall(r"\bminos\s+(\S+)", build)
    if platforms != [expected_platform] or minimums != [DEPLOYMENT_TARGET]:
        raise ValueError(
            f"Cohere final deployment command is not {expected_platform} at {DEPLOYMENT_TARGET}: "
            f"platform {platforms}, minos {minimums}"
        )


def build_archives(cache: Path, kind: str, sdk: str, offline: bool = False) -> list[Path]:
    use_metal = kind == "ios-arm64"
    stamp = source_stamp()
    build_dir = cache / "build" / f"{kind}-{ENGINE_REVISION[:12]}-{stamp}"
    ready_marker = build_dir / ".built"
    expected_marker = f"{ENGINE_REVISION}:{stamp}\n"
    expected_names = ["libtranscribe.a", "libggml.a", "libggml-base.a", "libggml-cpu.a"]
    if use_metal:
        expected_names.append("libggml-metal.a")

    def locate_archives() -> list[Path]:
        found = []
        for name in expected_names:
            matches = sorted(build_dir.rglob(name))
            if not matches:
                return []
            found.append(matches[0])
        return found

    if ready_marker.is_file() and ready_marker.read_text() == expected_marker:
        archives = locate_archives()
        if len(archives) == len(expected_names):
            return archives

    source_dir = fetch_source(cache, offline=offline)
    cmake = find_cmake()
    clang = subprocess.check_output(["xcrun", "--find", "clang"], text=True).strip()
    clangxx = subprocess.check_output(["xcrun", "--find", "clang++"], text=True).strip()
    target_triple = "arm64-apple-ios" + DEPLOYMENT_TARGET + ("-simulator" if kind == "ios-sim-arm64" else "")
    common_flags = f"-target {target_triple} -fPIC"

    build_dir.mkdir(parents=True, exist_ok=True)
    configure_cmd = [
        cmake,
        "-S", str(source_dir),
        "-B", str(build_dir),
        "-DCMAKE_BUILD_TYPE=Release",
        "-DCMAKE_SYSTEM_NAME=iOS",
        f"-DCMAKE_OSX_SYSROOT={sdk}",
        "-DCMAKE_OSX_ARCHITECTURES=arm64",
        f"-DCMAKE_OSX_DEPLOYMENT_TARGET={DEPLOYMENT_TARGET}",
        f"-DCMAKE_C_COMPILER={clang}",
        f"-DCMAKE_CXX_COMPILER={clangxx}",
        f"-DCMAKE_C_FLAGS={common_flags}",
        f"-DCMAKE_CXX_FLAGS={common_flags}",
        "-DTRANSCRIBE_BUILD_TESTS=OFF",
        "-DTRANSCRIBE_BUILD_EXAMPLES=OFF",
        "-DTRANSCRIBE_BUILD_TOOLS=OFF",
        "-DTRANSCRIBE_BUILD_SHARED=OFF",
        "-DTRANSCRIBE_USE_OPENMP=OFF",
        "-DTRANSCRIBE_GGML_BACKEND_DL=OFF",
        f"-DTRANSCRIBE_METAL={'ON' if use_metal else 'OFF'}",
        f"-DGGML_METAL={'ON' if use_metal else 'OFF'}",
        f"-DGGML_METAL_EMBED_LIBRARY={'ON' if use_metal else 'OFF'}",
        "-DGGML_NATIVE=OFF",
        "-DGGML_OPENMP=OFF",
        "-DGGML_ACCELERATE=ON",
        "-DBUILD_SHARED_LIBS=OFF",
    ]
    run(configure_cmd)
    jobs = str(max(1, min(8, os.cpu_count() or 4)))
    run([cmake, "--build", str(build_dir), "--target", "transcribe", "-j", jobs])
    archives = locate_archives()
    if len(archives) != len(expected_names):
        raise FileNotFoundError(f"Missing built transcribe.cpp archives in {build_dir}: expected {expected_names}")
    ready_marker.write_text(expected_marker)
    return archives


def bundle(cache: Path, offline: bool = False) -> None:
    env = os.environ
    sdk = env["SDKROOT"]
    platform = env["PLATFORM_NAME"]
    architectures = set(env["ARCHS"].split())
    app = Path(env["TARGET_BUILD_DIR"]) / env["WRAPPER_NAME"]
    framework = app / "Frameworks/ZirmetoCohereRuntime.framework"
    resources = app / "Cohere"
    if architectures != {"arm64"} or platform not in {"iphoneos", "iphonesimulator"}:
        shutil.rmtree(framework, ignore_errors=True)
        shutil.rmtree(resources, ignore_errors=True)
        if platform == "iphonesimulator" and architectures == {"x86_64"}:
            print("Cohere unavailable: no x86_64 simulator build")
            return
        raise ValueError(f"Cohere unsupported build target: {platform}/{architectures}")

    kind = "ios-sim-arm64" if platform == "iphonesimulator" else "ios-arm64"
    executable = app / env["EXECUTABLE_NAME"]
    app_links = subprocess.check_output(["otool", "-L", str(executable)], text=True)
    if "ZirmetoCohereRuntime.framework" in app_links:
        raise ValueError("Cohere runtime must be lazy-loaded via dlopen, never linked at app launch")

    archives = build_archives(cache, kind, sdk, offline=offline)
    framework.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="cohere-", dir=framework.parent) as staging:
        staged = Path(staging) / framework.name
        staged.mkdir()
        binary = staged / "ZirmetoCohereRuntime"
        exports = Path(staging) / "exports.txt"
        exports.write_text("".join("_" + name + "\n" for name in EXPORTS))
        target = "arm64-apple-ios" + DEPLOYMENT_TARGET + ("-simulator" if kind == "ios-sim-arm64" else "")
        link_cmd = [
            "xcrun", "clang++",
            "-target", target,
            "-isysroot", sdk,
            "-dynamiclib",
            "-Wl,-undefined,error",
            "-Wl,-exported_symbols_list," + str(exports),
            "-install_name", "@rpath/ZirmetoCohereRuntime.framework/ZirmetoCohereRuntime",
        ]
        for archive in archives:
            link_cmd.append("-Wl,-force_load," + str(archive))
        link_cmd += ["-lc++", "-framework", "Accelerate", "-framework", "Foundation"]
        if kind == "ios-arm64":
            link_cmd += ["-framework", "Metal", "-framework", "MetalKit"]
        link_cmd += ["-o", str(binary)]
        run(link_cmd)

        build = subprocess.check_output(["xcrun", "vtool", "-show-build", str(binary)], text=True)
        check_build_version(kind, build)

        (staged / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleExecutable": binary.name,
            "CFBundleIdentifier": "io.codemyriad.zirmeto.cohere.runtime",
            "CFBundleName": "ZirmetoCohereRuntime",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundlePackageType": "FMWK",
            "CFBundleVersion": "1",
            "CFBundleShortVersionString": ENGINE_VERSION,
            "MinimumOSVersion": DEPLOYMENT_TARGET,
            "CFBundleSupportedPlatforms": ["iPhoneSimulator" if kind == "ios-sim-arm64" else "iPhoneOS"],
        }))

        signing_identity = env.get("EXPANDED_CODE_SIGN_IDENTITY", "")
        if platform == "iphoneos" and env.get("CODE_SIGNING_ALLOWED") != "NO" and not signing_identity:
            raise ValueError("Cohere device framework requires the build's signing identity")
        if signing_identity or platform == "iphonesimulator":
            run(["codesign", "--force", "--sign", signing_identity or "-", "--timestamp=none", str(staged)])
            run(["codesign", "--verify", "--strict", str(staged)])

        shutil.rmtree(framework, ignore_errors=True)
        shutil.move(str(staged), str(framework))
        resources.mkdir(exist_ok=True)
        manifest = {
            "engine": PINS["engine"],
            "engineVersion": ENGINE_VERSION,
            "engineRevision": ENGINE_REVISION,
            "patches": [{"name": p["name"], "sha256": p["sha256"]} for p in PATCHES],
            "target": kind,
            "minimumOS": DEPLOYMENT_TARGET,
            "metal": kind == "ios-arm64",
        }
        (resources / "manifest.json").write_text(json.dumps(manifest, sort_keys=True) + "\n")


def samples_dir(cache: Path, offline: bool = False) -> Path:
    source_dir = fetch_source(cache, offline=offline)
    directory = source_dir / "samples"
    for name in ("fleurs-en.wav", "jfk.wav"):
        if not (directory / name).is_file():
            raise FileNotFoundError(f"Missing pinned transcribe.cpp sample: {directory / name}")
    return directory


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path, required=True)
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("--print-samples", action="store_true",
                        help="Verify/extract the pinned transcribe.cpp archive and print its samples/ directory.")
    args = parser.parse_args()
    if args.print_samples:
        print(samples_dir(args.cache, args.offline))
    else:
        bundle(args.cache, args.offline)
