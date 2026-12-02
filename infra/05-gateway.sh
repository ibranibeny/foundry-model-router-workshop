#!/usr/bin/env bash
# Step 5 - The AI gateway: named values, Foundry backends, sign-in fragment, CORS, the studio / ai / admin APIs,
#          the approval-required product and token metrics to Application Insights.
# Learn: https://learn.microsoft.com/azure/api-management/genai-gateway-capabilities
#        https://learn.microsoft.com/azure/api-management/api-management-howto-properties
#        https://learn.microsoft.com/azure/api-management/backends
#        https://learn.microsoft.com/azure/api-management/policy-fragments
source "$(dirname "$0")/lib.sh"
[ -n "${GATEWAY_URL:-}" ] || die "Run 04-apim.sh first"
[ -n "${MSA_APP_ID:-}" ] && [ -n "${ADMIN_APP_ID:-}" ] || die "Run 03-entra.sh first"
: "${GOOGLE_CLIENT_ID:=272170221672-hkm40t9hku4l128tuu5l3lfrq82nmo8h.apps.googleusercontent.com}"
: "${IMG_ACCOUNT:=$FOUNDRY}"
P="$HERE/policies"
put_policy() { # put_policy SUB-PATH FILE
  apim PUT "$1" "$(jq -n --rawfile v "$P/$2" '{properties:{format:"rawxml", value:$v}}')" || die "policy $2 was refused"
}

step "5.1  Named values (settings the policies read as {{name}})"
nv() { # nv NAME VALUE [secret]
  apim PUT "namedValues/$1" "$(jq -n --arg n "$1" --arg v "$2" --argjson s "${3:-false}" '{properties:{displayName:$n, value:$v, secret:$s}}')"
  for i in $(seq 1 30); do arm GET "$APIM_ID/namedValues/$1?api-version=$APIM_API" >/dev/null 2>&1 && break; sleep 4; done
  ok "{{$1}}$( [ "${3:-false}" = true ] && echo ' (secret)' || echo " = $2")"
}
nv site-origin       "$SITE_ORIGIN"
nv google-client-id  "$GOOGLE_CLIENT_ID"
nv msa-client-id     "$MSA_APP_ID"
nv admin-client-id   "$ADMIN_APP_ID"
nv tenant-id         "$TENANT_ID"
nv apim-arm-id       "$APIM_ID"
nv foundry-arm-id    "$FOUNDRY_ID"
nv product-id        "$PRODUCT_ID"
nv router-deployment "$ROUTER_DEPLOYMENT"
APPI_CONN="$(arm GET "$APPI_ID?api-version=2020-02-02" | jq -r .properties.ConnectionString)"
nv appi-connection   "$APPI_CONN" true

step "5.2  Backends (Microsoft Foundry endpoints)"
be() { # be ID URL DESCRIPTION
  apim PUT "backends/$1" "$(jq -n --arg u "$2" --arg d "$3" '{properties:{url:$u, protocol:"http", description:$d}}')"
  ok "$1 -> $2"
}
be foundry-openai "https://$FOUNDRY.openai.azure.com/openai/v1"        "Model router (OpenAI v1 API) on $FOUNDRY"
be foundry-mai    "https://$IMG_ACCOUNT.services.ai.azure.com/mai/v1"  "MAI image models on $IMG_ACCOUNT"
be foundry-speech "https://$FOUNDRY.cognitiveservices.azure.com"       "Azure Speech (MAI-Voice-2.1) on $FOUNDRY"

step "5.3  Policy fragment 'consumer-auth' (Google + Microsoft account tokens) and the global CORS policy"
apim PUT "policyFragments/consumer-auth" "$(jq -n --rawfile v "$P/fragment-consumer-auth.xml" '{properties:{format:"rawxml", value:$v,
  description:"Validates a Google ID token or a personal Microsoft account access token and sets uid, email, uname, idp, verified"}}')" \
  || die "policy fragment was refused"
ok "fragment consumer-auth"
put_policy "policies/policy" global.xml
ok "global policy: CORS for $SITE_ORIGIN"

api() { # api ID PATH DISPLAY SUBSCRIPTION_REQUIRED [SERVICE_URL]
  apim PUT "apis/$1" "$(jq -n --arg p "$2" --arg d "$3" --argjson s "$4" --arg u "${5:-}" '{properties:({displayName:$d, path:$p,
    protocols:["https"], subscriptionRequired:$s,
    subscriptionKeyParameterNames:{header:"Ocp-Apim-Subscription-Key", query:"subscription-key"}} + (if $u == "" then {} else {serviceUrl:$u} end))}')"
}
op() { # op API OP_ID METHOD TEMPLATE DISPLAY [param ...]
  local a="$1" o="$2" m="$3" t="$4" d="$5"; shift 5
  local params; params="$(printf '%s\n' "$@" | jq -R 'select(length>0) | {name:., type:"string", required:true}' | jq -s .)"
  apim PUT "apis/$a/operations/$o" "$(jq -n --arg m "$m" --arg t "$t" --arg d "$d" --argjson tp "$params" \
    '{properties:{displayName:$d, method:$m, urlTemplate:$t, templateParameters:$tp, responses:[]}}')"
}

step "5.4  API 'studio' (/studio): info, me, register"
api studio studio "Contoso AI Studio - sign-up" false
op studio info     GET  /info     "Live model router settings"
op studio me       GET  /me       "My access status"
op studio register POST /register "Request access"
put_policy "apis/studio/policies/policy" api-studio.xml
put_policy "apis/studio/operations/info/policies/policy" op-studio-info.xml
put_policy "apis/studio/operations/me/policies/policy" op-studio-me.xml
put_policy "apis/studio/operations/register/policies/policy" op-studio-register.xml
ok "$GATEWAY_URL/studio/{info,me,register}"

step "5.5  API 'ai' (/ai): chat (model router), image (MAI-Image), voice (MAI-Voice)"
api ai ai "Contoso AI Studio - models" true "https://$FOUNDRY.openai.azure.com/openai/v1"
op ai chat  POST /chat  "Chat through model router"
op ai image POST /image "Generate an image (MAI-Image)"
op ai voice POST /voice "Speak text (MAI-Voice-2.1)"
put_policy "apis/ai/policies/policy" api-ai.xml
put_policy "apis/ai/operations/chat/policies/policy" op-ai-chat.xml
put_policy "apis/ai/operations/image/policies/policy" op-ai-image.xml
put_policy "apis/ai/operations/voice/policies/policy" op-ai-voice.xml
ok "$GATEWAY_URL/ai/{chat,image,voice}"

step "5.6  Product '$PRODUCT_ID' - subscription required + approval required"
apim PUT "products/$PRODUCT_ID" "$(jq -n '{properties:{displayName:"Contoso AI Studio",
  description:"Model router, MAI image and MAI voice for approved demo users. Each sign-up is a subscription request that an administrator approves.",
  subscriptionRequired:true, approvalRequired:true, subscriptionsLimit:null, state:"published"}}')"
# No subscriptionsLimit: the approval records have no API Management user (owner), so a per-user limit of 1 would count
# every sign-up as the same user and refuse the second person ("Subscriptions limit reached for same user", HTTP 400).
# Each person still gets one record, because the record name is fixed by their sign-in id (g-<sub> / m-<sub>).
apim PUT "products/$PRODUCT_ID/apis/ai"
ok "product $PRODUCT_ID published, API 'ai' added"

step "5.7  API 'admin' (/admin): list, approve, reject, suspend, delete"
api admin admin "Contoso AI Studio - approvals" false
op admin list   GET    /requests                 "List access requests"
op admin action POST   "/requests/{id}/{action}" "Change a request" id action
op admin delete DELETE "/requests/{id}"          "Delete a request" id
put_policy "apis/admin/policies/policy" api-admin.xml
put_policy "apis/admin/operations/list/policies/policy" op-admin-list.xml
put_policy "apis/admin/operations/action/policies/policy" op-admin-action.xml
put_policy "apis/admin/operations/delete/policies/policy" op-admin-delete.xml
ok "$GATEWAY_URL/admin/requests"

step "5.8  Token metrics and request logs to Application Insights ($APPI)"
if apim PUT "loggers/appinsights" "$(jq -n --arg r "$APPI_ID" '{properties:{loggerType:"applicationInsights",
      description:"Contoso AI Studio gateway", resourceId:$r, credentials:{connectionString:"{{appi-connection}}"}}}')" &&
   apim PUT "apis/ai/diagnostics/applicationinsights" "$(jq -n --arg l "$APIM_ID/loggers/appinsights" '{properties:{loggerId:$l,
      alwaysLog:"allErrors", httpCorrelationProtocol:"W3C", verbosity:"information", logClientIp:false, metrics:true,
      sampling:{samplingType:"fixed", percentage:100}}}')"; then
  ok "logger + diagnostics (custom metrics on) - the llm-emit-token-metric policy writes to namespace contoso-ai-studio"
else
  warn "Application Insights logging wasn't configured; the gateway works without it"
fi

step "5.9  Settings for the GitHub Pages site (public identifiers only - no secrets)"
REGION_NAME="$(az account list-locations --query "[?name=='$LOCATION'].displayName | [0]" -o tsv)"
cat > "$HOME/studio-config.js" <<CFG
// Generated by infra/05-gateway.sh on $(date -u +%Y-%m-%dT%H:%MZ). Public identifiers only.
window.STUDIO_CONFIG = {
  gateway: "$GATEWAY_URL",
  region: "$REGION_NAME",
  googleClientId: "$GOOGLE_CLIENT_ID",
  msaClientId: "$MSA_APP_ID",
  adminClientId: "$ADMIN_APP_ID",
  tenantId: "$TENANT_ID",
  routerDeployment: "$ROUTER_DEPLOYMENT"
};
CFG
cat "$HOME/studio-config.js"
echo "  Copy this into docs: site/config.js (or let the next commit pick it up)."
