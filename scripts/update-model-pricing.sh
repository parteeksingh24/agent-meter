#!/bin/zsh
# Refreshes Sources/AgentTrayCore/Resources/model-pricing.json from models.dev.
# Keeps the anthropic and openai providers and each model's input, output, cache read, and cache write rates
# (USD per million tokens). Models without both an input and an output rate are left out, so they read as unpriced.
set -euo pipefail

project_root="${0:A:h:h}"
target="$project_root/Sources/AgentTrayCore/Resources/model-pricing.json"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

curl -sSfL --max-time 60 -o "$work/api.json" https://models.dev/api.json
# The site does not publish which commit built api.json, so record the repository head at fetch time
commit="$(curl -sSfL --max-time 30 -H 'Accept: application/vnd.github.sha' https://api.github.com/repos/anomalyco/models.dev/commits/dev)"
[[ "$commit" =~ '^[0-9a-f]{40}$' ]] || { echo "unexpected commit: $commit" >&2; exit 1; }

if [[ -f "$target" ]]; then
  cp "$target" "$work/existing.json"
else
  printf '{"providers":{}}\n' > "$work/existing.json"
fi

jq --sort-keys --slurpfile existing "$work/existing.json" --arg commit "$commit" --arg fetched "$(date -u +%Y-%m-%d)" '
  def tier_rates:
    select((.tier.type == "context") and (.tier.size | type) == "number" and (.tier.size > 0)
      and (.input | type) == "number" and (.output | type) == "number")
    | {threshold: .tier.size, input, output}
      + (if (.cache_read | type) == "number" then {cache_read} else {} end)
      + (if (.cache_write | type) == "number" then {cache_write} else {} end);
  def rates: .cost // {} | select((.input | type) == "number" and (.output | type) == "number")
    | ([.tiers[]? | tier_rates] | sort_by(.threshold)) as $tiers
    | {input, output}
      + (if (.cache_read | type) == "number" then {cache_read} else {} end)
      + (if (.cache_write | type) == "number" then {cache_write} else {} end)
      + (if ($tiers | length) > 0 then {tiers: $tiers} else {} end);
  (with_entries(select(.key == "anthropic" or .key == "openai"))
    | map_values([.models | to_entries[] | {key, value: (.value | rates)}] | from_entries)) as $fresh
  | ($existing[0].providers // {}) as $prior
  | {
    source: "https://models.dev/api.json",
    repository: "https://github.com/anomalyco/models.dev",
    commit: $commit,
    commitNote: "Head of the dev branch when fetched; the published api.json may lag it",
    fetched: $fetched,
    unit: "USD per million tokens",
    license: "MIT License. Copyright (c) 2025 models.dev. Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the \"Software\"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions: The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software. THE SOFTWARE IS PROVIDED \"AS IS\", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.",
    providers: ($fresh | with_entries(.value = (($prior[.key] // {}) + .value)))
  }' "$work/api.json" > "$work/model-pricing.json"

for provider in anthropic openai; do
  count="$(jq --arg p "$provider" '.providers[$p] | length' "$work/model-pricing.json")"
  (( count > 0 )) || { echo "no priced $provider models in api.json" >&2; exit 1; }
  echo "$provider: $count priced models"
done
mv "$work/model-pricing.json" "$target"
echo "wrote $target (commit $commit)"
