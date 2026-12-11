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
    Camera/PortraitCamera/App/CameraConnectLifecycle.swift
    Camera/PortraitCamera/CCAPI/CameraConnectionTrace.swift
    Camera/PortraitCamera/CCAPI/CameraDigestLogin.swift
    Camera/PortraitCamera/CCAPI/CameraTrustProfile.swift
    Camera/PortraitCamera/CCAPI/CCAPIModels.swift
    Camera/PortraitCamera/CCAPI/CCAPIParsing.swift
)

compile_and_run camera_connect_check -D DEBUG -D CAMERA_CONNECT_CHECK \
    "${ccapi_sources[@]}" \
    Camera/PortraitCamera/CCAPI/CCAPIClient.swift \
    Camera/PortraitCamera/App/CameraLink.swift \
    Camera/Tools/camera_connect_check.swift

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
    (
        cd "$check_tmp_dir"
        cat > ca.cnf <<'CERT'
[req]
distinguished_name=dn
x509_extensions=ca
[dn]
[ca]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
CERT
        for ca in root other; do
            openssl req -new -x509 -newkey rsa:2048 -nodes -sha256 -days 2 -subj "/CN=Camera fixture $ca" \
                -config ca.cnf -keyout "$ca.key" -out "$ca.pem" >/dev/null 2>&1
            openssl x509 -in "$ca.pem" -outform DER -out "$ca.der"
        done
        openssl req -new -newkey rsa:2048 -nodes -subj "/CN=Camera fixture" -keyout leaf.key -out leaf.csr >/dev/null 2>&1
        for leaf in leaf wrong-name no-eku wrong-name-no-eku decoy-no-eku; do
            ip=192.0.2.44
            if [[ "$leaf" == wrong-name* ]]; then ip=192.0.2.45; fi
            # The paired address appears only as text inside other entry types.
            if [[ "$leaf" == decoy* ]]; then ip='192.0.2.45,DNS:192.0.2.44,URI:https://192.0.2.44/'; fi
            printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=IP:%s\n' "$ip" > leaf.ext
            if [[ "$leaf" == *no-eku ]]; then
                printf 'basicConstraints=critical,CA:FALSE\nsubjectAltName=IP:%s\n' "$ip" > leaf.ext
            fi
            openssl x509 -req -in leaf.csr -CA root.pem -CAkey root.key -CAcreateserial -days 1 -sha256 \
                -extfile leaf.ext -out "$leaf.pem" >/dev/null 2>&1
            openssl x509 -in "$leaf.pem" -outform DER -out "$leaf.der"
        done
    )
    "${swift_compiler[@]}" "${swift_flags[@]}" -module-cache-path "$check_tmp_dir/module-cache" \
        Camera/PortraitCamera/CCAPI/{CameraTrustProfile,CameraDigestLogin,CCAPIModels,CCAPIParsing}.swift \
        Camera/Tools/camera_trust_check.swift -o "$check_tmp_dir/camera_trust_check"
    "$check_tmp_dir/camera_trust_check" "$check_tmp_dir"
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
