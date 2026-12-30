#!/usr/bin/env bash
set -euo pipefail

OTELCOL_VERSION="${1:-0.146.1}"
CONFIG_PATH="${2:-./_build/otelcol-contrib-upcloud-builder-config.yaml}"

MANIFEST_URL="https://raw.githubusercontent.com/open-telemetry/opentelemetry-collector-releases/v${OTELCOL_VERSION}/distributions/otelcol-contrib/manifest.yaml"
DIST_MODULE="github.com/upcloud-community/opentelemetry-upcloud-receiver/collector-contrib"
DIST_NAME="otelcol-contrib-upcloud"
DIST_DESCRIPTION="OpenTelemetry Collector Contrib with UpCloud receiver"
DIST_OUTPUT_PATH="./_build"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/voximo-collector-build.XXXXXXXX")"
trap 'rm -rf -- "${tmp_root}"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
tmp_manifest="${tmp_root}/manifest.yaml"

# Only the already pinned distribution has a reviewed, inert source overlay.
# No receiver instance binds it in ordinary construction, so existing raw
# metrics, factory, processing and exporter configuration are unchanged.
restart_receiver_path=""
if [[ "${OTELCOL_VERSION}" == "0.146.1" ]]; then
  restart_module="github.com/open-telemetry/opentelemetry-collector-contrib/receiver/k8sclusterreceiver"
  restart_version="v0.146.0"
  restart_sum="h1:n1SMgTh2lo+OfydPfWs/gr375E5N9qQDLWQjom0Zf+k="
  restart_patch="${SCRIPT_DIR}/../patches/k8sclusterreceiver-v0.146.0-observed-restart.patch"
  restart_receiver_path="${tmp_root}/k8sclusterreceiver"
  (cd "${tmp_root}" && GOWORK=off go mod download -json "${restart_module}@${restart_version}") > "${tmp_root}/receiver.json"
  grep -Fq "\"Sum\": \"${restart_sum}\"" "${tmp_root}/receiver.json"
  module_dir="$(go env GOMODCACHE)/${restart_module}@${restart_version}"
  cp -R "${module_dir}" "${restart_receiver_path}"
  chmod -R u+w "${restart_receiver_path}"
  (cd "${restart_receiver_path}" && git apply --check "${restart_patch}" && git apply "${restart_patch}")
fi

mkdir -p "$(dirname "${CONFIG_PATH}")"
curl -fsSL "${MANIFEST_URL}" > "${tmp_manifest}"

awk \
  -v dist_module="${DIST_MODULE}" \
  -v dist_name="${DIST_NAME}" \
  -v dist_description="${DIST_DESCRIPTION}" \
  -v dist_output_path="${DIST_OUTPUT_PATH}" \
  -v restart_receiver_path="${restart_receiver_path}" '
BEGIN {
  in_dist = 0
  added_receiver = 0
  patched_receiver = 0
}
{
  if ($0 == "dist:") {
    in_dist = 1
    print
    next
  }
  if (in_dist == 1 && $0 ~ /^[a-z][a-z_]*:$/) {
    in_dist = 0
  }
  if (in_dist == 1) {
    if ($0 ~ /^  module: /) {
      print "  module: " dist_module
      next
    }
    if ($0 ~ /^  name: /) {
      print "  name: " dist_name
      next
    }
    if ($0 ~ /^  description: /) {
      print "  description: " dist_description
      next
    }
    if ($0 ~ /^  output_path: /) {
      print "  output_path: " dist_output_path
      next
    }
  }
  print
  if (restart_receiver_path != "" && $0 == "  - gomod: github.com/open-telemetry/opentelemetry-collector-contrib/receiver/k8sclusterreceiver v0.146.0") {
    print "    path: " restart_receiver_path
    patched_receiver++
  }
  if ($0 == "receivers:" && added_receiver == 0) {
    print "  - gomod: github.com/upcloud-community/opentelemetry-upcloud-receiver v0.0.0"
    print "    import: github.com/upcloud-community/opentelemetry-upcloud-receiver/receiver/upcloudreceiver"
    print "    name: upcloudreceiver"
    print "    path: ./"
    added_receiver = 1
  }
}
END {
  if (restart_receiver_path != "" && patched_receiver != 1) {
    print "reviewed k8sclusterreceiver manifest entry not found exactly once" > "/dev/stderr"
    exit 1
  }
  if (added_receiver == 0) {
    print "receivers block not found in upstream manifest" > "/dev/stderr"
    exit 1
  }
}
' "${tmp_manifest}" > "${CONFIG_PATH}"

go install "go.opentelemetry.io/collector/cmd/builder@v${OTELCOL_VERSION}"
"$(go env GOPATH)/bin/builder" --skip-strict-versioning --config "${CONFIG_PATH}"
