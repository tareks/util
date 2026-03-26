#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<EOF
Usage: $(basename "$0") --source-url URL --target-url URL --state-dir DIR [OPTIONS]

Incrementally sync Bitbucket branches and tags into GitHub using a cached bare repository.

OPTIONS:
    --name NAME                 Display name for logs
    --source-url URL            Source Git URL
    --target-url URL            Target Git URL
    --state-dir DIR             Bare mirror directory to reuse between runs
    --bitbucket-username USER   Username for Bitbucket basic auth (default: x-token-auth)
    --bitbucket-token TOKEN     Token for Bitbucket basic auth
    --github-token TOKEN        GitHub token used for pushes
    -h, --help                  Show this help message
EOF
    exit 1
}

NAME=""
SOURCE_URL=""
TARGET_URL=""
STATE_DIR=""
BITBUCKET_USERNAME="x-token-auth"
BITBUCKET_TOKEN=""
GITHUB_TOKEN=""

while [[ $# -gt 0 ]]; do
    case $1 in
        --name)
            NAME="$2"
            shift 2
            ;;
        --source-url)
            SOURCE_URL="$2"
            shift 2
            ;;
        --target-url)
            TARGET_URL="$2"
            shift 2
            ;;
        --state-dir)
            STATE_DIR="$2"
            shift 2
            ;;
        --bitbucket-username)
            BITBUCKET_USERNAME="$2"
            shift 2
            ;;
        --bitbucket-token)
            BITBUCKET_TOKEN="$2"
            shift 2
            ;;
        --github-token)
            GITHUB_TOKEN="$2"
            shift 2
            ;;
        -h|--help)
            usage
            ;;
        *)
            echo "Error: Unknown argument: $1" >&2
            usage
            ;;
    esac
done

if [[ -z "$SOURCE_URL" || -z "$TARGET_URL" || -z "$STATE_DIR" ]]; then
    echo "Error: --source-url, --target-url, and --state-dir are required" >&2
    usage
fi

if [[ -z "$BITBUCKET_TOKEN" ]]; then
    echo "Error: --bitbucket-token is required" >&2
    exit 1
fi

if [[ -z "$GITHUB_TOKEN" ]]; then
    echo "Error: --github-token is required" >&2
    exit 1
fi

preflight_checks() {
    if ! command -v git > /dev/null 2>&1; then
        echo "Error: git is not installed or not in PATH" >&2
        exit 1
    fi
}

basic_auth_header() {
    local username="$1"
    local password="$2"
    local encoded

    encoded=$(printf '%s' "${username}:${password}" | base64 | tr -d '\n')
    printf 'AUTHORIZATION: basic %s\n' "$encoded"
}

git_with_header() {
    local auth_header="$1"
    shift

    git -c credential.helper= -c "http.extraHeader=${auth_header}" "$@"
}

ensure_state_dir() {
    if [[ -d "$STATE_DIR" ]]; then
        if git -C "$STATE_DIR" rev-parse --is-bare-repository > /dev/null 2>&1; then
            return
        fi

        echo "State directory exists but is not a bare repository: $STATE_DIR" >&2
        exit 1
    fi

    mkdir -p "$(dirname "$STATE_DIR")"
}

ensure_mirror_repo() {
    local source_header="$1"

    if [[ -d "$STATE_DIR" ]]; then
        echo "Reusing cached repository for ${NAME:-$SOURCE_URL}"
        git -C "$STATE_DIR" remote set-url origin "$SOURCE_URL"
        return
    fi

    echo "Creating cached repository for ${NAME:-$SOURCE_URL}"
    git_with_header "$source_header" clone --bare "$SOURCE_URL" "$STATE_DIR"
}

ensure_target_remote() {
    if git -C "$STATE_DIR" remote get-url target > /dev/null 2>&1; then
        git -C "$STATE_DIR" remote set-url target "$TARGET_URL"
        return
    fi

    git -C "$STATE_DIR" remote add target "$TARGET_URL"
}

has_local_refs() {
    local ref_namespace="$1"

    [[ -n "$(git -C "$STATE_DIR" for-each-ref --format='%(refname)' "$ref_namespace")" ]]
}

target_default_branch() {
    git_with_header "$1" -C "$STATE_DIR" ls-remote --symref target HEAD \
        | awk '/^ref:/ { sub("refs/heads/", "", $2); print $2; exit }'
}

delete_stale_target_branches() {
    local target_header="$1"
    local default_branch="$2"
    local target_branches
    local source_branches
    local branch_name

    target_branches=$(
        git_with_header "$target_header" -C "$STATE_DIR" ls-remote --heads target \
            | awk '{ sub("refs/heads/", "", $2); print $2 }'
    )
    source_branches=$(git -C "$STATE_DIR" for-each-ref --format='%(refname:strip=2)' refs/heads)

    while IFS= read -r branch_name; do
        if [[ -z "$branch_name" ]]; then
            continue
        fi

        if grep -Fxq "$branch_name" <<< "$source_branches"; then
            continue
        fi

        if [[ -n "$default_branch" && "$branch_name" == "$default_branch" ]]; then
            echo "Keeping target default branch '$branch_name' even though it is absent from source"
            continue
        fi

        echo "Deleting stale target branch '$branch_name'"
        git_with_header "$target_header" -C "$STATE_DIR" push target ":refs/heads/$branch_name"
    done <<< "$target_branches"
}

sync_repo() {
    local source_header="$1"
    local target_header="$2"
    local default_branch=""

    echo "Fetching updates from source for ${NAME:-$SOURCE_URL}"
    git_with_header "$source_header" -C "$STATE_DIR" fetch --prune --tags origin \
        '+refs/heads/*:refs/heads/*' \
        '+refs/tags/*:refs/tags/*'

    default_branch=$(target_default_branch "$target_header")

    if has_local_refs refs/heads; then
        echo "Pushing branches to target for ${NAME:-$TARGET_URL}"
        git_with_header "$target_header" -C "$STATE_DIR" push --force target \
            'refs/heads/*:refs/heads/*'
    else
        echo "No source branches found for ${NAME:-$SOURCE_URL}; skipping branch push"
    fi

    if has_local_refs refs/tags; then
        echo "Pushing tags to target for ${NAME:-$TARGET_URL}"
        git_with_header "$target_header" -C "$STATE_DIR" push --force target \
            'refs/tags/*:refs/tags/*'
    else
        echo "No source tags found for ${NAME:-$SOURCE_URL}; skipping tag push"
    fi

    delete_stale_target_branches "$target_header" "$default_branch"
}

preflight_checks

SOURCE_AUTH_HEADER=$(basic_auth_header "$BITBUCKET_USERNAME" "$BITBUCKET_TOKEN")
TARGET_AUTH_HEADER=$(basic_auth_header "x-access-token" "$GITHUB_TOKEN")

ensure_state_dir
ensure_mirror_repo "$SOURCE_AUTH_HEADER"
ensure_target_remote
sync_repo "$SOURCE_AUTH_HEADER" "$TARGET_AUTH_HEADER"

echo "Repository sync completed for ${NAME:-$TARGET_URL}"
