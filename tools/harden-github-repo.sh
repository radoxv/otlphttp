#!/usr/bin/env bash
set -euo pipefail

usage() {
    printf '%s\n' 'Usage: tools/harden-github-repo.sh --repo OWNER/REPO [--branch NAME] [--ci-check CONTEXT]' \
        '       [--admin-bypass] [--discussions] [--keep-wiki] [--keep-projects] [--dry-run]'
}
die() { printf '%s\n' "$*" >&2; usage >&2; exit 1; }

repo= branch=main ci_check= bypass=false discussions=false wiki=false projects=false dry_run=false
while (($#)); do
    case $1 in
        --repo|--branch|--ci-check)
            (($# >= 2)) && [[ -n $2 && $2 != --* ]] || die "Missing argument for $1"
            case $1 in
                --repo) repo=$2;;
                --branch) branch=$2;;
                --ci-check) ci_check=$2;;
            esac
            shift;;
        --admin-bypass) bypass=true;;
        --discussions) discussions=true;;
        --keep-wiki) wiki=true;;
        --keep-projects) projects=true;;
        --dry-run) dry_run=true;;
        -h|--help) usage; exit 0;;
        *) die "Unknown flag: $1";;
    esac
    shift
done
[[ $repo =~ ^[A-Za-z0-9]+(-[A-Za-z0-9]+)*/[A-Za-z0-9_.-]+$ && ${repo#*/} != . && ${repo#*/} != .. ]] ||
    die 'Provide --repo OWNER/REPO'
git check-ref-format "refs/heads/$branch" || die 'Invalid --branch name'
[[ $ci_check != *[[:cntrl:]]* && ( -n $ci_check || $bypass = false ) ]] ||
    die 'Provide a single-line --ci-check when enabling --admin-bypass'

base="repos/$repo"
headers=(--hostname github.com -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28')
list_endpoint="$base/rulesets?includes_parents=false&per_page=100"
list_rules=(api "${headers[@]}" --paginate "$list_endpoint" --jq '.[] | [.name, .id] | @tsv')
repo_fields=(--field delete_branch_on_merge=true --field "has_discussions=$discussions"
    --field "has_wiki=$wiki" --field "has_projects=$projects")

plan() { printf '%q ' gh "$@"; printf '\n'; }
request() {
    if [[ $dry_run = true ]]; then plan api "${headers[@]}" "$@"
    else gh api "${headers[@]}" "$@" >/dev/null
    fi
}

ruleset_json() {
    python3 - "$1" "$branch" "$ci_check" "$bypass" <<'PY'
import json
import sys

kind, branch, context, bypass = sys.argv[1:]
def rule(name):
    return {"type": name}

actors = []
target, ref = "branch", "refs/heads/" + branch
rules = [rule("deletion"), rule("non_fast_forward")]
if kind == "require-ci-on-main":
    rules = [{
        "type": "pull_request",
        "parameters": {
            "dismiss_stale_reviews_on_push": False,
            "require_code_owner_review": False,
            "require_last_push_approval": False,
            "required_approving_review_count": 0,
            "required_review_thread_resolution": False,
        },
    }, {
        "type": "required_status_checks",
        "parameters": {
            "strict_required_status_checks_policy": True,
            "required_status_checks": [{"context": context}],
        },
    }]
    if bypass == "true":
        actors = [{"actor_id": 5, "actor_type": "RepositoryRole", "bypass_mode": "always"}]
elif kind == "protect-release-tags":
    target, ref = "tag", "refs/tags/v*"
    rules.append(rule("update"))
print(json.dumps({
    "name": kind, "target": target, "enforcement": "active", "bypass_actors": actors,
    "conditions": {"ref_name": {"include": [ref], "exclude": []}}, "rules": rules,
}))
PY
}

verify_ruleset() {
    python3 - "$1" "$2" <<'PY'
import json
import sys

expected, actual = map(json.loads, sys.argv[1:])
matches = all(actual.get(key) == expected[key] for key in ("name", "target", "enforcement", "conditions"))
matches &= actual.get("bypass_actors") == expected["bypass_actors"]
wanted = {rule["type"]: rule for rule in expected["rules"]}
rules = actual.get("rules", [])
matches &= len(rules) == len(wanted)
for rule in rules:
    target = wanted.pop(rule["type"], None)
    matches &= target is not None
    if target and "parameters" in target:
        params = rule.get("parameters", {})
        if rule["type"] == "required_status_checks":
            params["required_status_checks"] = [
                {key: value for key, value in check.items() if key != "integration_id" or value is not None}
                for check in params.get("required_status_checks", [])
            ]
        matches &= all(params.get(key) == value for key, value in target["parameters"].items())
if not matches:
    sys.exit(f"Ruleset differs from expected policy: {expected['name']}. Review it manually.")
PY
}

ensure_ruleset() {
    local name=$1 body id actual
    body=$(ruleset_json "$name")
    if [[ $dry_run = true ]]; then
        printf 'If missing, with JSON %s:\n' "$body"
        plan api "${headers[@]}" --method POST "$base/rulesets" --input -
        plan api "${headers[@]}" --method GET "$base/rulesets/{id-for-$name}"
        return
    fi
    id=$(awk -F '\t' -v "name=$name" '$1 == name {print $2}' <<<"$rulesets")
    if [[ -z $id ]]; then
        id=$(gh api "${headers[@]}" --method POST "$base/rulesets" --input - --jq '.id' <<<"$body")
    fi
    [[ $id =~ ^[0-9]+$ ]] || die "No unique ruleset ID for $name"
    actual=$(gh api "${headers[@]}" --method GET "$base/rulesets/$id")
    verify_ruleset "$body" "$actual"
    printf 'Verified ruleset %s (%s)\n' "$name" "$id"
}

if [[ $dry_run = true ]]; then plan "${list_rules[@]}"
else rulesets=$(gh "${list_rules[@]}")
fi
request --method PUT "$base/private-vulnerability-reporting"
request --method PUT "$base/vulnerability-alerts"
request --method PUT "$base/automated-security-fixes"
request --method PATCH "$base" "${repo_fields[@]}"
ensure_ruleset protect-main
if [[ -n $ci_check ]]; then ensure_ruleset require-ci-on-main; fi
ensure_ruleset protect-release-tags
request --method GET "$base/vulnerability-alerts"

verify_value() {
    local endpoint=$1 filter=$2 expected=$3 result
    if [[ $dry_run = true ]]; then
        plan api "${headers[@]}" --method GET "$endpoint" --jq "$filter"
    else
        result=$(gh api "${headers[@]}" --method GET "$endpoint" --jq "$filter")
        [[ $result = "$expected" ]] || die "Live verification failed for $endpoint"
    fi
}
verify_value "$base/private-vulnerability-reporting" '.enabled' true
verify_value "$base/automated-security-fixes" '.enabled and (.paused == false)' true
verify_value "$base" '[.delete_branch_on_merge,.has_discussions,.has_wiki,.has_projects] | map(tostring) | join(",")' \
    "true,$discussions,$wiki,$projects"
