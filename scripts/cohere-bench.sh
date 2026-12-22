#!/bin/bash
# Opt-in warm Cohere Transcribe 2 Nano benchmark on the pinned transcribe.cpp fcdf11ce public fixtures
# (samples/fleurs-en.wav and samples/jfk.wav).
#
# Reuses ZirmetoTests/CohereFinalGoldenTests/testWarmCohereSharedFixturesBenchmark and the physical-device
# C bridge (CohereDecoder -> CCohereBridge). Never runs in routine CI and never downloads models unless invoked.
#
# Usage:
#   scripts/cohere-bench.sh [--simulator | --device <UDID>] [options]
#
# Options:
#   --simulator           Run CPU smoke test on an arm64 iOS Simulator clone (default; labeled distinctly as
#                         simulator smoke, NOT a device measurement; Metal is unavailable on simulator).
#   --device <UDID>       Run on a physical iOS device (default backends: metal,cpu).
#   --backends <list>     Comma-separated backends: metal,cpu (default on device), cpu (default on simulator),
#                         metal, or both.
#   --passes <N>          Measured passes per clip after 1 warm-up (default: 3, minimum: 3).
#   --threads <N>         CPU threads from 1 to 4 (default 4).
#   --model <PATH>        Path to pinned cohere-transcribe-2.0-nano-Q4_K_M.gguf (or "installed" on device).
#   --fixtures <DIR>      Directory containing fleurs-en.wav and jfk.wav (default: pinned transcribe.cpp samples/).
#   --out <PATH>          Output JSON path (default: .tools/bench/cohere-<mode>-<timestamp>.json).
#   --fetch               Fetch missing pinned Nano model and public samples (opt-in).
#   --help                Show this help.
#
# Environment:
#   ZIRMETO_COHERE_MODEL       Same as --model
#   ZIRMETO_COHERE_FIXTURES    Same as --fixtures
#   ZIRMETO_COHERE_CACHE       transcribe.cpp build/source cache (default: .tools/cohere)
#   ZIRMETO_COHERE_MODEL_ROOT  Model root for fetch-ci-models.py (default: .tools/models)
#   ZIRMETO_IPHONE             Simulator device type (default: "iPhone 17")
#   ZIRMETO_KEEP_SIMS          0 shuts down the simulator clone afterwards (default: 0)
set -euo pipefail

usage() {
    sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'
}

orig_args=("$@")
mode="simulator"
device_udid=""
backends=""
passes="3"
threads="4"
model_path="${ZIRMETO_COHERE_MODEL:-}"
fixtures_dir="${ZIRMETO_COHERE_FIXTURES:-}"
out_json=""
fetch_models=0

while [ $# -gt 0 ]; do
    case "$1" in
        --simulator) mode="simulator"; device_udid=""; shift ;;
        --device) mode="device"; device_udid="${2:?--device requires a UDID}"; shift 2 ;;
        --backends) backends="${2:?--backends requires a value}"; shift 2 ;;
        --passes) passes="${2:?--passes requires a value}"; shift 2 ;;
        --threads) threads="${2:?--threads requires a value}"; shift 2 ;;
        --model) model_path="${2:?--model requires a path}"; shift 2 ;;
        --fixtures) fixtures_dir="${2:?--fixtures requires a directory}"; shift 2 ;;
        --out) out_json="${2:?--out requires a path}"; shift 2 ;;
        --fetch) fetch_models=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if ! [[ "$threads" =~ ^[1-4]$ && "$passes" =~ ^[0-9]+$ ]] || [ "$passes" -lt 3 ]; then
    echo "Expected 1 to 4 threads and at least 3 measured passes." >&2
    exit 2
fi
if [ "$mode" = simulator ] && [ "$model_path" = installed ]; then
    echo "The installed model option requires a physical device." >&2
    exit 2
fi

if [ "${ZIRMETO_IOS_LOCK_HELD:-}" != 1 ]; then
    echo "taking the host lock ${ZIRMETO_HEAVY_LOCK:-$HOME/.zirmeto-heavy.lock} (waits while another run holds it)"
    # System Bash 3.2 treats an empty array as unset under nounset.
    exec env ZIRMETO_IOS_LOCK_HELD=1 ZIRMETO_HEAVY_LOCK_HELD=1 /usr/bin/lockf -k -t $(( ${ZIRMETO_LOCK_MINUTES:-60} * 60 )) \
        "${ZIRMETO_HEAVY_LOCK:-$HOME/.zirmeto-heavy.lock}" "$0" ${orig_args[@]+"${orig_args[@]}"}
fi

cd "$(dirname "$0")/.."
root=$PWD
cohere_cache="${ZIRMETO_COHERE_CACHE:-$root/.tools/cohere}"
model_root="${ZIRMETO_COHERE_MODEL_ROOT:-$root/.tools/models}"

if [ -z "$backends" ]; then
    if [ "$mode" = device ]; then
        backends="metal,cpu"
    else
        backends="cpu"
    fi
fi

# Locate pinned Nano Q4_K_M GGUF (unless using "installed" on device).
if [ -z "$model_path" ]; then
    fetch=(/usr/bin/python3 -I scripts/fetch-ci-models.py)
    found_root=""
    for candidate in "$model_root" "$root/.tools/models" "$root/.tools/ci-models"; do
        if "${fetch[@]}" --dest "$candidate" --ready cohere-transcribe-2-nano-q4km-v1 >/dev/null 2>&1; then
            found_root="$candidate"
            break
        fi
    done
    if [ -z "$found_root" ]; then
        if [ "$fetch_models" = 1 ]; then
            "${fetch[@]}" --dest "$model_root" --only cohere-transcribe-2-nano-q4km-v1
            found_root="$model_root"
        else
            echo "error: missing pinned Cohere Nano GGUF; pass --model <path>, --fetch, or run:" >&2
            echo "  python3 -I scripts/fetch-ci-models.py --dest .tools/models --only cohere-transcribe-2-nano-q4km-v1" >&2
            exit 1
        fi
    fi
    model_dir=$("${fetch[@]}" --dest "$found_root" --print-path cohere-transcribe-2-nano-q4km-v1)
    model_path="$model_dir/cohere-transcribe-2.0-nano-Q4_K_M.gguf"
fi

if [ "$model_path" != "installed" ] && [ ! -f "$model_path" ]; then
    echo "error: missing Cohere model file: $model_path" >&2
    exit 1
fi

# Locate pinned transcribe.cpp fcdf11ce public samples/ (fleurs-en.wav and jfk.wav).
if [ -z "$fixtures_dir" ]; then
    samples=(/usr/bin/python3 -I scripts/bundle-cohere.py --cache "$cohere_cache" --print-samples)
    if [ "$fetch_models" != 1 ]; then samples+=(--offline); fi
    fixtures_dir=$("${samples[@]}")
fi
for wav in fleurs-en.wav jfk.wav; do
    if [ ! -f "$fixtures_dir/$wav" ]; then
        echo "error: missing fixture $fixtures_dir/$wav" >&2
        exit 1
    fi
done

# Verify the public inputs before installing or staging anything on a phone.
/usr/bin/python3 -I scripts/cohere-bench.py verify "$fixtures_dir" "$model_path"

out_dir="$root/.tools/bench"
mkdir -p "$out_dir"
stamp=$(date +%Y%m%d-%H%M%S)-$$
out_json="${out_json:-$out_dir/cohere-${mode}-${stamp}.json}"
log="$out_dir/cohere-${mode}-${stamp}.log"
build_log="$out_dir/cohere-${mode}-${stamp}.build.log"
xcresult="$out_dir/cohere-${mode}-${stamp}.xcresult"
derived="$root/DerivedData.noindex/cohere-bench-${mode}"

echo "==> xcodegen"
xcodegen generate --quiet

test_id="-only-testing:ZirmetoTests/CohereFinalGoldenTests/testWarmCohereSharedFixturesBenchmark"

if [ "$mode" = simulator ]; then
    echo "==> build for testing (arm64 iOS Simulator smoke)"
    xcodebuild build-for-testing -project Zirmeto.xcodeproj -scheme Zirmeto \
        -derivedDataPath "$derived" -destination 'generic/platform=iOS Simulator' \
        CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO ONLY_ACTIVE_ARCH=YES ARCHS=arm64 \
        > "$build_log" 2>&1 \
        || { grep -E "error:" "$build_log" | head -20 >&2; echo "see $build_log" >&2; exit 1; }

    name="ts-$(basename "$root")-cohere-bench"
    udid=$(xcrun simctl list devices -j | /usr/bin/python3 -I -c '
import json, sys
for devices in json.load(sys.stdin)["devices"].values():
    for d in devices:
        if d["name"] == sys.argv[1] and d["isAvailable"]:
            print(d["udid"])
            sys.exit(0)
' "$name")
    if [ -z "$udid" ]; then
        runtime=$(xcrun simctl list runtimes -j | /usr/bin/python3 -I -c '
import json, sys
rs = [r for r in json.load(sys.stdin)["runtimes"] if r["platform"] == "iOS" and r["isAvailable"]]
print(sorted(rs, key=lambda r: [int(x) for x in r["version"].split(".")])[-1]["identifier"])
')
        udid=$(xcrun simctl create "$name" "${ZIRMETO_IPHONE:-iPhone 17}" "$runtime")
    fi
    cleanup_sim() {
        if [ "${ZIRMETO_KEEP_SIMS:-0}" = 0 ]; then
            xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
        fi
    }
    trap cleanup_sim EXIT
    xcrun simctl bootstatus "$udid" -b >/dev/null

    xctestrun=$(ls -t "$derived"/Build/Products/Zirmeto_*.xctestrun | head -1)
    echo "==> simulator smoke ($backends, passes=$passes, threads=$threads) on $name ($udid)"
    rc=0
    TEST_RUNNER_ZIRMETO_COHERE_BENCH_MODEL="$model_path" \
    TEST_RUNNER_ZIRMETO_COHERE_BENCH_FIXTURE_DIR="$fixtures_dir" \
    TEST_RUNNER_ZIRMETO_COHERE_BENCH_BACKENDS="$backends" \
    TEST_RUNNER_ZIRMETO_COHERE_BENCH_PASSES="$passes" \
    TEST_RUNNER_ZIRMETO_COHERE_BENCH_THREADS="$threads" \
    TEST_RUNNER_ZIRMETO_COHERE_BENCH_OUT="$out_dir/$stamp.simulator.json" \
    xcodebuild test-without-building -xctestrun "$xctestrun" \
        -destination "platform=iOS Simulator,id=$udid" \
        "$test_id" -resultBundlePath "$xcresult" > "$log" 2>&1 || rc=$?
else
    echo "==> build for testing (physical iOS device $device_udid)"
    xcodebuild build-for-testing -project Zirmeto.xcodeproj -scheme Zirmeto \
        -derivedDataPath "$derived" -destination "id=$device_udid" \
        COMPILER_INDEX_STORE_ENABLE=NO \
        > "$build_log" 2>&1 \
        || { grep -E "error:" "$build_log" | head -20 >&2; echo "see $build_log" >&2; exit 1; }

    bundle_id="io.codemyriad.zirmeto"
    app_path="$derived/Build/Products/Debug-iphoneos/Zirmeto.app"
    echo "==> install app and stage public fixtures on device $device_udid"
    xcrun devicectl device install app --device "$device_udid" "$app_path" >/dev/null
    stage_dir="Library/Caches/CohereBench"
    xcrun devicectl device copy to --device "$device_udid" \
        --domain-type appDataContainer --domain-identifier "$bundle_id" \
        --source "$fixtures_dir/fleurs-en.wav" --destination "$stage_dir/fixtures/fleurs-en.wav" >/dev/null
    xcrun devicectl device copy to --device "$device_udid" \
        --domain-type appDataContainer --domain-identifier "$bundle_id" \
        --source "$fixtures_dir/jfk.wav" --destination "$stage_dir/fixtures/jfk.wav" >/dev/null

    runner_model="$model_path"
    if [ "$model_path" != "installed" ]; then
        xcrun devicectl device copy to --device "$device_udid" \
            --domain-type appDataContainer --domain-identifier "$bundle_id" \
            --source "$model_path" --destination "$stage_dir/cohere-transcribe-2.0-nano-Q4_K_M.gguf" >/dev/null
        runner_model="$stage_dir/cohere-transcribe-2.0-nano-Q4_K_M.gguf"
    fi

    xctestrun=$(ls -t "$derived"/Build/Products/Zirmeto_*.xctestrun | head -1)
    echo "==> physical device benchmark ($backends, passes=$passes, threads=$threads) on $device_udid"
    rc=0
    TEST_RUNNER_ZIRMETO_COHERE_BENCH_MODEL="$runner_model" \
    TEST_RUNNER_ZIRMETO_COHERE_BENCH_FIXTURE_DIR="$stage_dir/fixtures" \
    TEST_RUNNER_ZIRMETO_COHERE_BENCH_BACKENDS="$backends" \
    TEST_RUNNER_ZIRMETO_COHERE_BENCH_PASSES="$passes" \
    TEST_RUNNER_ZIRMETO_COHERE_BENCH_THREADS="$threads" \
    xcodebuild test-without-building -xctestrun "$xctestrun" \
        -destination "id=$device_udid" \
        "$test_id" -resultBundlePath "$xcresult" > "$log" 2>&1 || rc=$?
fi

grep -E "Test Case .*(passed|failed|skipped)|error:" "$log" | head -20 || true
[ "$rc" = 0 ] || exit "$rc"

# Never report an older --out file as the result of a skipped or failed test.
/usr/bin/python3 -I scripts/cohere-bench.py collect "$mode" "$log" "$out_dir/$stamp.simulator.json" "$out_json"
echo "results: $out_json (log: $log)"
