# shellcheck shell=bash disable=SC2034
# Shared helpers for the scan-ballerina scripts. Sourced, not executed.
#
# The scripts read their inputs from environment variables and keep their state in the work
# directory, so they can be run locally as well as from action.yml:
#   SCAN_WORK_DIR       Work directory of this run (created by validate.sh).
#   GITHUB_WORKSPACE    Repository root. Defaults to the current directory.
#   GITHUB_OUTPUT       File the step outputs are written to. Defaults to stdout.

set -euo pipefail

# Supported scan tool lines, ordered by version and not overlapping: oldest version, first version
# after the line ("-" when open), and oldest Ballerina that runs it. 1.0.x is for Ballerina
# 2201.12.x, without workspaces, and 1.1.0 and later for 2201.13.x. Scan tool 0.x is left to the v0
# line of the action.
SCAN_TOOL_LINES="\
1.0.0 1.1.0 2201.12.0
1.1.0 - 2201.13.0
"
# The lines as an array, read once: version_ge's here-strings break a here-string loop in a command
# substitution. read -a, since mapfile is missing from the bash 3.2 of macOS runners.
IFS=$'\n' read -r -d '' -a SCAN_TOOL_ROWS <<< "$SCAN_TOOL_LINES" || true

# The oldest supported scan tool and the oldest Ballerina, which runs it, and the same for the newest
# line, the open one, which is not the one with the newest Ballerina.
read -r MIN_TOOL_VERSION _ MIN_BALLERINA_VERSION <<< "$SCAN_TOOL_LINES"
read -r NEWEST_LINE_TOOL_VERSION _ NEWEST_LINE_BALLERINA_VERSION <<< "$(awk '$2 == "-"' <<< "$SCAN_TOOL_LINES")"

# Prints the versions of a scan tool line, from its oldest version $1 and first version after it $2,
# such as 1.0.x, or 1.1.0 or later.
tool_line_text() {
  local major minor patch
  IFS=. read -r major minor patch <<< "$1"
  if [ "$2" = - ]; then
    printf '%s or later' "$1"
  elif [ "$patch" = 0 ] && [ "$2" = "$major.$((minor + 1)).0" ]; then
    printf '%s.%s.x' "$major" "$minor"
  else
    printf '%s or later before %s' "$1" "$2"
  fi
}

# Prints the supported lines grouped by the Ballerina they need, oldest Ballerina first. With $1,
# only the lines that need Ballerina $1 or later, by the same order.
tool_lines_text() {
  local bal bals row first below needed text="" lines
  IFS=$'\n' read -r -d '' -a bals <<< "$(awk 'NF { print $3 }' <<< "$SCAN_TOOL_LINES" | sort -u -t. -k1,1n -k2,2n -k3,3n)" || true
  for bal in "${bals[@]}"; do
    [ -z "${1:-}" ] || version_ge "$bal" "$1" || continue
    lines=""
    for row in "${SCAN_TOOL_ROWS[@]}"; do
      read -r first below needed <<< "$row"
      [ "$needed" = "$bal" ] || continue
      lines="${lines:+$lines and }$(tool_line_text "$first" "$below")"
    done
    case "$lines" in
      *" and "* | *" or later") text="${text:+$text, and }$lines, which need Ballerina $bal or later" ;;
      *) text="${text:+$text, and }$lines, which needs Ballerina $bal or later" ;;
    esac
  done
  printf '%s' "$text"
}

# Prints the supported scan tools for a message, such as "The action supports ...".
supported_tool_versions() {
  printf 'bal scan %s' "$(tool_lines_text)"
}

# Succeeds when the action supports scan tool version $1. A pre-release of a line's first version,
# such as 1.1.0-beta.1 or 1.1.0-<timestamp>, is supported only with staging Central, which is for
# testing a scan tool before its release, or with $2 set to stage-central.
tool_supported() {
  local lower="$1" first below _ row
  if [ -n "$CENTRAL_CACHE_PREFIX" ] || [ "${2:-}" = stage-central ]; then
    lower="${1%%-*}"
  fi
  for row in "${SCAN_TOOL_ROWS[@]}"; do
    [ -n "$row" ] || continue
    read -r first below _ <<< "$row"
    # The upper bound ignores a pre-release suffix, so 1.1.0-rc1 belongs to the 1.1 line.
    if version_ge "$lower" "$first" && { [ "$below" = - ] || ! version_ge "${1%%-*}" "$below"; }; then
      return 0
    fi
  done
  return 1
}

# The action line that supports the scan tools before 1.0.0.
V0_ACTION="ballerina-platform/scan-ballerina@v0"

# Prints the error for scan tool version $1, which the action does not support. $2 says where the
# version came from, such as "tool-version is 0.14.0". With $3 set to resolved, Ballerina Central
# chose it, so the error points to staging Central, where bal scan 1.x is until its release.
unsupported_tool_message() {
  if version_ge "${1%%-*}" "$MIN_TOOL_VERSION"; then
    printf '%s, which is not supported. The action supports %s. Set one of these, or leave tool-version empty to use the latest version compatible with the Ballerina version.' "$2" "$(supported_tool_versions)"
    if [ -z "$CENTRAL_CACHE_PREFIX" ] && tool_supported "$1" stage-central; then
      printf ' To test the pre-release %s, set the environment variable BALLERINA_STAGE_CENTRAL to true.' "$1"
    fi
    return
  fi
  printf '%s, but this version of the action supports bal scan %s and later only. Use %s for bal scan %s, or set tool-version to %s or later.' \
    "$2" "$MIN_TOOL_VERSION" "$V0_ACTION" "$1" "$MIN_TOOL_VERSION"
  # TODO: Remove once bal scan 1.0.0 and 1.1.0 are released to Ballerina Central.
  if [ "${3:-}" = resolved ] && [ -z "$CENTRAL_CACHE_PREFIX" ]; then
    printf ' During the bal scan 1.x beta, 1.x may be only on Ballerina staging Central: set the environment variable BALLERINA_STAGE_CENTRAL to true to use it.'
  fi
}

# Workspaces came with Ballerina 2201.13.0, so only the scan tool lines for it scan them: 1.0.x, for
# 2201.12.x, loads only packages.
MIN_WORKSPACE_BALLERINA_VERSION="2201.13.0"

# Succeeds when scan tool version $1 scans workspaces.
tool_scans_workspaces() {
  version_ge "$(known_tool_min_ballerina "$1")" "$MIN_WORKSPACE_BALLERINA_VERSION"
}

# Prints a boolean input that defaults to true as true or false.
bool_setting() {
  [ "$(trim "$1")" = false ] && echo false || echo true
}

# bal pulls packages and tools from Ballerina staging Central when BALLERINA_STAGE_CENTRAL is true,
# in any case, as for testing a pre-release, so the registry calls follow it. The answers cached for
# a job are kept apart per Central, so that a staging Central answer is never used for Ballerina
# Central.
case "${BALLERINA_STAGE_CENTRAL:-}" in
  [Tt][Rr][Uu][Ee])
    CENTRAL_REGISTRY_URL="https://api.staging-central.ballerina.io/2.0/registry"
    CENTRAL_CACHE_PREFIX="stage-central-"
    ;;
  *)
    CENTRAL_REGISTRY_URL="https://api.central.ballerina.io/2.0/registry"
    CENTRAL_CACHE_PREFIX=""
    ;;
esac

# The Central API 'bal tool pull scan' uses to pick the latest scan tool for a Ballerina version.
CENTRAL_TOOLS_URL="$CENTRAL_REGISTRY_URL/tools"
CENTRAL_PLATFORM="java21"
# The Central APIs for the latest Ballerina, which setup-ballerina also uses, and for every
# published scan tool version, with each version's details under $CENTRAL_SCAN_TOOL_VERSIONS_URL/<version>.
# Ballerina comes from Ballerina Central with staging Central too: setup-ballerina installs it from
# there, and staging Central does not keep its latest distribution up to date.
CENTRAL_LATEST_BALLERINA_URL="https://api.central.ballerina.io/2.0/update-tool/distributions/latest?version=2201.0.0"
CENTRAL_SCAN_TOOL_VERSIONS_URL="$CENTRAL_REGISTRY_URL/packages/ballerina/tool_scan"

# Options of every curl call: HTTPS only, with retries, and limits that fail a connection or a
# transfer that stalls instead of hanging the job. Downloads can be large, so there is no overall limit.
CURL_OPTS=(-fsSL --proto '=https' --retry 3 --connect-timeout 10 --speed-limit 1 --speed-time 60)

# Prints the version cached as $1, or else runs the rest of the arguments and caches what it prints,
# once per job. Fails when that is not a version. An empty $1 caches nothing. A failure is cached in
# the work directory, so a Central outage pays the retries once per run and a later run asks again.
cached_version() {
  local cache="" failed="" version
  [ -z "$1" ] || cache="$(tool_cache_dir)/$1"
  [ -z "$1" ] || [ -z "${SCAN_WORK_DIR:-}" ] || failed="$SCAN_WORK_DIR/$1.failed"
  shift
  [ -z "$failed" ] || [ ! -e "$failed" ] || return 1
  if [ -s "$cache" ]; then
    cat "$cache"
    return
  fi
  if version="$("$@")" && [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    [ -z "$cache" ] || printf '%s' "$version" > "$cache"
    printf '%s' "$version"
  else
    [ -z "$failed" ] || : > "$failed"
    return 1
  fi
}

# Like cached_version, for an answer that changes with new releases. Outside Actions the cache
# outlives the run, so it is not cached there.
cached_latest_version() {
  cached_version "${RUNNER_TEMP:+$1}" "${@:2}"
}

# A Central API call is small, so it also has a timeout for each attempt. Central answers HTTP 429
# when many jobs start together, so the retries back off until three minutes have passed.
central_get() {
  curl "${CURL_OPTS[@]}" --max-time 30 --retry 8 --retry-max-time 180 "$@"
}

# A GitHub API call with GITHUB_TOKEN. A POST passes --retry 0, since a retry after a lost
# response would create the item twice.
gh_api() {
  curl "${CURL_OPTS[@]}" --max-time 30 -H "Authorization: Bearer ${GITHUB_TOKEN:?GITHUB_TOKEN is not set}" \
    -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" "$@"
}

# Prints each page of the GitHub list at URL $1, queried with the rest of the arguments, as one
# JSON array per line. A response that is not a list fails.
gh_pages() {
  local url="$1" page=1 body
  shift
  while :; do
    body="$(gh_api -G "$url" "$@" -d per_page=100 -d "page=$page")" || return 1
    jq -e 'type == "array"' <<< "$body" > /dev/null || return 1
    jq -c . <<< "$body"
    [ "$(jq 'length' <<< "$body")" -eq 100 ] || return 0
    page=$((page + 1))
  done
}

# Prints the latest scan tool compatible with Ballerina $1. Central picks it from the Ballerina
# version in the User-Agent, as it does for 'bal tool pull scan'.
latest_compatible_tool_version() {
  cached_latest_version "${CENTRAL_CACHE_PREFIX}scan-tool-for-ballerina-$1" fetch_compatible_tool_version "$1"
}
fetch_compatible_tool_version() {
  central_get -H "User-Agent: $1" -H "Ballerina-Platform: $CENTRAL_PLATFORM" "$CENTRAL_TOOLS_URL/scan" \
    | jq -r '.version // empty'
}

# Sets PICKED_TOOL to the latest scan tool compatible with Ballerina $1, failing when Central cannot
# say. Dies when the action does not support that scan tool.
pick_compatible_tool() {
  PICKED_TOOL="$(latest_compatible_tool_version "$1")" || return 1
  echo "The latest bal scan compatible with Ballerina $1 is $PICKED_TOOL."
  tool_supported "$PICKED_TOOL" \
    || die "$(unsupported_tool_message "$PICKED_TOOL" "Ballerina Central picked bal scan $PICKED_TOOL as the latest version compatible with Ballerina $1" resolved)"
}

# Prints the latest scan tool release, whatever Ballerina it needs. Pre-releases are left out.
latest_tool_version() {
  cached_latest_version "${CENTRAL_CACHE_PREFIX}latest-scan-tool" fetch_latest_tool_version
}
fetch_latest_tool_version() {
  central_get "$CENTRAL_SCAN_TOOL_VERSIONS_URL" | jq -r '.[]' \
    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n1
}

# Prints the Ballerina scan tool $1 needs. Central records the patch it was built with, such as
# 2201.13.2, but serves it to every patch of that update, so only the update counts. The oldest
# Ballerina of the scan tool's line is used when that is later.
tool_min_ballerina() {
  local central known
  central="$(cached_version "${CENTRAL_CACHE_PREFIX}ballerina-for-scan-tool-$1" fetch_tool_min_ballerina "$1")" || return 1
  known="$(known_tool_min_ballerina "$1")"
  if version_ge "$known" "$central"; then
    printf '%s' "$known"
  else
    printf '%s' "$central"
  fi
}
# Central answers 404 for a version it does not have, which is recorded for tool_missing.
fetch_tool_min_ballerina() {
  local response
  if ! response="$(central_get -w '\n%{http_code}' "$CENTRAL_SCAN_TOOL_VERSIONS_URL/$1")"; then
    [ "${response##*$'\n'}" != 404 ] || [ -z "${SCAN_WORK_DIR:-}" ] || : > "$SCAN_WORK_DIR/scan-tool-$1.missing"
    return 1
  fi
  sed '$d' <<< "$response" \
    | jq -r '.ballerinaVersion // empty | capture("^(?<update>[0-9]+\\.[0-9]+)\\.").update + ".0"'
}

# True when Ballerina Central answered, in this run, that it has no scan tool version $1.
tool_missing() {
  [ -n "${SCAN_WORK_DIR:-}" ] && [ -e "$SCAN_WORK_DIR/scan-tool-$1.missing" ]
}

# Prints the oldest Ballerina of the supported scan tool line that version $1 belongs to, or of the
# oldest line for an older version. A pre-release counts as its release, so that 1.1.0-alpha belongs
# to the 1.1 line. The lines are ordered by version, so the last one that starts at or before it is
# its own.
known_tool_min_ballerina() {
  local row needed="$MIN_BALLERINA_VERSION" first
  for row in "${SCAN_TOOL_ROWS[@]}"; do
    [ -n "$row" ] || continue
    read -r first _ <<< "$row"
    if version_ge "${1%%-*}" "$first"; then
      needed="${row##* }"
    fi
  done
  printf '%s' "$needed"
}

# Prints the latest Ballerina release.
latest_ballerina_version() {
  cached_latest_version latest-ballerina fetch_latest_ballerina_version
}
fetch_latest_ballerina_version() {
  central_get "$CENTRAL_LATEST_BALLERINA_URL" | jq -r '.major // empty'
}

# The SonarQube platform plugin, published to GitHub Packages, which needs a token with
# read:packages. The 0.x versions were built for scan tool 0.x and are left to the v0 line of the
# action.
MIN_SONAR_PLUGIN_VERSION="1.0.0-beta.1"
SONAR_PLUGIN_URL="https://maven.pkg.github.com/ballerina-platform/sonar-ballerina/io/ballerina/sonar/sonar-platform-plugin/{version}/sonar-platform-plugin-{version}.jar"

# The plugin version used when none is given.
DEFAULT_SONAR_PLUGIN_VERSION="1.0.0-beta.1"

# Known plugin versions, newest first, and the SHA-256 a download must match.
SONAR_PLUGINS="\
1.0.0-beta.1 db57fbc16b38b7ed540f289d418d83b108aea58b21f563d6217ca4eb324d3a65
"

# Prints the error for platform plugin version $1, older than the action supports. $2 says where it
# was set, such as platform-config.sonarqube.plugin-version.
old_sonar_plugin_message() {
  printf '%s is %s, but the oldest supported version is %s. Set %s or later, or leave it out to use the default version %s. Use %s for plugin %s, which works with bal scan 0.x.' \
    "$2" "$1" "$MIN_SONAR_PLUGIN_VERSION" "$MIN_SONAR_PLUGIN_VERSION" "$DEFAULT_SONAR_PLUGIN_VERSION" "$V0_ACTION" "$1"
}

# The first platform plugin that adds the user's sonar.exclusions and sonar.test.exclusions to its own,
# and the only supported one before it, which replaces them.
MIN_EXCLUSIONS_PLUGIN_VERSION="1.0.0"
REPLACING_EXCLUSIONS_PLUGIN_VERSION="1.0.0-beta.1"

# Prints property $1, such as sonar.exclusions, as SonarScanner reads it: from the SonarScanner JSON
# params $3, or else from the properties file $2, trimmed. An empty value in the JSON params clears the
# file's.
sonar_property() {
  if jq -e --arg key "$1" 'objects | .[$key] != null' <<< "${3:-}" > /dev/null 2>&1; then
    jq -j --arg key "$1" '.[$key] | tostring | gsub("^\\s+|\\s+$"; "")' <<< "$3"
  else
    read_property "$2" "$1"
  fi
}

# Prints the properties file SonarScanner reads for package $1 when the action resolves none, given the
# JSON params $2: their project.settings, or else sonar-project.properties in their
# sonar.projectBaseDir. Relative paths are resolved against the package, where SonarScanner runs.
params_properties_file() {
  local file
  file="$(jq -j '."project.settings" // "" | tostring' <<< "$2")"
  if [ -z "$file" ]; then
    file="$(sonar_property sonar.projectBaseDir "" "$2")"
    [ -n "$file" ] || return 0
    file="$file/sonar-project.properties"
  fi
  file="$(to_unix_path "$file")"
  is_absolute_path "$file" || file="$1/$file"
  printf '%s' "$file"
}

# Prints what the plugin of $1, an item of sonarqube.json, does with the user's exclusions: replaces,
# adds, or unknown for a plugin file or URL. The version latest resolved to is in the file's name.
sonar_plugin_exclusions() {
  local version
  version="$(jq -r 'if .plugin.kind != "version" then ""
    elif .plugin.value == "latest" then ."plugin-file" | sub(".*sonar-platform-plugin-"; "") | sub("\\.jar$"; "")
    else .plugin.value end' <<< "$1" | tr -d '\r')"
  case "$version" in
    "") printf unknown ;;
    "$REPLACING_EXCLUSIONS_PLUGIN_VERSION") printf replaces ;;
    *) printf adds ;;
  esac
}

# Prints the SHA-256 of platform plugin version $1, failing when this release does not know it.
sonar_plugin_sha256() {
  awk -v v="$1" '$1 == v { print $2; found = 1 } END { exit !found }' <<< "$SONAR_PLUGINS"
}

# The SonarScanner CLI an action release pins, with the SHA-256 of each distribution. Each one
# bundles its own Java runtime.
PINNED_SONAR_SCANNER_VERSION="8.1.0.6389"

# Prints the SonarScanner distribution for the runner, such as linux-x64. action.yml names the
# folder it caches by it, so it must match the one install-sonarqube.sh installs.
sonar_scanner_dist() {
  local os arch
  case "${RUNNER_OS:-$(uname -s)}" in
    Linux) os=linux ;;
    macOS | Darwin) os=macosx ;;
    Windows | MINGW* | MSYS* | CYGWIN*) os=windows ;;
    *) return 1 ;;
  esac
  case "${RUNNER_ARCH:-$(uname -m)}" in
    ARM64 | arm64 | aarch64) arch=aarch64 ;;
    *) arch=x64 ;;
  esac
  # SonarSource publishes Windows for x64 only, which ARM64 Windows runs emulated.
  [ "$os" = windows ] && arch=x64
  printf '%s-%s' "$os" "$arch"
}

# The installed SonarScanner CLI.
sonar_scanner_dir() {
  printf '%s/sonar-scanner-%s-%s' "$(tool_cache_dir)" "$PINNED_SONAR_SCANNER_VERSION" "$1"
}

# Extracts zip file $1 into directory $2. GitHub-hosted Windows runners have no unzip, so 7-Zip,
# which they have, or PowerShell is used there. $3 forces one of unzip, 7z or powershell.
# Returns 127 when no extractor is found.
extract_zip() {
  local tool="${3:-}" t candidates=(unzip 7z)
  # Expand-Archive drops the execute bits that the JRE's helpers need on Linux and macOS.
  [ "$(sonar_scanner_dist 2> /dev/null || true)" != windows-x64 ] || candidates+=(powershell pwsh)
  if [ -z "$tool" ]; then
    for t in "${candidates[@]}"; do
      if command -v "$t" > /dev/null 2>&1; then
        tool="$t"
        break
      fi
    done
  fi
  mkdir -p "$2"
  case "$tool" in
    unzip) unzip -q "$1" -d "$2" ;;
    7z) 7z x -y -bd "-o$(to_native_path "$2")" "$(to_native_path "$1")" > /dev/null ;;
    powershell | pwsh)
      # The paths go through the environment, so that no quoting can break the command.
      ZIP_FILE="$(to_native_path "$1")" ZIP_DEST="$(to_native_path "$2")" "$tool" -NoProfile -NonInteractive -Command \
        '$ErrorActionPreference = "Stop"; $ProgressPreference = "SilentlyContinue"; Expand-Archive -LiteralPath $env:ZIP_FILE -DestinationPath $env:ZIP_DEST -Force'
      ;;
    *) return 127 ;;
  esac
}

# The SonarScanner download, which the Actions cache holds so that its checksum is verified on restore.
sonar_scanner_zip() {
  printf '%s/sonar-scanner-cli-%s-%s.zip' "$(tool_cache_dir)" "$PINNED_SONAR_SCANNER_VERSION" "$1"
}

# SONAR_USER_HOME of SonarScanner, one per SonarQube server ($1, a hash of its URL), so that the
# Actions cache of one server's analyzers is never mixed with another's.
sonar_user_home() {
  printf '%s/sonar-user-home/%s' "$(tool_cache_dir)" "$1"
}

# The number of SonarQube servers whose SONAR_USER_HOME action.yml keeps in the Actions cache: it
# has restore, save and check steps for each of these slots.
SONAR_CACHE_SLOTS=3

# Sets the access time of each file in SonarScanner cache folder $1, and in the plugins it unzipped,
# to 1970, then creates marker file $2, so that sonar-cache.sh can tell the files the scan read by an
# access time newer than it.
mark_sonar_cache() {
  [ -d "$1" ] || return 0
  find "$1" -mindepth 2 -maxdepth 2 -type f ! -path "$1/_*" -exec touch -a -t 197001020000 {} + 2> /dev/null || return 0
  [ ! -d "$1/_unzip" ] || find "$1/_unzip" -type f -exec touch -a -t 197001020000 {} + 2> /dev/null || true
  touch "$2"
}
sonar_scanner_sha256() {
  case "$1" in
    linux-x64) echo bb8f709f9cb73352f8d1260a3b3c506c0f41146754bc630762c126d795499d0b ;;
    linux-aarch64) echo 5e1c9328f4e261838de778c9e586ee608cca45ff7f0538108642219214628ba5 ;;
    windows-x64) echo 73f0e71928673d5b2f39bb86213342a30e51a14c8eec345164016bb29c8df8ee ;;
    macosx-x64) echo 8afc8bbff9008434e53b31cb681333ff643b999f84ca537db573d0fae8883cdc ;;
    macosx-aarch64) echo 20d12be4081896b337cd873d98ebd3d554be666086a45e31dd84a12ef51c3688 ;;
    *) return 1 ;;
  esac
}

# The mikefarah/yq an action release installs when the runner has no yq v4, as on GitHub-hosted
# Windows runners, with the SHA-256 of each binary.
PINNED_YQ_VERSION="4.54.1"
yq_sha256() {
  case "$1" in
    linux_amd64) echo 8e34fc298390875de416e6a4afcb8cabeceb25d9aa8506c1a2f9353cf702ea5f ;;
    linux_arm64) echo 189088da0c6429ec5178dfaab1a114805f6cab0b61b165ab236efedf1d57a71b ;;
    darwin_amd64) echo 3a812fce205a4d67014fb71b7fa297092210e580df3d8f52dddc2cf3a599c22b ;;
    darwin_arm64) echo fee511a181bd8b3e6b7da98842b41973bfac8cd3bcd341ed29a584620b5b2844 ;;
    windows_amd64) echo b645f47ebb3a0d2fbab52998550bbd0a1706f23b5ca5f5b48e638c580bb70928 ;;
    windows_arm64) echo c46a295a98c31173e72220da7c35f86fbcc1c2cd2da5188105f326b32585e984 ;;
    *) return 1 ;;
  esac
}

KNOWN_PLATFORMS=(github-code-scanning sonarqube)

# jq on Windows ends lines with CRLF, which 'read' keeps. JSON escapes CRs inside strings, so
# dropping every CR is safe; pipefail keeps jq's exit code.
if [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ]]; then
  jq() { command jq "$@" | tr -d '\r'; }
fi

# GitHub workflow commands. Values are escaped so that they cannot inject other commands. common.jq
# has the same escaping for the annotations that report.sh writes from jq.
escape_data() {
  local s="$1"
  s="${s//'%'/'%25'}"
  s="${s//$'\r'/'%0D'}"
  s="${s//$'\n'/'%0A'}"
  printf '%s' "$s"
}

escape_property() {
  local s
  s="$(escape_data "$1")"
  s="${s//':'/'%3A'}"
  s="${s//','/'%2C'}"
  printf '%s' "$s"
}

log_error() { echo "::error title=bal scan ($(escape_property "${CATEGORY:-bal-scan}"))::$(escape_data "$1")"; }
log_warning() { echo "::warning title=bal scan ($(escape_property "${CATEGORY:-bal-scan}"))::$(escape_data "$1")"; }
log_notice() { echo "::notice title=bal scan ($(escape_property "${CATEGORY:-bal-scan}"))::$(escape_data "$1")"; }

# Prints annotation $4 of level $1 (warning or notice) at line $3 of file $2. GitHub shows at most 10
# annotations of each level per step, so later ones are left out.
FILE_WARNINGS=0
FILE_NOTICES=0
log_file_annotation() {
  local shown
  if [ "$1" = notice ]; then
    FILE_NOTICES=$((FILE_NOTICES + 1)) && shown="$FILE_NOTICES"
  else
    FILE_WARNINGS=$((FILE_WARNINGS + 1)) && shown="$FILE_WARNINGS"
  fi
  [ "$shown" -le 10 ] || return 0
  echo "::$1 file=$(escape_property "$2"),line=$3,title=$(escape_property "bal scan ($(trim "${CATEGORY:-bal-scan}"))")::$(escape_data "$4")"
}
log_file_warning() { log_file_annotation warning "$@"; }
log_file_notice() { log_file_annotation notice "$@"; }

die() {
  log_error "$1"
  exit 1
}

# Writes a step output. Multi-line values use the heredoc form.
set_output() {
  local name="$1" value="$2" out="${GITHUB_OUTPUT:-/dev/stdout}"
  if [[ "$value" == *$'\n'* ]]; then
    local delim="EOF_$RANDOM$RANDOM"
    printf '%s<<%s\n%s\n%s\n' "$name" "$delim" "$value" "$delim" >> "$out"
  else
    printf '%s=%s\n' "$name" "$value" >> "$out"
  fi
}

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# The category in a form safe for file names, such as the work directory and the SARIF file.
safe_category() {
  tr -c 'A-Za-z0-9._-' '_' <<< "$(trim "${CATEGORY:-bal-scan}")" | sed 's/_$//'
}

# Splits a newline or comma separated list into one trimmed, non-empty item per line.
split_list() {
  local item
  tr ',' '\n' <<< "$1" | tr -d '\r' | while IFS= read -r item || [ -n "$item" ]; do
    item="$(trim "$item")"
    [ -n "$item" ] && printf '%s\n' "$item"
  done
  return 0
}

require_command() {
  command -v "$1" > /dev/null 2>&1 || die "'$1' is required on the runner but was not found on the path. $2"
}

# Converts a Windows path to the form bash uses, so paths can be compared on every runner.
to_unix_path() {
  if [ -n "$1" ] && command -v cygpath > /dev/null 2>&1; then
    cygpath -u "$1"
  else
    printf '%s' "$1"
  fi
}

workspace_root() {
  local root
  root="$(to_unix_path "${GITHUB_WORKSPACE:-$PWD}")"
  (cd "$root" && pwd -P)
}

# Prints the path of an existing directory relative to the repository root, "." for the root
# itself. Fails when the directory is outside the repository.
repo_relative_dir() {
  local root abs
  root="$(workspace_root)"
  abs="$(cd "$root" && cd "$1" && pwd -P)" || return 1
  if [ "$abs" = "$root" ]; then
    printf '.'
  elif [[ "$abs" == "$root"/* ]]; then
    printf '%s' "${abs#"$root"/}"
  else
    return 1
  fi
}

# Runs the bal command. On Windows runners it is bal.bat, which bash does not find as "bal".
bal_cmd() {
  if command -v bal > /dev/null 2>&1; then
    bal "$@"
  else
    bal.bat "$@"
  fi
}

has_bal() {
  command -v bal > /dev/null 2>&1 || command -v bal.bat > /dev/null 2>&1
}

# Prints the version of the bal on the path, such as 2201.13.5, or nothing when it cannot be read.
# A bal that fails, such as one without Java, prints nothing instead of failing the caller.
bal_version() {
  { bal_cmd version 2> /dev/null || true; } | tr -d '\r' | sed -n 's/^Ballerina \([0-9][^ ]*\).*/\1/p' | head -n1
}

# Fails when units.json ($3) has a workspace and Ballerina $1 or bal scan $2 cannot scan it. A
# version that is empty or not yet resolved, such as latest, is not checked.
check_workspace_support() {
  local bal="$1" tool="$2" units="$3" unsupported="" workspaces ws
  if [[ "$bal" =~ ^[0-9] ]] && ! version_ge "$bal" "$MIN_WORKSPACE_BALLERINA_VERSION"; then
    unsupported="Ballerina $bal"
  elif [[ "$tool" =~ ^[0-9] ]] && ! tool_scans_workspaces "$tool"; then
    unsupported="bal scan $tool"
  fi
  [ -n "$unsupported" ] || return 0
  workspaces="$(jq -r '.[] | select(.kind == "workspace") | .path' "$units")"
  [ -n "$workspaces" ] || return 0
  while IFS= read -r ws; do log_error "'$ws' is a workspace, which $unsupported does not support."; done <<< "$workspaces"
  die "This run uses $unsupported, which does not support workspaces. Workspaces need bal scan $(tool_lines_text "$MIN_WORKSPACE_BALLERINA_VERSION"): set ballerina-version to $MIN_WORKSPACE_BALLERINA_VERSION or later, and set tool-version to $NEWEST_LINE_TOOL_VERSION or later, or leave it empty to use the latest version compatible with that Ballerina. Or leave the workspaces out with exclude-paths."
}

# Prints the active scan tool version, or nothing when none is installed. Before Ballerina 2201.13,
# 'bal tool list' marks the active version with "*"; later ones list only that version.
active_tool_version() {
  bal_cmd tool list 2> /dev/null | tr -d '\r' \
    | awk -F'|' '$2 ~ /^[[:space:]]*scan[[:space:]]*$/ && match($3, /[0-9]+\.[0-9]+\.[0-9]+[^[:space:]]*/) {
        v = substr($3, RSTART, RLENGTH)
        if ($3 ~ /\*/) active = v
        else if (first == "") first = v
      }
      END { print (active != "" ? active : first) }'
}

# True when scan tool version $1 is in the local Central repository, whether or not it is active.
tool_pulled() {
  [ -d "$HOME/.ballerina/repositories/central.ballerina.io/bala/ballerina/tool_scan/$1" ]
}

# Removes the Ballerina distributions installed from .deb packages. Each version is its own package
# but installs into /usr/lib/ballerina, so dpkg refuses to install another version over it.
# Remove once setup-ballerina does this: https://github.com/ballerina-platform/setup-ballerina/issues/23
remove_ballerina_debs() {
  local pkgs sudo=sudo
  command -v dpkg-query > /dev/null 2>&1 || return 0
  # shellcheck disable=SC2016
  pkgs="$(dpkg-query -W -f='${Package} ${db:Status-Status}\n' 'ballerina-*' 2> /dev/null \
    | awk '$2 == "installed" { print $1 }')" || true
  [ -n "$pkgs" ] || return 0
  [ "$(id -u)" -eq 0 ] && sudo=""
  echo "Removing the installed Ballerina packages: ${pkgs//$'\n'/ }"
  # shellcheck disable=SC2086
  $sudo dpkg --remove $pkgs
}

has_command() {
  command -v "$1" > /dev/null 2>&1 || command -v "$1.bat" > /dev/null 2>&1 || command -v "$1.cmd" > /dev/null 2>&1
}

# Succeeds when version $1 is greater than or equal to version $2. A suffix such as -alpha marks a
# pre-release, which is lower than its release.
version_ge() {
  local na nb sa sb a b i
  na="$(sed -E 's/^([0-9]+(\.[0-9]+)*).*/\1/' <<< "$1")"
  nb="$(sed -E 's/^([0-9]+(\.[0-9]+)*).*/\1/' <<< "$2")"
  sa="${1#"$na"}"
  sb="${2#"$nb"}"
  IFS=. read -ra a <<< "$na"
  IFS=. read -ra b <<< "$nb"
  for ((i = 0; i < ${#a[@]} || i < ${#b[@]}; i++)); do
    local x="${a[i]:-0}" y="${b[i]:-0}"
    ((10#$x > 10#$y)) && return 0
    ((10#$x < 10#$y)) && return 1
  done
  [ -z "$sa" ] && return 0
  [ -z "$sb" ] && return 1
  [[ ! "$sa" < "$sb" ]]
}

# Parses the platform-config input (YAML or JSON) and prints it as compact JSON, "{}" when empty.
# Fails without printing anything when it is not valid YAML, since the parser's error can quote
# credentials.
platform_config_json() {
  if [ -z "$(trim "${PLATFORM_CONFIG:-}")" ]; then
    echo '{}'
    return
  fi
  local json
  json="$(yq -p yaml -o json -I0 '.' <<< "$PLATFORM_CONFIG" 2> /dev/null)" || return 1
  [ -z "$json" ] || [ "$json" = "null" ] && json='{}'
  printf '%s' "$json"
}

INVALID_PLATFORM_CONFIG="platform-config is not valid YAML. Give a mapping keyed by platform, such as 'sonarqube:'."

# Prints the [scan] table of a package's Ballerina.toml as JSON, "null" when it has none or the
# file cannot be read, in which case bal scan reports the problem. $1 is the package directory.
scan_table() {
  local json
  json="$(yq -p toml -o json -I0 '.scan' "$1/Ballerina.toml" 2> /dev/null)" || json=null
  printf '%s' "${json:-null}"
}

# Prints the directory bal scan resolves the relative paths of a Scan.toml against: the folder of
# a local file ($2), and the package ($1) for a remote one ($3 set) or none.
scan_toml_base_dir() {
  if [ -n "$2" ] && [ -z "${3:-}" ]; then
    dirname "$2"
  else
    printf '%s' "$1"
  fi
}

# Resolves a [scan] configPath of package $1: absolute, or relative to the package.
resolve_config_path() {
  if is_absolute_path "$2"; then
    printf '%s' "$(to_unix_path "$2")"
  else
    printf '%s' "$1/$(to_unix_path "$2")"
  fi
}

# bal scan reads Scan.toml from the package root, or from [scan] configPath in Ballerina.toml when
# the table is there. It treats a configPath that is not an existing file as a URL to download,
# and a [scan] table without configPath as an error. find-packages.sh checks each package's
# setting and downloads a remote Scan.toml into the work directory, so the scripts after it read
# and change that copy. It resolves the setting once per package, with scan_config_info, and
# keeps it in units.json for the scripts after it.

# Prints [scan] configPath of a [scan] table given as JSON, empty when it is not set.
config_path_of() {
  jq -r 'if type == "object" and (.configPath | type) == "string" then .configPath else "" end' <<< "$1"
}

# Prints [scan] configPath of package $1, empty when it is not set. Parses Ballerina.toml again, so
# it sees changes made since units.json was written.
scan_config_value() {
  config_path_of "$(scan_table "$1")"
}

# Prints the work-directory copy of a remote Scan.toml, one per URL.
remote_scan_toml_file() {
  printf '%s/remote-scan-toml/%s.toml' "${SCAN_WORK_DIR:?SCAN_WORK_DIR is not set}" \
    "$(printf '%s' "$1" | sha256_of /dev/stdin | cut -c1-16)"
}

# Prints the Scan.toml setting of package $1 as JSON, parsing its Ballerina.toml once:
#   table      whether Ballerina.toml has a [scan] table
#   config     its configPath, empty when it is not set
#   url        the URL the package reads its Scan.toml from, empty when the file is local or there
#              is none
#   scan-toml  the Scan.toml file the scan reads, empty when there is none: the work-directory
#              copy for a remote file
scan_config_info() {
  local pkg="$1" table config url="" file=""
  table="$(scan_table "$pkg")"
  config="$(config_path_of "$table")"
  if [[ "$config" =~ ^[A-Za-z][A-Za-z0-9+.-]*:// ]] && [ ! -f "$(resolve_config_path "$pkg" "$config")" ]; then
    url="$config"
    file="$(remote_scan_toml_file "$url")"
  elif [ -n "$config" ]; then
    file="$(resolve_config_path "$pkg" "$config")"
  elif [ -f "$pkg/Scan.toml" ]; then
    file="$pkg/Scan.toml"
  fi
  jq -nc --arg path "$pkg" --argjson table "$([ "$table" != null ] && echo true || echo false)" \
    --arg config "$config" --arg url "$url" --arg file "$file" \
    '{path: $path, table: $table, config: $config, url: $url, "scan-toml": $file}'
}

# Succeeds when Ballerina.toml $1 has a [workspace] table, with LF or CRLF line endings.
is_workspace_toml() {
  [ -f "$1" ] && grep -Eq '^[[:space:]]*\[workspace\][[:space:]]*(#.*)?'$'\r''?$' "$1"
}

# Prints the directory of the workspace whose Ballerina.toml lists package $1, both relative to the
# repository root, or fails when there is none.
enclosing_workspace() {
  local dir="$1"
  while [ "$dir" != "." ] && [ "$dir" != "/" ]; do
    dir="$(dirname "$dir")"
    is_workspace_toml "$dir/Ballerina.toml" \
      && yq -p toml -o json -I0 '.workspace.packages // []' "$dir/Ballerina.toml" 2> /dev/null \
        | jq -e -L "$(dirname "${BASH_SOURCE[0]}")" --arg ws "$dir" --arg p "$1" 'include "common";
            any(.[]; join_path($ws; tostring | sub("^\\./"; "") | sub("/+$"; "")) == $p)' > /dev/null \
      && { printf '%s' "$dir"; return 0; }
  done
  return 1
}

# Sets SCAN_PKG, SCAN_CONFIG, SCAN_URL and SCAN_TOML from the scan_config_info JSON in $1.
read_scan_config() {
  { IFS= read -r SCAN_PKG; IFS= read -r SCAN_CONFIG; IFS= read -r SCAN_URL; IFS= read -r SCAN_TOML; } \
    < <(jq -r '.path // "", .config // "", .url // "", ."scan-toml" // ""' <<< "$1")
}

# Prints the scan_config_info of package $2 kept in unit $1 of units.json, {} when there is none.
unit_scan_config() {
  jq -c --arg p "$2" '[."scan-config" // [] | .[] | select(.path == $p)] | first // {}' <<< "$1"
}

# Prints a Ballerina.toml ($1) with the configPath of its [scan] table set to $2. Only a
# 'configPath = ...' line directly under [scan] is changed, so callers check the result.
with_config_path() {
  awk -v path="$2" '
    /^[[:space:]]*\[/ { inscan = ($0 ~ /^[[:space:]]*\[[[:space:]]*scan[[:space:]]*\][[:space:]]*(#.*)?\r?$/) }
    inscan && /^[[:space:]]*configPath[[:space:]]*=/ { print "configPath = \"" path "\""; next }
    { print }
  ' "$1"
}

# Prints the [[platform]] entries of a Scan.toml file as a JSON array.
scan_toml_platforms() {
  local json
  json="$(yq -p toml -o json -I0 '.platform // []' "$1" 2> /dev/null)" || return 1
  printf '%s' "$json"
}

# Reads a key from a Java properties file. Handles '=', ':' and whitespace separators, keys without
# a value, continued lines and escapes, and trims the value as SonarScanner does. The C locale makes
# awk write the UTF-8 bytes of a \uXXXX escape.
read_property() {
  local file="$1" key="$2"
  [ -f "$file" ] || return 0
  LC_ALL=C awk -v key="$key" '
    function utf8(code) {
      if (code < 128) return sprintf("%c", code)
      if (code < 2048) return sprintf("%c%c", 192 + int(code / 64), 128 + code % 64)
      if (code < 65536) return sprintf("%c%c%c", 224 + int(code / 4096), 128 + int(code / 64) % 64, 128 + code % 64)
      return sprintf("%c%c%c%c", 240 + int(code / 262144), 128 + int(code / 4096) % 64, 128 + int(code / 64) % 64, 128 + code % 64)
    }
    function hex4(text,   code, i) {
      code = 0
      for (i = 1; i <= 4; i++) code = code * 16 + index("0123456789abcdef", tolower(substr(text, i, 1))) - 1
      return code
    }
    function unescape(text,   out, at, char, code) {
      while ((at = index(text, "\\")) > 0) {
        out = out substr(text, 1, at - 1)
        char = substr(text, at + 1, 1)
        text = substr(text, at + 2)
        if (char == "u" && text ~ /^[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]/) {
          code = hex4(text)
          # A character beyond U+FFFF is written as a surrogate pair.
          if (text ~ /^[Dd][89ABab][0-9A-Fa-f][0-9A-Fa-f]\\u[Dd][C-Fc-f][0-9A-Fa-f][0-9A-Fa-f]/) {
            code = 65536 + (code - 55296) * 1024 + hex4(substr(text, 7)) - 56320
            text = substr(text, 7)
          }
          char = utf8(code)
          text = substr(text, 5)
        } else if (char == "t") char = "\t"
        else if (char == "n") char = "\n"
        else if (char == "r") char = "\r"
        else if (char == "f") char = "\f"
        out = out char
      }
      return out text
    }
    function parse(line) {
      sub(/^[ \t\f]+/, "", line)
      # The key ends at the first separator that is not escaped.
      match(line, /^([^\\ \t\f=:]|\\.)*/)
      if (unescape(substr(line, 1, RLENGTH)) != key) return
      value = substr(line, RLENGTH + 1)
      sub(/^[ \t\f]*[=:]?[ \t\f]*/, "", value)
      value = unescape(value)
      gsub(/^[\001-\040]+|[\001-\040]+$/, "", value)
    }
    { sub(/\r$/, "") }
    !continued && /^[ \t]*[#!]/ { next }
    {
      line = $0
      if (continued) { sub(/^[ \t]+/, "", line); line = held line }
      # An odd number of backslashes at the end continues the line.
      continued = match(line, /\\+$/) && RLENGTH % 2 == 1
      if (continued) { held = substr(line, 1, length(line) - 1); next }
      parse(line)
    }
    END { if (continued) parse(held); if (value != "") print value }
  ' "$file"
}

# Converts a path to the form the runner's native programs, such as bal and Java, read. On Windows
# runners that is C:/..., which TOML and JSON strings take without escaping.
to_native_path() {
  if [ -n "$1" ] && command -v cygpath > /dev/null 2>&1; then
    cygpath -m "$1"
  else
    printf '%s' "$1"
  fi
}

# Succeeds when a path is absolute, on any runner.
is_absolute_path() {
  [[ "$1" = /* || "$1" =~ ^[A-Za-z]:[/\\] ]]
}

# Prints the SHA-256 of a file.
sha256_of() {
  if command -v sha256sum > /dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

# Downloads an https URL to a file, which is left untouched when the download fails. Further
# arguments go to curl.
download() {
  local url="$1" out="$2" tmp
  shift 2
  tmp="$(mktemp "$out.XXXXXX")"
  if curl "${CURL_OPTS[@]}" "$@" -o "$tmp" "$url"; then
    mv "$tmp" "$out"
  else
    rm -f "$tmp"
    return 1
  fi
}

# Cache shared by every run of the action in a job, so tools are downloaded only once.
tool_cache_dir() {
  local dir
  dir="$(to_unix_path "${RUNNER_TEMP:-${TMPDIR:-/tmp}}")/scan-ballerina-tools"
  mkdir -p "$dir"
  printf '%s' "$dir"
}

# Prints a Scan.toml without its sonarqube [[platform]] entry and the entry's sub-tables, keeping
# the rest byte for byte. Other forms are missed, so callers check with scan_toml_platforms.
drop_sonarqube_platform() {
  awk '
    function flush() { if (!drop) printf "%s", buf; buf = ""; drop = 0; inplat = 0 }
    /^[[:space:]]*\[/ {
      if ($0 ~ /^[[:space:]]*\[\[[[:space:]]*platform[[:space:]]*\]\]/) {
        if (inplat) flush()
        inplat = 1; insub = 0
      } else if ($0 ~ /^[[:space:]]*\[\[?[[:space:]]*platform[[:space:]]*\./) {
        inplat = 1
        insub = 1
      } else if (inplat) {
        flush()
      }
    }
    inplat {
      buf = buf $0 "\n"
      if (!insub && $0 ~ /^[[:space:]]*name[[:space:]]*=[[:space:]]*["\047]sonarqube["\047]/) drop = 1
      next
    }
    { print }
    END { if (inplat) flush() }
  '
}

# Succeeds when Scan.toml $1, with its sonarqube [[platform]] entry dropped and the entry the
# SonarQube scan appends added, is valid TOML with exactly one sonarqube entry, as use_plugin in
# scan.sh writes it. It cannot be for a platform array of inline tables, whatever its entries, or a
# multi-line string in the entry that holds a line starting with "[".
sonarqube_entry_replaceable() {
  local left
  ! inline_platform_array "$1" || return 1
  left="$( { drop_sonarqube_platform < "$1"; printf '\n[[platform]]\nname = "sonarqube"\npath = "plugin.jar"\n'; } \
    | yq -p toml -o json -I0 '[.platform // [] | .[] | select(.name == "sonarqube")] | length' 2> /dev/null | tr -d '\r')" || return 1
  [ "$left" = 1 ]
}

# Succeeds when Scan.toml $1 sets platform as a top-level key, such as an array of inline tables,
# which a [[platform]] table cannot be appended to.
inline_platform_array() {
  awk '/^[[:space:]]*\[/ { exit } /^[[:space:]]*("platform"|\047platform\047|platform)[[:space:]]*=/ { found = 1; exit } END { exit !found }' "$1"
}

# Kept in the git directory so a later run can restore files a stopped run left changed, while git
# status and git clean ignore it. Falls back to the work directory outside a git repository.
journal_dir() {
  local dir
  # --absolute-git-dir is the git directory of the worktree, and works with git 2.13 or later.
  if dir="$(git -C "$(workspace_root)" rev-parse --absolute-git-dir 2> /dev/null)" && [ -n "$dir" ]; then
    dir="${dir%$'\r'}/scan-ballerina"
  else
    dir="${SCAN_WORK_DIR:?SCAN_WORK_DIR is not set}/journal"
  fi
  to_unix_path "$dir"
}

JOURNAL=""
journal_init() {
  JOURNAL="$(journal_dir)"
  mkdir -p "$JOURNAL"
  touch "$JOURNAL/manifest.tsv"
}

# Keeps path $1 as it is now until restore_files runs: an existing file is copied to the journal
# and copied back byte for byte, and a path that does not exist yet is deleted. An existing
# directory is left as it is. $2 is the SHA-256 of what the action is about to write to the path,
# empty when another program writes it, such as SonarScanner.
protect() {
  local path="$1" written="${2:-}" backup=""
  [ -d "$path" ] && return 0
  if [ -e "$path" ]; then
    backup="$(mktemp "$JOURNAL/backup.XXXXXX")"
    cp "$path" "$backup"
  fi
  # Empty fields are written as "-", since read joins consecutive tabs.
  printf '%s\t%s\t%s\n' "$path" "${backup:--}" "${written:--}" >> "$JOURNAL/manifest.tsv"
}

# Reads one journal line into original, backup and written, with "-" read back as empty.
read_journal_line() {
  IFS=$'\t' read -r original backup written || return 1
  [ "$backup" != - ] || backup=""
  [ "$written" != - ] || written=""
}

# Restores every path in the journal of this run.
restore_files() {
  local original backup written
  [ -n "$JOURNAL" ] && [ -f "$JOURNAL/manifest.tsv" ] || return 0
  while read_journal_line; do
    [ -n "$original" ] || continue
    if [ -n "$backup" ]; then
      cp "$backup" "$original" && rm -f "$backup"
    else
      rm -rf "$original"
    fi
  done < "$JOURNAL/manifest.tsv"
  : > "$JOURNAL/manifest.tsv"
}

# Restores the files an earlier run left changed because it stopped before restoring them. A file
# the action wrote is restored only while it still holds what the action wrote, so a change made
# since, such as by a checkout, is kept. Paths are relative to the repository root.
recover_files() {
  local journal original backup written current
  journal="$(journal_dir)"
  [ -s "$journal/manifest.tsv" ] || return 0
  log_warning "An earlier run of the action stopped before it restored the files it changed during a scan, for example because it was cancelled. Restoring them now."
  while read_journal_line; do
    [ -n "$original" ] || continue
    current=""
    [ -f "$original" ] && current="$(sha256_of "$original")"
    if [ -n "$written" ] && [ "$current" != "$written" ]; then
      # Either the change never happened, or the file changed again since.
      if [ -n "$current" ] && [ -n "$backup" ] && [ -f "$backup" ] && [ "$current" = "$(sha256_of "$backup")" ]; then
        continue
      fi
      [ -z "$current" ] && [ -z "$backup" ] && continue
      log_warning "Left '$original' as it is, since it changed after the earlier run changed it."
    elif [ -n "$backup" ] && [ -f "$backup" ]; then
      cp "$backup" "$original"
      echo "Restored $original"
    elif [ -z "$backup" ] && [ -e "$original" ]; then
      rm -rf "$original"
      echo "Deleted $original, which the earlier run created"
    fi
  done < "$journal/manifest.tsv"
  rm -rf "$journal"
}
