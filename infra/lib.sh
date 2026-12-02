#!/usr/bin/env bash
# Shared settings and helpers for the Contoso AI Studio deployment (Azure Cloud Shell, Bash).
# Every value can be overridden: export NAME=value before you run a step.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE="${STATE:-$HOME/.contoso-model-router.env}"
[ -f "$STATE" ] && source "$STATE"

step() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }
ok()   { printf '  \033[32mOK\033[0m  %s\n' "$*"; }
warn() { printf '  \033[33m!!\033[0m  %s\n' "$*"; }
die()  { printf '  \033[31mXX\033[0m  %s\n' "$*"; exit 1; }
save() { # save KEY VALUE -> state file, so later steps (and a new Cloud Shell session) can reuse it
  touch "$STATE"; grep -v "^export $1=" "$STATE" > "$STATE.tmp" || true; mv "$STATE.tmp" "$STATE"
  printf 'export %s=%q\n' "$1" "$2" >> "$STATE"; export "$1=$2"; }

SUB_ID="$(az account show --query id -o tsv)"
TENANT_ID="$(az account show --query tenantId -o tsv)"
ME_UPN="$(az account show --query user.name -o tsv)"
ARM="https://management.azure.com"
GRAPH="https://graph.microsoft.com/v1.0"

: "${LOCATION:=eastus2}"                 # Foundry (model router + MAI-Voice) and API Management
: "${MEDIA_LOCATION:=eastus}"            # fallback region for MAI image models if East US 2 doesn't offer them
: "${RG:=rg-contoso-model-router}"
: "${SUFFIX:=$(printf '%s' "$SUB_ID" | md5sum | cut -c1-5)}"
: "${FOUNDRY:=fdy-contoso-router-$SUFFIX}"
: "${FOUNDRY_MEDIA:=fdy-contoso-media-$SUFFIX}"
: "${PROJECT:=proj-model-router}"
: "${APIM:=apim-contoso-ai-$SUFFIX}"
: "${LAW:=log-contoso-router-$SUFFIX}"
: "${APPI:=appi-contoso-router-$SUFFIX}"
: "${PUBLISHER_EMAIL:=$ME_UPN}"
: "${SITE_ORIGIN:=https://ibranibeny.github.io}"
: "${SITE_PATH:=/foundry-model-router-workshop}"
: "${ROUTER_DEPLOYMENT:=model-router}"
: "${ROUTER_CAPACITY:=50}"               # units: 1 unit = 1,000 TPM + 1 RPM (Learn: model router quotas)
: "${ROUTER_MODE:=balanced}"
: "${CLAUDE_MODELS:=claude-sonnet-5:1}"     # name:version pairs from the Learn pool table, tried in order
: "${CLAUDE_CAPACITY:=10}"
# Claude is sold by Anthropic through Azure Marketplace. Deploying it accepts Anthropic's terms and sends these attestation
# values with each request, so they must describe the real organization (Learn: deploy-claude-foundry, "Terms of use").
: "${CLAUDE_ORGANIZATION_NAME:=}"         # required to deploy Claude - no default on purpose
: "${CLAUDE_COUNTRY_CODE:=US}"
: "${CLAUDE_INDUSTRY:=technology}"
: "${PRODUCT_ID:=contoso-ai-studio}"
RG_ID="/subscriptions/$SUB_ID/resourceGroups/$RG"
# Built-in role definition IDs (stable even when display names change)
ROLE_AI_USER="53ca6127-db72-4b80-b1b0-d745d6d5456d"       # Azure AI User (Foundry User)
ROLE_COG_USER="a97b65f3-24c7-4388-baec-2e87135dc908"      # Cognitive Services User
ROLE_OPENAI_USER="5e0bd9bd-7b93-4f28-af87-19fc36ad61bd"   # Cognitive Services OpenAI User
ROLE_APIM_CONTRIB="312a565d-c81f-4fd8-895a-4e21e48d571c"  # API Management Service Contributor
APIM_ID="$RG_ID/providers/Microsoft.ApiManagement/service/$APIM"
APIM_API="2024-05-01"

arm() { # arm METHOD PATH [BODY]  - Azure Resource Manager call through az rest
  local m="$1" p="$2"; shift 2
  if [ $# -gt 0 ]; then az rest --method "$m" --url "$ARM$p" --headers "Content-Type=application/json" --body "$1" -o json
  else az rest --method "$m" --url "$ARM$p" -o json; fi
}
apim() { # apim METHOD sub-path [BODY]  - API Management child resource (output discarded)
  if [ -n "${3:-}" ]; then arm "$1" "$APIM_ID/$2?api-version=$APIM_API" "$3" >/dev/null
  else arm "$1" "$APIM_ID/$2?api-version=$APIM_API" >/dev/null; fi; }
role() { # role ROLE_ID_OR_NAME PRINCIPAL_OBJECT_ID SCOPE [principalType]
  local r="$1" p="$2" s="$3" t="${4:-ServicePrincipal}"
  for i in 1 2 3 4 5 6 7 8; do
    if out=$(az role assignment create --role "$r" --assignee-object-id "$p" --assignee-principal-type "$t" --scope "$s" -o none 2>&1); then return 0; fi
    echo "$out" | grep -qi "already exists" && return 0
    sleep 15
  done
  echo "$out"; return 1
}
