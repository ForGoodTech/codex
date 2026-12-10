#!/usr/bin/env bash
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

readonly upstream_url=https://github.com/openai/codex.git
readonly workflow_file=.github/workflows/surestinfo-codex-upgrade.yml
readonly snapshot_dir=ext/app-server-protocol-export
readonly stable_tag_pattern='^rust-v[0-9]+\.[0-9]+\.[0-9]+$'
readonly bot_name='github-actions[bot]'
readonly bot_email='41898282+github-actions[bot]@users.noreply.github.com'
readonly source_paths=(. ':(top,exclude)ext' ":(top,exclude,literal)$workflow_file")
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
  git show "$1:codex-rs/Cargo.toml" |
    python3 -c 'import sys, tomllib; print("rust-v" + tomllib.loads(sys.stdin.read())["workspace"]["package"]["version"])'
}

review_branches() {
  local suffix="${1#rust-v}-${2:0:12}"
  review_base_branch="automation/codex-review-base-$suffix"
  review_head_branch="automation/codex-rebased-$suffix"
}

find_pull_request() {
  gh pr list --repo "$GITHUB_REPOSITORY" --base "$review_base_branch" --head "$review_head_branch" \
    --state "$1" --limit 1 --json state,url --jq '.[0] | if . == null then "" else "\(.state) \(.url)" end'
}

plan() {
  local release current protocol_release existing_pr review_state=all
  release="$(gh api repos/openai/codex/releases/latest --jq .tag_name)"
  check_release_tag "$release"
  current="$(workspace_release HEAD)"
  check_release_tag "$current"
  protocol_release="$(git show "HEAD:$snapshot_dir/.codex-release" 2>/dev/null || true)"

  if [[ "$release" == "$current" && "$release" == "$protocol_release" ]]; then
    printf 'Fork main already has %s and its protocol export.\n' "$release" >> "$GITHUB_STEP_SUMMARY"
    return
  fi
  if [[ "$(printf '%s\n' "$release" "$current" | sort -V | tail -n1)" != "$release" ]]; then
    printf 'Fork main is already newer (%s) than the current upstream release (%s).\n' \
      "$current" "$release" >> "$GITHUB_STEP_SUMMARY"
    return
  fi

  review_branches "$release" "$(git rev-parse HEAD)"
  if [[ "${GITHUB_EVENT_NAME:-}" == workflow_dispatch ]]; then
    review_state=open
  fi
  existing_pr="$(find_pull_request "$review_state")"
  if [[ -n "$existing_pr" ]]; then
    printf 'A review PR for %s and this fork starting point already exists (%s).\n' \
      "$release" "$existing_pr" >> "$GITHUB_STEP_SUMMARY"
    return
  fi
  [[ "${PUSH_TOKEN_CONFIGURED:-}" == true ]] ||
    fail 'Add the CODEX_UPGRADE_PUSH_TOKEN repository Actions secret. See ext/README.md.'
  printf 'release=%s\n' "$release" >> "$GITHUB_OUTPUT"
}

current_main() {
  git ls-remote --exit-code origin refs/heads/main | cut -f1
}

require_current_main() {
  [[ "$(current_main)" == "$1" ]] ||
    fail 'Fork main moved. Prepare and review a fresh candidate for the current main.'
}

fetch_fork_history() {
  if [[ "$(git rev-parse --is-shallow-repository)" == true ]]; then
    git fetch --unshallow --no-tags origin refs/heads/main
  fi
}

fetch_release() {
  local release="$1" ref="refs/codex-upgrade/upstream/$1"
  check_release_tag "$release"
  git fetch --no-tags "$upstream_url" "refs/tags/$release:$ref"
  git rev-parse "$ref^{commit}"
}

verify_source() {
  local upstream_commit="$1" tip="$2"
  git merge-base --is-ancestor "$upstream_commit" "$tip" ||
    fail "The official release commit $upstream_commit is missing from the ancestry of $tip."
  git diff --quiet "$upstream_commit" "$tip" -- "${source_paths[@]}" ||
    fail "Source at $tip differs from $upstream_commit outside ext/ and $workflow_file."
}

verify_fork_history() {
  local old_upstream="$1" old_tip="$2" new_upstream="$3" rebased_tip="$4"
  local format='%an%n%ae%n%aI%n%B'
  verify_source "$old_upstream" "$old_tip"
  verify_source "$new_upstream" "$rebased_tip"
  git diff --quiet "$old_tip" "$rebased_tip" -- ext "$workflow_file" ||
    fail 'Replaying the fork commits changed the fork overlay.'
  cmp -s \
    <(git log -z --format="$format" "$old_upstream..$old_tip" | sort -z) \
    <(git log -z --format="$format" "$new_upstream..$rebased_tip" | sort -z) ||
    fail 'Replaying the fork commits changed their authors, dates, messages, or count.'
}

commit_upgrade() {
  git -c user.name="$bot_name" -c user.email="$bot_email" commit --no-gpg-sign -m "$1"
}

prepare() {
  local previous_main previous_release previous_upstream upstream_commit rebased_base outside_changes
  previous_main="$(git rev-parse HEAD)"
  require_current_main "$previous_main"
  fetch_fork_history

  previous_release="$(workspace_release "$previous_main")"
  previous_upstream="$(fetch_release "$previous_release")"
  upstream_commit="$(fetch_release "$CODEX_RELEASE")"
  [[ "$(workspace_release "$upstream_commit")" == "$CODEX_RELEASE" ]] ||
    fail "The official tag $CODEX_RELEASE does not match its Cargo workspace version."

  verify_source "$previous_upstream" "$previous_main"
  outside_changes="$(git log -m --format= --name-only "$previous_upstream..$previous_main" -- "${source_paths[@]}")"
  [[ -z "$outside_changes" ]] ||
    fail 'The fork history contains source changes outside ext/ and the upgrade workflow. Inspect the commits before rebasing.'
  git switch --detach "$previous_main"
  if ! GIT_EDITOR=true git -c user.name="$bot_name" -c user.email="$bot_email" \
    rebase --no-update-refs --rebase-merges --reapply-cherry-picks --empty=keep \
    --committer-date-is-author-date --no-gpg-sign --onto "$upstream_commit" "$previous_upstream"; then
    git status --short
    fail "Could not replay fork commit $(git rev-parse --short REBASE_HEAD 2>/dev/null || echo unknown). See the conflicting files above."
  fi

  rebased_base="$(git rev-parse HEAD)"
  verify_fork_history "$previous_upstream" "$previous_main" "$upstream_commit" "$rebased_base"
  {
    printf 'Replayed %s fork commits onto %s (%s).\n' \
      "$(git rev-list --count "$upstream_commit..$rebased_base")" "$CODEX_RELEASE" "$upstream_commit"
    printf '\n<details><summary>Fork commit comparison</summary>\n\n```text\n'
    git range-diff --no-color "$previous_upstream..$previous_main" "$upstream_commit..$rebased_base"
    printf '```\n</details>\n'
  } >> "$GITHUB_STEP_SUMMARY"

  perl -pi -e 's/rust-v[0-9]+\.[0-9]+\.[0-9]+(?![\w.-])/$ENV{CODEX_RELEASE}/g' \
    "${docker_release_files[@]}"
  git add -- "${docker_release_files[@]}"
  if ! git diff --cached --quiet; then
    commit_upgrade "Update fork Docker defaults to $CODEX_RELEASE"
  fi
  {
    printf 'previous_main=%s\n' "$previous_main"
    printf 'upstream_commit=%s\n' "$upstream_commit"
    printf 'rebased_base=%s\n' "$rebased_base"
  } >> "$GITHUB_OUTPUT"
}

write_record() {
  jq -n --arg release "$release" --arg previous_main "$previous_main" \
    --arg upstream "$upstream_commit" --arg base "$rebased_base" --arg candidate "$candidate" \
    '{release: $release, previous_main: $previous_main, upstream_commit: $upstream, rebased_base: $base, candidate: $candidate}' \
    > "$1"
}

load_record() {
  local record sha
  record="$(jq -er '[.release, .previous_main, .upstream_commit, .rebased_base, .candidate] | @tsv' "$1")"
  IFS=$'\t' read -r release previous_main upstream_commit rebased_base candidate <<< "$record"
  check_release_tag "$release"
  for sha in "$previous_main" "$upstream_commit" "$rebased_base" "$candidate"; do
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || fail 'The upgrade record contains an invalid commit ID.'
  done
  review_branches "$release" "$previous_main"
}

export_protocol() {
  local generated_dir release="$CODEX_RELEASE" previous_main="$PREVIOUS_MAIN"
  local upstream_commit="$UPSTREAM_COMMIT" rebased_base="$REBASED_BASE" candidate
  generated_dir="$(mktemp -d "$RUNNER_TEMP/codex-protocol.XXXXXXXX")"
  (
    cd codex-rs
    # Some official tags need Cargo to refresh the lockfile to build.
    cargo build -p codex-cli --bin codex
    git restore --worktree -- Cargo.lock
    "$CARGO_TARGET_DIR/debug/codex" app-server generate-ts --experimental --out "$generated_dir"
    "$CARGO_TARGET_DIR/debug/codex" app-server generate-json-schema --experimental --out "$generated_dir"
  )
  test -s "$generated_dir/ClientRequest.ts"
  test -s "$generated_dir/ClientRequest.json"
  printf '%s\n' "$release" > "$generated_dir/.codex-release"

  rm -rf -- "$snapshot_dir"
  mv -- "$generated_dir" "$snapshot_dir"
  git add -A -- "$snapshot_dir"
  commit_upgrade "Export app-server protocol for $release"
  candidate="$(git rev-parse HEAD)"
  verify_review

  mkdir -p "$RUNNER_TEMP/codex-rebase"
  write_record "$RUNNER_TEMP/codex-rebase/record.json"
  git update-ref refs/codex-upgrade/build-base "$rebased_base"
  git update-ref refs/codex-upgrade/build-candidate "$candidate"
  git bundle create "$RUNNER_TEMP/codex-rebase/candidate.bundle" \
    refs/codex-upgrade/build-base refs/codex-upgrade/build-candidate "^$upstream_commit"
}

verify_review() {
  local path size fork_update
  local -a docker_exclusions=()
  verify_source "$upstream_commit" "$rebased_base"
  verify_source "$upstream_commit" "$candidate"
  [[ -z "$(git rev-list --merges "$rebased_base..$candidate")" ]] ||
    fail 'The Docker and export commits must be a linear sequence above the rebase.'
  fork_update="$(git rev-parse "$candidate^")"
  if [[ "$fork_update" != "$rebased_base" ]]; then
    [[ "$(git rev-parse "$fork_update^")" == "$rebased_base" ]] ||
      fail 'The review candidate must be the Docker defaults and export commits above the rebased fork tip.'
    for path in "${docker_release_files[@]}"; do
      docker_exclusions+=(":(top,exclude,literal)$path")
    done
    git diff --quiet "$rebased_base" "$fork_update" -- . "${docker_exclusions[@]}" ||
      fail 'The first review commit changes files outside the Docker defaults.'
  fi
  git diff --quiet "$fork_update" "$candidate" -- . ":(top,exclude)$snapshot_dir" ||
    fail 'The export commit changes files outside the protocol snapshot.'
  [[ "$(git show "$candidate:$snapshot_dir/.codex-release")" == "$release" ]] ||
    fail 'The generated snapshot has the wrong release marker.'
  for path in ClientRequest.ts ClientRequest.json; do
    size="$(git cat-file -s "$candidate:$snapshot_dir/$path" 2>/dev/null)" && (( size > 0 )) ||
      fail "The generated snapshot is missing or has an empty $path."
  done
}

push_to_fork() {
  local push_auth
  [[ -n "${CODEX_UPGRADE_PUSH_TOKEN:-}" ]] || fail 'The fork push token is missing.'
  push_auth="$(printf 'x-access-token:%s' "$CODEX_UPGRADE_PUSH_TOKEN" | base64 -w0)"
  printf '::add-mask::%s\n' "$push_auth"
  CODEX_UPGRADE_AUTH_HEADER="AUTHORIZATION: basic $push_auth" \
    git --config-env=http.https://github.com/.extraheader=CODEX_UPGRADE_AUTH_HEADER push "$@"
}

stage_review() {
  local release previous_main upstream_commit rebased_base candidate review_base_branch review_head_branch
  local bundle_dir="$RUNNER_TEMP/codex-rebase" previous_upstream remote_refs existing_base existing_head
  load_record "$bundle_dir/record.json"
  [[ "$(git rev-parse HEAD)" == "$previous_main" ]] ||
    fail 'The build record has the wrong fork starting point.'
  require_current_main "$previous_main"
  fetch_fork_history
  previous_upstream="$(fetch_release "$(workspace_release "$previous_main")")"
  [[ "$(fetch_release "$release")" == "$upstream_commit" ]] ||
    fail "The official tag $release changed during the build."

  git fetch --no-tags "$bundle_dir/candidate.bundle" \
    refs/codex-upgrade/build-base:refs/codex-upgrade/local-base \
    refs/codex-upgrade/build-candidate:refs/codex-upgrade/local-candidate
  [[ "$(git rev-parse refs/codex-upgrade/local-base)" == "$rebased_base" && \
     "$(git rev-parse refs/codex-upgrade/local-candidate)" == "$candidate" ]] ||
    fail 'The Git bundle does not match the build record.'
  verify_fork_history "$previous_upstream" "$previous_main" "$upstream_commit" "$rebased_base"
  verify_review

  remote_refs="$(git ls-remote origin "refs/heads/$review_base_branch" "refs/heads/$review_head_branch")"
  existing_base="$(awk -v ref="refs/heads/$review_base_branch" '$2 == ref { print $1 }' <<< "$remote_refs")"
  existing_head="$(awk -v ref="refs/heads/$review_head_branch" '$2 == ref { print $1 }' <<< "$remote_refs")"
  if [[ -n "$existing_base" || -n "$existing_head" ]]; then
    [[ "$existing_base" == "$rebased_base" && -n "$existing_head" ]] ||
      fail 'Existing review branches differ from this rebase. Inspect the branches before retrying.'
    git fetch --no-tags origin "refs/heads/$review_head_branch"
    [[ "$(git rev-parse FETCH_HEAD)" == "$existing_head" ]] ||
      fail 'The existing review branch moved during preparation.'
    git diff --quiet "$candidate" "$existing_head" ||
      fail 'The existing candidate differs from this build. Inspect the review branch before retrying.'
    candidate="$existing_head"
    verify_review
  else
    push_to_fork --atomic \
      "--force-with-lease=refs/heads/$review_base_branch:" \
      "--force-with-lease=refs/heads/$review_head_branch:" \
      origin "$rebased_base:refs/heads/$review_base_branch" "$candidate:refs/heads/$review_head_branch"
  fi

  write_record "$RUNNER_TEMP/codex-rebase-review.json"
}

open_review() {
  local release previous_main upstream_commit rebased_base candidate review_base_branch review_head_branch
  local existing_pr pr_body pr_url
  load_record "$RUNNER_TEMP/codex-rebase-review.json"
  existing_pr="$(find_pull_request open)"
  if [[ -n "$existing_pr" ]]; then
    printf 'Review PR for %s already exists (%s).\n' "$release" "$existing_pr" >> "$GITHUB_STEP_SUMMARY"
    return
  fi

  pr_body="$(printf '%s\n\n%s\n\n%s\n\n%s\n\n%s\n' \
    "Replayed the fork's commits onto [OpenAI Codex $release](https://github.com/openai/codex/releases/tag/$release) at $upstream_commit." \
    'The comparison shows the Docker defaults and generated protocol files added after the rebase.' \
    'Mark this PR ready and submit an approval for the candidate. Then run **Upgrade Codex** on main, choose **publish**, and enter this PR number.' \
    "[Build and rebase summary]($GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID)" \
    "<!-- surestinfo-codex-rebase-run: $GITHUB_RUN_ID -->")"
  pr_url="$(gh pr create --repo "$GITHUB_REPOSITORY" --base "$review_base_branch" --head "$review_head_branch" \
    --draft --title "Review rebased Codex $release upgrade" --body "$pr_body")"
  printf 'Review the rebased candidate for %s: %s\n' "$release" "$pr_url" >> "$GITHUB_STEP_SUMMARY"
}

require_approval() {
  local number="$1" commit="$2" owner="${GITHUB_REPOSITORY%%/*}"
  gh api --paginate --slurp "repos/$GITHUB_REPOSITORY/pulls/$number/reviews?per_page=100" |
    jq -e --arg owner "$owner" --arg sha "$commit" '
      [flatten[] | select((.user.login | ascii_downcase) == ($owner | ascii_downcase))
        | select(.state == "APPROVED" or .state == "CHANGES_REQUESTED" or .state == "DISMISSED")]
      | last | .state == "APPROVED" and .commit_id == $sha
    ' >/dev/null ||
    fail "The fork owner must approve the exact candidate commit on PR #$number."
}

publish() {
  local release previous_main upstream_commit rebased_base candidate review_base_branch review_head_branch
  local number="$REVIEW_PR" pr run run_id receipt_dir
  [[ "$number" =~ ^[1-9][0-9]*$ ]] || fail 'Enter the number of the approved upgrade review PR.'

  pr="$(gh api "repos/$GITHUB_REPOSITORY/pulls/$number")"
  jq -e --arg repo "$GITHUB_REPOSITORY" --arg bot "$bot_name" '
    .state == "open" and .draft == false and .user.login == $bot and
    .base.repo.full_name == $repo and .head.repo.full_name == $repo
  ' <<< "$pr" >/dev/null ||
    fail "PR #$number must be an open, ready review PR created by the fork workflow."
  run_id="$(jq -r '.body // ""' <<< "$pr" | sed -n 's/^<!-- surestinfo-codex-rebase-run: \([1-9][0-9]*\) -->$/\1/p')"
  [[ "$run_id" =~ ^[1-9][0-9]*$ ]] || fail "PR #$number has no rebase build record."
  run="$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$run_id")"
  jq -e --arg file "$workflow_file" --arg repo "$GITHUB_REPOSITORY" '
    .path == $file and .head_branch == "main" and .head_repository.full_name == $repo and
    (.event == "workflow_dispatch" or .event == "schedule") and
    .status == "completed" and .conclusion == "success"
  ' <<< "$run" >/dev/null || fail 'The candidate must come from a successful preparation workflow.'

  receipt_dir="$(mktemp -d "$RUNNER_TEMP/codex-review.XXXXXXXX")"
  gh run download "$run_id" --repo "$GITHUB_REPOSITORY" --name codex-rebase-review --dir "$receipt_dir" ||
    fail "Could not retrieve the candidate record. If it expired, close PR #$number and run prepare manually."
  load_record "$receipt_dir/codex-rebase-review.json"
  [[ "$(jq -r '.head_sha' <<< "$run")" == "$previous_main" ]] ||
    fail 'The review record and preparation run have different fork starting points.'
  jq -e --arg base "$review_base_branch" --arg base_sha "$rebased_base" \
    --arg head "$review_head_branch" --arg sha "$candidate" '
    .base.ref == $base and .base.sha == $base_sha and .head.ref == $head and .head.sha == $sha
  ' <<< "$pr" >/dev/null || fail 'The review branches changed after preparation. Prepare a fresh candidate.'
  require_approval "$number" "$candidate"
  require_current_main "$previous_main"

  [[ "$(fetch_release "$release")" == "$upstream_commit" ]] ||
    fail "The official tag $release changed after preparation."
  git fetch --no-tags origin "refs/heads/$review_head_branch:refs/codex-upgrade/publish-candidate"
  [[ "$(git rev-parse refs/codex-upgrade/publish-candidate)" == "$candidate" ]] ||
    fail 'The candidate moved after approval.'
  verify_review

  push_to_fork --atomic "--force-with-lease=refs/heads/main:$previous_main" origin \
    "$previous_main:refs/tags/surestinfo/archive-main-$previous_main" \
    "$candidate:refs/tags/surestinfo/pin-$candidate" "$candidate:refs/heads/main"
  printf 'Published %s to fork main at %s and archived %s.\n' \
    "$release" "$candidate" "$previous_main" >> "$GITHUB_STEP_SUMMARY"
  if ! gh pr close "$number" --repo "$GITHUB_REPOSITORY"; then
    echo "::warning::Main was published successfully. Close review PR #$number on GitHub."
  fi
}

case "${1:-}" in
  plan) plan ;;
  prepare) prepare ;;
  export) export_protocol ;;
  stage-review) stage_review ;;
  open-review) open_review ;;
  publish) publish ;;
  *) fail 'Usage: upgrade.sh {plan|prepare|export|stage-review|open-review|publish}' ;;
esac
