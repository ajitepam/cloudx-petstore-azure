#!/usr/bin/env bash
# =============================================================================
# CloudX Module 8 - Azure Key Vault: database credentials from Key Vault (no code change)
#
# petstorepetservice / petstoreproductservice  (Container Apps, system-assigned managed identity)
#   env PETSTORE*SERVICE_DB_URL|USERNAME|PASSWORD = secretref:<app secret>
#   app secret <prefix>-db-url|username|password  = keyvaultref:<versionless Key Vault secret URI>,identityref:system
#   Key Vault (access-policy mode) -> policy "secrets get,list" for each identity -> PostgreSQL credentials
# The Spring Boot code is unchanged: application.yml already reads the datasource from these env vars.
#
# Every subcommand is idempotent (safe to run again): existing resources/values are kept.
#
# Usage:
#   ./scripts/deploy-module8.sh providers   # register Microsoft.KeyVault, ManagedIdentity, App, DBforPostgreSQL, DocumentDB, ContainerRegistry
#   ./scripts/deploy-module8.sh base [tag]  # Module 7 stack in module8-rg via deploy-module7.sh: infra + schema + deploy (default tag m7, ORDER_TAG=m7.1)
#   ./scripts/deploy-module8.sh keyvault    # Key Vault (standard, access policies, soft-delete 7 days, no purge protection)
#   ./scripts/deploy-module8.sh secrets     # 6 secrets: <pet|product>service-db-url/-username/-password (new version only if the value changed)
#   ./scripts/deploy-module8.sh identity    # system-assigned identity on the 2 DB apps + access policy secrets get,list
#   ./scripts/deploy-module8.sh wire        # app secrets -> keyvaultref, env vars -> secretref (new revision only if needed), drop old pg-password
#   ./scripts/deploy-module8.sh all         # providers + keyvault + secrets + identity + wire + verify (after base)
#   ./scripts/deploy-module8.sh verify      # vault, policies, secret names/URIs, identities, app secrets, env vars, revisions, Hikari log lines
#   ./scripts/deploy-module8.sh pause | resume | status   # delegated to deploy-module7.sh (PostgreSQL stop/start + apps 0/1)
#   ./scripts/deploy-module8.sh cleanup     # delete module8-rg (async); afterwards: ./scripts/deploy-module8.sh purge
#   ./scripts/deploy-module8.sh purge       # purge the soft-deleted Key Vault so the name is free again
#
# Git Bash on Windows: run `export MSYS_NO_PATHCONV=1` first.
# Secret values are never printed: the PostgreSQL admin password is read from ~/.m8-pg-pass (created by `base`).
# =============================================================================
set -euo pipefail

# ---------- configuration (override with env vars) ----------
RG="${RG:-module8-rg}"
LOCATION="${LOCATION:-centralus}"
PG="${PG:-ajitjha-m8-pg}"                            # global DNS name -> must be unique
PG_ADMIN="${PG_ADMIN:-pgadmin}"
PG_PASS_FILE="${PG_PASS_FILE:-$HOME/.m8-pg-pass}"
COSMOS="${COSMOS:-ajitjha-m8-cosmos}"
ENV_NAME="${ENV_NAME:-module8-env}"
KV="${KV:-ajitjha-m8-kv}"                            # global DNS name <vault>.vault.azure.net, 3-24 chars
KV_RETENTION_DAYS="${KV_RETENTION_DAYS:-7}"          # soft-delete retention (7 = minimum)
APP_TAG="${APP_TAG:-m7}"                             # pet/product images: code unchanged in Module 8
ORDER_TAG="${ORDER_TAG:-m7.1}"
M7="$(dirname "$0")/deploy-module7.sh"
export RG LOCATION PG PG_ADMIN PG_PASS_FILE COSMOS ENV_NAME ORDER_TAG   # read by deploy-module7.sh

# app name : Key Vault / app secret prefix : env var prefix : database
APPS=(
  "petstorepetservice:petservice:PETSTOREPETSERVICE:petstorepetservice_db"
  "petstoreproductservice:productservice:PETSTOREPRODUCTSERVICE:petstoreproductservice_db"
)

log()     { echo -e "\n==> $*" >&2; }                # stderr: never captured by $( )
info()    { echo "    $*" >&2; }
tsv()     { "$@" -o tsv | tr -d '\r'; }              # Windows az adds \r - strip it before using a value
kv_uri()  { echo "https://$KV.vault.azure.net/secrets/$1"; }   # versionless = always the latest version
pg_host() { echo "$PG.postgres.database.azure.com"; }

providers() {
  local p state
  for p in Microsoft.KeyVault Microsoft.ManagedIdentity Microsoft.App Microsoft.DBforPostgreSQL Microsoft.DocumentDB Microsoft.ContainerRegistry; do
    state=$(tsv az provider show -n "$p" --query registrationState)
    if [ "$state" = "Registered" ]; then
      info "$p already registered"
    else
      log "Register $p"
      az provider register --namespace "$p" --wait
    fi
  done
}

base() {
  "$M7" infra
  "$M7" schema
  "$M7" deploy "${1:-$APP_TAG}"
}

keyvault() {
  if az keyvault show -n "$KV" -g "$RG" -o none 2>/dev/null; then
    log "Key Vault $KV already exists"
  elif [ -n "$(tsv az keyvault list-deleted --query "[?name=='$KV'].name")" ]; then
    echo "Key Vault $KV is soft-deleted: run '$0 purge' (or 'az keyvault recover -n $KV') first" >&2
    exit 1
  else
    log "Key Vault $KV (standard, access policies, soft-delete $KV_RETENTION_DAYS days, $LOCATION)"
    az keyvault create -n "$KV" -g "$RG" -l "$LOCATION" --sku standard \
      --enable-rbac-authorization false --retention-days "$KV_RETENTION_DAYS" -o none
  fi
  # new vaults default to Azure RBAC (API 2026-02-01+); this module needs the access-policy model
  if [ "$(tsv az keyvault show -n "$KV" -g "$RG" --query properties.enableRbacAuthorization)" != "false" ]; then
    echo "Key Vault $KV uses Azure RBAC - this module needs access policies" >&2
    exit 1
  fi
}

# set_secret <name> <value> <content-type> - creates a new version only when the value changed
set_secret() {
  local name="$1" value="$2" ctype="$3" current=""
  current=$(az keyvault secret show --vault-name "$KV" -n "$name" --query value -o tsv 2>/dev/null | tr -d '\r') || true
  if [ "$current" = "$value" ]; then
    info "$name unchanged"
  else
    az keyvault secret set --vault-name "$KV" -n "$name" --value "$value" --content-type "$ctype" -o none   # -o none: output contains the value
    info "$name set (new version)"
  fi
}

secrets() {
  local pass a app sp db
  [ -s "$PG_PASS_FILE" ] || { echo "Missing $PG_PASS_FILE - run '$0 base' first" >&2; exit 1; }
  pass=$(tr -d '\r\n' < "$PG_PASS_FILE")
  for a in "${APPS[@]}"; do
    IFS=: read -r app sp _ db <<< "$a"
    log "Key Vault secrets for $app"
    set_secret "$sp-db-url"      "jdbc:postgresql://$(pg_host):5432/$db?sslmode=require" jdbc-url
    set_secret "$sp-db-username" "$PG_ADMIN" username
    set_secret "$sp-db-password" "$pass" password
  done
}

identity() {
  local a app type pid
  for a in "${APPS[@]}"; do
    IFS=: read -r app _ _ _ <<< "$a"
    type=$(tsv az containerapp identity show -n "$app" -g "$RG" --query type)
    case "$type" in
      *SystemAssigned*) log "$app: system-assigned identity already on" ;;
      *) log "$app: enable system-assigned identity"
         az containerapp identity assign -n "$app" -g "$RG" --system-assigned -o none ;;
    esac
    pid=$(tsv az containerapp identity show -n "$app" -g "$RG" --query principalId)
    info "access policy: secrets get,list for $pid"
    az keyvault set-policy -n "$KV" -g "$RG" --object-id "$pid" --secret-permissions get list -o none
  done
}

wire() {
  local a app sp ep refs have want
  for a in "${APPS[@]}"; do
    IFS=: read -r app sp ep _ <<< "$a"
    refs=$(tsv az containerapp secret list -n "$app" -g "$RG" --query "length([?starts_with(name,'$sp-db-') && keyVaultUrl])")
    if [ "$refs" = "3" ]; then
      log "$app: 3 Key Vault reference secrets already there"
    else
      log "$app: app secrets -> Key Vault references (system identity)"
      az containerapp secret set -n "$app" -g "$RG" --secrets \
        "$sp-db-url=keyvaultref:$(kv_uri "$sp-db-url"),identityref:system" \
        "$sp-db-username=keyvaultref:$(kv_uri "$sp-db-username"),identityref:system" \
        "$sp-db-password=keyvaultref:$(kv_uri "$sp-db-password"),identityref:system" -o none
    fi
    have=$(tsv az containerapp show -n "$app" -g "$RG" \
      --query "join(',', sort(properties.template.containers[0].env[?starts_with(name,'${ep}_DB_')].secretRef))")
    want="$sp-db-password,$sp-db-url,$sp-db-username"
    if [ "$have" = "$want" ]; then
      info "env vars ${ep}_DB_* already reference the Key Vault secrets"
    else
      log "$app: env vars -> secretref (new revision)"
      az containerapp update -n "$app" -g "$RG" --set-env-vars \
        "${ep}_DB_URL=secretref:$sp-db-url" "${ep}_DB_USERNAME=secretref:$sp-db-username" \
        "${ep}_DB_PASSWORD=secretref:$sp-db-password" -o none
    fi
    if [ -n "$(tsv az containerapp secret list -n "$app" -g "$RG" --query "[?name=='pg-password'].name")" ]; then
      log "$app: remove the old plain secret pg-password"
      az containerapp secret remove -n "$app" -g "$RG" --secret-names pg-password -o none
    fi
  done
}

verify() {
  local a app ep
  log "Key Vault"
  az keyvault show -n "$KV" -g "$RG" --query "{name:name, location:location, sku:properties.sku.name, uri:properties.vaultUri, rbac:properties.enableRbacAuthorization, softDeleteDays:properties.softDeleteRetentionInDays, purgeProtection:properties.enablePurgeProtection}" -o json
  log "Access policies (object id -> secret permissions)"
  az keyvault show -n "$KV" -g "$RG" --query "properties.accessPolicies[].{objectId:objectId, secrets:join(',', permissions.secrets)}" -o table
  log "Secrets (names + versionless URIs, never values)"
  az keyvault secret list --vault-name "$KV" --query "[].{name:name, contentType:contentType, enabled:attributes.enabled, uri:id}" -o table
  for a in "${APPS[@]}"; do
    IFS=: read -r app _ ep _ <<< "$a"
    log "$app"
    az containerapp identity show -n "$app" -g "$RG" --query "{identity:type, principalId:principalId}" -o json
    az containerapp secret list -n "$app" -g "$RG" --query "[].{secret:name, keyVaultUrl:keyVaultUrl, identity:identity}" -o table
    az containerapp show -n "$app" -g "$RG" --query "properties.template.containers[0].env[?starts_with(name,'${ep}_DB_')].{env:name, secretRef:secretRef, plainValue:value}" -o table
    az containerapp revision list -n "$app" -g "$RG" --query "[].{revision:name, active:properties.active, health:properties.healthState, traffic:properties.trafficWeight, replicas:properties.replicas}" -o table
    az containerapp logs show -n "$app" -g "$RG" --type console --tail 300 --format text 2>/dev/null \
      | grep -E "HikariPool-1 - (Added connection|Start completed)|Started .*Application" \
      || info "(no start-up DB lines in the last 300 log lines - app scaled to 0 or started long ago)"
  done
  echo "PetStore UI: https://$(tsv az containerapp show -n petstoreapp -g "$RG" --query properties.configuration.ingress.fqdn)"
}

cleanup() {
  log "Delete resource group $RG (Key Vault goes to soft-delete; ACR in permanent_rg is kept)"
  az group delete -n "$RG" --yes --no-wait
  echo "Check: az group exists -n $RG   (false = gone), then: $0 purge"
}

purge() {
  if az keyvault show -n "$KV" -o none 2>/dev/null; then
    echo "Key Vault $KV still exists - delete the resource group first ($0 cleanup)" >&2
    exit 1
  fi
  if [ -n "$(tsv az keyvault list-deleted --query "[?name=='$KV'].name")" ]; then
    log "Purge soft-deleted Key Vault $KV (permanent)"
    az keyvault purge -n "$KV" --location "$LOCATION"
  else
    info "Key Vault $KV is not in the soft-deleted list - nothing to purge"
  fi
}

case "${1:-}" in
  providers) providers ;;
  base)      base "${2:-}" ;;
  keyvault)  keyvault ;;
  secrets)   secrets ;;
  identity)  identity ;;
  wire)      wire ;;
  all)       providers; keyvault; secrets; identity; wire; verify ;;
  verify)    verify ;;
  pause|resume|status) "$M7" "$1" ;;
  cleanup)   cleanup ;;
  purge)     purge ;;
  *) sed -n '2,29p' "$0"; exit 1 ;;
esac
