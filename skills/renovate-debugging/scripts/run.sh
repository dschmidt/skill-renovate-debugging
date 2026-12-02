#!/usr/bin/env bash
#
# run.sh — Run Renovate locally via Docker and produce a filtered summary.
#
# Usage: run.sh [LOG_LEVEL] [--full] [-e KEY=VALUE ...]
#   LOG_LEVEL: debug (default), info, warn
#   --full:    Print raw output instead of filtered summary
#   -e KEY=VALUE: Extra env vars forwarded to Docker (repeatable)
#
set -euo pipefail

LOG_LEVEL="debug"
FULL_OUTPUT=false
EXTRA_ENV=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --full) FULL_OUTPUT=true; shift ;;
    -e) [[ $# -ge 2 ]] || { echo "Error: -e requires a KEY=VALUE argument"; exit 1; }; EXTRA_ENV+=("-e" "$2"); shift 2 ;;
    debug|info|warn) LOG_LEVEL="$1"; shift ;;
    *) echo "Unknown argument: $1"; exit 1 ;;
  esac
done

LOGFILE="/tmp/renovate-output.log"

# --- Preflight checks ---

if ! docker info > /dev/null 2>&1; then
  echo "ERROR: Docker is not running or not accessible."
  echo "Start Docker and try again."
  exit 1
fi

if ! git rev-parse --show-toplevel > /dev/null 2>&1; then
  echo "ERROR: Not inside a git repository."
  exit 1
fi

REPO_ROOT="$(git rev-parse --show-toplevel)"

# Check for Renovate config
CONFIG_FOUND=false
for f in renovate.json renovate.json5 .renovaterc .renovaterc.json; do
  if [ -f "$REPO_ROOT/$f" ]; then
    CONFIG_FOUND=true
    echo "Config: $f"
    break
  fi
done

if [ "$CONFIG_FOUND" = false ]; then
  # Check package.json for renovate key
  if [ -f "$REPO_ROOT/package.json" ] && grep -q '"renovate"' "$REPO_ROOT/package.json" 2>/dev/null; then
    CONFIG_FOUND=true
    echo "Config: package.json (renovate key)"
  fi
fi

if [ "$CONFIG_FOUND" = false ]; then
  echo "WARNING: No Renovate config file found. Renovate will use default settings."
fi

# --- Prepare cache ---
# The container runs as the calling user (see --user below), so the cache it
# writes belongs to that user and can be removed with a plain rm -rf.
mkdir -p /tmp/renovate-cache/containerbase

if [ ! -w /tmp/renovate-cache ] || find /tmp/renovate-cache ! -user "$(id -u)" -print -quit 2>/dev/null | grep -q .; then
  echo "ERROR: /tmp/renovate-cache holds files of another user, from a run as the"
  echo "container's own user. Remove them once, through Docker:"
  echo "  docker run --rm -v /tmp/renovate-cache:/c alpine rm -rf /c/containerbase /c/renovate"
  exit 1
fi

# --- Run Renovate ---
echo ""
echo "Running Renovate (log level: $LOG_LEVEL)..."
echo "Repository: $REPO_ROOT"
echo ""

# --user: the image runs as any uid in group 0 (its directories are writable by
# the group). Without it the container writes the mounted cache as uid 12021,
# which on Linux (unlike Docker Desktop) cannot create directories in a cache
# owned by the calling user (EACCES), and leaves files the user cannot delete.
# set +e: a failed run still gets its summary; the exit code is passed on.
set +e
docker run --rm \
  --user "$(id -u):0" \
  -v "$REPO_ROOT:/usr/src/app" \
  -v "/tmp/renovate-cache:/tmp/renovate/cache" \
  -e LOG_LEVEL="$LOG_LEVEL" \
  "${EXTRA_ENV[@]+"${EXTRA_ENV[@]}"}" \
  renovate/renovate:latest \
  --platform=local \
  > "$LOGFILE" 2>&1
DOCKER_EXIT=$?
set -e
echo "Done. (exit code: $DOCKER_EXIT)"

if [ "$FULL_OUTPUT" = true ]; then
  cat "$LOGFILE"
  echo ""
  echo "Full output above. Log saved to: $LOGFILE"
  exit $DOCKER_EXIT
fi

# --- Filter and summarize ---
echo ""
echo "============================================"
echo "  RENOVATE TEST SUMMARY"
echo "============================================"
echo ""

# Extract the packageFiles JSON once for reuse
PKGFILES_JSON=$(awk '/^DEBUG: packageFiles with updates/{found=1; next} found && /^[A-Z]/{exit} found{sub(/^       "config": /, ""); print}' "$LOGFILE")

# Config validation
echo "--- Config Validation ---"
# Messages about the configuration itself. A bare "invalid" also matches the
# skipReason of a dependency (invalid-value, invalid-version), which is not a
# configuration problem.
CONFIG_PATTERN="config-validation|config validation|invalid configuration|configuration (error|warning)|Config error"
if grep -qiE "$CONFIG_PATTERN" "$LOGFILE"; then
  grep -iE "$CONFIG_PATTERN" "$LOGFILE" | head -20
else
  echo "No config validation errors found."
fi
echo ""

# Managers detected
echo "--- Managers & Dependencies ---"
MANAGERS=$(echo "$PKGFILES_JSON" | jq -r 'to_entries[] | "\(.key)\t\(.value | length)\t\(.value | [.[].deps | length] | add)\t\(.value | [.[].deps[] | select(.updates | length > 0)] | length)"' 2>/dev/null)
if [ -n "$MANAGERS" ]; then
  printf "%-20s %-12s %-12s %s\n" "MANAGER" "FILES" "DEPS" "UPDATES"
  echo "$MANAGERS" | while IFS=$'\t' read -r mgr files deps updates; do
    printf "%-20s %-12s %-12s %s\n" "$mgr" "$files" "$deps" "$updates"
  done
else
  echo "No managers detected."
fi
echo ""

# Proposed updates — extract dep name, current version, new version, branch
echo "--- Proposed Updates ---"
UPDATES=$(echo "$PKGFILES_JSON" | jq -r 'to_entries[] | .value[] | .deps[] | select(.updates | length > 0) | . as $dep | .updates[] | [$dep.depName, ($dep.currentVersion // $dep.currentValue), (.newVersion // .newValue), .branchName] | @tsv' 2>/dev/null \
  | sort -u)
if [ -n "$UPDATES" ]; then
  printf "%-40s %-15s %-15s %s\n" "DEPENDENCY" "CURRENT" "NEW" "BRANCH"
  echo "$UPDATES" | while IFS=$'\t' read -r dep current new branch; do
    printf "%-40s %-15s %-15s %s\n" "$dep" "$current" "$new" "$branch"
  done
else
  echo "No updates proposed."
fi
echo ""

# Warnings
# Renovate's text log starts each entry with its level, padded to six
# characters: " WARN:", "ERROR:", "FATAL:".
echo "--- Warnings ---"
WARN_COUNT=$(grep -cE '^ ?WARN:' "$LOGFILE" 2>/dev/null || true)
WARN_COUNT=${WARN_COUNT:-0}
echo "Total warnings: $WARN_COUNT"
if [ "$WARN_COUNT" -gt 0 ]; then
  grep -E '^ ?WARN:' "$LOGFILE" 2>/dev/null | head -15
fi
echo ""

# Errors
echo "--- Errors ---"
ERROR_COUNT=$(grep -cE '^(ERROR|FATAL):' "$LOGFILE" 2>/dev/null || true)
ERROR_COUNT=${ERROR_COUNT:-0}
echo "Total errors: $ERROR_COUNT"
if [ "$ERROR_COUNT" -gt 0 ]; then
  grep -E '^(ERROR|FATAL):' "$LOGFILE" 2>/dev/null | head -15
fi
echo ""

# Custom managers
echo "--- Custom/Regex Managers ---"
if grep -qE "(customManagers|regexManagers|Custom manager)" "$LOGFILE" 2>/dev/null; then
  grep -E "(customManagers|regexManagers|Custom manager)" "$LOGFILE" 2>/dev/null | head -10
else
  echo "No custom managers detected."
fi
echo ""

echo "============================================"
echo "Full log: $LOGFILE ($(wc -l < "$LOGFILE") lines)"
echo "============================================"

exit $DOCKER_EXIT
