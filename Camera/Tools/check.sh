#!/usr/bin/env bash
set -euo pipefail

# Run from any directory. All binaries, module caches, and build output are temporary.
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_dir="$(cd -- "$script_dir/../.." && pwd)"
logic_only=false
if [[ "${1:-}" == "--logic-only" && $# -eq 1 ]]; then
    logic_only=true
elif [[ $# -ne 0 ]]; then
    printf 'Usage: bash Camera/Tools/check.sh [--logic-only]\n' >&2
    exit 2
fi

check_tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/portrait-camera-checks.XXXXXX")"
trap 'rm -rf -- "$check_tmp_dir"' EXIT

cd -- "$repo_dir"
swift_compiler=(swiftc)
swift_flags=(-swift-version 5 -parse-as-library)
if [[ "$(uname -s)" == Darwin ]]; then
    swift_compiler=(xcrun swiftc)
    swift_flags+=(-target "$(uname -m)-apple-macosx13.0")
fi

compile_and_run() {
    local check_name="$1"
    shift
    printf '\nRunning %s\n' "$check_name"
    "${swift_compiler[@]}" "${swift_flags[@]}" \
        -module-cache-path "$check_tmp_dir/module-cache" \
        "$@" -o "$check_tmp_dir/$check_name"
    "$check_tmp_dir/$check_name"
}

ccapi_sources=(
    Camera/PortraitCamera/CCAPI/CCAPIModels.swift
    Camera/PortraitCamera/CCAPI/CCAPIParsing.swift
)

compile_and_run logic_check \
    "${ccapi_sources[@]}" \
    Camera/PortraitCamera/Analysis/ExposureHeuristics.swift \
    Camera/Tools/logic_check.swift

compile_and_run capture_check \
    "${ccapi_sources[@]}" \
    Camera/PortraitCamera/CCAPI/CCAPIClient.swift \
    Camera/Tools/capture_check.swift

compile_and_run workflow_check \
    Camera/PortraitCamera/App/PhotoWorkflowState.swift \
    Camera/Tools/workflow_check.swift

compile_and_run usb_transport_check \
    "${ccapi_sources[@]}" \
    Camera/PortraitCamera/USB/PTPProperties.swift \
    Camera/Tools/usb_transport_check.swift

compile_and_run event_transport_check \
    "${ccapi_sources[@]}" \
    Camera/PortraitCamera/CCAPI/CCAPIClient.swift \
    Camera/Tools/event_transport_check.swift

compile_and_run follow_state_check \
    Camera/PortraitCamera/App/CameraFollowState.swift \
    Camera/Tools/follow_state_check.swift

compile_and_run next_shot_check \
    "${ccapi_sources[@]}" \
    Camera/PortraitCamera/Analysis/ExposureHeuristics.swift \
    Camera/PortraitCamera/App/NextShotPlanner.swift \
    Camera/Tools/next_shot_check.swift

compile_and_run style_context_check \
    Camera/PortraitCamera/Analysis/ExposureHeuristics.swift \
    Camera/PortraitCamera/Analysis/StyleContext.swift \
    Camera/Tools/style_context_check.swift

if [[ "$(uname -s)" == Darwin ]]; then
    compile_and_run render_check \
        "${ccapi_sources[@]}" \
        Camera/PortraitCamera/App/NextShotPlanner.swift \
        Camera/PortraitCamera/Analysis/PhotoMetadataReader.swift \
        Camera/PortraitCamera/Analysis/ExposureHeuristics.swift \
        Camera/PortraitCamera/Analysis/StyleContext.swift \
        Camera/PortraitCamera/Analysis/ImageSampler.swift \
        Camera/PortraitCamera/Style/StyleRenderer.swift \
        Camera/Tools/render_check.swift
fi

if [[ "$logic_only" == false ]]; then
    printf '\nBuilding the iOS Simulator app (no signing)\n'
    xcodebuild \
        -project Camera/PortraitCamera.xcodeproj \
        -scheme PortraitCamera \
        -configuration Debug \
        -destination 'generic/platform=iOS Simulator' \
        -derivedDataPath "$check_tmp_dir/DerivedData" \
        CODE_SIGNING_ALLOWED=NO \
        build
fi

printf '\nCamera checks passed.\n'
