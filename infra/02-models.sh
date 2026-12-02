#!/usr/bin/env bash
# Step 2 - Model deployments: model router (custom pool + routing mode), optional Claude, MAI image.
# Learn: https://learn.microsoft.com/azure/foundry/openai/how-to/model-router-configure
#        https://learn.microsoft.com/azure/foundry/openai/concepts/model-router-models
#        https://learn.microsoft.com/azure/foundry/foundry-models/how-to/use-foundry-models-mai-image
source "$(dirname "$0")/lib.sh"
[ -n "${FOUNDRY_ID:-}" ] || die "Run 01-foundry.sh first"

step "2.1  Models that model router 2025-11-18 can route to in $LOCATION"
POOL="$(az rest --method get --url "$ARM/subscriptions/$SUB_ID/providers/Microsoft.CognitiveServices/locations/$LOCATION/models?api-version=2025-06-01" \
  --query "value[?model.name=='model-router' && model.version=='2025-11-18'] | [0].model.capabilities.models" -o tsv 2>/dev/null || true)"
if [ -z "$POOL" ] || [ "$POOL" = "None" ]; then
  warn "The models API returned no pool list; using the Learn table values (Nov 2026)."
  POOL='[{"format":"OpenAI","name":"gpt-5.6-luna","version":"2026-07-09"},{"format":"OpenAI","name":"gpt-5.6-sol","version":"2026-07-09"},{"format":"DeepSeek","name":"DeepSeek-V3.2","version":"1"},{"format":"xAI","name":"grok-4-1-fast-reasoning","version":"1"},{"format":"Microsoft","name":"mai-code-2-flash","version":"2026-11-17"}]'
fi
echo "$POOL" | jq -r '.[] | "  \(.format)\t\(.name)\t\(.version)"' | column -t -s $'\t' | sed 's/^/  /'
echo "  -> $(echo "$POOL" | jq length) models in the pool"

# The routing subset for this demo: GPT + DeepSeek + Grok (+ Claude when you deploy it). Override with WANT="name name ...".
WANT="${WANT:-gpt-5.6-luna gpt-5.6-sol gpt-5.4-mini DeepSeek-V3.2 grok-4-1-fast-reasoning}"
SUBSET="$(echo "$POOL" | jq -c --arg w "$WANT" '[.[] | select(.name as $n | ($w | split(" ")) | index($n))]')"

step "2.2  Claude - model router routes to a Claude model only when you deploy it in this resource (Global Standard)"
deploy_claude() { # NAME VERSION -> 0 when deployed
  if az cognitiveservices account deployment show -g "$RG" -n "$FOUNDRY" --deployment-name "$1" -o none 2>/dev/null; then ok "$1 already deployed"; return 0; fi
  # modelProviderData = the attestation Anthropic requires; the resource provider uses it to accept the Marketplace offer
  arm PUT "$FOUNDRY_ID/deployments/$1?api-version=2025-10-01-preview" "$(jq -n --arg n "$1" --arg v "$2" --argjson c "$CLAUDE_CAPACITY" \
      --arg o "$CLAUDE_ORGANIZATION_NAME" --arg cc "$CLAUDE_COUNTRY_CODE" --arg ind "$CLAUDE_INDUSTRY" '{
    sku:{name:"GlobalStandard", capacity:$c},
    properties:{model:{format:"Anthropic", name:$n, version:$v},
                modelProviderData:{organizationName:$o, countryCode:$cc, industry:$ind}}}')" >/dev/null 2>/tmp/claude.err || return 1
  for i in $(seq 1 30); do
    st=$(az cognitiveservices account deployment show -g "$RG" -n "$FOUNDRY" --deployment-name "$1" --query properties.provisioningState -o tsv 2>/dev/null || true)
    [ "$st" = "Succeeded" ] && { ok "$1 (version $2, Global Standard, $CLAUDE_CAPACITY units) deployed"; return 0; }
    [ "$st" = "Failed" ] && return 1; sleep 10
  done; return 1
}
if [ -z "$CLAUDE_ORGANIZATION_NAME" ]; then
  warn "Skipped: set CLAUDE_ORGANIZATION_NAME (and CLAUDE_COUNTRY_CODE, CLAUDE_INDUSTRY) to accept Anthropic's terms and deploy Claude."
  warn "Later: bash infra/pool.sh add claude-sonnet-5"
else
  for cv in $CLAUDE_MODELS; do
    cn="${cv%%:*}"; cver="${cv##*:}"
    if deploy_claude "$cn" "$cver"; then
      SUBSET="$(echo "$SUBSET" | jq -c --arg n "$cn" --arg v "$cver" 'map(select(.name != $n)) + [{format:"Anthropic", name:$n, version:$v}]')"
      save CLAUDE_DEPLOYED "$cn"; break
    else
      warn "$cn $cver wasn't deployed: $(tail -c 300 /tmp/claude.err 2>/dev/null | tr '\n' ' ')"
    fi
  done
fi
save ROUTER_POOL "$SUBSET"

step "2.3  Model router deployment '$ROUTER_DEPLOYMENT' - mode $ROUTER_MODE, $(echo "$SUBSET" | jq length)-model subset"
body() { jq -n --argjson cap "$1" --arg mode "$ROUTER_MODE" --argjson models "$SUBSET" '{
  sku:{name:"GlobalStandard", capacity:$cap},
  properties:{model:{format:"OpenAI", name:"model-router", version:"2025-11-18"},
              routing:{mode:$mode, models:$models}}}'; }
URL="$FOUNDRY_ID/deployments/$ROUTER_DEPLOYMENT?api-version=2025-10-01-preview"
CAP="$ROUTER_CAPACITY"
for attempt in 1 2 3 4 5 6; do
  arm PUT "$URL" "$(body "$CAP")" >/dev/null 2>/tmp/router.err && break
  ERR="$(tr '\n' ' ' < /tmp/router.err)"
  if NO="$(echo "$ERR" | grep -oP "does not have access to the model '[^']*Name:\K[^,']+")"; then
    # Some pool models need access your subscription may not have yet: drop them from the subset and try again
    warn "This subscription can't use $NO yet - removed from the subset"
    SUBSET="$(echo "$SUBSET" | jq -c --arg n "$NO" 'map(select(.name != $n))')"
  elif [ "$CAP" != "10" ] && echo "$ERR" | grep -qiE "capacity|quota"; then
    warn "Capacity $CAP was refused; retrying with 10 units"; CAP=10
  else
    die "Model router deployment failed: $(echo "$ERR" | cut -c1-300)"
  fi
  [ "$(echo "$SUBSET" | jq length)" -ge 2 ] || die "Fewer than two models left in the subset"
done
save ROUTER_POOL "$SUBSET"
for i in $(seq 1 30); do
  st=$(az cognitiveservices account deployment show -g "$RG" -n "$FOUNDRY" --deployment-name "$ROUTER_DEPLOYMENT" --query properties.provisioningState -o tsv 2>/dev/null || true)
  [ "$st" = "Succeeded" ] && break; sleep 10
done
ok "$ROUTER_DEPLOYMENT is $st"
arm GET "$URL" | jq '{deployment:.name, sku:.sku, model:.properties.model.name, version:.properties.model.version, routing:.properties.routing}'

step "2.4  MAI image models (text-to-image)"
IMG_LOC="$LOCATION"; IMG_ACCOUNT="$FOUNDRY"
if [ -z "$(az cognitiveservices model list -l "$LOCATION" --query "[?model.name=='MAI-Image-2.7'] | [0].model.version" -o tsv 2>/dev/null)" ]; then
  warn "MAI-Image-2.7 is not offered in $LOCATION; using a second Foundry resource in $MEDIA_LOCATION"
  IMG_LOC="$MEDIA_LOCATION"; IMG_ACCOUNT="$FOUNDRY_MEDIA"
fi
if [ "$IMG_ACCOUNT" != "$FOUNDRY" ] && ! az cognitiveservices account show -n "$IMG_ACCOUNT" -g "$RG" -o none 2>/dev/null; then
  arm PUT "$RG_ID/providers/Microsoft.CognitiveServices/accounts/$IMG_ACCOUNT?api-version=2025-06-01" "$(jq -n --arg l "$IMG_LOC" --arg n "$IMG_ACCOUNT" '{
      location:$l, kind:"AIServices", sku:{name:"S0"}, identity:{type:"SystemAssigned"},
      properties:{customSubDomainName:$n, allowProjectManagement:true, publicNetworkAccess:"Enabled", disableLocalAuth:true}}')" >/dev/null
  for i in $(seq 1 60); do
    [ "$(az cognitiveservices account show -n "$IMG_ACCOUNT" -g "$RG" --query properties.provisioningState -o tsv 2>/dev/null)" = "Succeeded" ] && break; sleep 10
  done
  ok "$IMG_ACCOUNT ($IMG_LOC) created"
  ME_OID="$(az ad signed-in-user show --query id -o tsv)"
  role "$ROLE_AI_USER" "$ME_OID" "$RG_ID/providers/Microsoft.CognitiveServices/accounts/$IMG_ACCOUNT" User && ok "Azure AI User on $IMG_ACCOUNT"
fi
save IMG_ACCOUNT "$IMG_ACCOUNT"; save IMG_LOCATION "$IMG_LOC"
save IMG_ACCOUNT_ID "$RG_ID/providers/Microsoft.CognitiveServices/accounts/$IMG_ACCOUNT"
# MAI image capacity: with 1 unit, the video tab's 3 back-to-back scenes got HTTP 429 in our run. The quota we saw
# was 12 per model in East US; check Foundry > Manage > Quota for yours and override with IMG_CAPACITY / IMG_FLASH_CAPACITY.
: "${IMG_CAPACITY:=4}"; : "${IMG_FLASH_CAPACITY:=10}"
deploy_img() { # DEPLOYMENT MODEL VERSION CAPACITY  (create or update)
  az cognitiveservices account deployment create -g "$RG" -n "$IMG_ACCOUNT" --deployment-name "$1" \
    --model-format Microsoft --model-name "$2" --model-version "$3" --sku-name GlobalStandard --sku-capacity "$4" -o none && ok "$1 -> $2 ($3), capacity $4"
}
deploy_img mai-image "MAI-Image-2.7" "2026-11-02" "$IMG_CAPACITY" || deploy_img mai-image "MAI-Image-2.6" "2026-07-31" "$IMG_CAPACITY"
deploy_img mai-image-flash "MAI-Image-2.7-Flash" "2026-11-02" "$IMG_FLASH_CAPACITY" || deploy_img mai-image-flash "MAI-Image-2.6-Flash" "2026-07-31" "$IMG_FLASH_CAPACITY" || true

step "2.5  Deployments"
az cognitiveservices account deployment list -g "$RG" -n "$FOUNDRY" --query "[].{deployment:name, model:properties.model.name, version:properties.model.version, sku:sku.name, capacity:sku.capacity}" -o table
[ "$IMG_ACCOUNT" != "$FOUNDRY" ] && az cognitiveservices account deployment list -g "$RG" -n "$IMG_ACCOUNT" --query "[].{deployment:name, model:properties.model.name, version:properties.model.version, sku:sku.name}" -o table || true
echo "  MAI-Voice-2.1 needs no deployment: it is an Azure Speech voice on $FOUNDRY (custom domain + Entra ID)."
