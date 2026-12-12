#!/usr/bin/env bash
set -euo pipefail

VAULT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/vps-deploy"
VAULT_FILE="${VAULT_DIR}/secrets.env.age"
VAULT_TMP=""
WORKFLOW_PATH=".github/workflows/deploy.yml"
PR_BRANCH="ci/wire-coolify-deploy"

# Vault entries kept locally but not pushed as repo secrets.
META_KEYS=(CI_WORKFLOW_REF GITLAB_USERNAME)
# Vault entries pushed to the target repo as GitHub Actions secrets (allowlist).
SECRET_KEYS=(
  GITLAB_REGISTRY_USER
  GITLAB_REGISTRY_TOKEN
  TS_OAUTH_CLIENT_ID
  TS_OAUTH_SECRET
  VPS_TAILSCALE_IP
  COOLIFY_TOKEN
)
# Entries that are never echoed when typed.
SENSITIVE_KEYS=(GITLAB_REGISTRY_TOKEN TS_OAUTH_SECRET COOLIFY_TOKEN)

trap '[[ -n "$VAULT_TMP" ]] && rm -f "$VAULT_TMP"' EXIT

# In bash 5.2+ an '&' in a ${var//pat/repl} replacement is special; make
# template substitution literal.
shopt -u patsub_replacement 2>/dev/null || true

for cmd in gh age base64 tr diff mktemp; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: '$cmd' is required but not installed." >&2
    exit 1
  fi
done

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

With no options, pushes the deploy secrets and a caller workflow to a repo.

Options:
  --init         Create or replace the encrypted local credentials vault
                 (${VAULT_FILE})
  --rotate KEY   Update a single vault entry without re-entering the rest.
                 KEY is one of: ${META_KEYS[*]} ${SECRET_KEYS[*]}
  --secrets-only Push the vault's secrets and leave ${WORKFLOW_PATH}
                 completely alone (use after --rotate, or when the repo's
                 workflow is customized)
  --dry-run      Show what would change (secrets, existing-file diff,
                 generated workflow) without modifying GitHub
  --pr           Propose ${WORKFLOW_PATH} via a pull request
                 (branch ${PR_BRANCH}) instead of committing to the
                 default branch; use this for protected branches
  --yes, -y      Don't ask before replacing an existing ${WORKFLOW_PATH}
  --help, -h     Show this help message
EOF
}

# ---------------------------------------------------------------- helpers ---

is_known_key() {
  local candidate="$1" k
  for k in "${META_KEYS[@]}" "${SECRET_KEYS[@]}"; do
    [[ "$k" == "$candidate" ]] && return 0
  done
  return 1
}

is_sensitive() {
  local candidate="$1" k
  for k in "${SENSITIVE_KEYS[@]}"; do
    [[ "$k" == "$candidate" ]] && return 0
  done
  return 1
}

to_lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# Decrypted secrets must never be written to disk. load_vault feeds the
# decrypted vault to a here-string; Bash < 5.1 (e.g. macOS's stock 3.2) backs
# here-strings with a temp file, whereas 5.1+ uses an in-memory pipe for small
# ones. Refuse to run on older Bash rather than risk it.
# BOOTSTRAP_MIN_BASH (e.g. "99.0") overrides the minimum; the tests use it to
# exercise the failure path, since BASH_VERSINFO is read-only.
require_modern_bash() {
  local min="${BOOTSTRAP_MIN_BASH:-5.1}" major minor
  [[ "$min" =~ ^[0-9]+\.[0-9]+$ ]] || min="5.1"
  major="${min%%.*}"
  minor="${min#*.}"
  if (( BASH_VERSINFO[0] > major || (BASH_VERSINFO[0] == major && BASH_VERSINFO[1] >= minor) )); then
    return 0
  fi
  echo "Error: this script needs Bash ${min}+ (found ${BASH_VERSION})." >&2
  echo "  It decrypts your credentials vault in memory, and older Bash versions" >&2
  echo "  can spill that to a temporary file on disk." >&2
  echo "  macOS ships Bash 3.2: install a newer one ('brew install bash') and make" >&2
  echo "  sure it comes first on your PATH, then re-run." >&2
  exit 1
}

no_input_error() {
  echo "Error: no input available (this script needs an interactive terminal or piped answers)." >&2
  exit 1
}

# ask VAR PROMPT [silent]: read one line into VAR; fail clearly on EOF.
ask() {
  local __name="$1" __prompt="$2" __mode="${3:-}" __reply
  if [[ "$__mode" == "silent" ]]; then
    read -r -s -p "$__prompt" __reply || no_input_error
    echo
  else
    read -r -p "$__prompt" __reply || no_input_error
  fi
  printf -v "$__name" '%s' "$__reply"
}

# gh_call CMD...: run a command capturing stdout in GH_OUT and stderr in
# GH_ERR separately (so warnings on stderr never pollute parsed output).
# Returns the command's exit status.
gh_call() {
  local errfile rc=0
  errfile="$(mktemp)"
  GH_OUT="$("$@" 2>"$errfile")" || rc=$?
  GH_ERR="$(cat "$errfile")"
  rm -f "$errfile"
  return "$rc"
}

# Tailscale CGNAT range: 100.64.0.0/10 (100.64.0.0 - 100.127.255.255).
valid_tailscale_ip() {
  local a b c d
  [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  a=$((10#${BASH_REMATCH[1]})); b=$((10#${BASH_REMATCH[2]}))
  c=$((10#${BASH_REMATCH[3]})); d=$((10#${BASH_REMATCH[4]}))
  (( a == 100 && b >= 64 && b <= 127 && c <= 255 && d <= 255 ))
}

# Validate the vault variables currently set in the environment.
# Prints every problem found and returns non-zero if there were any.
validate_vault_vars() {
  local status=0 key val
  local re_ref='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml@[A-Za-z0-9_./-]+$'
  local re_user='^[a-z0-9_.-]+$'

  for key in "${META_KEYS[@]}" "${SECRET_KEYS[@]}"; do
    val="${!key-}"
    if [[ -z "$val" ]]; then
      echo "  - ${key} is empty" >&2
      status=1
    elif [[ "$val" == *[[:cntrl:]]* ]]; then
      echo "  - ${key} contains control characters" >&2
      status=1
    fi
  done

  if [[ -n "${CI_WORKFLOW_REF-}" && ! "$CI_WORKFLOW_REF" =~ $re_ref ]]; then
    echo "  - CI_WORKFLOW_REF must look like owner/repo/.github/workflows/file.yml@ref" >&2
    status=1
  fi
  if [[ -n "${GITLAB_USERNAME-}" && ! "$GITLAB_USERNAME" =~ $re_user ]]; then
    echo "  - GITLAB_USERNAME may only contain a-z, 0-9, '_', '.', '-'" >&2
    status=1
  fi
  if [[ -n "${VPS_TAILSCALE_IP-}" ]] && ! valid_tailscale_ip "$VPS_TAILSCALE_IP"; then
    echo "  - VPS_TAILSCALE_IP must be a Tailscale address (100.64.0.0/10, e.g. 100.101.102.103)" >&2
    status=1
  fi
  return "$status"
}

clear_vault_vars() {
  local key
  for key in "${META_KEYS[@]}" "${SECRET_KEYS[@]}"; do
    printf -v "$key" '%s' ""
  done
}

# Drop secret values from the environment once they are no longer needed.
scrub_secrets() {
  local key
  for key in "${SECRET_KEYS[@]}"; do
    unset "$key"
  done
}

# Prompt for one vault entry (silently for tokens/secrets) into the variable
# of the same name.
prompt_value() {
  local key="$1" label="$2"
  if is_sensitive "$key"; then
    ask "$key" "${label}: " silent
  else
    ask "$key" "${label}: "
  fi
}

# Decrypt the vault and load every entry into same-named variables. Unknown
# entries are ignored with a warning. Does not validate.
load_vault() {
  local plain line key val
  clear_vault_vars

  if ! plain="$(age -d "$VAULT_FILE")"; then
    echo "Error: could not decrypt ${VAULT_FILE} (wrong passphrase or corrupt file)." >&2
    exit 1
  fi

  while IFS= read -r line; do
    line="${line%$'\r'}"
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"
    val="${line#*=}"
    if is_known_key "$key"; then
      printf -v "$key" '%s' "$val"
    else
      echo "  [warn] Ignoring unknown vault entry: ${key}" >&2
    fi
  done <<< "$plain"

  plain=""
  GITLAB_USERNAME="$(to_lower "$GITLAB_USERNAME")"
}

# Encrypt the currently loaded vault variables. Writes to a temp file and
# moves it into place, so a failed or interrupted run never leaves a
# truncated vault (or destroys the previous one). Only ciphertext ever reaches
# that temp file: the plaintext goes through a pipe straight into `age`.
# (Secrets are likewise never exported, never put in argv, and reach
# `gh secret set` via stdin.)
write_vault() {
  local key
  mkdir -p "$VAULT_DIR"
  chmod 700 "$VAULT_DIR"

  VAULT_TMP="$(mktemp "${VAULT_DIR}/.secrets.env.age.XXXXXX")"
  (
    umask 077
    for key in "${META_KEYS[@]}" "${SECRET_KEYS[@]}"; do
      printf '%s=%s\n' "$key" "${!key}"
    done | age -p -o "$VAULT_TMP"
  )
  chmod 600 "$VAULT_TMP"
  mv -f "$VAULT_TMP" "$VAULT_FILE"
  VAULT_TMP=""
}

# Push the vault's secrets (and COOLIFY_APP_UUID, unless it was left blank) to
# REPO_SLUG, or just list them under --dry-run. Secrets reach `gh` via stdin.
push_all_secrets() {
  local key
  for key in "${SECRET_KEYS[@]}"; do
    if [[ "$DRY_RUN" == "true" ]]; then
      echo "  [dry-run] Would set secret: $key"
    else
      printf '%s' "${!key}" | gh secret set "$key" --repo "$REPO_SLUG"
      echo "  [ok] Secret set: $key"
    fi
  done
  scrub_secrets

  if [[ -z "$COOLIFY_UUID" ]]; then
    echo "  [skip] COOLIFY_APP_UUID left as-is"
  elif [[ "$DRY_RUN" == "true" ]]; then
    echo "  [dry-run] Would set secret: COOLIFY_APP_UUID"
  else
    printf '%s' "$COOLIFY_UUID" | gh secret set "COOLIFY_APP_UUID" --repo "$REPO_SLUG"
    echo "  [ok] Secret set: COOLIFY_APP_UUID"
  fi
}

parse_repo_slug() {
  local input="$1"
  input="${input%/}"
  input="${input%.git}"
  input="${input%/}"
  input="${input#git@github.com:}"
  input="${input#ssh://git@github.com/}"
  input="${input#https://github.com/}"
  input="${input#http://github.com/}"
  printf '%s' "$input"
}

# ------------------------------------------------------------------ modes ---

cmd_init() {
  local reply
  if [[ -f "$VAULT_FILE" ]]; then
    ask reply "A vault already exists at ${VAULT_FILE}. Replace it? [y/N] "
    if [[ ! "$reply" =~ ^[Yy]$ ]]; then
      echo "Aborted; existing vault left untouched." >&2
      exit 1
    fi
  fi

  echo "Creating encrypted deploy vault at: $VAULT_FILE"
  echo

  clear_vault_vars
  prompt_value CI_WORKFLOW_REF "Reusable workflow ref (e.g. user/ci-templates/.github/workflows/coolify-deploy.yml@v2)"
  prompt_value GITLAB_USERNAME "GitLab username (lowercase)"
  prompt_value GITLAB_REGISTRY_USER "GITLAB_REGISTRY_USER (gh-actions-push user)"
  prompt_value GITLAB_REGISTRY_TOKEN "GITLAB_REGISTRY_TOKEN"
  prompt_value TS_OAUTH_CLIENT_ID "TS_OAUTH_CLIENT_ID"
  prompt_value TS_OAUTH_SECRET "TS_OAUTH_SECRET"
  prompt_value VPS_TAILSCALE_IP "VPS_TAILSCALE_IP (100.x.x.x)"
  prompt_value COOLIFY_TOKEN "COOLIFY_TOKEN (deploy-only)"
  echo

  GITLAB_USERNAME="$(to_lower "$GITLAB_USERNAME")"
  if ! validate_vault_vars; then
    echo "Error: fix the problems above and re-run --init. Nothing was written." >&2
    exit 1
  fi

  write_vault
  scrub_secrets
  echo "Vault saved and locked (mode 600): $VAULT_FILE"
}

cmd_rotate() {
  local key="$1"
  if ! is_known_key "$key"; then
    echo "Error: unknown vault entry '${key}'." >&2
    echo "Valid entries: ${META_KEYS[*]} ${SECRET_KEYS[*]}" >&2
    exit 1
  fi
  if [[ ! -f "$VAULT_FILE" ]]; then
    echo "No encrypted vault found at $VAULT_FILE. Run '$0 --init' first." >&2
    exit 1
  fi

  load_vault
  prompt_value "$key" "New value for ${key}"
  if [[ "$key" == "GITLAB_USERNAME" ]]; then
    GITLAB_USERNAME="$(to_lower "$GITLAB_USERNAME")"
  fi

  if ! validate_vault_vars; then
    echo "Error: vault would be invalid (listed above). Nothing was written." >&2
    exit 1
  fi

  echo "Re-encrypting vault (you will be asked to set a passphrase)..."
  write_vault
  scrub_secrets
  echo "Updated ${key} in ${VAULT_FILE}."
  if is_sensitive "$key" || [[ " ${SECRET_KEYS[*]} " == *" ${key} "* ]]; then
      echo "Run '$(basename "$0") --secrets-only' for each repo to push the new secret."
    else
      echo "Run '$(basename "$0")' (or '--pr') on each repo to update ${WORKFLOW_PATH}."
    fi
}

# --------------------------------------------------------- argument parse ---

MODE="run"
DRY_RUN=false
USE_PR=false
ASSUME_YES=false
SECRETS_ONLY=false
ROTATE_KEY=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --init)
      if [[ "$MODE" != "run" ]]; then
        echo "Error: --init and --rotate are mutually exclusive." >&2
        exit 1
      fi
      MODE="init"
      ;;
    --rotate)
      if [[ $# -lt 2 ]]; then
        echo "Error: --rotate needs a KEY argument." >&2
        usage >&2
        exit 1
      fi
      if [[ "$MODE" != "run" ]]; then
        echo "Error: --init and --rotate are mutually exclusive." >&2
        exit 1
      fi
      MODE="rotate"
      ROTATE_KEY="$2"
      shift
      ;;
    --dry-run)
      DRY_RUN=true
      ;;
    --pr)
      USE_PR=true
      ;;
    --yes|-y)
      ASSUME_YES=true
      ;;
    --secrets-only)
      SECRETS_ONLY=true
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

if [[ "$MODE" != "run" && ( "$DRY_RUN" == "true" || "$USE_PR" == "true" \
      || "$ASSUME_YES" == "true" || "$SECRETS_ONLY" == "true" ) ]]; then
  echo "Error: --dry-run, --pr, --yes and --secrets-only only apply when pushing to a repo, not with --${MODE}." >&2
  exit 1
fi

if [[ "$SECRETS_ONLY" == "true" && ( "$USE_PR" == "true" || "$ASSUME_YES" == "true" ) ]]; then
  echo "Error: --secrets-only never touches the workflow, so --pr and --yes don't apply." >&2
  exit 1
fi

require_modern_bash

case "$MODE" in
  init)
    cmd_init
    exit 0
    ;;
  rotate)
    cmd_rotate "$ROTATE_KEY"
    exit 0
    ;;
esac

# ---------------------------------------------------------------- main run ---

if [[ ! -f "$VAULT_FILE" ]]; then
  echo "No encrypted vault found at $VAULT_FILE. Run '$0 --init' first." >&2
  exit 1
fi

GH_AUTHED=false
if gh auth status >/dev/null 2>&1; then
  GH_AUTHED=true
fi
if [[ "$DRY_RUN" == "false" && "$GH_AUTHED" == "false" ]]; then
  echo "Error: GitHub CLI is not authenticated. Run 'gh auth login' first." >&2
  exit 1
fi

ask RAW_REPO "GitHub repo URL (SSH, HTTPS, or owner/repo): "
REPO_SLUG="$(parse_repo_slug "$RAW_REPO")"

if [[ ! "$REPO_SLUG" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ \
      || "${REPO_SLUG%%/*}" =~ ^\.+$ || "${REPO_SLUG##*/}" =~ ^\.+$ ]]; then
  echo "Error: Could not parse 'owner/repo' from '$RAW_REPO'." >&2
  exit 1
fi

REPO_NAME_LOWER="$(to_lower "${REPO_SLUG##*/}")"

if [[ "$SECRETS_ONLY" == "true" ]]; then
  ask COOLIFY_UUID "Coolify App UUID (blank to keep the repo's existing value): "
else
  ask COOLIFY_UUID "Coolify App UUID: "
fi
if [[ -z "$COOLIFY_UUID" && "$SECRETS_ONLY" == "true" ]]; then
  :  # rotation rarely changes the app UUID; leave the existing secret alone
elif [[ ! "$COOLIFY_UUID" =~ ^[A-Za-z0-9_-]{8,64}$ ]]; then
  echo "Error: Coolify App UUID must be 8-64 characters of letters, digits, '-' or '_'." >&2
  exit 1
fi

IMAGE_SUBNAME=""
if [[ "$SECRETS_ONLY" == "false" ]]; then
  ask IMAGE_SUBNAME "GitLab container image sub-name [${REPO_NAME_LOWER}]: "
  IMAGE_SUBNAME="$(to_lower "${IMAGE_SUBNAME:-$REPO_NAME_LOWER}")"
  re_image_component='[a-z0-9]+([._-][a-z0-9]+)*'
  if [[ ! "$IMAGE_SUBNAME" =~ ^${re_image_component}(/${re_image_component})*$ ]]; then
    echo "Error: image sub-name '${IMAGE_SUBNAME}' is not a valid container image name." >&2
    exit 1
  fi
fi

echo
if [[ "$DRY_RUN" == "true" ]]; then
  echo "[DRY RUN] Unlocking vault to render preview for ${REPO_SLUG}..."
else
  echo "Unlocking vault to push secrets to ${REPO_SLUG}..."
fi

# Decrypt fully and validate BEFORE touching the target repo, so a bad vault
# can never leave the repo with a half-updated set of secrets.
load_vault
if ! validate_vault_vars; then
  echo "Error: vault has missing or invalid entries (listed above). Re-run with --init." >&2
  exit 1
fi

# --secrets-only: push the secrets and stop. The repo's workflow is never read,
# diffed, prompted about or written, so a customized deploy.yml is safe.
if [[ "$SECRETS_ONLY" == "true" ]]; then
  echo
  push_all_secrets
  echo
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "[DRY RUN] Nothing was changed; the workflow would be left untouched."
  else
    echo "Done! Secrets updated on ${REPO_SLUG}; ${WORKFLOW_PATH} was left untouched."
  fi
  exit 0
fi

IMAGE_NAME="registry.gitlab.com/${GITLAB_USERNAME}/containers/${IMAGE_SUBNAME}"

# Resolve the repo's real default branch first: the generated workflow's
# triggers and deploy guard must use it (not a hard-coded "main").
DEFAULT_BRANCH=""
EXISTING_NOTE=""
if [[ "$GH_AUTHED" == "true" ]]; then
  if gh_call gh api "repos/${REPO_SLUG}" --jq '.default_branch'; then
    DEFAULT_BRANCH="$GH_OUT"
  elif [[ "$DRY_RUN" == "true" ]]; then
    EXISTING_NOTE="could not read repo ${REPO_SLUG} (${GH_ERR}); assuming default branch 'main'"
  else
    echo "Error: could not read repo ${REPO_SLUG}: ${GH_ERR}" >&2
    exit 1
  fi
else
  EXISTING_NOTE="GitHub CLI not authenticated; skipped checking the repo (assuming default branch 'main')"
fi
if [[ -n "$DEFAULT_BRANCH" && ! "$DEFAULT_BRANCH" =~ ^[A-Za-z0-9._/-]+$ ]]; then
  echo "Error: unexpected default branch name '${DEFAULT_BRANCH}'." >&2
  exit 1
fi
TEMPLATE_BRANCH="${DEFAULT_BRANCH:-main}"

WORKFLOW_YAML=$(cat <<'EOF'
name: Build and Deploy

on:
  push:
    branches: ["__DEFAULT_BRANCH__"]
  pull_request:
    branches: ["__DEFAULT_BRANCH__"]
  workflow_dispatch:

permissions:
  contents: read

concurrency:
  group: deploy-${{ github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}

jobs:
  deploy:
    uses: __CI_WORKFLOW_REF__
    with:
      image-name: __IMAGE_NAME__
      deploy: ${{ github.event_name != 'pull_request' && github.ref == 'refs/heads/__DEFAULT_BRANCH__' }}
    secrets:
      GITLAB_REGISTRY_USER: ${{ secrets.GITLAB_REGISTRY_USER }}
      GITLAB_REGISTRY_TOKEN: ${{ secrets.GITLAB_REGISTRY_TOKEN }}
      TS_OAUTH_CLIENT_ID: ${{ secrets.TS_OAUTH_CLIENT_ID }}
      TS_OAUTH_SECRET: ${{ secrets.TS_OAUTH_SECRET }}
      VPS_TAILSCALE_IP: ${{ secrets.VPS_TAILSCALE_IP }}
      COOLIFY_TOKEN: ${{ secrets.COOLIFY_TOKEN }}
      COOLIFY_APP_UUID: ${{ secrets.COOLIFY_APP_UUID }}
EOF
)

WORKFLOW_YAML="${WORKFLOW_YAML//__CI_WORKFLOW_REF__/${CI_WORKFLOW_REF}}"
WORKFLOW_YAML="${WORKFLOW_YAML//__IMAGE_NAME__/${IMAGE_NAME}}"
WORKFLOW_YAML="${WORKFLOW_YAML//__DEFAULT_BRANCH__/${TEMPLATE_BRANCH}}"

# Inspect the target repo's current deploy.yml (before changing anything), so
# replacing it is a visible, confirmed decision rather than a silent overwrite.
#   WORKFLOW_ACTION: create | replace | skip (already identical)
WORKFLOW_ACTION="create"
EXISTING_SHA=""
EXISTING_CONTENT=""

if [[ -n "$DEFAULT_BRANCH" ]]; then
  if gh_call gh api "repos/${REPO_SLUG}/contents/${WORKFLOW_PATH}?ref=${DEFAULT_BRANCH}" \
      --jq '.sha + " " + (.content | gsub("\n"; ""))'; then
    read -r EXISTING_SHA existing_b64 <<< "$GH_OUT"
    EXISTING_CONTENT="$(printf '%s' "$existing_b64" | base64 -d)"
    if [[ "$EXISTING_CONTENT" == "$WORKFLOW_YAML" ]]; then
      WORKFLOW_ACTION="skip"
      EXISTING_NOTE="${WORKFLOW_PATH} already exists on ${DEFAULT_BRANCH} and is identical"
    else
      WORKFLOW_ACTION="replace"
      EXISTING_NOTE="${WORKFLOW_PATH} already exists on ${DEFAULT_BRANCH} and DIFFERS"
    fi
  elif [[ "$GH_ERR" == *"HTTP 404"* ]]; then
    EXISTING_NOTE="${WORKFLOW_PATH} does not exist on ${DEFAULT_BRANCH}; it will be created"
  elif [[ "$DRY_RUN" == "true" ]]; then
    EXISTING_NOTE="could not check for an existing ${WORKFLOW_PATH}: ${GH_ERR}"
  else
    echo "Error: could not check for an existing ${WORKFLOW_PATH}: ${GH_ERR}" >&2
    exit 1
  fi
fi

echo
echo "Workflow: ${EXISTING_NOTE}"
if [[ "$WORKFLOW_ACTION" == "replace" ]]; then
  diff -u --label "existing (${DEFAULT_BRANCH})" --label "generated" \
    <(printf '%s\n' "$EXISTING_CONTENT") <(printf '%s\n' "$WORKFLOW_YAML") || true
  echo
fi

if [[ "$DRY_RUN" == "false" && "$WORKFLOW_ACTION" == "replace" \
      && "$USE_PR" == "false" && "$ASSUME_YES" == "false" ]]; then
  ask reply "Replace ${WORKFLOW_PATH} on ${REPO_SLUG}@${DEFAULT_BRANCH}? [y/N] "
  if [[ ! "$reply" =~ ^[Yy]$ ]]; then
    echo "Aborted before changing anything." >&2
    echo "  To update only the secrets and keep this workflow, re-run with --secrets-only." >&2
    exit 1
  fi
fi

# --pr preflight: resolve the base commit now, BEFORE any secret is pushed, so
# a failure here (e.g. an empty repo) leaves the repo untouched.
BASE_SHA=""
if [[ "$DRY_RUN" == "false" && "$USE_PR" == "true" && "$WORKFLOW_ACTION" != "skip" ]]; then
  if ! gh_call gh api "repos/${REPO_SLUG}/git/ref/heads/${DEFAULT_BRANCH}" --jq '.object.sha'; then
    echo "Error: could not read the ${DEFAULT_BRANCH} ref of ${REPO_SLUG} (is the repo empty?): ${GH_ERR}" >&2
    exit 1
  fi
  BASE_SHA="$GH_OUT"
fi

echo
push_all_secrets

if [[ "$DRY_RUN" == "true" ]]; then
  echo
  if [[ "$WORKFLOW_ACTION" == "skip" ]]; then
    echo "  [dry-run] Would leave ${WORKFLOW_PATH} unchanged"
  elif [[ "$USE_PR" == "true" ]]; then
    echo "  [dry-run] Would push ${WORKFLOW_PATH} to branch ${PR_BRANCH} and open a pull request"
  else
    echo "  [dry-run] Would commit ${WORKFLOW_PATH} directly to the default branch"
  fi
  echo
  echo "--- [DRY RUN] Generated ${WORKFLOW_PATH} ---"
  printf '%s\n' "$WORKFLOW_YAML"
  echo "--- End Preview ---"
  exit 0
fi

PR_URL=""
if [[ "$WORKFLOW_ACTION" != "skip" ]]; then
  TARGET_BRANCH="$DEFAULT_BRANCH"
  FILE_SHA="$EXISTING_SHA"

  if [[ "$USE_PR" == "true" ]]; then
    TARGET_BRANCH="$PR_BRANCH"
    if gh_call gh api --method POST "repos/${REPO_SLUG}/git/refs" \
        -f "ref=refs/heads/${PR_BRANCH}" -f "sha=${BASE_SHA}" --silent; then
      :
    elif [[ "$GH_ERR" == *"Reference already exists"* ]]; then
      # A leftover branch (e.g. from an already-merged PR) must not be built
      # on: reset it to the current default-branch tip so the new PR carries
      # no stale history and can't conflict. This branch is owned by this
      # script, so discarding its old commits is intended. FILE_SHA stays the
      # default branch's file sha, since the branch now equals the default.
      if ! gh_call gh api --method PATCH "repos/${REPO_SLUG}/git/refs/heads/${PR_BRANCH}" \
          -f "sha=${BASE_SHA}" -F force=true --silent; then
        echo "Error: could not reset existing branch ${PR_BRANCH}: ${GH_ERR}" >&2
        echo "  Secrets were already set; re-running is safe." >&2
        exit 1
      fi
      echo "  Branch ${PR_BRANCH} already existed; reset it to ${DEFAULT_BRANCH}@${BASE_SHA:0:7}."
    else
      echo "Error: could not create branch ${PR_BRANCH}: ${GH_ERR}" >&2
      echo "  Secrets were already set; re-running is safe." >&2
      exit 1
    fi
  fi

  WORKFLOW_B64="$(printf '%s\n' "$WORKFLOW_YAML" | base64 | tr -d '\n')"
  API_ARGS=(
    --method PUT
    "repos/${REPO_SLUG}/contents/${WORKFLOW_PATH}"
    -f "message=ci: wire up reusable Coolify deploy workflow"
    -f "content=${WORKFLOW_B64}"
    -f "branch=${TARGET_BRANCH}"
  )
  if [[ -n "$FILE_SHA" ]]; then
    API_ARGS+=(-f "sha=${FILE_SHA}")
  fi

  echo
  echo "Pushing ${WORKFLOW_PATH} to ${REPO_SLUG} (${TARGET_BRANCH})..."
  if ! gh api "${API_ARGS[@]}" --silent; then
    echo "Error: could not write ${WORKFLOW_PATH} to ${TARGET_BRANCH}." >&2
    echo "  Secrets were already set; re-running is safe." >&2
    if [[ "$USE_PR" == "false" ]]; then
      echo "  If ${DEFAULT_BRANCH} is protected, re-run with --pr." >&2
    fi
    exit 1
  fi

  if [[ "$USE_PR" == "true" ]]; then
    if PR_URL="$(gh pr create --repo "$REPO_SLUG" --base "$DEFAULT_BRANCH" --head "$PR_BRANCH" \
        --title "ci: wire up reusable Coolify deploy workflow" \
        --body "Adds ${WORKFLOW_PATH}, which calls ${CI_WORKFLOW_REF}." 2>&1)"; then
      :
    else
      echo "  [warn] Could not open the pull request (it may already exist): ${PR_URL}" >&2
      PR_URL=""
    fi
  fi
fi

echo
case "${WORKFLOW_ACTION}:${USE_PR}" in
  skip:*)
    echo "Done! Secrets are set; ${WORKFLOW_PATH} was already up to date."
    ;;
  *:true)
    echo "Done! Secrets are set; the caller workflow is proposed in a pull request."
    if [[ -n "$PR_URL" ]]; then echo "  PR:       ${PR_URL}"; fi
    ;;
  *)
    echo "Done! All $(( ${#SECRET_KEYS[@]} + 1 )) secrets and the caller workflow are live."
    echo "  Note:     Run 'git pull' locally to sync ${WORKFLOW_PATH}."
    ;;
esac
echo "  Repo:     https://github.com/${REPO_SLUG}"
echo "  Workflow: ${CI_WORKFLOW_REF}"
echo "  Image:    ${IMAGE_NAME}"
