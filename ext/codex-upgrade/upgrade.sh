#!/usr/bin/env bash
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

readonly upstream_url=https://github.com/openai/codex.git
readonly workflow_file=.github/workflows/surestinfo-codex-upgrade.yml
readonly snapshot_dir=ext/app-server-protocol-export
readonly stable_tag_pattern='^rust-v[0-9]+\.[0-9]+\.[0-9]+$'
readonly docker_release_files=(
  ext/docker/pi/README.md
  ext/docker/pi/build_image.sh
  ext/docker/pi-camera/README.md
  ext/docker/pi-camera/build_image.sh
  ext/docker/pi-web/README.md
  ext/docker/pi-web/build_image.sh
)

fail() {
  echo "::error::$*" >&2
  exit 1
}

check_release_tag() {
  [[ "$1" =~ $stable_tag_pattern ]] || fail "Expected an official stable Codex release tag, got $1"
}

workspace_release() {
  python3 -c 'import tomllib; print("rust-v" + tomllib.load(open("codex-rs/Cargo.toml", "rb"))["workspace"]["package"]["version"])'
}

upgrade_branch() {
  printf 'automation/codex-upgrade-%s\n' "${1#rust-v}"
}

find_pull_request() {
  gh pr list --repo "$GITHUB_REPOSITORY" --base main --head "$1" --state all \
    --limit 1 --json state,url --jq '.[0] | if . == null then "" else "\(.state) \(.url)" end'
}

describe_existing_pr() {
  printf 'The pull request for %s already exists (%s).\n' "$1" "$2" >> "$GITHUB_STEP_SUMMARY"
}

plan() {
  local release current_release protocol_release existing_pr
  release="$(gh api repos/openai/codex/releases/latest --jq .tag_name)"
  check_release_tag "$release"
  current_release="$(workspace_release)"
  check_release_tag "$current_release"
  protocol_release="$(git show "HEAD:$snapshot_dir/.codex-release" 2>/dev/null || true)"

  if [[ "$release" == "$current_release" && "$release" == "$protocol_release" ]]; then
    printf 'Fork main already has %s and its protocol export.\n' "$release" >> "$GITHUB_STEP_SUMMARY"
    return
  fi
  if [[ "$(printf '%s\n' "$release" "$current_release" | sort -V | tail -n1)" != "$release" ]]; then
    printf 'Fork main is already newer (%s) than the current upstream release (%s).\n' \
      "$current_release" "$release" >> "$GITHUB_STEP_SUMMARY"
    return
  fi

  existing_pr="$(find_pull_request "$(upgrade_branch "$release")")"
  if [[ -n "$existing_pr" ]]; then
    describe_existing_pr "$release" "$existing_pr"
    return
  fi
  [[ "${PUSH_TOKEN_CONFIGURED:-}" == true ]] ||
    fail 'Add the CODEX_UPGRADE_PUSH_TOKEN repository Actions secret before running an upgrade. See ext/README.md.'
  printf 'release=%s\n' "$release" >> "$GITHUB_OUTPUT"
}

fetch_release() {
  check_release_tag "$1"
  git fetch --no-tags --depth=1 "$upstream_url" "refs/tags/$1"
  git rev-parse 'FETCH_HEAD^{commit}'
}

verify_source() {
  local upstream_commit="$1"
  git diff --cached --quiet "$upstream_commit" -- . \
    ':(top,exclude)ext' ":(top,exclude,literal)$workflow_file" ||
    fail "Staged source differs from the official release outside ext/ and $workflow_file."
}

prepare() {
  local upstream_commit
  upstream_commit="$(fetch_release "$CODEX_RELEASE")"
  git restore --source="$upstream_commit" --staged --worktree -- . \
    ':(top,exclude)ext' ":(top,exclude,literal)$workflow_file"
  [[ "$(workspace_release)" == "$CODEX_RELEASE" ]] ||
    fail "The official tag $CODEX_RELEASE does not match the Codex workspace version."
  verify_source "$upstream_commit"

  perl -pi -e 's/rust-v[0-9]+\.[0-9]+\.[0-9]+(?![\w.-])/$ENV{CODEX_RELEASE}/g' \
    "${docker_release_files[@]}"
  git add -- "${docker_release_files[@]}"
  printf 'upstream_commit=%s\n' "$upstream_commit" >> "$GITHUB_OUTPUT"
}

export_protocol() {
  local codex_bin generated_dir
  codex_bin="$CARGO_TARGET_DIR/debug/codex"
  generated_dir="$(mktemp -d "$RUNNER_TEMP/codex-protocol.XXXXXXXX")"
  (
    cd codex-rs
    # Some official release tags need Cargo to refresh the lockfile to build.
    # Restore the tagged copy from the index before packaging the upgrade.
    cargo build -p codex-cli --bin codex
    git restore --worktree -- Cargo.lock
    "$codex_bin" app-server generate-ts --experimental --out "$generated_dir"
    "$codex_bin" app-server generate-json-schema --experimental --out "$generated_dir"
  )
  test -s "$generated_dir/ClientRequest.ts"
  test -s "$generated_dir/ClientRequest.json"
  printf '%s\n' "$CODEX_RELEASE" > "$generated_dir/.codex-release"

  rm -rf -- "$snapshot_dir"
  mv -- "$generated_dir" "$snapshot_dir"
  git add -A -- "$snapshot_dir"
  git diff --cached --binary --full-index --no-renames HEAD > "$RUNNER_TEMP/codex-upgrade.patch"
}

verify_proposal() {
  local upstream_commit path size
  local -a allowed_extension_paths=(":(top,exclude)$snapshot_dir")
  upstream_commit="$(fetch_release "$CODEX_RELEASE")"
  [[ "$upstream_commit" == "$UPSTREAM_COMMIT" ]] ||
    fail "$CODEX_RELEASE changed during the build. Run the workflow again."
  verify_source "$upstream_commit"

  for path in "${docker_release_files[@]}"; do
    allowed_extension_paths+=(":(top,exclude,literal)$path")
  done
  git diff --cached --quiet HEAD -- "$workflow_file" ext "${allowed_extension_paths[@]}" ||
    fail 'The upgrade changes fork files outside the Docker release references and protocol export.'
  [[ "$(git show ":$snapshot_dir/.codex-release")" == "$CODEX_RELEASE" ]] ||
    fail 'The staged protocol export has the wrong release marker.'
  for path in ClientRequest.ts ClientRequest.json; do
    size="$(git cat-file -s ":$snapshot_dir/$path" 2>/dev/null)" && (( size > 0 )) ||
      fail "The staged protocol export is missing or has an empty $path."
  done
}

commit_upgrade() {
  git -c user.name='github-actions[bot]' \
    -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
    commit "$@"
}

publish() {
  local branch branch_ref existing_pr current_main base_sha existing_branch
  local candidate_tree review_commit push_auth pr_body pr_url
  check_release_tag "$CODEX_RELEASE"
  branch="$(upgrade_branch "$CODEX_RELEASE")"
  branch_ref="refs/heads/$branch"
  existing_pr="$(find_pull_request "$branch")"
  if [[ -n "$existing_pr" ]]; then
    describe_existing_pr "$CODEX_RELEASE" "$existing_pr"
    return
  fi

  base_sha="$(git rev-parse HEAD)"
  current_main="$(git ls-remote --exit-code origin refs/heads/main | cut -f1)"
  [[ "$base_sha" == "$current_main" ]] ||
    fail 'Fork main moved during the build. Run Upgrade Codex again.'
  git apply --cached --binary "$RUNNER_TEMP/codex-upgrade.patch"
  verify_proposal
  candidate_tree="$(git write-tree)"

  existing_branch="$(git ls-remote origin "$branch_ref")"
  if [[ -n "$existing_branch" ]]; then
    git fetch --no-tags --depth=3 origin "$branch_ref"
    git merge-base --is-ancestor "$base_sha" FETCH_HEAD &&
      [[ "$(git rev-parse 'FETCH_HEAD^{tree}')" == "$candidate_tree" ]] ||
      fail "The existing upgrade branch has different changes: $branch. Review it before retrying."
    review_commit="$(git rev-parse FETCH_HEAD)"
  else
    git reset --quiet HEAD -- ext
    if ! git diff --cached --quiet; then
      commit_upgrade -m "Upgrade Codex source to $CODEX_RELEASE" \
        -m "Official upstream commit: $UPSTREAM_COMMIT"
    fi
    git read-tree "$candidate_tree"
    if ! git diff --cached --quiet; then
      commit_upgrade -m "Refresh fork Docker defaults and protocol exports for $CODEX_RELEASE"
    fi
    review_commit="$(git rev-parse HEAD)"
    push_auth="$(printf 'x-access-token:%s' "$CODEX_UPGRADE_PUSH_TOKEN" | base64 -w0)"
    printf '::add-mask::%s\n' "$push_auth"
    CODEX_UPGRADE_AUTH_HEADER="AUTHORIZATION: basic $push_auth" \
      git --config-env=http.https://github.com/.extraheader=CODEX_UPGRADE_AUTH_HEADER \
      push origin "HEAD:$branch_ref"
  fi

  pr_body="$(printf '%s\n\n%s\n\n%s\n\n%s\n' \
    "Upgrade to [OpenAI Codex $CODEX_RELEASE](https://github.com/openai/codex/releases/tag/$CODEX_RELEASE) at upstream commit $UPSTREAM_COMMIT." \
    "This PR carries the official release source, the fork's updated Docker defaults, and the experimental TypeScript and JSON Schema exports generated from the same source." \
    "[Review the fork changes commit]($GITHUB_SERVER_URL/$GITHUB_REPOSITORY/commit/$review_commit)" \
    "[Build and export logs]($GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID)")"
  pr_url="$(gh pr create --repo "$GITHUB_REPOSITORY" --base main --head "$branch" --draft \
    --title "Upgrade Codex to $CODEX_RELEASE" --body "$pr_body")"
  printf 'Draft upgrade pull request for %s: %s\n' "$CODEX_RELEASE" "$pr_url" >> "$GITHUB_STEP_SUMMARY"
}

case "${1:-}" in
  plan) plan ;;
  prepare) prepare ;;
  export) export_protocol ;;
  publish) publish ;;
  *) fail 'Usage: upgrade.sh {plan|prepare|export|publish}' ;;
esac
