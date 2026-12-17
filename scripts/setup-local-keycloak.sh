#!/bin/bash
# Configures the local Keycloak (docker-compose.yml) for development: the `system` realm,
# the service and UI clients, the system-users group and the superuser account.
# Safe to re-run: existing objects are left as they are.
#
# Usage: scripts/setup-local-keycloak.sh
# Optional environment overrides:
#   KC_CONTAINER (keycloak)  KC_ADMIN (admin)  KC_ADMIN_PASSWORD (admin)
#   KM_SECRET    client secret for system-manager-service; must match KEYCLOAK_MANAGER_SECRET
#                used by keycloak-manager (default: the local-dev value in docker-compose.yml)
#   UI_SECRET    client secret for user-management-ui (default: generated)
#   SUPERUSER_PASSWORD  temporary password for superuser@system.local (default: generated)
set -euo pipefail

KC_CONTAINER="${KC_CONTAINER:-keycloak}"
KC_ADMIN="${KC_ADMIN:-admin}"
KC_ADMIN_PASSWORD="${KC_ADMIN_PASSWORD:-admin}"
KM_SECRET="${KM_SECRET:-gFdj5TMLFvvscCs5tVoFH6HrhjWrOAZE}"
UI_SECRET="${UI_SECRET:-$(openssl rand -hex 16)}"
SUPERUSER_PASSWORD="${SUPERUSER_PASSWORD:-Temp-$(openssl rand -hex 6)}"
REALM=system
SUPERUSER=superuser@system.local
SUPERUSER_ID=a0000000-0000-0000-0000-000000000001

kc() { docker exec "$KC_CONTAINER" /opt/keycloak/bin/kcadm.sh "$@"; }
id_of() { kc get "$1" -r "$REALM" -q "$2" --fields id --format csv --noquotes | head -1; }

echo "=== Logging in to Keycloak as ${KC_ADMIN} ==="
kc config credentials --server http://localhost:8080 --realm master \
  --user "$KC_ADMIN" --password "$KC_ADMIN_PASSWORD" >/dev/null

echo "=== Realm '${REALM}' (GOV.UK login theme, email as username) ==="
if ! kc get "realms/${REALM}" >/dev/null 2>&1; then
  kc create realms -s realm="$REALM" -s enabled=true >/dev/null
fi
kc update "realms/${REALM}" -s loginTheme=gov-uk -s registrationEmailAsUsername=true

echo "=== User profile: keep systemUserId/capabilities/systemRoles attributes (admin-editable only) ==="
# Keycloak 24+ drops user attributes that are not declared in the user profile. ADMIN_EDIT keeps
# them, lets keycloak-manager write them via the Admin API, and stops users editing their own
# capabilities in the account console (they are copied into the JWT).
docker exec "$KC_CONTAINER" bash -c "
  /opt/keycloak/bin/kcadm.sh get users/profile -r ${REALM} > /tmp/user-profile.json
  if ! grep -q unmanagedAttributePolicy /tmp/user-profile.json; then
    sed -i '0,/^{/s//{\n  \"unmanagedAttributePolicy\" : \"ADMIN_EDIT\",/' /tmp/user-profile.json
  fi
  sed -i 's/\"unmanagedAttributePolicy\" : \"[A-Z_]*\"/\"unmanagedAttributePolicy\" : \"ADMIN_EDIT\"/' /tmp/user-profile.json
  /opt/keycloak/bin/kcadm.sh update users/profile -r ${REALM} -f /tmp/user-profile.json"

echo "=== Client 'system-manager-service' (used by keycloak-manager) ==="
KM_CID=$(id_of clients clientId=system-manager-service)
if [ -z "$KM_CID" ]; then
  kc create clients -r "$REALM" -s clientId=system-manager-service -s enabled=true \
    -s clientAuthenticatorType=client-secret -s secret="$KM_SECRET" \
    -s serviceAccountsEnabled=true -s publicClient=false \
    -s standardFlowEnabled=false -s directAccessGrantsEnabled=false >/dev/null
  KM_CID=$(id_of clients clientId=system-manager-service)
fi
for role in manage-users manage-realm manage-clients; do
  kc add-roles -r "$REALM" --uusername service-account-system-manager-service \
    --cclientid realm-management --rolename "$role"
done
# Keycloak 26.8+ rejects Admin REST API calls unless the token carries the admin API audience
ADMIN_SCOPE_ID=$(kc get client-scopes -r "$REALM" --fields id,name --format csv --noquotes \
  | grep ',kc-admin-api$' | cut -d, -f1 || true)
if [ -n "$ADMIN_SCOPE_ID" ]; then
  kc update "clients/${KM_CID}/default-client-scopes/${ADMIN_SCOPE_ID}" -r "$REALM"
fi

echo "=== Group 'system-users' ==="
if [ -z "$(id_of groups search=system-users)" ]; then
  kc create groups -r "$REALM" -s name=system-users >/dev/null
fi

echo "=== Client 'user-management-ui' with the systemUserId claim mapper ==="
UI_CID=$(id_of clients clientId=user-management-ui)
UI_CREATED=false
if [ -z "$UI_CID" ]; then
  kc create clients -r "$REALM" -s clientId=user-management-ui -s publicClient=false \
    -s secret="$UI_SECRET" \
    -s 'redirectUris=["http://localhost:3000/auth/callback"]' \
    -s 'attributes={"post.logout.redirect.uris":"http://localhost:3000"}' \
    -s 'webOrigins=["http://localhost:3000"]' >/dev/null
  UI_CID=$(id_of clients clientId=user-management-ui)
  UI_CREATED=true
  kc create "clients/${UI_CID}/protocol-mappers/models" -r "$REALM" \
    -s name=systemUserId -s protocol=openid-connect -s protocolMapper=oidc-usermodel-attribute-mapper \
    -s 'config={"user.attribute":"systemUserId","claim.name":"systemUserId","jsonType.label":"String","id.token.claim":"true","access.token.claim":"true","userinfo.token.claim":"true"}' >/dev/null
fi

echo "=== Superuser '${SUPERUSER}' (systemUserId ${SUPERUSER_ID}, matches the Flyway bootstrap data) ==="
SUPERUSER_CREATED=false
if [ -z "$(id_of users username=${SUPERUSER})" ]; then
  kc create users -r "$REALM" -s username="$SUPERUSER" -s email="$SUPERUSER" \
    -s firstName=Super -s lastName=User -s enabled=true -s emailVerified=true \
    -s "attributes.systemUserId=[\"${SUPERUSER_ID}\"]" >/dev/null
  kc set-password -r "$REALM" --username "$SUPERUSER" --new-password "$SUPERUSER_PASSWORD" --temporary
  SUPERUSER_CREATED=true
fi
SU_ID=$(id_of users username=${SUPERUSER})
GROUP_ID=$(id_of groups search=system-users)
kc update "users/${SU_ID}/groups/${GROUP_ID}" -r "$REALM" -s realm="$REALM" -s userId="$SU_ID" -s groupId="$GROUP_ID" -n

echo
echo "Done. Next:"
echo "  1. Restart keycloak-manager so it creates the capabilities/systemRoles mappers:  docker restart km"
if [ "$UI_CREATED" = true ]; then
  echo "  2. In user-management-ui/.env set:  KEYCLOAK_CLIENT_SECRET=${UI_SECRET}"
else
  echo "  2. user-management-ui client already existed: copy its secret from the Keycloak admin console (Clients > user-management-ui > Credentials) into user-management-ui/.env"
fi
if [ "$SUPERUSER_CREATED" = true ]; then
  echo "  3. First login at http://localhost:3000 as ${SUPERUSER} with temporary password: ${SUPERUSER_PASSWORD}"
else
  echo "  3. ${SUPERUSER} already existed; its password was not changed"
fi
