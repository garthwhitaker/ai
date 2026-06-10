#!/usr/bin/env bash
# =============================================================================
# run-all-upgrades.sh
# Maps Jira story keys to local repo paths and runs batch-upgrader.sh for each,
# with up to MAX_PARALLEL concurrent executions.
#
# Usage:
#   ./run-all-upgrades.sh
#
# Optional environment variables:
#   UPGRADER_LOG_DIR    - Directory for per-ticket logs (default: /tmp/batch-upgrader-logs)
#   UPGRADER_ENV_FILE   - Path to .env file to source (default: .env next to this script)
#   UPGRADER_DRY_RUN    - Set to "true" to print the plan without executing
#   MAX_PARALLEL        - Max concurrent upgrades (default: 3)
#
# Edit the manifest section below to map your Epic's stories to local repo paths.
# =============================================================================

set -euo pipefail

# ── Colour helpers ─────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; DIM='\033[2m'; RESET='\033[0m'

info()    { echo -e "${CYAN}[INFO]${RESET}  $*"; }
success() { echo -e "${GREEN}[PASS]${RESET}  $*"; }
warn()    { echo -e "${YELLOW}[SKIP]${RESET}  $*"; }
error()   { echo -e "${RED}[FAIL]${RESET}  $*"; }
header()  { echo -e "\n${BOLD}$*${RESET}"; }
dim()     { echo -e "${DIM}$*${RESET}"; }

# ── Locate batch-upgrader.sh ───────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UPGRADER="$SCRIPT_DIR/batch-upgrader.sh"

if [[ ! -f "$UPGRADER" ]]; then
  echo -e "${RED}[ERROR]${RESET} batch-upgrader.sh not found at: $UPGRADER" >&2
  exit 1
fi
chmod +x "$UPGRADER"

# ── Optional: source a .env file ──────────────────────────────────────────────
UPGRADER_ENV_FILE="${UPGRADER_ENV_FILE:-$SCRIPT_DIR/.env}"
if [[ -f "$UPGRADER_ENV_FILE" ]]; then
  info "Sourcing environment from: $UPGRADER_ENV_FILE"
  set -a && source "$UPGRADER_ENV_FILE" && set +a
fi

# ── Configuration ──────────────────────────────────────────────────────────────
MAX_PARALLEL="${MAX_PARALLEL:-3}"
DRY_RUN="${UPGRADER_DRY_RUN:-false}"
LOG_DIR="${UPGRADER_LOG_DIR:-/tmp/batch-upgrader-logs}"
SUMMARY_LOG="${LOG_DIR}/run-all-$(date +%Y%m%d%H%M%S).log"
mkdir -p "$LOG_DIR"

# ── Result tracking (via temp files to survive subshells) ──────────────────────
RESULTS_DIR="$(mktemp -d)"
trap 'rm -rf "$RESULTS_DIR"' EXIT

# =============================================================================
# ── UPGRADE MANIFEST ──────────────────────────────────────────────────────────
# Format: add_upgrade "JIRA-KEY" "/absolute/path/to/repo"
# Tickets are processed in declaration order, up to MAX_PARALLEL at a time.
# =============================================================================
declare -a UPGRADE_ORDER=()
declare -A UPGRADES=()

add_upgrade() {
  local key="$1" dir="$2"
  UPGRADES["$key"]="$dir"
  UPGRADE_ORDER+=("$key")
}

# ── ADD YOUR EPIC'S STORIES HERE ──────────────────────────────────────────────
add_upgrade "PROJ-101" "/repos/service-auth"
add_upgrade "PROJ-102" "/repos/service-payments"
add_upgrade "PROJ-103" "/repos/service-notifications"
add_upgrade "PROJ-104" "/repos/service-reporting"
# add_upgrade "PROJ-105" "/repos/service-gateway"
# =============================================================================

TOTAL="${#UPGRADE_ORDER[@]}"

# ── Print run plan ─────────────────────────────────────────────────────────────
header "=============================================="
header "  Batch Upgrade Runner"
echo   "  Total tickets : $TOTAL"
echo   "  Max parallel  : $MAX_PARALLEL"
echo   "  Log directory : $LOG_DIR"
echo   "  Summary log   : $SUMMARY_LOG"
[[ "$DRY_RUN" == "true" ]] && echo -e "  ${YELLOW}DRY RUN MODE — no changes will be made${RESET}"
header "=============================================="
echo ""

for KEY in "${UPGRADE_ORDER[@]}"; do
  dim "  $KEY  →  ${UPGRADES[$KEY]}"
done
echo ""

if [[ "$DRY_RUN" == "true" ]]; then
  info "Dry run complete. Unset UPGRADER_DRY_RUN to execute."
  exit 0
fi

# ── Worker function (runs in background) ───────────────────────────────────────
run_upgrade() {
  local JIRA_KEY="$1"
  local TARGET_DIR="$2"
  local RESULT_FILE="$RESULTS_DIR/${JIRA_KEY}.result"
  local START_TIME
  START_TIME="$(date +%s)"

  if "$UPGRADER" "$JIRA_KEY" "$TARGET_DIR" \
      >> "${LOG_DIR}/${JIRA_KEY}-runner.log" 2>&1; then
    local ELAPSED=$(( $(date +%s) - START_TIME ))
    echo "SUCCESS|${ELAPSED}" > "$RESULT_FILE"
  else
    local EC=$?
    local ELAPSED=$(( $(date +%s) - START_TIME ))
    if [[ $EC -eq 2 || $EC -eq 3 ]]; then
      echo "SKIPPED|${ELAPSED}" > "$RESULT_FILE"
    else
      echo "FAILED|${ELAPSED}" > "$RESULT_FILE"
    fi
  fi
}

# ── Parallel execution with concurrency cap ────────────────────────────────────
info "Starting parallel execution (max $MAX_PARALLEL concurrent)..."
echo ""

declare -a PIDS=()
declare -a PID_KEYS=()

wait_for_slot() {
  # Block until the number of running background jobs drops below MAX_PARALLEL
  while [[ ${#PIDS[@]} -ge $MAX_PARALLEL ]]; do
    local NEW_PIDS=()
    local NEW_KEYS=()
    for i in "${!PIDS[@]}"; do
      if kill -0 "${PIDS[$i]}" 2>/dev/null; then
        NEW_PIDS+=("${PIDS[$i]}")
        NEW_KEYS+=("${PID_KEYS[$i]}")
      fi
    done
    PIDS=("${NEW_PIDS[@]+"${NEW_PIDS[@]}"}")
    PID_KEYS=("${NEW_KEYS[@]+"${NEW_KEYS[@]}"}")
    [[ ${#PIDS[@]} -ge $MAX_PARALLEL ]] && sleep 2
  done
}

START_TIME="$(date +%s)"

for JIRA_KEY in "${UPGRADE_ORDER[@]}"; do
  TARGET_DIR="${UPGRADES[$JIRA_KEY]}"
  wait_for_slot
  info "Launching $JIRA_KEY → $TARGET_DIR"
  run_upgrade "$JIRA_KEY" "$TARGET_DIR" &
  PIDS+=("$!")
  PID_KEYS+=("$JIRA_KEY")
done

# Wait for all remaining background jobs
info "All tickets launched — waiting for completion..."
wait

# ── Collect results ────────────────────────────────────────────────────────────
PASS=0; FAIL=0; SKIP=0
declare -a RESULT_LINES=()

for JIRA_KEY in "${UPGRADE_ORDER[@]}"; do
  TARGET_DIR="${UPGRADES[$JIRA_KEY]}"
  RESULT_FILE="$RESULTS_DIR/${JIRA_KEY}.result"

  if [[ -f "$RESULT_FILE" ]]; then
    IFS='|' read -r STATUS ELAPSED < "$RESULT_FILE"
  else
    STATUS="FAILED"
    ELAPSED="?"
  fi

  case "$STATUS" in
    SUCCESS) (( PASS++ )); RESULT_LINES+=("SUCCESS|$JIRA_KEY|${ELAPSED}s|$TARGET_DIR") ;;
    SKIPPED) (( SKIP++ )); RESULT_LINES+=("SKIPPED|$JIRA_KEY|${ELAPSED}s|$TARGET_DIR") ;;
    *)       (( FAIL++ )); RESULT_LINES+=("FAILED|$JIRA_KEY|${ELAPSED}s|$TARGET_DIR")  ;;
  esac
done

TOTAL_ELAPSED=$(( $(date +%s) - START_TIME ))

# ── Summary report ─────────────────────────────────────────────────────────────
{
  echo ""
  echo "=============================================="
  echo "  Run Complete"
  echo "  Total elapsed : ${TOTAL_ELAPSED}s"
  echo "  Passed  : $PASS"
  echo "  Failed  : $FAIL"
  echo "  Skipped : $SKIP"
  echo "----------------------------------------------"
  echo "  Per-ticket results:"
  echo ""
  for ENTRY in "${RESULT_LINES[@]}"; do
    IFS='|' read -r STATUS KEY ELAPSED DIR <<< "$ENTRY"
    printf "  %-8s %s  (%s)  %s\n" "$STATUS" "$KEY" "$ELAPSED" "$DIR"
  done
  echo ""
  echo "  Full logs: $LOG_DIR"
  echo "=============================================="
} | tee -a "$SUMMARY_LOG"

# Pretty re-print with colour to terminal
echo ""
header "=============================================="
header "  Run Complete"
echo   "  Total elapsed : ${TOTAL_ELAPSED}s"
echo   "  Passed  : $PASS  |  Failed : $FAIL  |  Skipped : $SKIP"
header "----------------------------------------------"

for ENTRY in "${RESULT_LINES[@]}"; do
  IFS='|' read -r STATUS KEY ELAPSED DIR <<< "$ENTRY"
  case "$STATUS" in
    SUCCESS) echo -e "  ${GREEN}✓${RESET} $KEY  ($ELAPSED)  ${DIM}$DIR${RESET}" ;;
    SKIPPED) echo -e "  ${YELLOW}⊘${RESET} $KEY  ($ELAPSED)  ${DIM}$DIR${RESET}" ;;
    FAILED)  echo -e "  ${RED}✗${RESET} $KEY  ($ELAPSED)  ${DIM}$DIR${RESET}" ;;
  esac
done

echo ""
dim "  Logs: $LOG_DIR"
header "=============================================="

[[ $FAIL -gt 0 ]] && exit 1 || exit 0
