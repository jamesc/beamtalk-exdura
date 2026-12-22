#!/usr/bin/env bash
# Copyright 2026 James Casey
# SPDX-License-Identifier: Apache-2.0
#
# Report a failed run of the property soak: open an issue, or comment on the one
# that is open. Each failure has the property's name, its smallest case and the
# token that replays it.
#
#   GITHUB_REPOSITORY=… GITHUB_SHA=… RUN_URL=… report-soak.sh LOG_DIRECTORY

set -euo pipefail

title="Property soak failed"
body="$(mktemp)"
{
  echo "A nightly run of the property tests failed on ${GITHUB_SHA}: ${RUN_URL}"
  found=""
  for log in "$1"/*.log; do
    [ -e "$log" ] || continue
    # From each FAIL line to the next empty one.
    failures="$(awk '/^FAIL / {on = 1} /^$/ {if (on) print ""; on = 0} on' "$log")"
    if [ -z "$failures" ]; then
      # Then something else went wrong, unless this version passed.
      ! grep -qE ' 0 failed \(' "$log" || continue
      failures="$(tail -n 40 "$log")"
    fi
    found=yes
    printf '\n### %s\n\n' "$(basename "$log" .log)"
    grep -m1 '^property base seed' "$log" || true
    # A case can be large, and an issue holds 65,536 characters. The fence is
    # longer than any that a random text is likely to hold.
    printf '\n~~~~~~~~\n%s\n~~~~~~~~\n' "$(head -c 20000 <<<"$failures")"
  done
  [ -n "$found" ] || printf '\nIt left no log of a failure, so look at the run itself.\n'
} >"$body"

open="$(gh api "repos/${GITHUB_REPOSITORY}/issues?state=open&creator=github-actions%5Bbot%5D&per_page=100" \
  --jq "[.[] | select(.pull_request == null and .title == \"$title\") | .number][0] // empty")"
if [ -n "$open" ]; then
  gh api "repos/${GITHUB_REPOSITORY}/issues/${open}/comments" -F "body=@${body}" --jq .html_url
else
  gh api "repos/${GITHUB_REPOSITORY}/issues" -f "title=${title}" -F "body=@${body}" --jq .html_url
fi
