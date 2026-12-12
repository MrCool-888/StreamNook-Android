#!/usr/bin/env bash
set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

if [[ "${GITHUB_REPOSITORY:-}" != "MrCool-888/StreamNook-Android" ]]; then
  echo "Refusing preview build outside MrCool-888/StreamNook-Android" >&2
  exit 1
fi
: "${ANDROID_HOME:?ANDROID_HOME must be set by the Android SDK setup step}"
: "${RUNNER_TEMP:?RUNNER_TEMP must be set by GitHub Actions}"
: "${ANDROID_PREVIEW_KEYSTORE_BASE64:?ANDROID_PREVIEW_KEYSTORE_BASE64 is required}"
: "${ANDROID_PREVIEW_KEYSTORE_PASSWORD:?ANDROID_PREVIEW_KEYSTORE_PASSWORD is required}"
: "${ANDROID_PREVIEW_KEY_ALIAS:?ANDROID_PREVIEW_KEY_ALIAS is required}"
: "${ANDROID_PREVIEW_TAG:?ANDROID_PREVIEW_TAG is required}"
: "${ANDROID_PREVIEW_VERSION:?ANDROID_PREVIEW_VERSION is required}"
: "${STREAMNOOK_PREVIEW_APPLICATION_ID:?STREAMNOOK_PREVIEW_APPLICATION_ID is required}"
: "${PREVIEW_OUTPUT_DIR:?PREVIEW_OUTPUT_DIR is required}"

if [[ "$(git rev-parse "refs/tags/$ANDROID_PREVIEW_TAG^{commit}")" != "$(git rev-parse HEAD)" ]]; then
  echo "Preview checkout does not match its release tag" >&2
  exit 1
fi

android_project="$repo_root/src-tauri/gen/android"
keystore_properties="$android_project/keystore.properties"
local_properties="$android_project/local.properties"
if [[ -e "$keystore_properties" || -e "$local_properties" ]]; then
  echo "Use a clean Android checkout for the preview build" >&2
  exit 1
fi
staging_dir="$(mktemp -d "$RUNNER_TEMP/streamnook-preview.XXXXXX")"
keystore_path="$staging_dir/streamnook-android-preview.jks"
tauri_override="$staging_dir/tauri-preview-version.json"
output_dir="$PREVIEW_OUTPUT_DIR"
apk_output_dir="$android_project/app/build/outputs/apk"

cleanup() {
  rm -f -- "$keystore_properties" "$local_properties"
  rm -rf -- "$staging_dir"
}
trap cleanup EXIT

if [[ "$output_dir" != "$RUNNER_TEMP/android-plugin-preview-release" ]]; then
  echo "Unexpected preview output directory" >&2
  exit 1
fi
rm -rf -- "$output_dir"
mkdir -p -- "$output_dir"

# Decode directly into the runner temp directory; never print the secret or key.
printf '%s' "$ANDROID_PREVIEW_KEYSTORE_BASE64" | base64 --decode > "$keystore_path"
chmod 600 "$keystore_path"

# Java Properties syntax treats backslash and leading whitespace specially.
# Escape each value so arbitrary keystore passwords and runner paths round-trip.
python3 - "$keystore_properties" "$keystore_path" <<'PY'
from pathlib import Path
import os
import sys

target = Path(sys.argv[1])

def escape(value: str) -> str:
    out = []
    for index, char in enumerate(value):
        if char == "\\":
            out.append("\\\\")
        elif char == "\t":
            out.append("\\t")
        elif char == "\n":
            out.append("\\n")
        elif char == "\r":
            out.append("\\r")
        elif char == "\f":
            out.append("\\f")
        elif ord(char) > 0x7E:
            out.append(f"\\u{ord(char):04x}")
        elif char in "=:#!" or (char == " " and index == 0):
            out.append("\\" + char)
        else:
            out.append(char)
    return "".join(out)

store_file = sys.argv[2]
store_password = os.environ["ANDROID_PREVIEW_KEYSTORE_PASSWORD"]
key_alias = os.environ["ANDROID_PREVIEW_KEY_ALIAS"]
contents = "\n".join((
    f"storeFile={escape(store_file)}",
    f"storePassword={escape(store_password)}",
    f"keyAlias={escape(key_alias)}",
    f"keyPassword={escape(store_password)}",
    "",
))
target.write_text(contents, encoding="ISO-8859-1")
target.chmod(0o600)
PY
unset ANDROID_PREVIEW_KEYSTORE_BASE64 ANDROID_PREVIEW_KEYSTORE_PASSWORD

ndk_path="$ANDROID_HOME/ndk/28.2.13676358"
test -d "$ndk_path" || { echo "Pinned Android NDK is missing" >&2; exit 1; }
cat > "$local_properties" <<EOF
sdk.dir=$ANDROID_HOME
ndk.dir=$ndk_path
EOF
chmod 600 "$local_properties"

build_tools="$ANDROID_HOME/build-tools/36.0.0"
apksigner="$build_tools/apksigner"
aapt2="$build_tools/aapt2"
test -x "$apksigner" || { echo "Pinned apksigner is missing" >&2; exit 1; }
test -x "$aapt2" || { echo "Pinned aapt2 is missing" >&2; exit 1; }

# Prevent stale outputs from an earlier local invocation being mistaken for this build.
rm -rf -- "$apk_output_dir"
config_json="$(python3 - "$tauri_override" "$ANDROID_PREVIEW_VERSION" <<'PY'
import json
import sys
from pathlib import Path

path = Path(sys.argv[1])
path.write_text(json.dumps({"version": sys.argv[2]}), encoding="utf-8")
print(path)
PY
)"

npx tauri android build \
  --apk \
  --split-per-abi \
  --target aarch64 x86_64 \
  --config "$config_json" \
  -- --locked

mapfile -t built_apks < <(find "$apk_output_dir" -type f -name '*.apk' -print | sort)
if [[ "${#built_apks[@]}" -ne 2 ]]; then
  echo "Expected exactly two split APKs (aarch64 and x86_64); found ${#built_apks[@]}" >&2
  exit 1
fi

arm_apk=""
x86_apk=""
for apk in "${built_apks[@]}"; do
  case "$(basename "$apk")" in
    *arm64-v8a*) arm_apk="$apk" ;;
    *x86_64*) x86_apk="$apk" ;;
    *) echo "Unexpected split APK output filename" >&2; exit 1 ;;
  esac
done
[[ -n "$arm_apk" && -n "$x86_apk" ]] || {
  echo "Build did not produce both arm64-v8a and x86_64 APKs" >&2
  exit 1
}

verify_apk() {
  local source_apk="$1"
  local abi="$2"
  local output_name="$3"
  local destination="$output_dir/$output_name"
  local badging="$staging_dir/$abi.badging"
  local entries="$staging_dir/$abi.entries"

  "$apksigner" verify --verbose "$source_apk" >/dev/null
  "$aapt2" dump badging "$source_apk" > "$badging"
  grep -Fq "package: name='$STREAMNOOK_PREVIEW_APPLICATION_ID'" "$badging" || {
    echo "APK package name does not match the preview application ID" >&2
    exit 1
  }
  grep -Fq "versionName='$ANDROID_PREVIEW_VERSION'" "$badging" || {
    echo "APK version name does not match the preview version" >&2
    exit 1
  }
  unzip -Z1 "$source_apk" > "$entries"
  grep -Eq "^lib/$abi/[^/]+\.so$" "$entries" || {
    echo "APK does not contain a native library for $abi" >&2
    exit 1
  }
  cp -- "$source_apk" "$destination"
  echo "Verified $output_name"
}

verify_apk "$arm_apk" "arm64-v8a" "StreamNook-Android-Preview-$ANDROID_PREVIEW_VERSION-arm64-v8a.apk"
verify_apk "$x86_apk" "x86_64" "StreamNook-Android-Preview-$ANDROID_PREVIEW_VERSION-x86_64.apk"
cp -- LICENSE "$output_dir/LICENSE"
cp -- THIRD-PARTY-NOTICES.md "$output_dir/THIRD-PARTY-NOTICES.md"
