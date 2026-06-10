# batch-upgrader

Unattended batch automation for Spring Boot and JDK upgrades across multiple local repositories.
Driven by Jira story keys, executed by Claude Code, verified by Jenkins.

---

## How it works

For each Jira story key → local repo mapping you define:

1. Checks out a fresh `feature/<JIRA-KEY>` branch
2. Invokes Claude Code in unattended mode (`claude -p --dangerously-skip-permissions`)
3. Claude reads the ticket title to determine the upgrade target
4. Detects the current version from `pom.xml`
5. Computes every intermediate minor version in the upgrade path
6. Attempts your upgrade slash skill (`/springboot-upgrade`, `/jdk-upgrade`, etc.) — falls back to trusted reference URLs if no skill exists
7. Runs `rewrite` CLI recipes at each intermediate step
8. Validates the local build, creates a single commit, and pushes
9. Polls Jenkins until the build completes
10. On success: transitions the Jira ticket to **Ready for Review**
11. On failure: downloads logs, triages, fixes, and retries up to 3 times

A `.upgrade-state.json` file is written to each repo root to track progress across retries. It is gitignored automatically.

---

## Files

```
batch-upgrader.sh      # Core runner — one ticket, one repo
run-all-upgrades.sh    # Manifest runner — all tickets, parallel execution
.env                   # Your credentials (never commit this)
```

---

## Prerequisites

| Tool | Purpose |
|------|---------|
| [Claude Code](https://docs.anthropic.com/en/docs/claude-code) | Unattended upgrade agent |
| `git` | Branch management and pushing |
| `rewrite` CLI | Applying OpenRewrite recipes (must be on `$PATH`) |
| Maven or Gradle | Local build validation |
| Jira slash skill (`~/.claude/commands/jira.md`) | Reading tickets and transitioning status |
| Jenkins slash skill (`~/.claude/commands/jenkins.md`) | Polling builds and fetching logs |

---

## Setup

### 1. Clone and make executable

```bash
git clone git@github.com:YOUR_ORG/batch-upgrader.git
cd batch-upgrader
chmod +x batch-upgrader.sh run-all-upgrades.sh
```

### 2. Create your `.env` file

```bash
cat > .env << EOF
ANTHROPIC_API_KEY=sk-ant-...
JIRA_BASE_URL=https://yourorg.atlassian.net
JIRA_API_TOKEN=your-jira-api-token
JIRA_EMAIL=you@yourorg.com
JENKINS_BASE_URL=https://jenkins.yourorg.com
JENKINS_API_TOKEN=your-jenkins-api-token
GIT_AUTHOR_EMAIL=you@yourorg.com
EOF
```

> `.env` is gitignored. Never commit it.

### 3. Update the trusted reference URLs

Open `batch-upgrader.sh` and update the `TRUSTED_URLS` array near the top with your finalised URLs:

```bash
TRUSTED_URLS=(
  "https://spring.io/blog"
  "https://docs.spring.io/spring-boot/docs/current/reference/html"
  "https://docs.openrewrite.org"
)
```

### 4. Edit the upgrade manifest

Open `run-all-upgrades.sh` and update the manifest section:

```bash
add_upgrade "PROJ-101" "/repos/service-auth"
add_upgrade "PROJ-102" "/repos/service-payments"
add_upgrade "PROJ-103" "/repos/service-notifications"
```

---

## Usage

### Dry run (recommended first step)

Prints the plan without touching any repo or ticket:

```bash
UPGRADER_DRY_RUN=true ./run-all-upgrades.sh
```

### Single ticket

Run one ticket against one repo directly — useful for testing before batch execution:

```bash
./batch-upgrader.sh PROJ-123 /repos/service-auth
```

### Full batch

Runs all tickets in the manifest, up to 3 concurrently:

```bash
./run-all-upgrades.sh
```

### Override parallelism

```bash
MAX_PARALLEL=2 ./run-all-upgrades.sh
```

---

## Output

All per-ticket output is silent during execution. Logs are written to:

```
/tmp/batch-upgrader-logs/
  PROJ-101-20240610120000.log   # Claude Code stream output
  PROJ-101-runner.log           # Shell-level runner output
  run-all-20240610120000.log    # Full summary log
```

A colour-coded summary is printed to the terminal when the run completes:

```
✓ PROJ-101  (142s)  /repos/service-auth
✓ PROJ-102  (198s)  /repos/service-payments
✗ PROJ-103  (312s)  /repos/service-notifications
⊘ PROJ-104  (1s)    /repos/service-reporting        ← directory not found
```

Override the log directory:

```bash
UPGRADER_LOG_DIR=/var/log/upgrades ./run-all-upgrades.sh
```

---

## State file

Each repo gets a `.upgrade-state.json` at its root during execution:

```json
{
  "ticket": "PROJ-123",
  "branch": "feature/PROJ-123",
  "from_version": "2.7.12",
  "to_version": "3.2.0",
  "intermediate_steps": ["3.0", "3.1", "3.2"],
  "completed_steps": ["3.0", "3.1"],
  "rewrite_syntax": "rewrite run --recipe ...",
  "skill_used": "slash",
  "push_count": 1,
  "status": "in_progress"
}
```

The file is always overwritten on a fresh run. It is kept after completion for audit purposes and is automatically added to `.gitignore`.

---

## Slash command signatures

The prompt expects these exact command formats. Update `batch-upgrader.sh` if your commands differ:

| Command | Purpose |
|---------|---------|
| `/jira provide me the details of jira <KEY>` | Fetch ticket title and description |
| `/jira transition <KEY> "Ready for Review"` | Transition ticket status |
| `/jenkins tell me the status of the build for branch <BRANCH>` | Poll build status |
| `/jenkins tell me the logs for branch <BRANCH>` | Download build logs |
| `/springboot-upgrade` | Spring Boot upgrade skill (falls back if not found) |
| `/jdk-upgrade` | JDK upgrade skill (falls back if not found) |

---

## Exit codes

| Code | Meaning |
|------|---------|
| `0` | Success |
| `1` | Claude run failed or build permanently failed after 3 retries |
| `2` | Target directory does not exist |
| `3` | Target directory is not a git repository |
| `9` | Missing required arguments or environment variables |

---

## Testing

Before running against real work repos, test against a throwaway repo:

1. Create a basic Spring Boot project with a `pom.xml` at a known version
2. Create a Jira ticket with a title like `Upgrade Spring Boot 2.7 to 3.0`
3. Run a dry run, then a single-ticket run:

```bash
UPGRADER_DRY_RUN=true ./run-all-upgrades.sh
./batch-upgrader.sh PROJ-123 /path/to/test-repo
```

This will surface any slash command signature mismatches or `rewrite` CLI issues before touching production repos.
