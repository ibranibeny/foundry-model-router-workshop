#!/usr/bin/env bash
# Step 1 - Resource group, Microsoft Foundry resource (East US 2) and a Foundry project.
# Learn: https://learn.microsoft.com/azure/foundry/how-to/create-projects
source "$(dirname "$0")/lib.sh"

step "1.1  Resource group $RG ($LOCATION)"
az group create -n "$RG" -l "$LOCATION" --tags workshop=foundry-model-router -o none
ok "$RG in subscription $(az account show --query name -o tsv)"

create_foundry() { # NAME LOCATION
  local name="$1" loc="$2" st=""
  if az cognitiveservices account show -n "$name" -g "$RG" -o none 2>/dev/null; then ok "$name already exists"; return; fi
  # kind AIServices = Microsoft Foundry resource. A custom subdomain is required for Microsoft Entra ID (keyless) calls.
  arm PUT "$RG_ID/providers/Microsoft.CognitiveServices/accounts/$name?api-version=2025-06-01" "$(jq -n --arg l "$loc" --arg n "$name" '{
      location:$l, kind:"AIServices", sku:{name:"S0"}, identity:{type:"SystemAssigned"},
      properties:{customSubDomainName:$n, allowProjectManagement:true, publicNetworkAccess:"Enabled", disableLocalAuth:true}}')" >/dev/null
  for i in $(seq 1 60); do
    st=$(az cognitiveservices account show -n "$name" -g "$RG" --query properties.provisioningState -o tsv 2>/dev/null || true)
    [ "$st" = "Succeeded" ] && break; sleep 10
  done
  [ "$st" = "Succeeded" ] || die "$name is $st"
  ok "$name ($loc) created - keys disabled, Microsoft Entra ID only"
}

step "1.2  Microsoft Foundry resource $FOUNDRY ($LOCATION)"
create_foundry "$FOUNDRY" "$LOCATION"
save FOUNDRY "$FOUNDRY"; save RG "$RG"; save LOCATION "$LOCATION"; save SUFFIX "$SUFFIX"
save FOUNDRY_ID "$RG_ID/providers/Microsoft.CognitiveServices/accounts/$FOUNDRY"

step "1.3  Foundry project $PROJECT"
arm PUT "$FOUNDRY_ID/projects/$PROJECT?api-version=2025-06-01" "$(jq -n --arg l "$LOCATION" '{
    location:$l, identity:{type:"SystemAssigned"},
    properties:{displayName:"Model router workshop", description:"Contoso AI Studio - model router, MAI image and MAI voice"}}')" >/dev/null
ok "project $PROJECT"

step "1.4  Data-plane role for you ($ME_UPN), so the Foundry portal playgrounds work"
ME_OID="$(az ad signed-in-user show --query id -o tsv)"
role "$ROLE_AI_USER" "$ME_OID" "$FOUNDRY_ID" User && ok "Azure AI User on $FOUNDRY"
role "$ROLE_COG_USER" "$ME_OID" "$FOUNDRY_ID" User && ok "Cognitive Services User on $FOUNDRY"

az cognitiveservices account show -n "$FOUNDRY" -g "$RG" \
  --query "{name:name, kind:kind, location:location, endpoint:properties.endpoint, localAuth:properties.disableLocalAuth}" -o table
