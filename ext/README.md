# Codex Extensions

This directory contains helper assets for running Codex outside the main
workspace. The runtime-specific material lives under the target directories,
while shared protocol and example assets stay here.

Fork-specific changes live under `ext/` and in
`.github/workflows/surestinfo-codex-upgrade.yml`. All other files follow the
official upstream release.

## Runtime targets

- `docker/pi/` - builds a Docker image that packages the Codex CLI,
  `codex-app-server`, and TCP proxies for the app server and Codex SDK. See
  [docker/pi/README.md](docker/pi/README.md).
- `vm/pi/` - builds a Firecracker-oriented root filesystem for running the
  Codex app-server proxy inside a disposable microVM. See
  [vm/pi/README.md](vm/pi/README.md).

## Shared assets

- `app-server-protocol-export/` - Generated TypeScript bindings and JSON
  Schemas used as a development reference for the Codex app-server protocol.
- `examples/` - Standalone scripts that demonstrate talking to the app server
  and SDK proxy. These are most often used with the Docker proxy workflow.

## Upgrade Codex

Open the fork's [Actions tab](https://github.com/ForGoodTech/codex/actions),
select **Upgrade Codex → Run workflow** on `main`, and choose **prepare**.
The scheduled check also prepares a candidate every six hours when there is a
new stable release. Preparation replays the fork commits onto the official
upstream tag, updates the Docker defaults, builds Codex, and commits the new
protocol snapshot at the tip.

The run summary shows the replayed commits and links to a draft review PR.
Its base is the rebased fork tip before the new Docker and export commits,
so **Files changed** shows the changes made for this release. As the fork
owner, click **Ready for review**, then **Files changed → Review changes →
Approve → Submit review**. Leave the PR open for publishing. The workflow
reuses an existing review PR for the same release and starting `main` commit.

Return to **Upgrade Codex → Run workflow** on `main`, select **publish**,
and enter the approved review PR number. Publishing verifies the approval
and build record for the exact candidate, archives the previous `main` tip,
tags the new pin, moves `main` to the rebased candidate, and closes the
review PR. If `main` has moved since preparation, prepare and review a new
candidate from the current `main`.

Before the first upgrade, create a
[fine-grained personal access token](https://github.com/settings/personal-access-tokens/new)
with **Only select repositories** set to `ForGoodTech/codex` and **Read and write**
access for **Contents** and **Workflows**. Save it as a repository Actions secret
named `CODEX_UPGRADE_PUSH_TOKEN` under **Settings → Secrets and variables →
Actions**. GitHub requires the Workflows permission when a release changes
upstream workflow files. The token pushes the review branches and publishes
the approved `main` update and its tags.
Under **Settings → Actions → General**, allow GitHub Actions to create pull
requests so the built-in token can open the draft. Update the repository
secret when the token expires.

## Manual protocol exports

On a fork checkout prepared for an official release, run this Bash block
from the Codex repository root. Rustup selects the toolchain from the checkout
and Cargo builds the CLI from source. The block reads the release version
from the Cargo workspace and exports TypeScript and
JSON Schema, including experimental APIs, and replaces the previous snapshot
after both exports succeed.

```bash
(
  set -euo pipefail
  release=$(python3 -c 'import tomllib; print("rust-v" + tomllib.load(open("codex-rs/Cargo.toml", "rb"))["workspace"]["package"]["version"])')
  [[ "$release" =~ ^rust-v[0-9]+\.[0-9]+\.[0-9]+$ ]]
  protocol_export_dir=$(mktemp -d "$PWD/ext/.app-server-protocol-export.XXXXXXXX")
  trap 'rm -rf -- "$protocol_export_dir"' EXIT

  (
    cd codex-rs
    cargo run -p codex-cli --bin codex -- \
      app-server generate-ts --experimental \
      --out "$protocol_export_dir"

    cargo run -p codex-cli --bin codex -- \
      app-server generate-json-schema --experimental \
      --out "$protocol_export_dir"
  )

  printf '%s\n' "$release" > "$protocol_export_dir/.codex-release"
  rm -rf -- ext/app-server-protocol-export
  mv -- "$protocol_export_dir" ext/app-server-protocol-export
  git diff --stat -- ext/app-server-protocol-export
  git status --short -- ext/app-server-protocol-export
)
```

Review, commit, and push the changes under `ext/app-server-protocol-export/`,
including `.codex-release`. SurestInfo CI checks the marker against the pinned
runtime version.
