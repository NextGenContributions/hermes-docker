#!/usr/bin/env bash
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
if [[ $# != 1 || ! "$1" =~ ^(patch|minor|major)$ ]]; then
    echo "Usage: $0 {patch|minor|major}" >&2
    exit 2
fi
if [[ -n "$(git status --porcelain)" ]]; then
    echo "Working tree must be clean" >&2
    exit 1
fi
branch="$(git symbolic-ref --quiet --short HEAD)" || { echo "A branch is required" >&2; exit 1; }
upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}')" || {
    echo "Branch must have an upstream" >&2
    exit 1
}
remote="$(git config --get "branch.$branch.remote")"
merge="$(git config --get "branch.$branch.merge")"
git fetch --quiet "$remote" "$merge" --tags
if ! git merge-base --is-ancestor "$upstream" HEAD; then
    echo "Branch is behind or diverged from $upstream" >&2
    exit 1
fi

previous="$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)"
if [[ -f VERSION ]]; then
    version="$(<VERSION)"
else
    version="${previous#v}"
fi
if [[ ! "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    echo "VERSION or latest tag must be a stable SemVer" >&2
    exit 1
fi
major="${BASH_REMATCH[1]}"
minor="${BASH_REMATCH[2]}"
patch="${BASH_REMATCH[3]}"
case "$1" in
    major) major=$((major + 1)); minor=0; patch=0 ;;
    minor) minor=$((minor + 1)); patch=0 ;;
    patch) patch=$((patch + 1)) ;;
esac
version="$major.$minor.$patch"
tag="v$version"
if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
    echo "Tag $tag already exists" >&2
    exit 1
fi
if [[ -f CHANGELOG.md ]] && [[ "$(head -n 1 CHANGELOG.md)" != '# Changelog' ]]; then
    echo "CHANGELOG.md must start with '# Changelog'" >&2
    exit 1
fi
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
{
    printf '# Changelog\n\n## [%s] - %s\n\n### Changed\n\n' "$version" "$(date -u +%F)"
    if [[ -n "$previous" ]]; then
        commits="$(git log --format='- %s' "$previous"..HEAD)"
    else
        commits="$(git log --format='- %s' HEAD)"
    fi
    printf '%s\n\n' "${commits:-- Security refresh; no commits since the previous release.}"
    if [[ -f CHANGELOG.md ]]; then
        tail -n +2 CHANGELOG.md
    fi
} > "$tmp"
cat "$tmp" > CHANGELOG.md
printf '%s\n' "$version" > VERSION
git add VERSION CHANGELOG.md
git commit -m "chore(release): $tag" -m 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>' >&2
git tag -a "$tag" -m "Release $tag"
printf '%s\n' "$version"
