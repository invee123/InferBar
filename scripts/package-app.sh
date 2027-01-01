#!/usr/bin/env bash
set -euo pipefail

# Resolve repository root relative to this script so it works from any cwd.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

APP_NAME="InferBar"
VERSION="1.1.0"
CREATE_ZIP=false
INSTALL_APP=false
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
SKIP_BUILD=false

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Build, bundle, sign, and optionally archive or install ${APP_NAME}.app.

Options:
  --version <ver>      Set CFBundleShortVersionString (default: ${VERSION})
  --zip                Create dist/${APP_NAME}-<version>.zip using ditto
  --install            Replace <install-dir>/${APP_NAME}.app (stops running instance)
  --install-dir <dir>  Target directory for --install (default: /Applications, e.g. ~/Applications)
  --skip-build         Reuse existing .build/release/${APP_NAME}
  -h, --help           Show this help message and exit

Environment variables:
  INSTALL_DIR        Default directory for --install when --install-dir is omitted.
  CODESIGN_IDENTITY  Developer ID identity for hardened signing (--options runtime --timestamp).
                     When unset, performs ad-hoc signing (--sign -).
  NOTARY_PROFILE     Keychain profile name for xcrun notarytool submission and stapling.
                     Requires a Developer ID signature (CODESIGN_IDENTITY).
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --version requires a value." >&2
        exit 1
      fi
      VERSION="$2"
      shift 2
      ;;
    --zip)
      CREATE_ZIP=true
      shift
      ;;
    --install)
      INSTALL_APP=true
      shift
      ;;
    --install-dir)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "Error: --install-dir requires a value." >&2
        exit 1
      fi
      INSTALL_DIR="$2"
      shift 2
      ;;
    --install-dir=*)
      INSTALL_DIR="${1#*=}"
      if [[ -z "${INSTALL_DIR}" ]]; then
        echo "Error: --install-dir requires a value." >&2
        exit 1
      fi
      shift
      ;;
    --skip-build)
      SKIP_BUILD=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown option '$1'." >&2
      usage >&2
      exit 1
      ;;
  esac
done

BINARY_PATH="${REPO_ROOT}/.build/release/${APP_NAME}"
PLIST_SRC="${REPO_ROOT}/packaging/Info.plist"
DIST_DIR="${REPO_ROOT}/dist"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
ZIP_PATH="${DIST_DIR}/${APP_NAME}-${VERSION}.zip"
INSTALL_DIR="${INSTALL_DIR/#\~/${HOME}}"
INSTALL_DIR="${INSTALL_DIR%/}"
INSTALL_PATH="${INSTALL_DIR}/${APP_NAME}.app"

if [[ ! -f "${PLIST_SRC}" ]]; then
  echo "Error: missing Info.plist at ${PLIST_SRC}" >&2
  exit 1
fi

# Step 1: Build release binary (unless skipped).
if [[ "${SKIP_BUILD}" == true ]]; then
  echo "==> Skipping build (reusing ${BINARY_PATH})"
else
  echo "==> Building ${APP_NAME} (release)..."
  swift build --package-path "${REPO_ROOT}" -c release
fi

if [[ ! -x "${BINARY_PATH}" ]]; then
  echo "Error: release binary not found or not executable at ${BINARY_PATH}" >&2
  exit 1
fi

# Step 2: Assemble the .app bundle in dist/.
echo "==> Packaging ${APP_BUNDLE} (version ${VERSION})..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"

cp "${BINARY_PATH}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
chmod +x "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

cp "${PLIST_SRC}" "${APP_BUNDLE}/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "${VERSION}" "${APP_BUNDLE}/Contents/Info.plist"
plutil -lint "${APP_BUNDLE}/Contents/Info.plist"

# Step 3: Code sign the bundle.
if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
  echo "==> Signing with identity: ${CODESIGN_IDENTITY}"
  codesign --force --options runtime --timestamp --sign "${CODESIGN_IDENTITY}" "${APP_BUNDLE}"
else
  echo "==> Ad-hoc signing ${APP_BUNDLE}"
  codesign --force --sign - "${APP_BUNDLE}"
fi

# Step 4: Optionally create a distributable zip archive.
create_zip() {
  local dest="$1"
  rm -f "${dest}"
  echo "==> Creating archive ${dest}..."
  ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${dest}"
}

if [[ "${CREATE_ZIP}" == true ]]; then
  create_zip "${ZIP_PATH}"
fi

# Step 5: Optionally notarize and staple if NOTARY_PROFILE is set.
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  if [[ -z "${CODESIGN_IDENTITY:-}" ]]; then
    echo "Error: NOTARY_PROFILE requires CODESIGN_IDENTITY to be set for Developer ID signing." >&2
    exit 1
  fi

  TEMP_ZIP=""
  NOTARY_ZIP="${ZIP_PATH}"
  if [[ "${CREATE_ZIP}" != true ]]; then
    TEMP_ZIP="$(mktemp -t "${APP_NAME}-notary").zip"
    NOTARY_ZIP="${TEMP_ZIP}"
    create_zip "${NOTARY_ZIP}"
  fi

  echo "==> Submitting ${NOTARY_ZIP} for notarization (profile: ${NOTARY_PROFILE})..."
  xcrun notarytool submit "${NOTARY_ZIP}" --keychain-profile "${NOTARY_PROFILE}" --wait

  echo "==> Stapling notarization ticket to ${APP_BUNDLE}..."
  xcrun stapler staple "${APP_BUNDLE}"

  if [[ -n "${TEMP_ZIP}" ]]; then
    rm -f "${TEMP_ZIP}"
  elif [[ "${CREATE_ZIP}" == true ]]; then
    # Re-archive so the distributed zip includes the stapled ticket.
    create_zip "${ZIP_PATH}"
  fi
fi

# Step 6: Optionally install into INSTALL_DIR.
if [[ "${INSTALL_APP}" == true ]]; then
  if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
    echo "Warning: ${APP_NAME} is currently running. Stopping it before replacing ${INSTALL_PATH}..."
    pkill -x "${APP_NAME}" || true
    for _ in {1..10}; do
      if ! pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
        break
      fi
      sleep 0.2
    done
    if pgrep -x "${APP_NAME}" >/dev/null 2>&1; then
      echo "Warning: ${APP_NAME} did not exit cleanly; sending SIGKILL..."
      pkill -9 -x "${APP_NAME}" || true
    fi
  fi

  echo "==> Installing to ${INSTALL_PATH}..."
  mkdir -p "${INSTALL_DIR}"
  rm -rf "${INSTALL_PATH}"
  ditto "${APP_BUNDLE}" "${INSTALL_PATH}"
fi

echo "==> Done: ${APP_BUNDLE}"
if [[ "${CREATE_ZIP}" == true ]]; then
  echo "    Archive: ${ZIP_PATH}"
fi
if [[ "${INSTALL_APP}" == true ]]; then
  echo "    Installed: ${INSTALL_PATH}"
fi
