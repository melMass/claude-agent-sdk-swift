#!/usr/bin/env bash
# Opens an issue when a Python SDK release changes the SDK's source, listing
# the commits since the last version covered. Releases that only bump the
# bundled CLI open nothing.
#
# The last version covered is the newer of the one the README's Parity section
# names and the one recorded in the latest `upstream` issue, open or closed.
#
# Usage: GH_REPO=owner/name upstream-releases.sh
#        DRY_RUN=1 prints the issue instead of opening it.
set -euo pipefail

upstream=anthropics/claude-agent-sdk-python
label=upstream
readme="$(cd "$(dirname "$0")/../.." && pwd)/README.md"
: "${GH_REPO:?set to the repository that gets the issues, as owner/name}"

parity=$(sed -nE 's/^Compared with the Python SDK ([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' "$readme")
if [[ ! $parity =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "README.md needs one line starting 'Compared with the Python SDK X.Y.Z'" >&2
  exit 1
fi

# `--label` alone is enough to trust the marker: only maintainers can label.
bodies=$(gh issue list --label "$label" --state all --limit 20 --json body --jq '.[].body')
reported=$(sed -nE 's/^<!-- upstream-python: ([0-9]+\.[0-9]+\.[0-9]+) -->.*/\1/p' <<<"$bodies")
since=$(printf '%s\n' "$parity" "$reported" | sort -V | tail -n 1)

latest=$(gh release view --repo "$upstream" --json tagName --jq .tagName)
latest=${latest#v}
if [[ ! $latest =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Unexpected upstream release tag: $latest" >&2
  exit 1
fi

if [[ $(printf '%s\n' "$since" "$latest" | sort -V | tail -n 1) == "$since" ]]; then
  echo "Up to date: $since is covered, upstream is at $latest"
  exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git clone --quiet --bare --filter=blob:none "https://github.com/$upstream.git" "$work/sdk"

# Subjects go in code spans so that `#123` and `@name` in them neither link to
# this repository's issues nor notify anyone.
commits=$(git -C "$work/sdk" log --no-merges --reverse --format='%H %s' "v$since..v$latest" -- \
  src ':!src/claude_agent_sdk/_version.py' ':!src/claude_agent_sdk/_cli_version.py' |
  tr -d '`' |
  sed -E "s|^([0-9a-f]{40}) (.*)$|- [ ] [\`\2\`](https://github.com/$upstream/commit/\1)|")

if [[ -z $commits ]]; then
  echo "No source changes from $since to $latest"
  exit 0
fi

title="Python SDK $latest: port changes since $since"
cat >"$work/body.md" <<EOF
<!-- upstream-python: $latest -->
The Python SDK released [$latest](https://github.com/$upstream/releases/tag/v$latest).
These commits changed its source since $since ([full diff](https://github.com/$upstream/compare/v$since...v$latest)):

$commits

Tick what is ported or does not apply to Swift. When all of it is covered, set
the Python version in the README's Parity section to $latest and close this issue.
EOF

if [[ -n ${DRY_RUN:-} ]]; then
  echo "$title"
  echo
  cat "$work/body.md"
  exit 0
fi

gh label create "$label" --description "Changes in the official SDKs to port" --color 5319e7 --force
gh issue create --title "$title" --label "$label" --body-file "$work/body.md"
