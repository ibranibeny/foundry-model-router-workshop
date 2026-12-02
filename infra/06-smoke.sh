#!/usr/bin/env bash
# Step 6 - Smoke tests: model router (direct), MAI image, MAI voice, then the gateway (CORS, sign-in checks, admin API).
source "$(dirname "$0")/lib.sh"
set +e
[ -n "${GATEWAY_URL:-}" ] || { echo "Run steps 1-5 first"; exit 1; }
: "${IMG_ACCOUNT:=$FOUNDRY}"
PASS=0; FAIL=0
pass() { PASS=$((PASS+1)); ok "$*"; }
fail() { FAIL=$((FAIL+1)); warn "FAIL  $*"; }
TOK="$(az account get-access-token --resource https://cognitiveservices.azure.com --query accessToken -o tsv)"
OAI="https://$FOUNDRY.openai.azure.com/openai/v1"

step "6.1  Model router picks a model per prompt (direct call as $ME_UPN)"
printf '  %-46s %-28s %s\n' "prompt" "model chosen by the router" "tokens in/out"
for q in "Say hi in Bahasa Indonesia." \
         "Write a Python function that validates an Indonesian NIK number, with tests." \
         "A train leaves Jakarta at 09:10 at 80 km/h; another leaves Bandung (150 km away) at 09:40 at 70 km/h toward it. When and where do they meet? Show the reasoning."; do
  for try in 1 2 3 4 5 6; do
    R="$(curl -sS -X POST "$OAI/chat/completions" -H "Authorization: Bearer $TOK" -H "Content-Type: application/json" \
      -d "$(jq -n --arg q "$q" --arg m "$ROUTER_DEPLOYMENT" '{model:$m, messages:[{role:"user", content:$q}], max_completion_tokens:3000}')")"
    echo "$R" | jq -e .model >/dev/null 2>&1 && break
    echo "$R" | grep -qiE "PermissionDenied|401|403|not have permission" && { sleep 20; continue; }
    break
  done
  if echo "$R" | jq -e .model >/dev/null 2>&1; then
    printf '  %-46s %-28s %s\n' "${q:0:44}" "$(echo "$R" | jq -r .model)" "$(echo "$R" | jq -r '"\(.usage.prompt_tokens)/\(.usage.completion_tokens)"')"
    PASS=$((PASS+1))
  else fail "router: $(echo "$R" | head -c 300)"; fi
done

step "6.2  Per-request routing controls (preview): mode=cost, then GPT only, then Claude only"
rc_call() { # rc_call ROUTING_CONFIG_JSON
  curl -sS -X POST "$OAI/chat/completions" -H "Authorization: Bearer $TOK" -H "Content-Type: application/json" \
    -H "Foundry-Features: ModelRouterControls=V1Preview" \
    -d "$(jq -n --arg m "$ROUTER_DEPLOYMENT" --argjson rc "$1" '{model:$m, messages:[{role:"user", content:"In one short sentence, what is a model router?"}], routing_config:$rc}')"
}
for rc in '{"mode":"cost"}' '{"models":["gpt-5.6-luna","gpt-5.6-sol"]}' ${CLAUDE_DEPLOYED:+"{\"models\":[\"$CLAUDE_DEPLOYED\"]}"}; do
  R="$(rc_call "$rc")"
  if echo "$R" | jq -e .model >/dev/null 2>&1; then
    pass "routing_config $rc -> $(echo "$R" | jq -r .model)"
    echo "$R" | jq -c '.model_selection_details.model_router_details // empty' | cut -c1-300 | sed 's/^/        /'
  else warn "routing_config $rc not accepted (preview): $(echo "$R" | head -c 250)"; fi
done

step "6.3  MAI image (direct call to $IMG_ACCOUNT)"
R="$(curl -sS -X POST "https://$IMG_ACCOUNT.services.ai.azure.com/mai/v1/images/generations" -H "Authorization: Bearer $TOK" \
  -H "Content-Type: application/json" -d '{"model":"mai-image-flash","prompt":"An isometric illustration of a glowing router choosing between five AI models, soft Azure blue","width":1024,"height":1024}')"
if echo "$R" | jq -e '.data[0].b64_json' >/dev/null 2>&1; then
  echo "$R" | jq -r '.data[0].b64_json' | base64 -d > "$HOME/smoke-image.png"; pass "mai-image-flash -> ~/smoke-image.png ($(stat -c %s "$HOME/smoke-image.png") bytes)"
else fail "MAI image: $(echo "$R" | head -c 300)"; fi

step "6.4  MAI-Voice-2.1 (direct call to Azure Speech on $FOUNDRY)"
HTTP="$(curl -sS -o "$HOME/smoke-voice.mp3" -w '%{http_code}' -X POST "https://$FOUNDRY.cognitiveservices.azure.com/tts/cognitiveservices/v1" \
  -H "Authorization: Bearer $TOK" -H "Content-Type: application/ssml+xml" -H "X-Microsoft-OutputFormat: audio-24khz-48kbitrate-mono-mp3" \
  --data '<speak version="1.0" xmlns="http://www.w3.org/2001/10/synthesis" xmlns:mstts="http://www.w3.org/2001/mstts" xml:lang="en-US"><voice name="en-US-Harper:MAI-Voice-2.1-Flash">Model router picked the right model for you.</voice></speak>')"
[ "$HTTP" = "200" ] && pass "MAI-Voice-2.1-Flash -> ~/smoke-voice.mp3 ($(stat -c %s "$HOME/smoke-voice.mp3") bytes)" || fail "MAI voice HTTP $HTTP: $(head -c 200 "$HOME/smoke-voice.mp3")"

step "6.5  Gateway $GATEWAY_URL"
C="$(curl -sS -o /dev/null -D - -X OPTIONS "$GATEWAY_URL/ai/chat" -H "Origin: $SITE_ORIGIN" -H "Access-Control-Request-Method: POST" \
  -H "Access-Control-Request-Headers: authorization,content-type,ocp-apim-subscription-key,x-idp" | tr -d '\r' | grep -i '^access-control-allow-origin' )"
[ -n "$C" ] && pass "CORS preflight from $SITE_ORIGIN: $C" || fail "CORS preflight returned no Access-Control-Allow-Origin"
R="$(curl -sS "$GATEWAY_URL/studio/info")"
echo "$R" | jq -e '.routing' >/dev/null 2>&1 && pass "GET /studio/info: mode $(echo "$R" | jq -r '.routing.mode') with $(echo "$R" | jq -r '.routing.models | length') models" \
  || fail "/studio/info: $(echo "$R" | head -c 300)"
H="$(curl -sS -o /dev/null -w '%{http_code}' "$GATEWAY_URL/studio/me")"
[ "$H" = "401" ] && pass "GET /studio/me without a sign-in -> 401" || fail "/studio/me without a sign-in returned $H"
H="$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$GATEWAY_URL/ai/chat" -H "Content-Type: application/json" -d '{}')"
[ "$H" = "401" ] && pass "POST /ai/chat without a key -> 401" || fail "/ai/chat without a key returned $H"

step "6.6  Admin API as $ME_UPN (Approver role)"
AT="$(az account get-access-token --scope "api://$ADMIN_APP_ID/Approvals.ReadWrite" --query accessToken -o tsv 2>/dev/null)"
if [ -n "$AT" ]; then
  R="$(curl -sS "$GATEWAY_URL/admin/requests" -H "Authorization: Bearer $AT")"
  echo "$R" | jq -e '.items' >/dev/null 2>&1 && pass "GET /admin/requests -> $(echo "$R" | jq '.items | length') request(s), admin $(echo "$R" | jq -r .admin)" \
    || fail "/admin/requests: $(echo "$R" | head -c 300)"
else warn "Azure CLI couldn't get a token for the admin API here; test it from the admin console instead"; fi

echo; echo "  Passed: $PASS   Failed: $FAIL"
