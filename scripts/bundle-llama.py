#!/usr/bin/env python3
"""Build-time only: fetch, pin-check, compile and embed the private llama.cpp runtime for iOS.

Run as an Xcode post-build phase (like scripts/bundle-cohere.py). Builds static llama.cpp + ggml
archives into the cache (`.tools/llama`) for arm64 iOS 18.0 (device with embedded Metal shaders + CPU;
simulator with CPU), compiles `Llama/zirmeto_llama_runtime.cpp`, links them into
`Frameworks/ZirmetoLlamaRuntime.framework` exporting only the 6 `zirmeto_llama_rt_*` C API symbols,
checks `vtool -show-build` for `minos 18.0`, and signs the framework.
"""
import argparse
from datetime import timezone
from email.utils import parsedate_to_datetime
import hashlib
import json
import math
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
PINS = json.loads((ROOT / "Llama/pins.json").read_text())
DEPLOYMENT_TARGET = PINS["deploymentTarget"]
ENGINE_REVISION = PINS["engineRevision"]
ENGINE_VERSION = PINS["engineVersion"]
SHIM_SOURCE = ROOT / "Llama/zirmeto_llama_runtime.cpp"
EXPORTS = [
    "zirmeto_llama_rt_open",
    "zirmeto_llama_rt_count_tokens",
    "zirmeto_llama_rt_complete",
    "zirmeto_llama_rt_cancel",
    "zirmeto_llama_rt_result_free",
    "zirmeto_llama_rt_close",
]


def framework_version(tag: str) -> str:
    """Apple requires numeric version components. Keep the upstream tag in the runtime manifest."""
    version = tag.removeprefix("b")
    if not re.fullmatch(r"[0-9]+(?:[.][0-9]+){0,2}", version):
        raise ValueError(f"Invalid llama.cpp framework version: {tag}")
    return version


def digest(path: Path) -> str:
    hashed = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            hashed.update(block)
    return hashed.hexdigest()


def verify(path: Path, pin: dict) -> None:
    if not path.is_file() or path.stat().st_size != pin["bytes"] or digest(path) != pin["sha256"]:
        raise ValueError(f"Llama pinned input differs: {path.name}")


def source_stamp() -> str:
    hashed = hashlib.sha256()
    hashed.update(ENGINE_REVISION.encode("utf-8"))
    hashed.update(b"\0")
    hashed.update(digest(SHIM_SOURCE).encode("utf-8"))
    return hashed.hexdigest()[:12]


def retry_delay(header: str, fallback: int) -> int:
    if re.fullmatch(r"[0-9]+", header):
        # Return a value above the budget for arbitrarily long Retry-After headers.
        digits = header.lstrip("0") or "0"
        return int(digits) if len(digits) <= 2 else 100
    try:
        when = parsedate_to_datetime(header)
        if when.tzinfo is None:
            when = when.replace(tzinfo=timezone.utc)
        return max(0, math.ceil(when.timestamp() - time.time()))
    except (ValueError, OverflowError, TypeError, OSError):
        return fallback


def open_archive(url: str):
    """Recover from short HTTP 429 responses without holding the build lock indefinitely."""
    backoff = iter((15, 60))
    remaining = 90
    while True:
        try:
            return urllib.request.urlopen(url, timeout=180)
        except urllib.error.HTTPError as error:
            fallback = next(backoff, None)
            if error.code != 429 or fallback is None:
                raise
            delay = retry_delay((error.headers or {}).get("Retry-After", "").strip(), fallback)
            if delay > remaining:
                raise
            error.close()
            remaining -= delay
            print(f"Llama source rate limited (HTTP 429), retrying in {delay}s", flush=True)
            time.sleep(delay)


def fetch_source(cache: Path, offline: bool = False) -> Path:
    pin = PINS["archive"]
    archive = cache / pin["name"]
    if archive.exists():
        verify(archive, pin)
    else:
        if offline:
            raise FileNotFoundError(f"Llama offline input absent: {pin['name']}")
        archive.parent.mkdir(parents=True, exist_ok=True)
        temporary = archive.with_suffix(archive.suffix + ".part")
        try:
            with open_archive(pin["url"]) as source, temporary.open("wb") as target:
                copied = 0
                for block in iter(lambda: source.read(1024 * 1024), b""):
                    copied += len(block)
                    if copied > pin["bytes"]:
                        raise ValueError(f"Llama input exceeds pinned size: {pin['name']}")
                    target.write(block)
            verify(temporary, pin)
            temporary.replace(archive)
        finally:
            temporary.unlink(missing_ok=True)
    source_dir = cache / f"llama.cpp-{ENGINE_REVISION[:12]}"
    marker = source_dir / ".extracted"
    expected_marker = f"{ENGINE_REVISION}\n"
    if not marker.is_file() or marker.read_text() != expected_marker:
        with tempfile.TemporaryDirectory(prefix="llama-extract-", dir=cache) as staging:
            staging_root = Path(staging).resolve()
            with tarfile.open(archive, "r:gz") as tar:
                for member in tar.getmembers():
                    dest = (staging_root / member.name).resolve()
                    if staging_root != dest and staging_root not in dest.parents:
                        raise ValueError(f"Unsafe tar member path: {member.name}")
                tar.extractall(staging)
            extracted = Path(staging) / f"llama.cpp-{ENGINE_REVISION}"
            if not extracted.is_dir():
                raise ValueError(f"Unexpected archive root in {archive.name}")
            shutil.rmtree(source_dir, ignore_errors=True)
            shutil.move(str(extracted), str(source_dir))
            marker.write_text(expected_marker)
    return source_dir


def find_cmake() -> str:
    for candidate in (shutil.which("cmake"), "/opt/homebrew/bin/cmake", "/usr/local/bin/cmake"):
        if candidate and os.access(candidate, os.X_OK):
            return candidate
    raise FileNotFoundError("cmake not found; install cmake to build ZirmetoLlamaRuntime")


def run(command) -> None:
    print("Llama:", " ".join(map(str, command)), flush=True)
    subprocess.run(list(map(str, command)), check=True)


def check_build_version(kind: str, build: str) -> None:
    expected_platform = "IOSSIMULATOR" if kind == "ios-sim-arm64" else "IOS"
    platforms = re.findall(r"\bplatform\s+(\S+)", build)
    minimums = re.findall(r"\bminos\s+(\S+)", build)
    if platforms != [expected_platform] or minimums != [DEPLOYMENT_TARGET]:
        raise ValueError(
            f"Llama final deployment command is not {expected_platform} at {DEPLOYMENT_TARGET}: "
            f"platform {platforms}, minos {minimums}"
        )


def build_archives(cache: Path, kind: str, sdk: str, offline: bool = False) -> tuple[Path, list[Path]]:
    use_metal = kind == "ios-arm64"
    build_dir = cache / "build" / f"{kind}-{ENGINE_REVISION[:12]}"
    ready_marker = build_dir / ".built"
    expected_marker = f"{ENGINE_REVISION}\n"
    expected_names = ["libllama.a", "libggml.a", "libggml-base.a", "libggml-cpu.a"]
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

    source_dir = fetch_source(cache, offline=offline)
    if ready_marker.is_file() and ready_marker.read_text() == expected_marker:
        archives = locate_archives()
        if len(archives) == len(expected_names):
            return source_dir, archives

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
        "-DBUILD_SHARED_LIBS=OFF",
        "-DLLAMA_BUILD_TESTS=OFF",
        "-DLLAMA_BUILD_EXAMPLES=OFF",
        "-DLLAMA_BUILD_TOOLS=OFF",
        "-DLLAMA_BUILD_SERVER=OFF",
        "-DLLAMA_CURL=OFF",
        "-DGGML_BACKEND_DL=OFF",
        f"-DGGML_METAL={'ON' if use_metal else 'OFF'}",
        f"-DGGML_METAL_EMBED_LIBRARY={'ON' if use_metal else 'OFF'}",
        "-DGGML_NATIVE=OFF",
        "-DGGML_OPENMP=OFF",
        "-DGGML_ACCELERATE=ON",
        "-DGGML_BLAS=OFF",
    ]
    run(configure_cmd)
    jobs = str(max(1, min(8, os.cpu_count() or 4)))
    run([cmake, "--build", str(build_dir), "--target", "llama", "-j", jobs])
    archives = locate_archives()
    if len(archives) != len(expected_names):
        raise FileNotFoundError(f"Missing built llama.cpp archives in {build_dir}: expected {expected_names}")
    ready_marker.write_text(expected_marker)
    return source_dir, archives


def bundle(cache: Path, offline: bool = False) -> None:
    env = os.environ
    sdk = env["SDKROOT"]
    platform = env["PLATFORM_NAME"]
    architectures = set(env["ARCHS"].split())
    app = Path(env["TARGET_BUILD_DIR"]) / env["WRAPPER_NAME"]
    framework = app / "Frameworks/ZirmetoLlamaRuntime.framework"
    resources = app / "Llama"
    if architectures != {"arm64"} or platform not in {"iphoneos", "iphonesimulator"}:
        shutil.rmtree(framework, ignore_errors=True)
        shutil.rmtree(resources, ignore_errors=True)
        if platform == "iphonesimulator" and architectures == {"x86_64"}:
            print("Llama unavailable: no x86_64 simulator build")
            return
        raise ValueError(f"Llama unsupported build target: {platform}/{architectures}")

    kind = "ios-sim-arm64" if platform == "iphonesimulator" else "ios-arm64"
    executable = app / env["EXECUTABLE_NAME"]
    app_links = subprocess.check_output(["otool", "-L", str(executable)], text=True)
    if "ZirmetoLlamaRuntime.framework" in app_links:
        raise ValueError("Llama runtime must be lazy-loaded via dlopen, never linked at app launch")

    source_dir, archives = build_archives(cache, kind, sdk, offline=offline)
    framework.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="llama-", dir=framework.parent) as staging:
        staged = Path(staging) / framework.name
        staged.mkdir()
        binary = staged / "ZirmetoLlamaRuntime"
        shim_obj = Path(staging) / "zirmeto_llama_runtime.o"
        exports = Path(staging) / "exports.txt"
        exports.write_text("".join("_" + name + "\n" for name in EXPORTS))
        target = "arm64-apple-ios" + DEPLOYMENT_TARGET + ("-simulator" if kind == "ios-sim-arm64" else "")

        compile_cmd = [
            "xcrun", "clang++",
            "-std=c++17",
            "-O2",
            "-fPIC",
            "-target", target,
            "-isysroot", sdk,
            "-I", str(source_dir / "include"),
            "-I", str(source_dir / "ggml/include"),
            "-c", str(SHIM_SOURCE),
            "-o", str(shim_obj),
        ]
        run(compile_cmd)

        link_cmd = [
            "xcrun", "clang++",
            "-target", target,
            "-isysroot", sdk,
            "-dynamiclib",
            "-Wl,-undefined,error",
            "-Wl,-exported_symbols_list," + str(exports),
            "-install_name", "@rpath/ZirmetoLlamaRuntime.framework/ZirmetoLlamaRuntime",
            str(shim_obj),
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
            "CFBundleIdentifier": "io.codemyriad.zirmeto.llama.runtime",
            "CFBundleName": "ZirmetoLlamaRuntime",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundlePackageType": "FMWK",
            "CFBundleVersion": "1",
            "CFBundleShortVersionString": framework_version(ENGINE_VERSION),
            "MinimumOSVersion": DEPLOYMENT_TARGET,
            "CFBundleSupportedPlatforms": ["iPhoneSimulator" if kind == "ios-sim-arm64" else "iPhoneOS"],
        }))

        signing_identity = env.get("EXPANDED_CODE_SIGN_IDENTITY", "")
        if platform == "iphoneos" and env.get("CODE_SIGNING_ALLOWED") != "NO" and not signing_identity:
            raise ValueError("Llama device framework requires the build's signing identity")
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
            "shimSha256": digest(SHIM_SOURCE),
            "target": kind,
            "minimumOS": DEPLOYMENT_TARGET,
            "metal": kind == "ios-arm64",
        }
        (resources / "manifest.json").write_text(json.dumps(manifest, sort_keys=True) + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path, required=True)
    parser.add_argument("--offline", action="store_true")
    args = parser.parse_args()
    bundle(args.cache, args.offline)
