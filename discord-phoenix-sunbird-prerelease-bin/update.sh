#!/usr/bin/env bash
# Tracks Discord Phoenix's development Linux x64 manifest and Sunbird's prerelease-build
# release archive, updates PKGBUILD and .SRCINFO, verifies checksums/CRC32, and builds.

set -Eeuo pipefail
shopt -s inherit_errexit
IFS=$'\n\t'

readonly SCRIPT_NAME="${0##*/}"
readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly PKGBUILD_FILE="${SCRIPT_DIR}/PKGBUILD"
readonly SRCINFO_FILE="${SCRIPT_DIR}/.SRCINFO"

readonly DISCORD_MANIFEST_URL="https://discord.com/api/updates/distributions/phoenix/manifests/latest?channel=development&platform=linux&arch=x64"
readonly DISCORD_DEFAULT_DISTRO_PREFIX="https://development.dl2.discordapp.net/distro/phoenix/development/linux/x64/"
readonly SUNBIRD_SITE_URL="https://github.com/sunbird-tools/sunbird/releases/download/prerelease-build/site.tar.gz"
readonly SUNBIRD_GITHUB_API="https://api.github.com/repos/sunbird-tools/sunbird"
readonly SUNBIRD_RELEASE_API="${SUNBIRD_GITHUB_API}/releases/tags/prerelease-build"

DRY_RUN=false
NO_BUILD=false
DO_COMMIT=false
FORCE_UPDATE=false
WORKDIR=""

usage() {
  cat <<EOF
Usage: ${SCRIPT_NAME} [OPTIONS]

Update PKGBUILD and .SRCINFO from Discord Phoenix (development) and Sunbird (prerelease-build).

Options:
  -n, --dry-run   Fetch upstream metadata and report pending changes without editing files
      --no-build  Update PKGBUILD, checksums, and .SRCINFO without running makepkg build
      --commit    Commit updated PKGBUILD and .SRCINFO if inside a clean git working tree
      --force     Refresh checksums and .SRCINFO even when upstream versions match PKGBUILD
  -h, --help      Display this help message and exit

Prerequisites:
  curl, jq, tar, gzip, od, sha256sum, updpkgsums, makepkg, brotli, magick

Exit codes:
  0  Success (up to date or updated)
  1  Validation, network, checksum, or build failure
  2  Invalid CLI usage
EOF
}

log_info() {
  printf '[INFO] %s\n' "$*"
}

log_error() {
  printf >&2 '[ERROR] %s\n' "$*"
}

cleanup() {
  if [[ -n "${WORKDIR}" && -d "${WORKDIR}" ]]; then
    rm -rf -- "${WORKDIR}"
  fi
}

require_commands() {
  local -a required=(curl jq tar gzip od sha256sum updpkgsums makepkg brotli magick)
  local cmd
  for cmd in "${required[@]}"; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
      log_error "Missing required command: ${cmd}"
      exit 1
    fi
  done

  if [[ "${DO_COMMIT}" == true ]] && ! command -v git >/dev/null 2>&1; then
    log_error "Missing required command for --commit: git"
    exit 1
  fi
}

parse_args() {
  while (( $# > 0 )); do
    case "$1" in
      -n|--dry-run)
        DRY_RUN=true
        ;;
      --no-build)
        NO_BUILD=true
        ;;
      --commit)
        DO_COMMIT=true
        ;;
      --force)
        FORCE_UPDATE=true
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      --)
        shift
        break
        ;;
      *)
        log_error "Unknown option: $1"
        usage >&2
        exit 2
        ;;
    esac
    shift
  done

  if (( $# > 0 )); then
    log_error "Unexpected positional arguments: $*"
    usage >&2
    exit 2
  fi
}

ensure_clean_git_if_committing() {
  if [[ "${DO_COMMIT}" != true ]]; then
    return 0
  fi

  if ! git -C "${SCRIPT_DIR}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    log_error "--commit requested, but ${SCRIPT_DIR} is not inside a git repository"
    exit 1
  fi

  if [[ -n "$(git -C "${SCRIPT_DIR}" status --porcelain --untracked-files=no -- PKGBUILD .SRCINFO)" ]]; then
    log_error "Working tree has uncommitted PKGBUILD/.SRCINFO changes; aborting"
    exit 1
  fi
}

fetch_discord_manifest() {
  local manifest_json
  manifest_json=$(curl -fsSL --connect-timeout 15 --max-time 60 "${DISCORD_MANIFEST_URL}")

  LATEST_VER=$(jq -r '(.full.host_version | map(tostring) | join(".")) // empty' <<< "${manifest_json}")
  LATEST_DISTRO_URL=$(jq -r '.full.url // empty' <<< "${manifest_json}")
  LATEST_DISTRO_SHA256=$(jq -r '.full.package_sha256 // empty' <<< "${manifest_json}")

  if [[ ! "${LATEST_VER}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    log_error "Invalid host_version in Discord manifest: '${LATEST_VER}'"
    exit 1
  fi

  if [[ ! "${LATEST_DISTRO_URL}" =~ ^https://[A-Za-z0-9.-]+/.+/full\.distro$ ]]; then
    log_error "Invalid distro URL in Discord manifest: '${LATEST_DISTRO_URL}'"
    exit 1
  fi

  if [[ ! "${LATEST_DISTRO_SHA256}" =~ ^[0-9a-f]{64}$ ]]; then
    log_error "Invalid package_sha256 in Discord manifest: '${LATEST_DISTRO_SHA256}'"
    exit 1
  fi
}

github_curl() {
  local -a auth_args=()
  if [[ -n "${GH_TOKEN:-}" ]]; then
    auth_args=(-H "Authorization: Bearer ${GH_TOKEN}")
  fi
  curl -fsSL --connect-timeout 15 --max-time 60 \
    "${auth_args[@]}" \
    -H "Accept: application/vnd.github+json" \
    "$1"
}

fetch_sunbird_release_metadata() {
  local release_json
  release_json=$(github_curl "${SUNBIRD_RELEASE_API}")

  LATEST_SITE_SHA256=$(jq -r '(.assets[] | select(.name == "site.tar.gz") | .digest // empty) | sub("^sha256:"; "")' <<< "${release_json}")
  if [[ ! "${LATEST_SITE_SHA256}" =~ ^[0-9a-f]{64}$ ]]; then
    log_error "Invalid or missing site.tar.gz SHA-256 digest in prerelease-build release: '${LATEST_SITE_SHA256}'"
    exit 1
  fi
}

fetch_sunbird_prerelease() {
  local site_tar="${WORKDIR}/site.tar.gz"
  curl -fsSL --connect-timeout 15 --max-time 300 -o "${site_tar}" "${SUNBIRD_SITE_URL}"

  local got_sha256
  got_sha256=$(sha256sum "${site_tar}" | awk '{print $1}')
  if [[ "${got_sha256}" != "${LATEST_SITE_SHA256}" ]]; then
    log_error "Sunbird site.tar.gz SHA-256 mismatch (release='${LATEST_SITE_SHA256}', got='${got_sha256}')"
    exit 1
  fi

  tar -xzf "${site_tar}" -C "${WORKDIR}" "version.json" "plugins/libphoenix-linux-x86_64.so"

  LATEST_SUNBIRD_VER=$(jq -r '.loader // empty' "${WORKDIR}/version.json")
  local want_crc
  want_crc=$(jq -r '.loader_crcs["libphoenix-linux-x86_64.so"] // empty' "${WORKDIR}/version.json")

  if [[ -z "${LATEST_SUNBIRD_VER}" || ! "${LATEST_SUNBIRD_VER}" =~ ^[A-Za-z0-9._-]+$ ]]; then
    log_error "Invalid loader version in site.tar.gz version.json: '${LATEST_SUNBIRD_VER}'"
    exit 1
  fi

  local got_crc
  got_crc=$(gzip -c < "${WORKDIR}/plugins/libphoenix-linux-x86_64.so" | tail -c8 | od -An -N4 -tu4 | tr -d ' \n')
  if [[ -z "${want_crc}" || "${want_crc}" != "${got_crc}" ]]; then
    log_error "Loader CRC-32 mismatch in site.tar.gz (version.json='${want_crc}', computed='${got_crc}')"
    exit 1
  fi

  # Prerelease loader versions look like YYYY.MM.DD.HHMM-<short_sha>-pre.<run_id>
  local short_sha="${LATEST_SUNBIRD_VER#*-}"
  short_sha="${short_sha%%-*}"
  if [[ ! "${short_sha}" =~ ^[0-9a-f]{7,40}$ ]]; then
    log_error "Could not parse Sunbird short commit from loader '${LATEST_SUNBIRD_VER}'"
    exit 1
  fi

  local commit_json
  commit_json=$(github_curl "${SUNBIRD_GITHUB_API}/commits/${short_sha}")
  LATEST_SUNBIRD_REV=$(jq -r '.sha // empty' <<< "${commit_json}")
  if [[ ! "${LATEST_SUNBIRD_REV}" =~ ^[0-9a-f]{40}$ ]]; then
    log_error "Could not resolve Sunbird commit for short SHA '${short_sha}'"
    exit 1
  fi
}

read_current_pkgbuild() {
  if [[ ! -r "${PKGBUILD_FILE}" ]]; then
    log_error "PKGBUILD not found: ${PKGBUILD_FILE}"
    exit 1
  fi

  local parsed
  parsed=$(
    # shellcheck source=/dev/null
    source "${PKGBUILD_FILE}"
    printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' \
      "${_pkgname}" "${pkgname}" "${pkgver}" "${pkgrel}" "${_sunbird_ver}" "${_sunbird_rev}" "${_sunbird_sha256:-}" "${_distro_url}"
  )

  mapfile -t current_fields <<< "${parsed}"
  BASE_PKGNAME="${current_fields[0]:-}"
  PKGNAME="${current_fields[1]:-}"
  CUR_VER="${current_fields[2]:-}"
  CUR_REL="${current_fields[3]:-}"
  CUR_SUNBIRD_VER="${current_fields[4]:-}"
  CUR_SUNBIRD_REV="${current_fields[5]:-}"
  CUR_SUNBIRD_SHA256="${current_fields[6]:-}"
  CUR_DISTRO_URL="${current_fields[7]:-}"
}

update_pkgbuild_fields() {
  local new_ver="$1"
  local new_rel="$2"
  local new_distro_url_expr="$3"
  local tmp_pkgbuild="${WORKDIR}/PKGBUILD.new"

  awk \
    -v pkgver="${new_ver}" \
    -v pkgrel="${new_rel}" \
    -v sunbird_ver="${LATEST_SUNBIRD_VER}" \
    -v sunbird_rev="${LATEST_SUNBIRD_REV}" \
    -v sunbird_sha256="${LATEST_SITE_SHA256}" \
    -v distro_url="${new_distro_url_expr}" \
    '
    BEGIN { OFS = "=" }
    /^pkgver=/ { print "pkgver", pkgver; next }
    /^pkgrel=/ { print "pkgrel", pkgrel; next }
    /^_sunbird_ver=/ { print "_sunbird_ver", "\"" sunbird_ver "\""; next }
    /^_sunbird_rev=/ { print "_sunbird_rev", "\"" sunbird_rev "\""; next }
    /^_sunbird_sha256=/ { print "_sunbird_sha256", "\"" sunbird_sha256 "\""; next }
    /^_distro_url=/ { print "_distro_url", "\"" distro_url "\""; next }
    { print }
    ' "${PKGBUILD_FILE}" > "${tmp_pkgbuild}"

  mv -- "${tmp_pkgbuild}" "${PKGBUILD_FILE}"
}

restore_sunbird_skip_sum() {
  local tmp_pkgbuild="${WORKDIR}/PKGBUILD.skip"

  awk '
    BEGIN { in_b2=0; idx=0 }
    /^b2sums=\(/ { in_b2=1; idx=1; print; next }
    in_b2 {
      idx++
      if (idx == 2) sub(/\x27[^\x27]*\x27|"[^"]*"/, "\x27SKIP\x27")
      if ($0 ~ /\)[[:space:]]*(#.*)?$/) in_b2=0
      print
      next
    }
    { print }
  ' "${PKGBUILD_FILE}" > "${tmp_pkgbuild}"

  mv -- "${tmp_pkgbuild}" "${PKGBUILD_FILE}"

  local sunbird_sum
  sunbird_sum=$(
    # shellcheck source=/dev/null
    source "${PKGBUILD_FILE}"
    printf '%s' "${b2sums[1]:-}"
  )
  if [[ "${sunbird_sum}" != "SKIP" ]]; then
    log_error "Failed to preserve SKIP checksum for Sunbird source in PKGBUILD (got '${sunbird_sum}')"
    exit 1
  fi
}

stage_and_verify_sources() {
  local new_ver="$1"
  local srcdest="${WORKDIR}/srcdest"
  mkdir -p -- "${srcdest}"

  if [[ -f "${WORKDIR}/site.tar.gz" ]]; then
    cp -- "${WORKDIR}/site.tar.gz" "${srcdest}/sunbird-prerelease-${LATEST_SUNBIRD_VER}.tar.gz"
  fi

  local distro_dest="${srcdest}/${BASE_PKGNAME}-${new_ver}.distro"
  log_info "Downloading Discord Phoenix ${new_ver} for SHA-256 verification..."
  curl -fsSL --connect-timeout 15 --max-time 600 -o "${distro_dest}" "${LATEST_DISTRO_URL}"

  local got_sha256
  got_sha256=$(sha256sum "${distro_dest}" | awk '{print $1}')
  if [[ "${got_sha256}" != "${LATEST_DISTRO_SHA256}" ]]; then
    log_error "Discord package SHA-256 mismatch (manifest='${LATEST_DISTRO_SHA256}', got='${got_sha256}')"
    exit 1
  fi
}

main() {
  parse_args "$@"
  require_commands
  ensure_clean_git_if_committing

  WORKDIR=$(mktemp -d)
  trap cleanup EXIT

  read_current_pkgbuild
  fetch_discord_manifest
  fetch_sunbird_release_metadata

  local discord_changed=false
  local sunbird_changed=false
  if [[ "${LATEST_VER}" != "${CUR_VER}" || "${LATEST_DISTRO_URL}" != "${CUR_DISTRO_URL}" ]]; then
    discord_changed=true
  fi
  if [[ "${LATEST_SITE_SHA256}" != "${CUR_SUNBIRD_SHA256}" ]]; then
    sunbird_changed=true
  fi

  if [[ "${FORCE_UPDATE}" != true && "${discord_changed}" == false && "${sunbird_changed}" == false ]]; then
    log_info "Already up to date (${CUR_VER}-${CUR_REL}, loader ${CUR_SUNBIRD_VER})."
    exit 0
  fi

  if [[ "${sunbird_changed}" == true || "${FORCE_UPDATE}" == true ]]; then
    fetch_sunbird_prerelease
  else
    LATEST_SUNBIRD_VER="${CUR_SUNBIRD_VER}"
    LATEST_SUNBIRD_REV="${CUR_SUNBIRD_REV}"
  fi

  local new_ver="${CUR_VER}"
  local new_rel=$(( CUR_REL + 1 ))
  if [[ "${discord_changed}" == true ]]; then
    new_ver="${LATEST_VER}"
    new_rel=1
  fi

  local distro_url_expr="${LATEST_DISTRO_URL}"
  if [[ "${LATEST_DISTRO_URL}" == "${DISCORD_DEFAULT_DISTRO_PREFIX}${new_ver}/full.distro" ]]; then
    # Keep ${pkgver} parameterized when upstream follows the standard CDN path.
    distro_url_expr="${DISCORD_DEFAULT_DISTRO_PREFIX}\${pkgver}/full.distro"
  fi

  log_info "Pending update: ${CUR_VER}-${CUR_REL} (${CUR_SUNBIRD_VER}) -> ${new_ver}-${new_rel} (${LATEST_SUNBIRD_VER})"
  if [[ "${DRY_RUN}" == true ]]; then
    log_info "Dry-run enabled; no files modified."
    exit 0
  fi

  stage_and_verify_sources "${new_ver}"
  update_pkgbuild_fields "${new_ver}" "${new_rel}" "${distro_url_expr}"

  (
    cd -- "${SCRIPT_DIR}"
    SRCDEST="${WORKDIR}/srcdest" updpkgsums
    restore_sunbird_skip_sum
    makepkg --printsrcinfo > "${SRCINFO_FILE}"
  )

  if ! grep -qE '^[[:space:]]*b2sums = SKIP$' "${SRCINFO_FILE}"; then
    log_error "Generated .SRCINFO is missing SKIP checksum for Sunbird source"
    exit 1
  fi

  if [[ "${NO_BUILD}" != true ]]; then
    local pkgdest="${WORKDIR}/pkgdest"
    mkdir -p -- "${pkgdest}"
    log_info "Verifying package build..."
    (
      cd -- "${SCRIPT_DIR}"
      SRCDEST="${WORKDIR}/srcdest" PKGDEST="${pkgdest}" makepkg -f --clean
    )
  fi

  if [[ "${DO_COMMIT}" == true ]]; then
    git -C "${SCRIPT_DIR}" add -- PKGBUILD .SRCINFO
    git -C "${SCRIPT_DIR}" commit -m "chore(${PKGNAME}): update to ${new_ver}-${new_rel} (loader ${LATEST_SUNBIRD_VER})"
    log_info "Committed update for ${PKGNAME}."
  fi

  log_info "Updated ${PKGNAME} to ${new_ver}-${new_rel}."
}

main "$@"
