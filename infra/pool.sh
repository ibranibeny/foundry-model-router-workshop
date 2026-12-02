#!/usr/bin/env bash
# Manage which models sit behind the model router deployment - add GPT, Claude, DeepSeek, Grok or MAI models, remove them,
# change the routing mode, or test one model with a per-request restriction.
#
#   bash infra/pool.sh show                         # mode + model subset of the deployment
#   bash infra/pool.sh pool                         # every model the router can use in this region (* = in your subset)
#   bash infra/pool.sh add gpt-6.1-sol gpt-5.4-mini # add GPT models (nothing to deploy - they're in the router pool)
#   CLAUDE_ORGANIZATION_NAME="<your org>" bash infra/pool.sh add claude-sonnet-5   # deploys Claude first, then adds it
#   bash infra/pool.sh remove grok-4-1-fast-reasoning
#   bash infra/pool.sh mode quality                 # balanced | quality | cost
#   bash infra/pool.sh full                         # drop the subset: route across the full pool
#   bash infra/pool.sh test claude-sonnet-5         # one request restricted to these models (per-request controls, preview)
#
# Learn: https://learn.microsoft.com/azure/foundry/openai/how-to/model-router-configure#route-to-a-subset-of-models
#        https://learn.microsoft.com/azure/foundry/openai/how-to/model-router-configure#add-claude-models
#        https://learn.microsoft.com/azure/foundry/openai/concepts/model-router-models
source "$(dirname "$0")/lib.sh"
[ -n "${FOUNDRY_ID:-}" ] || die "Run 01-foundry.sh and 02-models.sh first"
URL="$FOUNDRY_ID/deployments/$ROUTER_DEPLOYMENT?api-version=2025-10-01-preview"
cur() { arm GET "$URL"; }
pool_json() {
  local p; p="$(az rest --method get --url "$ARM/subscriptions/$SUB_ID/providers/Microsoft.CognitiveServices/locations/$LOCATION/models?api-version=2025-06-01" \
    --query "value[?model.name=='model-router' && model.version=='2025-11-18'] | [0].model.capabilities.models" -o tsv 2>/dev/null || true)"
  [ -n "$p" ] && [ "$p" != "None" ] && echo "$p" || die "The models API didn't return the router pool for $LOCATION"
}
put() { # put MODE MODELS_JSON_OR_null
  local d; d="$(cur)"
  arm PUT "$URL" "$(jq -n --argjson d "$d" --arg mode "$1" --argjson models "$2" '{
    sku:$d.sku,
    properties:{model:$d.properties.model,
      routing:({mode:$mode} + (if $models == null then {} else {models:$models} end))}}')" >/dev/null
  ok "saved - changes take up to five minutes to reach every request"
}
show() {
  cur | jq -r '"  deployment  \(.name)  (\(.sku.name), \(.sku.capacity) units)",
    "  mode        \(.properties.routing.mode // "balanced")",
    (if (.properties.routing.models // []) | length == 0 then "  models      full pool (every pool model available in this region)"
     else "  models      \((.properties.routing.models | length)) in the subset:", (.properties.routing.models[] | "              \(.format)\t\(.name)\t\(.version)") end)'
}
cmd="${1:-show}"; shift || true
case "$cmd" in
  show) step "Model router deployment $ROUTER_DEPLOYMENT on $FOUNDRY"; show ;;
  pool)
    step "Router pool in $LOCATION (* = in your subset)"
    IN="$(cur | jq -c '[.properties.routing.models[]?.name]')"
    pool_json | jq -r --argjson in "$IN" '.[] | "\(if ($in | index(.name)) then "*" else " " end) \(.format)\t\(.name)\t\(.version)"' | column -t -s $'\t' | sed 's/^/  /' ;;
  add)
    [ $# -gt 0 ] || die "usage: pool.sh add MODEL [MODEL ...]"
    P="$(pool_json)"; D="$(cur)"
    MODE="$(echo "$D" | jq -r '.properties.routing.mode // "balanced"')"
    SUB="$(echo "$D" | jq -c '.properties.routing.models // []')"
    for n in "$@"; do
      e="$(echo "$P" | jq -c --arg n "$n" '[.[] | select(.name == $n)][0] // empty')"
      [ -n "$e" ] || die "$n isn't in the model router pool for $LOCATION (see: pool.sh pool)"
      if [ "$(echo "$e" | jq -r .format)" = "Anthropic" ]; then
        step "Deploy $n in $FOUNDRY first (Global Standard, version $(echo "$e" | jq -r .version))"
        [ -n "$CLAUDE_ORGANIZATION_NAME" ] || die "Set CLAUDE_ORGANIZATION_NAME, CLAUDE_COUNTRY_CODE and CLAUDE_INDUSTRY: deploying Claude accepts Anthropic's Marketplace terms with these values"
        if ! az cognitiveservices account deployment show -g "$RG" -n "$FOUNDRY" --deployment-name "$n" -o none 2>/dev/null; then
          arm PUT "$FOUNDRY_ID/deployments/$n?api-version=2025-10-01-preview" "$(jq -n --argjson e "$e" --argjson c "$CLAUDE_CAPACITY" \
            --arg o "$CLAUDE_ORGANIZATION_NAME" --arg cc "$CLAUDE_COUNTRY_CODE" --arg ind "$CLAUDE_INDUSTRY" '{
            sku:{name:"GlobalStandard", capacity:$c},
            properties:{model:$e, modelProviderData:{organizationName:$o, countryCode:$cc, industry:$ind}}}')" >/dev/null
          for i in $(seq 1 30); do
            st=$(az cognitiveservices account deployment show -g "$RG" -n "$FOUNDRY" --deployment-name "$n" --query properties.provisioningState -o tsv 2>/dev/null || true)
            [ "$st" = "Succeeded" ] && break; [ "$st" = "Failed" ] && die "$n deployment failed"; sleep 10
          done
        fi
        ok "$n deployed"
      fi
      if [ "$SUB" = "[]" ]; then ok "$n: the deployment routes across the full pool, so nothing else to change"; continue; fi
      SUB="$(echo "$SUB" | jq -c --argjson e "$e" 'map(select(.name != $e.name)) + [$e]')"
      ok "$n ($(echo "$e" | jq -r '"\(.format) \(.version)"')) added to the subset"
    done
    if [ "$SUB" != "[]" ]; then step "Update $ROUTER_DEPLOYMENT"; put "$MODE" "$SUB"; save ROUTER_POOL "$SUB"; fi
    show ;;
  remove)
    D="$(cur)"; MODE="$(echo "$D" | jq -r '.properties.routing.mode // "balanced"')"
    SUB="$(echo "$D" | jq -c --args '[.properties.routing.models[]? | select(.name as $n | $ARGS.positional | index($n) | not)]' "$@")"
    [ "$(echo "$SUB" | jq length)" -ge 2 ] || die "Keep at least two models in a subset so model router can fail over (Learn)"
    put "$MODE" "$SUB"; save ROUTER_POOL "$SUB"; show ;;
  mode)
    [[ "${1:-}" =~ ^(balanced|quality|cost)$ ]] || die "usage: pool.sh mode balanced|quality|cost"
    put "$1" "$(cur | jq -c '.properties.routing.models // null')"; show ;;
  full) put "$(cur | jq -r '.properties.routing.mode // "balanced"')" null; show ;;
  test)
    [ $# -gt 0 ] || die "usage: pool.sh test MODEL [MODEL ...]"
    TOK="$(az account get-access-token --resource https://cognitiveservices.azure.com --query accessToken -o tsv)"
    R="$(curl -sS -X POST "https://$FOUNDRY.openai.azure.com/openai/v1/chat/completions" -H "Authorization: Bearer $TOK" \
      -H "Content-Type: application/json" -H "Foundry-Features: ModelRouterControls=V1Preview" \
      -d "$(jq -n --arg m "$ROUTER_DEPLOYMENT" --args '{model:$m, messages:[{role:"user", content:"In one sentence: which model are you?"}],
            routing_config:{models:$ARGS.positional}}' "$@")")"
    echo "$R" | jq -r 'if .model then "  answered by \(.model): \(.choices[0].message.content)" else "  \(.)" end' | cut -c1-400 ;;
  *) die "unknown command $cmd (show | pool | add | remove | mode | full | test)" ;;
esac
