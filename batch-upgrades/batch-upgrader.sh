#!/usr/bin/env bash
# =============================================================================
# batch-upgrader.sh
# Checks out a feature branch and invokes Claude Code in unattended mode to:
#   1. Read the Jira ticket
#   2. Detect current version from pom.xml
#   3. Compute intermediate upgrade steps
#   4. Apply upgrades via slash skill or web research fallback
#   5. Validate locally, commit, push
#   6. Poll Jenkins and triage failures
#   7. Transition Jira to Ready for Review on success
#
# Usage:
#   ./batch-upgrader.sh <JIRA_TICKET_KEY> <TARGET_DIR>
#
# Example:
#   ./batch-upgrader.sh PROJ-123 /repos/service-auth
#
# Required environment variables:
#   ANTHROPIC_API_KEY   - Anthropic API key for Claude Code
#   JIRA_BASE_URL       - e.g. https://yourorg.atlassian.net
#   JIRA_API_TOKEN      - Jira API token
#   JIRA_EMAIL          - Jira account email
#   JENKINS_BASE_URL    - e.g. https://jenkins.yourorg.com
#   JENKINS_API_TOKEN   - Jenkins API token
#   GIT_AUTHOR_EMAIL    - Email for git commits
#
# Exit codes:
#   0  - Success
#   1  - Claude run failed or build permanently failed
#   2  - Target directory does not exist
#   3  - Target directory is not a git repository
#   9  - Missing required arguments or environment variables
# =============================================================================

set -euo pipefail

# ── Colour helpers ─────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { echo -e "${CYAN}[INFO]${RESET}  $*"; }
success() { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
error()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
header()  { echo -e "\n${BOLD}$*${RESET}"; }

# ── Argument validation ────────────────────────────────────────────────────────
JIRA_KEY="${1:-}"
TARGET_DIR="${2:-}"

if [[ -z "$JIRA_KEY" || -z "$TARGET_DIR" ]]; then
  error "Missing required arguments."
  echo "  Usage: $0 <JIRA_TICKET_KEY> <TARGET_DIR>"
  echo "  Example: $0 PROJ-123 /repos/service-auth"
  exit 9
fi

# ── Environment variable checks ────────────────────────────────────────────────
MISSING_VARS=()
for VAR in ANTHROPIC_API_KEY JIRA_BASE_URL JIRA_API_TOKEN JIRA_EMAIL \
           JENKINS_BASE_URL JENKINS_API_TOKEN GIT_AUTHOR_EMAIL; do
  [[ -z "${!VAR:-}" ]] && MISSING_VARS+=("$VAR")
done

if [[ ${#MISSING_VARS[@]} -gt 0 ]]; then
  error "The following required environment variables are not set:"
  for VAR in "${MISSING_VARS[@]}"; do echo "    - $VAR"; done
  echo ""
  echo "  Tip: place them in .env next to this script — it is auto-sourced."
  exit 9
fi

# ── Directory validation ───────────────────────────────────────────────────────
if [[ ! -d "$TARGET_DIR" ]]; then
  error "Directory '$TARGET_DIR' does not exist. Skipping."
  exit 2
fi

if [[ ! -d "$TARGET_DIR/.git" ]]; then
  error "'$TARGET_DIR' is not a git repository. Skipping."
  exit 3
fi

# ── Derived values ─────────────────────────────────────────────────────────────
BRANCH_NAME="feature/${JIRA_KEY}"
LOG_DIR="${UPGRADER_LOG_DIR:-/tmp/batch-upgrader-logs}"
LOG_FILE="${LOG_DIR}/${JIRA_KEY}-$(date +%Y%m%d%H%M%S).log"
STATE_FILE="${TARGET_DIR}/.upgrade-state.json"
GITIGNORE_FILE="${TARGET_DIR}/.gitignore"

mkdir -p "$LOG_DIR"

header "=============================================="
header "  Batch Upgrader"
echo   "  Jira Key  : $JIRA_KEY"
echo   "  Directory : $TARGET_DIR"
echo   "  Branch    : $BRANCH_NAME"
echo   "  Log       : $LOG_FILE"
header "=============================================="

# ── Switch to repo ─────────────────────────────────────────────────────────────
cd "$TARGET_DIR"

# ── Ensure .upgrade-state.json is gitignored ───────────────────────────────────
if [[ ! -f "$GITIGNORE_FILE" ]] || ! grep -qF ".upgrade-state.json" "$GITIGNORE_FILE"; then
  info "Appending .upgrade-state.json to .gitignore"
  echo ".upgrade-state.json" >> "$GITIGNORE_FILE"
fi

# ── Git branch setup ───────────────────────────────────────────────────────────
info "Fetching latest from origin..."
git fetch origin

DEFAULT_BRANCH="main"
if ! git rev-parse --verify "origin/main" &>/dev/null; then
  if git rev-parse --verify "origin/master" &>/dev/null; then
    DEFAULT_BRANCH="master"
  else
    error "Cannot find origin/main or origin/master."
    exit 1
  fi
fi

info "Checking out fresh branch: $BRANCH_NAME (from origin/$DEFAULT_BRANCH)"
git branch -D "$BRANCH_NAME" 2>/dev/null || true
git checkout -b "$BRANCH_NAME" "origin/$DEFAULT_BRANCH"
success "Branch $BRANCH_NAME ready."

# ── Initialise fresh state file ────────────────────────────────────────────────
info "Initialising state file: $STATE_FILE"
cat > "$STATE_FILE" << EOF
{
  "ticket": "$JIRA_KEY",
  "branch": "$BRANCH_NAME",
  "from_version": null,
  "to_version": null,
  "intermediate_steps": [],
  "completed_steps": [],
  "rewrite_syntax": null,
  "skill_used": null,
  "push_count": 0,
  "status": "in_progress"
}
EOF

# ── Trusted reference URLs ─────────────────────────────────────────────────────
# Update these when you have finalised the exact URLs.
TRUSTED_URLS=(
  "https://spring.io/blog"
  "https://docs.spring.io/spring-boot/docs/current/reference/html"
  "https://docs.openrewrite.org"
)
TRUSTED_URLS_STR=$(printf '  - %s\n' "${TRUSTED_URLS[@]}")

# ── Build the Claude prompt ────────────────────────────────────────────────────
read -r -d '' CLAUDE_PROMPT << PROMPT
You are an unattended upgrade automation agent. Execute every step below
in order. Never ask for confirmation. Never skip a step.

CONTEXT:
- Working directory: $TARGET_DIR
- Jira ticket: $JIRA_KEY
- Git branch already checked out: $BRANCH_NAME
- State file: $STATE_FILE (already initialised — overwrite freely)
- Jira base URL: $JIRA_BASE_URL
- Jenkins base URL: $JENKINS_BASE_URL

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
STEP 1 — DISCOVER REWRITE CLI SYNTAX
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
Run: rewrite --help
Parse the output to understand the exact command syntax for running recipes.
Save the discovered syntax to the "rewrite_syntax" field in $STATE_FILE.

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
STEP 2 — READ JIRA TICKET
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
Run: /jira provide me the details of jira $JIRA_KEY
Extract the upgrade target from the ticket title (e.g. "Spring Boot 3.2", "JDK 17").
Save the to_version to $STATE_FILE.

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
STEP 3 — DETECT CURRENT VERSION
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
Read pom.xml (or build.gradle if no pom.xml) in $TARGET_DIR.
Identify the current Spring Boot or JDK version. pom.xml is the source of truth.
Use the Jira ticket details only if the version cannot be determined from pom.xml.
Save the from_version to $STATE_FILE.

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
STEP 4 — COMPUTE INTERMEDIATE UPGRADE PATH
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
Compute every minor version between from_version and to_version inclusive.
Example: 2.7 → 3.2 produces steps: [3.0, 3.1, 3.2].
Save the full list to the "intermediate_steps" field in $STATE_FILE.

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
STEP 5 — RESEARCH UPGRADE GUIDE
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
First attempt the relevant slash skill for this upgrade type.
Examples: /springboot-upgrade, /jdk-upgrade (adapt to the detected upgrade type).

If the slash command succeeds, set "skill_used": "slash" in $STATE_FILE.

If the slash command is not found or returns an error:
- Log exactly: "No skill found for <upgrade type>, falling back to web research"
- Set "skill_used": "fallback" in $STATE_FILE
- Research the upgrade using ONLY these trusted URLs:
$TRUSTED_URLS_STR
- Read the migration guide for each intermediate version step.

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
STEP 6 — EXECUTE UPGRADE (ONE STEP AT A TIME)
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
For each version in intermediate_steps (in order):

  6a. Apply all code changes required for this version step per the migration guide.
      Use the rewrite CLI (syntax discovered in STEP 1) to apply relevant recipes.
      Also apply any manual changes the migration guide specifies.

  6b. After completing all changes for this step, mark it complete:
      Append the version to "completed_steps" in $STATE_FILE.

  6c. Continue to the next step. Do NOT run a local build between steps.

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
STEP 7 — LOCAL BUILD VALIDATION
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
After ALL steps in intermediate_steps are complete, run local build validation:
- Maven project:  mvn verify -q
- Gradle project: ./gradlew build
- Node project:   npm install && npm test

If validation passes, continue to STEP 8.

If validation fails:
- Triage the error.
- Apply a targeted fix.
- Re-run validation.
- Retry up to 3 times before continuing anyway (Jenkins will catch remaining issues).

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
STEP 8 — SINGLE COMMIT AND PUSH
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
Stage all modified files. Do NOT stage .upgrade-state.json.
Create a single commit with message:
  "$JIRA_KEY: upgrade <from_version> to <to_version>"

Push branch $BRANCH_NAME to origin.
Increment "push_count" in $STATE_FILE.

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
STEP 9 — POLL JENKINS
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
Run: /jenkins tell me the status of the build for branch $BRANCH_NAME
Poll every 60 seconds for up to 15 minutes until the build completes.

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
STEP 10a — IF BUILD PASSES
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
Run: /jira transition $JIRA_KEY "Ready for Review"
Update $STATE_FILE: set "status" to "success".
Print exactly:
{ "status": "success", "ticket": "$JIRA_KEY", "branch": "$BRANCH_NAME" }

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
STEP 10b — IF BUILD FAILS
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
Check push_count in $STATE_FILE. If push_count >= 3, go to STEP 10c.

Otherwise:
- Run: /jenkins tell me the logs for branch $BRANCH_NAME
- Triage the root cause.
- Apply a targeted fix AND complete any remaining intermediate_steps not yet
  in completed_steps (re-read the migration guide if needed).
- Run local build validation again.
- Create a single commit:
  "$JIRA_KEY: fix CI failure - <short reason>"
- Push and return to STEP 9.

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
STEP 10c — PERMANENT FAILURE
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
Update $STATE_FILE: set "status" to "failed".
Print exactly:
{ "status": "failed", "ticket": "$JIRA_KEY", "branch": "$BRANCH_NAME", "reason": "<one-line root cause>" }
Exit with code 1.
PROMPT

# ── Invoke Claude Code (non-interactive) ───────────────────────────────────────
info "Starting Claude Code unattended run for $JIRA_KEY..."

claude -p "$CLAUDE_PROMPT" \
  --dangerously-skip-permissions \
  --allowedTools "Bash,Read,Edit" \
  --output-format stream-json \
  2>&1 | tee "$LOG_FILE"

CLAUDE_EXIT="${PIPESTATUS[0]}"

echo ""
if [[ $CLAUDE_EXIT -ne 0 ]]; then
  error "Claude exited with code $CLAUDE_EXIT for $JIRA_KEY. See: $LOG_FILE"
  exit 1
fi

success "$JIRA_KEY completed. Log: $LOG_FILE"
