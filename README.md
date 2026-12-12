# ci-templates

Reusable GitHub Actions workflow and Dockerfile templates for building a container image, pushing it to the GitLab Container Registry, and triggering a [Coolify](https://coolify.io) deployment over [Tailscale](https://tailscale.com).

## What's here

| Path | Purpose |
| --- | --- |
| `.github/workflows/coolify-deploy.yml` | Reusable workflow (`workflow_call`): build with Buildx, push to GitLab CR, join the tailnet as an ephemeral node, call the Coolify deploy API. |
| `dockerfiles/fastapi.Dockerfile` | Multi-stage Python 3.13 / uvicorn image (non-root, port 8000, healthcheck on `/api/health`). |
| `dockerfiles/sveltekit-pnpm.Dockerfile` | Multi-stage Node 24 / pnpm SvelteKit image (non-root, port 3000, healthcheck on `/api/health`). |
| `dockerfiles/static-zensical.Dockerfile` | Static-site build served by unprivileged nginx (port 8080). |
| `scripts/bootstrap-deploy.sh` | Wires a repo up to the reusable workflow: pushes the required secrets and a caller `deploy.yml`. |
| `tests/bootstrap-deploy.test.sh` | Offline tests for the bootstrap script (stubbed `age` and `gh`). |

## Using the reusable workflow

A caller workflow looks like this (the bootstrap script generates it for you):

```yaml
jobs:
  deploy:
    uses: OWNER/ci-templates/.github/workflows/coolify-deploy.yml@v1
    with:
      image-name: registry.gitlab.com/<gitlab-user>/containers/<name>
      deploy: ${{ github.event_name != 'pull_request' && github.ref == 'refs/heads/main' }}
    secrets:
      GITLAB_REGISTRY_USER: ${{ secrets.GITLAB_REGISTRY_USER }}
      GITLAB_REGISTRY_TOKEN: ${{ secrets.GITLAB_REGISTRY_TOKEN }}
      TS_OAUTH_CLIENT_ID: ${{ secrets.TS_OAUTH_CLIENT_ID }}
      TS_OAUTH_SECRET: ${{ secrets.TS_OAUTH_SECRET }}
      VPS_TAILSCALE_IP: ${{ secrets.VPS_TAILSCALE_IP }}
      COOLIFY_TOKEN: ${{ secrets.COOLIFY_TOKEN }}
      COOLIFY_APP_UUID: ${{ secrets.COOLIFY_APP_UUID }}
```

With `deploy: false` (pull requests) the image is built but not pushed, and no registry login, Tailscale connection or deploy happens.

### Inputs

| Input | Default | Description |
| --- | --- | --- |
| `image-name` | *(required)* | Full GitLab registry path, without a tag. Tagged `:latest` and `:sha-<7 chars>`. |
| `context` | `.` | Docker build context. |
| `dockerfile` | `Dockerfile` | Path to the Dockerfile. |
| `build-args` | `""` | Newline-separated `KEY=VALUE` build args. |
| `target` | `""` | Optional build stage target. |
| `deploy` | `true` | Push the image and trigger the Coolify deploy. |

### Secrets

Every caller repo needs these (all are supplied by the caller; nothing is stored in this repo):

| Secret | What it is |
| --- | --- |
| `GITLAB_REGISTRY_USER` / `GITLAB_REGISTRY_TOKEN` | GitLab credentials with registry push access. |
| `TS_OAUTH_CLIENT_ID` / `TS_OAUTH_SECRET` | Tailscale OAuth client allowed to create nodes tagged `tag:ci`. |
| `VPS_TAILSCALE_IP` | The Coolify host's Tailscale address (`100.64.0.0/10`). |
| `COOLIFY_TOKEN` | Coolify API token. Use a deploy-only token. |
| `COOLIFY_APP_UUID` | UUID of the Coolify application to deploy. |

Your tailnet ACLs must allow `tag:ci` to reach the Coolify host on port 8000.

## Bootstrapping a repo

`scripts/bootstrap-deploy.sh` keeps the shared credentials in a local [age](https://github.com/FiloSottile/age)-encrypted vault (`~/.config/vps-deploy/secrets.env.age`, never inside a repo) and pushes them to any repo with the [GitHub CLI](https://cli.github.com). Requires `gh` (authenticated), `age`, `base64`, `tr`, `diff` and `mktemp`, plus **Bash 5.1 or newer**. The script decrypts the vault in memory and refuses to run on older Bash, which can back here-strings with a temp file on disk. macOS ships Bash 3.2, so install a current one (`brew install bash`) and make sure it comes first on your `PATH`.

```bash
scripts/bootstrap-deploy.sh --init                   # create / replace the encrypted vault
scripts/bootstrap-deploy.sh --dry-run                # preview secrets, existing-file diff, generated workflow
scripts/bootstrap-deploy.sh                          # set secrets + commit .github/workflows/deploy.yml
scripts/bootstrap-deploy.sh --pr                     # propose deploy.yml in a pull request instead
scripts/bootstrap-deploy.sh --secrets-only           # push secrets only; never touch the workflow
scripts/bootstrap-deploy.sh --rotate COOLIFY_TOKEN   # change one vault entry
```

To rotate a credential, run `--rotate KEY` once, then `--secrets-only` for each repo. `--secrets-only` is also the right mode for repos whose `deploy.yml` you've customized, since it never reads or replaces the workflow.

Two vault entries are not secrets but feed the generated workflow: `CI_WORKFLOW_REF` and `GITLAB_USERNAME`. After changing either with `--rotate`, `--secrets-only` will not pick it up; run the script normally (or with `--pr`) on each repo to regenerate `deploy.yml`.

Behaviour worth knowing:

- The vault is fully decrypted and validated **before** anything is sent to GitHub, so a bad vault never leaves a repo half-configured.
- If `deploy.yml` already exists, you see a diff and are asked before it is replaced (`--yes` skips the prompt; `--pr` never needs one).
- The generated workflow uses the repo's real default branch for its triggers and only deploys from that branch.
- Use `--pr` when the default branch is protected. If the `ci/wire-coolify-deploy` branch is left over from an earlier run, it is reset to the current default-branch tip, so the new PR never carries stale history.

## Development

```bash
bash tests/bootstrap-deploy.test.sh   # offline; no credentials or network needed
```

CI (`.github/workflows/lint.yml`) runs ShellCheck, the test suite, actionlint and hadolint.

Third-party actions are pinned to commit SHAs (with a `# vN` comment) so a moved tag can't run untrusted code with your secrets; Dependabot (`.github/dependabot.yml`) opens a weekly PR to keep them current.

## License

[MIT](LICENSE)
