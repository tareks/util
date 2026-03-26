#!/usr/bin/env bash
set -euo pipefail

RULESET_NAME="Default branch protection"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS] REPO [REPO...]

Create GitHub repositories and apply a default-branch ruleset without creating commits.

OPTIONS:
    --prefix PREFIX          Prefix to add to all repo names
    --owner OWNER            Organization or user owning the repo (default: authenticated user)
    --private                Create private repos (default)
    --public                 Create public repos
    --bypass-app APP_ID      GitHub App ID that can bypass the default-branch ruleset
    --bypass-app-id APP_ID   Alias for --bypass-app
    -h, --help               Show this help message

EXAMPLES:
    $(basename "$0") my-repo
    $(basename "$0") --public my-repo
    $(basename "$0") --bypass-app 123456 my-repo
    $(basename "$0") --prefix "mirror-" --owner my-org repo1 repo2
EOF
    exit 1
}

PREFIX=""
OWNER=""
VISIBILITY="private"
BYPASS_APP_ID=""
EFFECTIVE_OWNER=""

while [[ $# -gt 0 ]]; do
    case $1 in
        --prefix)
            PREFIX="$2"
            shift 2
            ;;
        --owner)
            OWNER="$2"
            shift 2
            ;;
        --private)
            VISIBILITY="private"
            shift
            ;;
        --public)
            VISIBILITY="public"
            shift
            ;;
        --bypass-app|--bypass-app-id)
            BYPASS_APP_ID="$2"
            shift 2
            ;;
        -h|--help)
            usage
            ;;
        *)
            break
            ;;
    esac
done

REPOS=("$@")

if [[ ${#REPOS[@]} -eq 0 ]]; then
    echo "Error: At least one repository name is required" >&2
    usage
fi

if [[ -n "$BYPASS_APP_ID" && ! "$BYPASS_APP_ID" =~ ^[0-9]+$ ]]; then
    echo "Error: --bypass-app must be a numeric GitHub App ID" >&2
    exit 1
fi

preflight_checks() {
    if ! command -v gh > /dev/null 2>&1; then
        echo "Error: GitHub CLI ('gh') is not installed or not in PATH" >&2
        exit 1
    fi

    if ! gh auth status > /dev/null 2>&1; then
        echo "Error: GitHub CLI is not authenticated. Run 'gh auth login' and try again." >&2
        exit 1
    fi
}

resolve_owner() {
    if [[ -n "$OWNER" ]]; then
        printf '%s\n' "$OWNER"
        return
    fi

    gh api user --jq .login
}

repo_exists() {
    local full_name="$1"

    gh api "repos/$full_name" > /dev/null 2>&1
}

ensure_repo() {
    local full_name="$1"

    if repo_exists "$full_name"; then
        echo "Repository already exists: $full_name"
        return
    fi

    echo "Creating repository: $full_name (${VISIBILITY})"
    gh repo create "$full_name" --"$VISIBILITY" --clone=false > /dev/null
}

ruleset_payload() {
    local bypass_actors='[]'

    if [[ -n "$BYPASS_APP_ID" ]]; then
        bypass_actors=$(cat <<EOF
[
  {
    "actor_id": $BYPASS_APP_ID,
    "actor_type": "Integration",
    "bypass_mode": "always"
  }
]
EOF
)
    fi

    cat <<EOF
{
  "name": "$RULESET_NAME",
  "target": "branch",
  "enforcement": "active",
  "bypass_actors": $bypass_actors,
  "conditions": {
    "ref_name": {
      "include": ["~DEFAULT_BRANCH"],
      "exclude": []
    }
  },
  "rules": [
    {
      "type": "deletion"
    },
    {
      "type": "non_fast_forward"
    },
    {
      "type": "pull_request",
      "parameters": {
        "dismiss_stale_reviews_on_push": false,
        "require_code_owner_review": false,
        "require_last_push_approval": false,
        "required_approving_review_count": 1,
        "required_review_thread_resolution": false
      }
    }
  ]
}
EOF
}

upsert_ruleset() {
    local full_name="$1"
    local existing_ruleset_id

    existing_ruleset_id=$(
        gh api "repos/$full_name/rulesets?includes_parents=false" \
            --jq ".[] | select(.name == \"$RULESET_NAME\") | .id" \
            | head -n 1
    )

    echo "Applying default-branch ruleset for: $full_name"

    if [[ -n "$existing_ruleset_id" ]]; then
        ruleset_payload | gh api -X PUT "repos/$full_name/rulesets/$existing_ruleset_id" \
            -H "Accept: application/vnd.github+json" \
            --input - > /dev/null
        echo "Updated ruleset: $RULESET_NAME"
        return
    fi

    ruleset_payload | gh api -X POST "repos/$full_name/rulesets" \
        -H "Accept: application/vnd.github+json" \
        --input - > /dev/null
    echo "Created ruleset: $RULESET_NAME"
}

configure_repo() {
    local repo_name="$1"
    local full_name="$EFFECTIVE_OWNER/$repo_name"

    ensure_repo "$full_name"
    upsert_ruleset "$full_name"
}

preflight_checks
EFFECTIVE_OWNER=$(resolve_owner)

for repo in "${REPOS[@]}"; do
    configure_repo "${PREFIX}${repo}"
done

echo ""
echo "Done! Processed ${#REPOS[@]} repository(ies)"
