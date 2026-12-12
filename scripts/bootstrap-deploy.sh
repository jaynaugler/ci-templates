#!/usr/bin/env bash
set -euo pipefail

VAULT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/vps-deploy"
VAULT_FILE="${VAULT_DIR}/secrets.env.age"
VAULT_TMP=""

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

trap '[[ -n "$VAULT_TMP" ]] && rm -f "$VAULT_TMP"' EXIT

is_known_key() {
  local candidate="$1" k
  for k in "${META_KEYS[@]}" "${SECRET_KEYS[@]}"; do
    [[ "$k" == "$candidate" ]] && return 0
  done
  return 1
}

# Validate the vault variables currently set in the environment.
# Prints every problem found and returns non-zero if there were any.
validate_vault_vars() {
  local status=0 key val
  local re_ref='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml@[A-Za-z0-9_./-]+$'
  local re_user='^[a-z0-9_.-]+$'
  local re_ip='^100\.([0-9]{1,3}\.){2}[0-9]{1,3}$'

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
  if [[ -n "${VPS_TAILSCALE_IP-}" && ! "$VPS_TAILSCALE_IP" =~ $re_ip ]]; then
    echo "  - VPS_TAILSCALE_IP must be a Tailscale address (100.x.x.x)" >&2
    status=1
  fi
  return "$status"
}

for cmd in gh age base64 tr; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: '$cmd' is required but not installed." >&2
    exit 1
  fi
done

usage() {
  cat <<EOF
Usage: $(basename "$0") [--init | --dry-run | --help]

  --init     Create or rotate the encrypted local credentials vault (${VAULT_FILE})
  --dry-run  Preview the generated .github/workflows/deploy.yml without pushing to GitHub
  --help     Show this help message
EOF
}

init_vault() {
  local reply
  if [[ -f "$VAULT_FILE" ]]; then
    read -r -p "A vault already exists at ${VAULT_FILE}. Replace it? [y/N] " reply
    if [[ ! "$reply" =~ ^[Yy]$ ]]; then
      echo "Aborted; existing vault left untouched." >&2
      exit 1
    fi
  fi

  echo "Creating encrypted deploy vault at: $VAULT_FILE"
  echo

  read -r -p "Reusable workflow ref (e.g. user/ci-templates/.github/workflows/coolify-deploy.yml@v1): " CI_WORKFLOW_REF
  read -r -p "GitLab username (lowercase): " GITLAB_USERNAME
  read -r -p "GITLAB_REGISTRY_USER (gh-actions-push user): " GITLAB_REGISTRY_USER
  read -r -s -p "GITLAB_REGISTRY_TOKEN: " GITLAB_REGISTRY_TOKEN; echo
  read -r -p "TS_OAUTH_CLIENT_ID: " TS_OAUTH_CLIENT_ID
  read -r -s -p "TS_OAUTH_SECRET: " TS_OAUTH_SECRET; echo
  read -r -p "VPS_TAILSCALE_IP (100.x.x.x): " VPS_TAILSCALE_IP
  read -r -s -p "COOLIFY_TOKEN (deploy-only): " COOLIFY_TOKEN; echo
  echo

  GITLAB_USERNAME="$(printf '%s' "$GITLAB_USERNAME" | tr '[:upper:]' '[:lower:]')"
  if ! validate_vault_vars; then
    echo "Error: fix the problems above and re-run --init. Nothing was written." >&2
    exit 1
  fi

  mkdir -p "$VAULT_DIR"
  chmod 700 "$VAULT_DIR"

  # Encrypt to a temp file, then move into place, so a failed or interrupted
  # run never leaves a truncated vault (or destroys the previous one).
  VAULT_TMP="$(mktemp "${VAULT_DIR}/.secrets.env.age.XXXXXX")"
  (
    umask 077
    printf '%s\n' \
      "CI_WORKFLOW_REF=${CI_WORKFLOW_REF}" \
      "GITLAB_USERNAME=${GITLAB_USERNAME}" \
      "GITLAB_REGISTRY_USER=${GITLAB_REGISTRY_USER}" \
      "GITLAB_REGISTRY_TOKEN=${GITLAB_REGISTRY_TOKEN}" \
      "TS_OAUTH_CLIENT_ID=${TS_OAUTH_CLIENT_ID}" \
      "TS_OAUTH_SECRET=${TS_OAUTH_SECRET}" \
      "VPS_TAILSCALE_IP=${VPS_TAILSCALE_IP}" \
      "COOLIFY_TOKEN=${COOLIFY_TOKEN}" \
      | age -p -o "$VAULT_TMP"
  )
  chmod 600 "$VAULT_TMP"
  mv -f "$VAULT_TMP" "$VAULT_FILE"
  VAULT_TMP=""

  echo "Vault saved and locked (mode 600): $VAULT_FILE"
}

DRY_RUN=false
case "${1:-}" in
  --init)
    init_vault
    exit 0
    ;;
  --dry-run)
    DRY_RUN=true
    ;;
  --help|-h)
    usage
    exit 0
    ;;
  "")
    ;;
  *)
    echo "Unknown option: $1" >&2
    usage >&2
    exit 1
    ;;
esac

if [[ ! -f "$VAULT_FILE" ]]; then
  echo "No encrypted vault found at $VAULT_FILE. Run '$0 --init' first." >&2
  exit 1
fi

if [[ "$DRY_RUN" == "false" ]] && ! gh auth status >/dev/null 2>&1; then
  echo "Error: GitHub CLI is not authenticated. Run 'gh auth login' first." >&2
  exit 1
fi

parse_repo_slug() {
  local input="$1"
  input="${input%.git}"
  input="${input%/}"
  input="${input#git@github.com:}"
  input="${input#ssh://git@github.com/}"
  input="${input#https://github.com/}"
  input="${input#http://github.com/}"
  printf '%s' "$input"
}

read -r -p "GitHub repo URL (SSH, HTTPS, or owner/repo): " RAW_REPO
REPO_SLUG="$(parse_repo_slug "$RAW_REPO")"

if [[ ! "$REPO_SLUG" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
  echo "Error: Could not parse 'owner/repo' from '$RAW_REPO'." >&2
  exit 1
fi

REPO_NAME_LOWER="$(printf '%s' "${REPO_SLUG##*/}" | tr '[:upper:]' '[:lower:]')"

read -r -p "Coolify App UUID: " COOLIFY_UUID
if [[ -z "$COOLIFY_UUID" ]]; then
  echo "Error: Coolify App UUID cannot be empty." >&2
  exit 1
fi

read -r -p "GitLab container image sub-name [${REPO_NAME_LOWER}]: " IMAGE_SUBNAME
IMAGE_SUBNAME="${IMAGE_SUBNAME:-$REPO_NAME_LOWER}"
IMAGE_SUBNAME="$(printf '%s' "$IMAGE_SUBNAME" | tr '[:upper:]' '[:lower:]')"

echo
if [[ "$DRY_RUN" == "true" ]]; then
  echo "[DRY RUN] Unlocking vault to render preview for ${REPO_SLUG}..."
else
  echo "Unlocking vault to push secrets to ${REPO_SLUG}..."
fi

for key in "${META_KEYS[@]}" "${SECRET_KEYS[@]}"; do
  printf -v "$key" '%s' ""
done

# Decrypt fully and validate BEFORE touching the target repo, so a bad vault
# can never leave the repo with a half-updated set of secrets.
if ! VAULT_PLAIN="$(age -d "$VAULT_FILE")"; then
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
done <<< "$VAULT_PLAIN"
unset VAULT_PLAIN

GITLAB_USERNAME="$(printf '%s' "$GITLAB_USERNAME" | tr '[:upper:]' '[:lower:]')"
if ! validate_vault_vars; then
  echo "Error: vault has missing or invalid entries (listed above). Re-run with --init." >&2
  exit 1
fi

for key in "${SECRET_KEYS[@]}"; do
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "  [dry-run] Would set secret: $key"
  else
    printf '%s' "${!key}" | gh secret set "$key" --repo "$REPO_SLUG"
    echo "  [ok] Secret set: $key"
  fi
done

if [[ "$DRY_RUN" == "true" ]]; then
  echo "  [dry-run] Would set secret: COOLIFY_APP_UUID"
else
  printf '%s' "$COOLIFY_UUID" | gh secret set "COOLIFY_APP_UUID" --repo "$REPO_SLUG"
  echo "  [ok] Secret set: COOLIFY_APP_UUID"
fi

IMAGE_NAME="registry.gitlab.com/${GITLAB_USERNAME}/containers/${IMAGE_SUBNAME}"

WORKFLOW_YAML=$(cat <<'EOF'
name: Build and Deploy

on:
  push:
    branches: ["main"]
  pull_request:
    branches: ["main"]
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
      deploy: ${{ github.event_name != 'pull_request' }}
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

if [[ "$DRY_RUN" == "true" ]]; then
  echo
  echo "--- [DRY RUN] Generated .github/workflows/deploy.yml ---"
  printf '%s\n' "$WORKFLOW_YAML"
  echo "--- End Preview ---"
  exit 0
fi

WORKFLOW_B64="$(printf '%s\n' "$WORKFLOW_YAML" | base64 | tr -d '\n')"

DEFAULT_BRANCH="$(gh api "repos/${REPO_SLUG}" --jq '.default_branch')"
EXISTING_SHA="$(gh api "repos/${REPO_SLUG}/contents/.github/workflows/deploy.yml?ref=${DEFAULT_BRANCH}" --jq '.sha' 2>/dev/null || true)"

API_ARGS=(
  --method PUT
  "repos/${REPO_SLUG}/contents/.github/workflows/deploy.yml"
  -f "message=ci: wire up reusable Coolify deploy workflow"
  -f "content=${WORKFLOW_B64}"
  -f "branch=${DEFAULT_BRANCH}"
)

if [[ -n "$EXISTING_SHA" ]]; then
  API_ARGS+=(-f "sha=${EXISTING_SHA}")
fi

echo
echo "Pushing .github/workflows/deploy.yml to ${REPO_SLUG} (${DEFAULT_BRANCH})..."
gh api "${API_ARGS[@]}" --silent

echo
echo "Done! All $(( ${#SECRET_KEYS[@]} + 1 )) secrets and the caller workflow are live."
echo "  Repo:     https://github.com/${REPO_SLUG}"
echo "  Workflow: ${CI_WORKFLOW_REF}"
echo "  Image:    ${IMAGE_NAME}"
echo "  Note:     Run 'git pull' locally to sync .github/workflows/deploy.yml."