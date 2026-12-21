#!/usr/bin/env bash
# Step 2: finds the packages and workspaces to scan.
#
# Each entry in SCAN_PATHS is a package or a directory searched for Ballerina.toml, skipping
# target, build and .git. A workspace is scanned as one unit from its root, so its member
# packages are not scanned again on their own. Units matching EXCLUDE_PATHS are dropped; a member
# of a scanned workspace that matches is still scanned, with a warning. Each
# package's remote Scan.toml is downloaded to the work directory, and a package whose Scan.toml
# settings cannot be used fails the step. Files that an earlier
# run left changed, because it stopped before restoring them, are restored first.
#
# Inputs (environment): SCAN_WORK_DIR, SCAN_PATHS, EXCLUDE_PATHS, SONARQUBE, CATEGORY.
# Writes: $SCAN_WORK_DIR/units.json, a list of {path, kind, members}, with paths relative to
# the repository root.
# Outputs: count (units to scan).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"

WORK="${SCAN_WORK_DIR:?SCAN_WORK_DIR is not set}"
ROOT="$(workspace_root)"
cd "$ROOT"

# Before any Ballerina.toml or Scan.toml is read, so that none still holds a change of an earlier
# run that was stopped before it restored it.
recover_files

FOUND=()
while IFS= read -r p; do
  while IFS= read -r toml; do
    FOUND+=("$(repo_relative_dir "$(dirname "$toml")")")
  # A target or build directory is pruned only when it is not itself a package.
  done < <(find "$p" -mindepth 1 \( -name .git -o \( -name target -o -name build \) -type d \
    ! -exec sh -c 'test -f "$1/Ballerina.toml"' sh {} \; \) -prune -o -name Ballerina.toml -type f -print)
done < <(split_list "${SCAN_PATHS:-.}")

UNITS='[]'
if [ "${#FOUND[@]}" -gt 0 ]; then
  # One unit per line, collected into the list by a single jq call.
  UNITS="$(while IFS= read -r dir; do
    if is_workspace_toml "$dir/Ballerina.toml"; then
      MEMBERS="$(yq -p toml -o json -I0 '.workspace.packages // []' "$dir/Ballerina.toml" 2> /dev/null || echo '[]')"
      jq -nc --arg path "$dir" --argjson members "$MEMBERS" \
        '{path: $path, kind: "workspace", members: [$members[] | tostring | sub("^\\./"; "") | sub("/+$"; "")]}'
    else
      jq -nc --arg path "$dir" '{path: $path, kind: "package", members: []}'
    fi
  done < <(printf '%s\n' "${FOUND[@]}" | sort -u) | jq -sc '.')"
fi

EXCLUDES="$(split_list "${EXCLUDE_PATHS:-}" | jq -R . | jq -sc .)"
# bal scan cannot leave a member out of a workspace scan, so exclude-paths drops only its findings.
# A workspace whose members are all excluded is excluded itself.
# A glob such as ws/billing/**, ws/billing/* or ws/billing/?* covers everything in the member without
# matching its directory, so it counts when its last segment matches every name, only "*" with at
# most one "?", and the part before that segment matches the directory.
WS_EXCLUDES="$(jq -c -L "$SCRIPT_DIR" --argjson excludes "$EXCLUDES" 'include "common";
  def member_excluded: excluded($excludes)
    or excluded([$excludes[] | sub("/+$"; "") | select(test("/(\\*+|\\*+\\?\\**|\\**\\?\\*+)$"))
      | sub("/(\\*+|\\*+\\?\\**|\\**\\?\\*+)$"; "")]);
  [.[] | select(.kind == "workspace" and (.path | excluded($excludes) | not))
    | .path as $ws | [.members[] | join_path($ws; .)] as $members
    | {path: $ws, all: (($members | length) > 0 and all($members[]; member_excluded)),
       excluded: [$members[] | select(member_excluded)]}]' <<< "$UNITS")"
while IFS= read -r ws; do
  log_notice "Every member of the workspace '$ws' matches exclude-paths, so the workspace is not scanned."
done < <(jq -r '.[] | select(.all) | .path' <<< "$WS_EXCLUDES")
while IFS=$'\t' read -r ws member; do
  message="'$member' matches exclude-paths, but it is a member of the workspace '$ws', which is scanned as a whole. It is still built and scanned, so its errors still fail the scan; its findings are left out of the SARIF file, the platforms that read it and the gate."
  [ "${SONARQUBE:-false}" != true ] \
    || message="$message Its findings are still uploaded to SonarQube, which receives the whole workspace. To leave it out of SonarQube, give the other members in paths instead of the workspace."
  log_warning "$message"
done < <(jq -r '.[] | select(.all | not) | .path as $ws | .excluded[] | [$ws, .] | @tsv' <<< "$WS_EXCLUDES")
UNITS="$(jq -c -L "$SCRIPT_DIR" --argjson excludes "$EXCLUDES" --argjson ws "$WS_EXCLUDES" '
  include "common";
  ([.[] | select(.kind == "workspace") | .path as $ws | .members[] | join_path($ws; .)]) as $covered
  | [$ws[] | select(.all) | .path] as $emptied
  | map(select(
      (.kind == "workspace" or (.path | IN($covered[]) | not))
      and (.path | excluded($excludes) | not)
      and (.path | IN($emptied[]) | not)))
' <<< "$UNITS")"

# A path given in paths that is in a member of a scanned workspace adds nothing on its own.
PATH_DIRS="$(while IFS= read -r p; do repo_relative_dir "$p"; echo; done < <(split_list "${SCAN_PATHS:-.}") | jq -R . | jq -sc .)"
while IFS=$'\t' read -r p member ws; do
  where="'$p', a member"
  [ "$p" = "$member" ] || where="'$p', which is in '$member', a member"
  log_notice "paths has $where of the workspace '$ws'. The workspace is scanned as a whole, with the platforms of its own Scan.toml."
done < <(jq -r -L "$SCRIPT_DIR" --argjson paths "$PATH_DIRS" 'include "common";
  .[] | select(.kind == "workspace") | .path as $ws | .members[] | join_path($ws; .) as $m
    | $paths[] | select(. == $m or startswith($m + "/")) | [., $m, $ws] | @tsv' <<< "$UNITS")

COUNT="$(jq 'length' <<< "$UNITS")"

if [ "$COUNT" -eq 0 ]; then
  log_warning "No Ballerina package was found in paths '$(split_list "${SCAN_PATHS:-.}" | paste -sd, -)'. Nothing was scanned."
else
  echo "Found $COUNT package(s) to scan:"
  jq -r '.[] | "  \(.path)\(if .kind == "workspace" then " (workspace)" else "" end)"' <<< "$UNITS"
fi

# Prints why the Scan.toml settings of a package cannot be used, or nothing when they can. $1 is
# its scan_config_info. A remote Scan.toml is downloaded into the work directory, since the action
# changes the file during a scan: scan.sh points configPath to a changed copy for each scan.
scan_config_problem() {
  local pkg config url file probe
  [ "$(jq -r '.table' <<< "$1")" = true ] || return 0
  read_scan_config "$1"
  pkg="$SCAN_PKG" config="$SCAN_CONFIG" url="$SCAN_URL"
  if [ -z "$config" ]; then
    echo "Package '$pkg' has a [scan] table in Ballerina.toml without configPath, which bal scan rejects. Set configPath to its Scan.toml file, or remove the table to use the package's Scan.toml."
  elif [ -z "$url" ]; then
    [ -f "$(resolve_config_path "$pkg" "$config")" ] \
      || echo "Package '$pkg' sets [scan] configPath in Ballerina.toml to '$config', which is not an existing file. Give a path relative to the package, or an https URL."
  elif ! [[ "$url" =~ ^https:// ]]; then
    # The scan tool loads the JAR of each [[platform]] entry, so the file must not be changed in transit.
    echo "Package '$pkg' reads its Scan.toml from '$url'. Use an https URL, since the scan tool loads the platform plugins the file names."
  else
    # The scan uses this configPath line, so check now that it can be changed.
    probe="$(with_config_path "$pkg/Ballerina.toml" /scan-ballerina/Scan.toml | yq -p toml -o json -I0 '.scan.configPath // ""' 2> /dev/null | tr -d '\r' || true)"
    if [ "$probe" != '"/scan-ballerina/Scan.toml"' ]; then
      echo "Package '$pkg' sets [scan] configPath in Ballerina.toml in a form the action cannot change. Write it as a configPath = \"...\" line under a [scan] table."
      return 0
    fi
    file="$(remote_scan_toml_file "$url")"
    if [ ! -f "$file" ]; then
      mkdir -p "$(dirname "$file")"
      if ! curl "${CURL_OPTS[@]}" -o "$file" "$url"; then
        rm -f "$file"
        echo "Package '$pkg': could not download its Scan.toml from '$url' ([scan] configPath in Ballerina.toml)."
        return 0
      fi
      echo "Downloaded the Scan.toml of '$pkg' from $url" >&2
    fi
    yq -p toml -o json '.' "$file" > /dev/null 2>&1 \
      || echo "Package '$pkg': the Scan.toml at '$url' is not valid TOML."
  fi
}

# Each package, including each workspace member, needs Scan.toml settings the action can use,
# whatever platforms are selected, since a scan fails without them. Checked before the tools are
# downloaded. bal scan itself fails a package whose dependencies are not locked in Dependencies.toml.
PROBLEMS=()
# The scan_config_info of each enclosing workspace, by directory, and the workspace Scan.toml of
# each package without its own.
WS_INFOS='{}'
PKG_WS='{}'
# A workspace unit lists the workspace itself before its members: its Scan.toml holds the platforms
# of a workspace scan.
INFOS="$(while IFS= read -r pkg; do
  [ -d "$pkg" ] || continue
  scan_config_info "$pkg"
done < <(jq -r -L "$SCRIPT_DIR" 'include "common";
  .[] | if .kind == "workspace" then .path, (.path as $ws | .members[] | join_path($ws; .)) else .path end' <<< "$UNITS") \
  | jq -sc '.')"
WS_UNITS="$(jq -c '[.[] | select(.kind == "workspace") | .path]' <<< "$UNITS")"
# The workspace of each member of a workspace unit, so only packages scanned on their own need
# enclosing_workspace to walk up their ancestors.
MEMBER_WS="$(jq -c -L "$SCRIPT_DIR" 'include "common";
  [.[] | select(.kind == "workspace") | .path as $ws | .members[] | {key: join_path($ws; .), value: $ws}]
  | from_entries' <<< "$UNITS")"
while IFS= read -r info; do
  problem="$(scan_config_problem "$info")"
  [ -z "$problem" ] || PROBLEMS+=("$problem")
  read_scan_config "$info"
  if jq -e --arg p "$SCAN_PKG" 'index($p) != null' <<< "$WS_UNITS" > /dev/null; then
    WS_INFOS="$(jq -c --arg w "$SCAN_PKG" --argjson i "$info" '. + {($w): $i}' <<< "$WS_INFOS")"
    continue
  fi
  # bal scan reads the workspace Scan.toml for a member without its own. The SonarQube scan writes
  # one for such a member, so it starts from the workspace's to keep its settings.
  [ -n "$SCAN_TOML" ] && continue
  ws="$(jq -r --arg p "$SCAN_PKG" '.[$p] // ""' <<< "$MEMBER_WS")"
  if [ -n "$ws" ] || ws="$(enclosing_workspace "$SCAN_PKG")"; then
    if ! jq -e --arg w "$ws" 'has($w)' <<< "$WS_INFOS" > /dev/null; then
      ws_info="$(scan_config_info "$ws")"
      problem="$(scan_config_problem "$ws_info")"
      [ -z "$problem" ] || PROBLEMS+=("$problem")
      WS_INFOS="$(jq -c --arg w "$ws" --argjson i "$ws_info" '. + {($w): $i}' <<< "$WS_INFOS")"
    fi
    PKG_WS="$(jq -c --arg p "$SCAN_PKG" --arg w "$ws" --argjson infos "$WS_INFOS" \
      '. + (if $infos[$w]."scan-toml" != "" then {($p): $infos[$w]."scan-toml"} else {} end)' <<< "$PKG_WS")"
  fi
done < <(jq -c '.[]' <<< "$INFOS")
INFOS="$(jq -c --argjson ws "$PKG_WS" \
  'map(if $ws[.path] then . + {"workspace-scan-toml": $ws[.path]} else . end)' <<< "$INFOS")"
if [ "${#PROBLEMS[@]}" -gt 0 ]; then
  for p in "${PROBLEMS[@]}"; do log_error "$p"; done
  exit 1
fi

# Each unit keeps the Scan.toml settings of its packages, so the later steps need not parse
# Ballerina.toml again.
jq -L "$SCRIPT_DIR" --argjson infos "$INFOS" 'include "common";
  map(. as $u
    | (if .kind == "workspace" then [.path, (.members[] | join_path($u.path; .))] else [.path] end) as $pkgs
    | . + {"scan-config": [$infos[] | select(.path | IN($pkgs[]))]})' <<< "$UNITS" > "$WORK/units.json"

set_output count "$COUNT"
