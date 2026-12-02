#!/usr/bin/env bash
# Step 3 - Microsoft Entra app registrations
#   a) "personal accounts" app: lets Outlook.com / Hotmail / Live users sign in to the GitHub Pages demo
#      and get an access token for the gateway (scope access_as_user).
#   b) "admin console" app: single-tenant, only users with the Approver app role can sign in.
# Learn: https://learn.microsoft.com/entra/identity-platform/supported-accounts-validation
#        https://learn.microsoft.com/entra/identity-platform/howto-add-app-roles-in-apps
source "$(dirname "$0")/lib.sh"
DEMO_URL="$SITE_ORIGIN$SITE_PATH/demo/"
ADMIN_URL="$SITE_ORIGIN$SITE_PATH/admin/"
uuid() { python3 -c 'import uuid; print(uuid.uuid4())'; }
graph() { az rest --method "$1" --url "$GRAPH/$2" --headers Content-Type=application/json ${3:+--body "$3"} -o json; }

step "3.1  App registration for personal Microsoft accounts"
MSA_NAME="Contoso AI Studio - personal accounts"
MSA_APP_ID="${MSA_APP_ID:-$(az ad app list --display-name "$MSA_NAME" --query "[0].appId" -o tsv)}"
if [ -z "$MSA_APP_ID" ]; then
  SID="$(uuid)"
  mk() { jq -n --arg aud "$1" --arg sid "$SID" --arg r "$DEMO_URL" --arg n "$MSA_NAME" '{
    displayName:$n, signInAudience:$aud,
    api:{requestedAccessTokenVersion:2, oauth2PermissionScopes:[{id:$sid, value:"access_as_user", type:"User", isEnabled:true,
      adminConsentDisplayName:"Use Contoso AI Studio", adminConsentDescription:"Call the Contoso AI Studio gateway as the signed-in user.",
      userConsentDisplayName:"Use Contoso AI Studio", userConsentDescription:"Lets the demo call the Contoso AI Studio gateway as you."}]},
    spa:{redirectUris:[$r]}}'; }
  if ! OBJ="$(graph POST applications "$(mk PersonalMicrosoftAccount)" | jq -r .id)"; then
    warn "PersonalMicrosoftAccount was refused; using AzureADandPersonalMicrosoftAccount with the 'consumers' authority instead"
    OBJ="$(graph POST applications "$(mk AzureADandPersonalMicrosoftAccount)" | jq -r .id)"
  fi
  MSA_APP_ID="$(graph GET "applications/$OBJ" | jq -r .appId)"
  graph PATCH "applications/$OBJ" "{\"identifierUris\":[\"api://$MSA_APP_ID\"]}" >/dev/null
  # Put the user's email address in the access token too (the gateway shows it to the approver)
  graph PATCH "applications/$OBJ" '{"optionalClaims":{"accessToken":[{"name":"email"}],"idToken":[{"name":"email"}]}}' >/dev/null \
    || warn "optional email claim not added; the gateway falls back to preferred_username"
fi
save MSA_APP_ID "$MSA_APP_ID"
ok "$MSA_NAME  appId $MSA_APP_ID  scope api://$MSA_APP_ID/access_as_user  redirect $DEMO_URL"

step "3.2  App registration for the admin console (single tenant, Approver role)"
ADM_NAME="Contoso AI Studio - admin console"
ADMIN_APP_ID="${ADMIN_APP_ID:-$(az ad app list --display-name "$ADM_NAME" --query "[0].appId" -o tsv)}"
if [ -z "$ADMIN_APP_ID" ]; then
  SID2="$(uuid)"; ROLE_ID="$(uuid)"
  OBJ="$(graph POST applications "$(jq -n --arg sid "$SID2" --arg rid "$ROLE_ID" --arg r "$ADMIN_URL" --arg n "$ADM_NAME" '{
    displayName:$n, signInAudience:"AzureADMyOrg",
    api:{requestedAccessTokenVersion:2, oauth2PermissionScopes:[{id:$sid, value:"Approvals.ReadWrite", type:"User", isEnabled:true,
      adminConsentDisplayName:"Approve Contoso AI Studio users", adminConsentDescription:"List, approve, reject and suspend access requests.",
      userConsentDisplayName:"Approve Contoso AI Studio users", userConsentDescription:"List, approve, reject and suspend access requests."}]},
    appRoles:[{id:$rid, allowedMemberTypes:["User"], displayName:"Approver", value:"Approver", isEnabled:true,
      description:"Can approve, reject and suspend Contoso AI Studio access requests"}],
    spa:{redirectUris:[$r]}}')" | jq -r .id)"
  ADMIN_APP_ID="$(graph GET "applications/$OBJ" | jq -r .appId)"
  # API identifier, Azure CLI pre-authorized (for smoke tests), and the permissions the console signs in with
  graph PATCH "applications/$OBJ" "$(jq -n --arg app "$ADMIN_APP_ID" --arg sid "$SID2" '{
    identifierUris:["api://\($app)"],
    api:{requestedAccessTokenVersion:2,
         oauth2PermissionScopes:[{id:$sid, value:"Approvals.ReadWrite", type:"User", isEnabled:true,
           adminConsentDisplayName:"Approve Contoso AI Studio users", adminConsentDescription:"List, approve, reject and suspend access requests.",
           userConsentDisplayName:"Approve Contoso AI Studio users", userConsentDescription:"List, approve, reject and suspend access requests."}],
         preAuthorizedApplications:[{appId:"04b07795-8ddb-461a-bbee-02f9e1bf7b46", delegatedPermissionIds:[$sid]}]},
    requiredResourceAccess:[
      {resourceAppId:$app, resourceAccess:[{id:$sid, type:"Scope"}]},
      {resourceAppId:"00000003-0000-0000-c000-000000000000", resourceAccess:[
        {id:"37f7f235-527c-4136-accd-4a02d197296e", type:"Scope"},
        {id:"14dad69e-099b-42c9-810b-d002981feec1", type:"Scope"},
        {id:"7427e0e9-2fba-42fe-b0c0-848c9e6a8182", type:"Scope"},
        {id:"e1fe6dd8-ba31-4d61-89e7-88639da4683d", type:"Scope"}]}]}')" >/dev/null
  SP="$(graph POST servicePrincipals "{\"appId\":\"$ADMIN_APP_ID\",\"appRoleAssignmentRequired\":true}" | jq -r .id)"
  sleep 20
  ME_OID="$(az ad signed-in-user show --query id -o tsv)"
  graph POST "servicePrincipals/$SP/appRoleAssignedTo" "{\"principalId\":\"$ME_OID\",\"resourceId\":\"$SP\",\"appRoleId\":\"$ROLE_ID\"}" >/dev/null \
    && ok "Approver role assigned to $ME_UPN"
  az ad app permission admin-consent --id "$ADMIN_APP_ID" -o none 2>/dev/null \
    && ok "Admin consent granted" || warn "Admin consent not granted (needs an admin role); you'll consent once at first sign-in"
fi
save ADMIN_APP_ID "$ADMIN_APP_ID"
ok "$ADM_NAME  appId $ADMIN_APP_ID  scope api://$ADMIN_APP_ID/Approvals.ReadWrite  redirect $ADMIN_URL"
echo "  Only users assigned the Approver role can sign in (appRoleAssignmentRequired = true)."
