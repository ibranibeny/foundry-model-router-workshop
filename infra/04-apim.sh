#!/usr/bin/env bash
# Step 4 - Monitoring, Azure API Management (Basic v2) as the AI gateway, and its managed identity roles.
# Learn: https://learn.microsoft.com/azure/api-management/genai-gateway-capabilities
#        https://learn.microsoft.com/azure/api-management/v2-service-tiers-overview
source "$(dirname "$0")/lib.sh"
[ -n "${FOUNDRY_ID:-}" ] || die "Run 01-foundry.sh first"

step "4.1  Log Analytics workspace + Application Insights (gateway logs and token metrics)"
az monitor log-analytics workspace create -g "$RG" -n "$LAW" -l "$LOCATION" -o none
LAW_ID="$(az monitor log-analytics workspace show -g "$RG" -n "$LAW" --query id -o tsv)"
arm PUT "$RG_ID/providers/Microsoft.Insights/components/$APPI?api-version=2020-02-02" "$(jq -n --arg l "$LOCATION" --arg w "$LAW_ID" '{
  location:$l, kind:"web", properties:{Application_Type:"web", WorkspaceResourceId:$w}}')" >/dev/null
APPI_ID="$RG_ID/providers/Microsoft.Insights/components/$APPI"
save LAW_ID "$LAW_ID"; save APPI_ID "$APPI_ID"
ok "$LAW + $APPI"

step "4.2  API Management $APIM (Basic v2, system-assigned managed identity)"
if ! arm GET "$APIM_ID?api-version=$APIM_API" >/dev/null 2>&1; then
  arm PUT "$APIM_ID?api-version=$APIM_API" "$(jq -n --arg l "$LOCATION" --arg e "$PUBLISHER_EMAIL" '{
    location:$l, sku:{name:"BasicV2", capacity:1}, identity:{type:"SystemAssigned"},
    properties:{publisherEmail:$e, publisherName:"Contoso AI Studio"}}')" >/dev/null
  echo "  provisioning... (v2 tiers usually take a few minutes)"
fi
for i in $(seq 1 120); do
  st="$(arm GET "$APIM_ID?api-version=$APIM_API" | jq -r .properties.provisioningState)"
  [ "$st" = "Succeeded" ] && break; sleep 20
done
[ "$st" = "Succeeded" ] || die "API Management is $st"
APIM_JSON="$(arm GET "$APIM_ID?api-version=$APIM_API")"
APIM_PRINCIPAL="$(echo "$APIM_JSON" | jq -r .identity.principalId)"
GATEWAY_URL="$(echo "$APIM_JSON" | jq -r .properties.gatewayUrl)"
save APIM "$APIM"; save APIM_PRINCIPAL "$APIM_PRINCIPAL"; save GATEWAY_URL "$GATEWAY_URL"
ok "$APIM  gateway $GATEWAY_URL  identity $APIM_PRINCIPAL"

step "4.3  Roles for the gateway's managed identity (no keys anywhere)"
role "$ROLE_COG_USER"    "$APIM_PRINCIPAL" "$FOUNDRY_ID" && ok "Cognitive Services User on $FOUNDRY (Speech / MAI-Voice)"
role "$ROLE_OPENAI_USER" "$APIM_PRINCIPAL" "$FOUNDRY_ID" && ok "Cognitive Services OpenAI User on $FOUNDRY (model router)"
role "$ROLE_AI_USER"     "$APIM_PRINCIPAL" "$FOUNDRY_ID" && ok "Azure AI User on $FOUNDRY"
if [ -n "${IMG_ACCOUNT_ID:-}" ] && [ "$IMG_ACCOUNT_ID" != "$FOUNDRY_ID" ]; then
  role "$ROLE_COG_USER" "$APIM_PRINCIPAL" "$IMG_ACCOUNT_ID" && ok "Cognitive Services User on $IMG_ACCOUNT (MAI image)"
  role "$ROLE_AI_USER"  "$APIM_PRINCIPAL" "$IMG_ACCOUNT_ID" && ok "Azure AI User on $IMG_ACCOUNT"
fi
role "$ROLE_APIM_CONTRIB" "$APIM_PRINCIPAL" "$APIM_ID" && ok "API Management Service Contributor on $APIM itself (approval records)"
