#!/usr/bin/env bash
#
# publish-dx-runtime-artifacts.sh
#
# Builds the DX-Runtime install artifacts from one DEEPX-AI/dx-runtime release
# and uploads them to the public S3 bucket that the com.deepx.dx-runtime
# Greengrass component downloads from at deploy time (see
# infra/sources/greengrass-runtime.yaml and
# infra/dx-compiler-greengrass-marketplace.yaml).
#
# Every artifact comes from the submodule commit that dx-runtime pins at
# DX_RUNTIME_REF (default: main), and every version and path is read from those
# submodules' release.ver, so nothing here needs editing for a new release.
#
# Artifacts produced (keys under s3://$BUCKET/$PREFIX/, PREFIX defaults to
# dx-runtime/v<dx-runtime release.ver>):
#   dxrt-driver-dkms_<ver>_all.deb   NPU Linux driver (DKMS)    dx_rt_npu_linux_driver release/<ver>/
#   libdxrt-bin_<ver>_amd64.deb      dx_rt prebuilt package     dx_rt release/<ver>/
#   libdxrt-bin_<ver>_arm64.deb      dx_rt prebuilt package     dx_rt release/<ver>/
#   fw.bin                           DX-M1 M.2 firmware         dx_fw m1/<ver>/mdot2/fw.bin
#   dx_stream.tar.gz                 dx_stream source tree      dx_stream (no .git)
#   versions.txt, SHA256SUMS         provenance
#
# On the device the build/flash order is:
#   dx_rt_npu_linux_driver -> dx_rt -> dx_fw -> dx_stream
#
# Requirements: git (with read access to the DEEPX-AI repos), tar, sha256sum,
# and, unless DX_ARTIFACT_DRY_RUN=1, the AWS CLI with write access to the bucket.
#
# Usage:
#   DX_ARTIFACT_DRY_RUN=1 ./scripts/publish-dx-runtime-artifacts.sh   # build only, keep output dir
#   ./scripts/publish-dx-runtime-artifacts.sh                          # build + upload
#   DX_RUNTIME_REF=v2.5.1 DX_ARTIFACT_PREFIX=dx-runtime/v2.5.1 ./scripts/publish-dx-runtime-artifacts.sh
#
set -euo pipefail

BUCKET="${DX_ARTIFACT_BUCKET:-deepx-public-bucket}"
REGION="${AWS_REGION:-ap-northeast-2}"
RUNTIME_REPO="${DX_RUNTIME_REPO:-https://github.com/DEEPX-AI/dx-runtime.git}"
RUNTIME_REF="${DX_RUNTIME_REF:-main}"
FW_BOARD="${DX_FW_BOARD:-mdot2}"   # DX-M1 M.2 module
DRY_RUN="${DX_ARTIFACT_DRY_RUN:-}"

WORK="$(mktemp -d)"
if [ -z "$DRY_RUN" ]; then trap 'rm -rf "$WORK"' EXIT; fi
OUT="$WORK/out"
mkdir -p "$OUT"
cd "$WORK"

ver() { sed -n '1s/^v//p' "$1/release.ver" | tr -d ' \r'; }

echo "==> dx-runtime ${RUNTIME_REF}"
git clone --quiet --depth 1 --branch "$RUNTIME_REF" "$RUNTIME_REPO" dx-runtime
cd dx-runtime
# Only the four submodules the component installs (dx_app is not shipped).
git submodule update --init --depth 1 -- dx_rt_npu_linux_driver dx_rt dx_fw dx_stream
RUNTIME_VER="$(ver .)"
PREFIX="${DX_ARTIFACT_PREFIX:-dx-runtime/v${RUNTIME_VER}}"

DRIVER_VER="$(ver dx_rt_npu_linux_driver)"
DXRT_VER="$(ver dx_rt)"
FW_VER="$(ver dx_fw)"
DXSTREAM_VER="$(ver dx_stream)"

echo "==> [1/4] driver ${DRIVER_VER}"
shopt -s nullglob
driver_debs=(dx_rt_npu_linux_driver/release/"$DRIVER_VER"/dxrt-driver-dkms_*_all.deb)
[ "${#driver_debs[@]}" -eq 1 ] || { echo "expected one driver deb in release/${DRIVER_VER}, found ${#driver_debs[@]}" >&2; exit 1; }
DRIVER_DEB="$(basename "${driver_debs[0]}")"
cp "${driver_debs[0]}" "$OUT/"

echo "==> [2/4] dx_rt ${DXRT_VER} (amd64 + arm64)"
for arch in amd64 arm64; do
  cp "dx_rt/release/${DXRT_VER}/libdxrt-bin_${DXRT_VER}_${arch}.deb" "$OUT/"
done

echo "==> [3/4] firmware ${FW_VER} (${FW_BOARD})"
cp "dx_fw/m1/${FW_VER}/${FW_BOARD}/fw.bin" "$OUT/fw.bin"

echo "==> [4/4] dx_stream ${DXSTREAM_VER}"
rm -rf dx_stream/.git
tar czf "$OUT/dx_stream.tar.gz" dx_stream

{
  echo "dx-runtime=v${RUNTIME_VER} ($(git rev-parse HEAD))"
  for s in dx_rt_npu_linux_driver dx_rt dx_fw; do echo "${s}=v$(ver "$s") ($(git -C "$s" rev-parse HEAD))"; done
  echo "dx_stream=v${DXSTREAM_VER} ($(git ls-tree HEAD dx_stream | cut -d' ' -f3 | cut -f1))"
  echo "fw_board=${FW_BOARD}"
} > "$OUT/versions.txt"
(cd "$OUT" && sha256sum -- *.deb fw.bin dx_stream.tar.gz > SHA256SUMS)
cat "$OUT/versions.txt"
(cd "$OUT" && ls -l)

if [ -n "$DRY_RUN" ]; then
  echo
  echo "Dry run: not uploading. Artifacts kept in $OUT"
  echo "Would upload to s3://${BUCKET}/${PREFIX}/ (region ${REGION})"
  exit 0
fi

# A release prefix is immutable once devices may have pulled from it.
if aws s3 ls "s3://${BUCKET}/${PREFIX}/" --region "$REGION" >/dev/null 2>&1; then
  echo "s3://${BUCKET}/${PREFIX}/ already exists; refusing to overwrite. Set DX_ARTIFACT_PREFIX to a new path." >&2
  exit 1
fi

echo "==> Uploading to s3://${BUCKET}/${PREFIX}/ (region ${REGION})"
for f in "$DRIVER_DEB" "libdxrt-bin_${DXRT_VER}_amd64.deb" "libdxrt-bin_${DXRT_VER}_arm64.deb" fw.bin dx_stream.tar.gz versions.txt SHA256SUMS; do
  aws s3 cp "$OUT/$f" "s3://${BUCKET}/${PREFIX}/${f}" --region "$REGION"
done

echo
echo "Done. Component download base URL (DxRuntimeArtifactBaseUrl):"
echo "  https://${BUCKET}.s3.${REGION}.amazonaws.com/${PREFIX}"
echo "Recipe values: DRIVER_DEB=\"${DRIVER_DEB}\"  DXRT_DEB_VERSION=\"${DXRT_VER}\""
