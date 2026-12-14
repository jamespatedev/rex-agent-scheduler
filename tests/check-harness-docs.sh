#!/bin/sh
# Checks that every harness's docs page (rex_agent_scheduler/harness.lua) still loads. Needs network access and a
# Rex server for `rex do`. Prints the HTTP status per page; exits 1 if any page doesn't answer 200.
#
#   tests/check-harness-docs.sh
#
# A page that loads can still have changed: when a tool releases a new major version, read its page and compare the
# flags with the harness entry.
here=$(cd "$(dirname "$0")/.." && pwd)
list=$(cd "$here" && rex do /dev/stdin <<'LUA'
package.path = "./?.lua;" .. package.path
local seen = {}
for _, h in ipairs(require("rex_agent_scheduler.harness").LIST) do
  if not seen[h.docs] then seen[h.docs] = true; print(h.name .. " " .. h.docs) end
end
LUA
) || { echo "check-harness-docs: couldn't read the harness list" >&2; exit 2; }
bad=0
echo "$list" | {
  while read -r name url; do
    code=$(curl -sL -o /dev/null -m 20 -A 'Mozilla/5.0 (link check)' -w '%{http_code}' "$url")
    printf '%-14s %s %s\n' "$name" "$code" "$url"
    [ "$code" = 200 ] || bad=1
  done
  exit $bad
}
