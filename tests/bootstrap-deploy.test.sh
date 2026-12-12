#!/usr/bin/env bash
# Offline tests for scripts/bootstrap-deploy.sh.
# `age` and `gh` are replaced by stubs on PATH, so no credentials, network or
# real GitHub repo are involved. Run: bash tests/bootstrap-deploy.test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${ROOT}/scripts/bootstrap-deploy.sh"

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/cfg/vps-deploy"

export T
export XDG_CONFIG_HOME="$T/cfg"
export FIXTURE="$T/fixture.env"
export GH_LOG="$T/gh.log"
VAULT="$T/cfg/vps-deploy/secrets.env.age"
PATH="$T/bin:$PATH"

# --- stubs -------------------------------------------------------------------
cat > "$T/bin/age" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "-d" ]]; then
  [[ -n "${AGE_FAIL:-}" ]] && exit 1
  cat "$FIXTURE"
else
  out=""
  while [[ $# -gt 0 ]]; do [[ "$1" == "-o" ]] && out="$2"; shift; done
  cat > "$out"
fi
EOF

cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "GH: $*" >> "$GH_LOG"
case "$*" in
  "auth status"*)
    [[ -n "${GH_UNAUTH:-}" ]] && exit 1; exit 0 ;;
  *"secret set"*)
    cat > /dev/null ;;
  "api repos/me/app --jq"*)
    [[ -n "${REPO_FAIL:-}" ]] && { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    echo "${STUB_BRANCH:-main}" ;;
  *"git/ref/heads"*)
    [[ -n "${BASE_FAIL:-}" ]] && { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
    echo basesha ;;
  *"--method POST"*)
    [[ -n "${POST_EXISTS:-}" ]] && { echo "gh: Reference already exists (HTTP 422)" >&2; exit 1; }
    [[ -n "${POST_FORBIDDEN:-}" ]] && { echo "gh: Forbidden (HTTP 403)" >&2; exit 1; }
    exit 0 ;;
  *"--method PATCH"*)
    echo "$*" >> "$T/patch.log"
    [[ -n "${PATCH_FAIL:-}" ]] && { echo "gh: Validation Failed (HTTP 422)" >&2; exit 1; }
    exit 0 ;;
  *"--method PUT"*)
    echo "$*" >> "$T/put.log"; exit 0 ;;
  *"contents/.github/workflows/deploy.yml?ref="*)
    case "${FILE_MODE:-absent}" in
      absent) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
      same)   echo "sha123 $(base64 < "$T/gen.yml" | tr -d '\n')" ;;
      differs) echo "sha123 $(printf 'name: old\n' | base64 | tr -d '\n')" ;;
      err)    echo "gh: HTTP 500" >&2; exit 1 ;;
      noisy)  echo "gh: a warning on stderr" >&2; echo "sha123 $(printf 'name: old\n' | base64 | tr -d '\n')" ;;
    esac ;;
  "pr create"*)
    echo "https://github.com/me/app/pull/1" ;;
esac
exit 0
EOF
chmod +x "$T/bin/age" "$T/bin/gh"

write_good_fixture() {
  cat > "$FIXTURE" <<'EOF'
CI_WORKFLOW_REF=me/ci-templates/.github/workflows/coolify-deploy.yml@v1
GITLAB_USERNAME=MeUser
GITLAB_REGISTRY_USER=u
GITLAB_REGISTRY_TOKEN=tok==
TS_OAUTH_CLIENT_ID=cid
TS_OAUTH_SECRET=sec
VPS_TAILSCALE_IP=100.64.1.2
COOLIFY_TOKEN=ct
EOF
}

# --- harness -----------------------------------------------------------------
PASS=0
FAIL=0
OUT=""
RC=0

# run ARGS...  (stdin answers come from $INPUT; stdout+stderr land in $OUT)
run() {
  : > "$GH_LOG"; : > "$T/put.log"; : > "$T/patch.log"
  OUT="$(printf '%b' "$INPUT" | bash "$SCRIPT" "$@" 2>&1)"
  RC=$?
}

count_log() { grep -c -- "$1" "$GH_LOG" 2>/dev/null || true; }

check() { # name, condition-result(0/1)
  if [[ "$2" -eq 0 ]]; then
    PASS=$((PASS + 1)); echo "  ok   $1"
  else
    FAIL=$((FAIL + 1)); echo "  FAIL $1"; echo "       rc=$RC; output tail:"; printf '%s\n' "$OUT" | tail -8 | sed 's/^/       | /'
  fi
}
rc_is()       { [[ "$RC" -eq "$1" ]]; }
out_has()     { [[ "$OUT" == *"$1"* ]]; }
out_lacks()   { [[ "$OUT" != *"$1"* ]]; }
secret_sets() { [[ "$(count_log 'secret set')" -eq "$1" ]]; }
puts()        { [[ "$(count_log 'method PUT')" -eq "$1" ]]; }
patches()     { [[ "$(count_log 'method PATCH')" -eq "$1" ]]; }
no_branch_lookup() { [[ "$(count_log 'api repos/me/app --jq')" -eq 0 ]]; }
gh_log_empty() { [[ ! -s "$GH_LOG" ]]; }
content_lookups() { [[ "$(count_log 'contents/')" -eq "$1" ]]; }
vault_mode_600() { [[ "$(stat -c %a "$VAULT")" == 600 ]]; }   # GNU stat (Linux/CI)
vault_dir_clean() { [[ "$(find "$T/cfg/vps-deploy" -type f | wc -l)" -eq 1 ]]; }

# Default answers: repo, Coolify UUID, default image sub-name
INPUT='me/app\nabcdefgh12\n\n'
touch "$VAULT"
write_good_fixture

# Render once to get the exact YAML the script generates (for the "identical" case).
run --dry-run
printf '%s\n' "$OUT" | sed -n '/^--- \[DRY RUN\]/,/^--- End/p' | sed '1d;$d' > "$T/gen.yml"

echo "Vault validation"
write_good_fixture; sed -i '/COOLIFY_TOKEN/d' "$FIXTURE"
run;           check "missing entry: aborts"                 "$(rc_is 1; echo $?)"
check "missing entry: pushes no secrets"                     "$(secret_sets 0; echo $?)"
write_good_fixture; sed -i 's/^VPS_TAILSCALE_IP=.*/VPS_TAILSCALE_IP=1.2.3.4/' "$FIXTURE"
run;           check "non-Tailscale IP rejected"             "$(out_has 'VPS_TAILSCALE_IP must be'; echo $?)"
write_good_fixture; sed -i 's/^VPS_TAILSCALE_IP=.*/VPS_TAILSCALE_IP=100.300.1.1/' "$FIXTURE"
run;           check "out-of-range octet rejected"           "$(out_has 'VPS_TAILSCALE_IP must be'; echo $?)"
write_good_fixture; sed -i 's/^VPS_TAILSCALE_IP=.*/VPS_TAILSCALE_IP=100.200.1.1/' "$FIXTURE"
run;           check "100.200.x.x (outside 100.64/10) rejected" "$(out_has 'VPS_TAILSCALE_IP must be'; echo $?)"
write_good_fixture; echo "FOO=bar" >> "$FIXTURE"
run;           check "unknown entry ignored with warning"    "$(out_has 'Ignoring unknown vault entry: FOO'; echo $?)"
check "unknown entry is not pushed as a secret"              "$(secret_sets 7; echo $?)"
write_good_fixture
AGE_FAIL=1 run; check "decrypt failure: clear error"        "$(out_has 'could not decrypt'; echo $?)"
check "decrypt failure: pushes nothing"                      "$(secret_sets 0; echo $?)"

echo "Repo input validation"
INPUT='me/app\nshort\n' run;                check "bad Coolify UUID rejected"      "$(out_has 'Coolify App UUID must be'; echo $?)"
INPUT='me/app\nabcdefgh12\na//b\n' run;     check "image name a//b rejected"       "$(out_has 'not a valid container image name'; echo $?)"
INPUT='me/app\nabcdefgh12\na/../b\n' run;   check "image name a/../b rejected"     "$(out_has 'not a valid container image name'; echo $?)"
INPUT='me/app\nabcdefgh12\nteam/web-app\n' run --dry-run
check "nested image name team/web-app accepted"              "$(out_has 'containers/team/web-app'; echo $?)"
INPUT='me/..\nabcdefgh12\n\n' run;          check "repo name '..' rejected"        "$(out_has "Could not parse"; echo $?)"
INPUT='https://github.com/me/app.git/\nabcdefgh12\n\n' run --dry-run
check "URL with .git/ parsed to me/app"                      "$(out_has 'preview for me/app'; echo $?)"
INPUT='' run;                               check "EOF on stdin: clear error"      "$(out_has 'no input available'; echo $?)"
INPUT='me/app\nabcdefgh12\n\n'

echo "Existing deploy.yml handling"
FILE_MODE=absent run;  check "absent: 7 secrets + 1 PUT"     "$(secret_sets 7 && puts 1; echo $?)"
FILE_MODE=same run;    check "identical: secrets set, no PUT" "$(secret_sets 7 && puts 0; echo $?)"
INPUT='me/app\nabcdefgh12\n\nn\n' FILE_MODE=differs run
check "differs + decline: aborts"                            "$(rc_is 1; echo $?)"
check "differs + decline: nothing changed"                   "$(secret_sets 0 && puts 0; echo $?)"
check "differs: diff is shown"                               "$(out_has '+name: Build and Deploy'; echo $?)"
FILE_MODE=differs run --yes; check "differs + --yes: replaces without prompt" "$(secret_sets 7 && puts 1; echo $?)"
FILE_MODE=err run;     check "lookup 500: aborts"            "$(rc_is 1; echo $?)"
check "lookup 500: nothing changed"                          "$(secret_sets 0 && puts 0; echo $?)"
FILE_MODE=noisy run --yes
check "stderr noise does not corrupt parsing"                "$(rc_is 0 && puts 1; echo $?)"
REPO_FAIL=1 run;       check "unreadable repo: aborts, nothing changed" "$(rc_is 1 && secret_sets 0; echo $?)"

echo "Default branch handling"
STUB_BRANCH=master FILE_MODE=absent run --dry-run
check "triggers use the real default branch"                 "$(out_has 'branches: ["master"]'; echo $?)"
check "deploy guard uses the real default branch"            "$(out_has "github.ref == 'refs/heads/master'"; echo $?)"
check "no leftover placeholder"                              "$(out_lacks '__DEFAULT_BRANCH__'; echo $?)"
FILE_MODE=absent run --dry-run
check "main repo: deploy guard present"                      "$(out_has "github.ref == 'refs/heads/main'"; echo $?)"

echo "--pr mode"
FILE_MODE=differs run --pr
check "--pr: no confirmation prompt, PR opened"              "$(rc_is 0 && out_has 'pull/1'; echo $?)"
check "--pr: branch created + file PUT"                      "$(puts 1 && [[ "$(count_log 'method POST')" -eq 1 ]]; echo $?)"
POST_EXISTS=1 FILE_MODE=differs run --pr
check "--pr: stale branch is reset, not reused"              "$(rc_is 0 && out_has 'already existed; reset it to main@basesha'; echo $?)"
check "--pr: reset is a forced PATCH to the default tip"     "$(patches 1 && grep -q 'git/refs/heads/ci/wire-coolify-deploy' "$T/patch.log" && grep -q 'sha=basesha' "$T/patch.log" && grep -q 'force=true' "$T/patch.log"; echo $?)"
check "--pr: file is written once, using default-branch sha" "$(puts 1 && grep -q 'sha=sha123' "$T/put.log"; echo $?)"
POST_EXISTS=1 PATCH_FAIL=1 FILE_MODE=differs run --pr
check "--pr: failed reset aborts with the real error"        "$(rc_is 1 && out_has 'could not reset existing branch' && out_has 'HTTP 422' && puts 0; echo $?)"
FILE_MODE=differs run --pr
check "--pr: fresh branch needs no reset"                    "$(rc_is 0 && patches 0; echo $?)"
POST_FORBIDDEN=1 FILE_MODE=differs run --pr
check "--pr: real branch error is surfaced, not masked"      "$(rc_is 1 && out_has 'Forbidden' && out_lacks 'already exists; updating it'; echo $?)"
check "--pr: failed branch creation writes no file"          "$(puts 0; echo $?)"
BASE_FAIL=1 FILE_MODE=differs run --pr
check "--pr: base ref failure aborts BEFORE any secret"      "$(rc_is 1 && secret_sets 0; echo $?)"

echo "--dry-run"
FILE_MODE=differs run --dry-run
check "dry-run: no mutations"                                "$(secret_sets 0 && puts 0 && [[ "$(count_log 'method POST')" -eq 0 ]]; echo $?)"
check "dry-run: shows diff and plan"                         "$(out_has 'DIFFERS' && out_has 'Would commit'; echo $?)"
FILE_MODE=absent run --dry-run --pr
check "dry-run --pr: describes PR plan"                      "$(out_has 'open a pull request'; echo $?)"
GH_UNAUTH=1 run --dry-run
check "dry-run works unauthenticated"                        "$(rc_is 0 && out_has 'not authenticated'; echo $?)"
GH_UNAUTH=1 run
check "real run requires gh auth"                            "$(rc_is 1 && secret_sets 0; echo $?)"

echo "--secrets-only"
INPUT='me/app\nabcdefgh12\n' FILE_MODE=differs run --secrets-only
check "secrets-only: sets all 7 secrets"                     "$(rc_is 0 && secret_sets 7; echo $?)"
check "secrets-only: customized workflow is never touched"   "$(puts 0 && [[ "$(count_log 'method POST')" -eq 0 ]] && patches 0; echo $?)"
check "secrets-only: no workflow lookup or replace prompt"   "$(content_lookups 0 && out_lacks 'Replace' && out_lacks 'DIFFERS'; echo $?)"
check "secrets-only: no default-branch lookup"               "$(no_branch_lookup; echo $?)"
check "secrets-only: says the workflow was left untouched"   "$(out_has 'was left untouched'; echo $?)"
INPUT='me/app\n\n' run --secrets-only
check "secrets-only: blank UUID keeps the existing secret"   "$(rc_is 0 && secret_sets 6 && out_has 'COOLIFY_APP_UUID left as-is'; echo $?)"
INPUT='me/app\nshort\n' run --secrets-only
check "secrets-only: a non-blank bad UUID is still rejected" "$(rc_is 1 && out_has 'Coolify App UUID must be' && secret_sets 0; echo $?)"
INPUT='me/app\nabcdefgh12\n' run --secrets-only --dry-run
check "secrets-only --dry-run: lists secrets, mutates nothing" "$(rc_is 0 && secret_sets 0 && out_has 'Would set secret: COOLIFY_TOKEN'; echo $?)"
GH_UNAUTH=1 INPUT='me/app\nabcdefgh12\n' run --secrets-only --dry-run
check "secrets-only --dry-run works unauthenticated"         "$(rc_is 0; echo $?)"
write_good_fixture; sed -i '/COOLIFY_TOKEN/d' "$FIXTURE"
INPUT='me/app\nabcdefgh12\n' run --secrets-only
check "secrets-only: bad vault pushes nothing"               "$(rc_is 1 && secret_sets 0; echo $?)"
write_good_fixture
run --secrets-only --pr;   check "secrets-only with --pr rejected"        "$(rc_is 1 && out_has 'never touches the workflow'; echo $?)"
run --secrets-only --yes;  check "secrets-only with --yes rejected"       "$(rc_is 1 && out_has 'never touches the workflow'; echo $?)"
run --init --secrets-only; check "secrets-only with --init rejected"      "$(rc_is 1 && out_has 'only apply when pushing'; echo $?)"
INPUT='newtok==\n' run --rotate COOLIFY_TOKEN
check "rotate: points at --secrets-only"                     "$(out_has "--secrets-only' for each repo"; echo $?)"
INPUT='me/app\nabcdefgh12\n\nn\n' FILE_MODE=differs run
check "declined replace hints at --secrets-only"             "$(rc_is 1 && out_has 're-run with --secrets-only'; echo $?)"
INPUT='me/app\nabcdefgh12\n\n'

echo "Bash version guard"
BOOTSTRAP_MIN_BASH=99.0 run
check "too-old Bash: refuses to run"                         "$(rc_is 1 && out_has 'needs Bash 99.0+' && out_has 'brew install bash'; echo $?)"
check "too-old Bash: nothing decrypted, no gh calls"         "$(gh_log_empty; echo $?)"
BOOTSTRAP_MIN_BASH=99.0 run --init
check "too-old Bash: also guards --init/--rotate paths"      "$(rc_is 1 && out_has 'needs Bash 99.0+'; echo $?)"
BOOTSTRAP_MIN_BASH=99.0 run --help
check "too-old Bash: --help still works"                     "$(rc_is 0 && out_has 'Usage:'; echo $?)"
BOOTSTRAP_MIN_BASH=nonsense run --help
check "malformed override falls back to 5.1 (and --help ok)" "$(rc_is 0; echo $?)"

echo "--init / --rotate"
INPUT='n\n' run --init
check "init: declining keeps existing vault"                 "$(rc_is 1; echo $?)"
before="$(md5sum < "$VAULT")"
INPUT='y\nme/ci/.github/workflows/x.yml@v1\nUser\nu\ntok\ncid\nsec\n10.0.0.1\nct\n' run --init
check "init: invalid IP writes nothing"                      "$(rc_is 1 && [[ "$before" == "$(md5sum < "$VAULT")" ]]; echo $?)"
INPUT='y\nme/ci/.github/workflows/x.yml@v1\nUser\nu\ntok\ncid\nsec\n100.101.1.2\nct\n' run --init
check "init: valid input replaces vault"                     "$(rc_is 0 && grep -q 'GITLAB_USERNAME=user' "$VAULT"; echo $?)"
check "init: vault is mode 600"                              "$(vault_mode_600; echo $?)"
check "init: no temp files left behind"                      "$(vault_dir_clean; echo $?)"
write_good_fixture
INPUT='newtok==\n' run --rotate COOLIFY_TOKEN
check "rotate: updates the entry"                            "$(rc_is 0 && grep -q 'COOLIFY_TOKEN=newtok==' "$VAULT"; echo $?)"
before="$(md5sum < "$VAULT")"
INPUT='1.2.3.4\n' run --rotate VPS_TAILSCALE_IP
check "rotate: invalid value writes nothing"                 "$(rc_is 1 && [[ "$before" == "$(md5sum < "$VAULT")" ]]; echo $?)"
run --rotate NOPE;     check "rotate: unknown key rejected"  "$(rc_is 1 && out_has 'unknown vault entry'; echo $?)"
run --rotate;          check "rotate: missing KEY rejected"  "$(rc_is 1 && out_has 'needs a KEY'; echo $?)"

echo "Flag handling"
run --init --rotate COOLIFY_TOKEN; check "--init with --rotate rejected" "$(rc_is 1 && out_has 'mutually exclusive'; echo $?)"
run --init --dry-run;              check "--init with --dry-run rejected" "$(rc_is 1 && out_has 'only apply when pushing'; echo $?)"
run --bogus;                       check "unknown option rejected"        "$(rc_is 1 && out_has 'Unknown option'; echo $?)"

echo
echo "Passed: ${PASS}  Failed: ${FAIL}"
[[ "$FAIL" -eq 0 ]]
