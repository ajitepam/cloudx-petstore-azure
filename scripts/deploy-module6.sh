#!/usr/bin/env bash
# =============================================================================
# CloudX Module 6 - Functions and Storage (OrderItemsReserver)
#
# PetStore (Container Apps) --HTTP--> OrderItemsReserver (Azure Function, Java 21,
# container deployment, hosted on Container Apps) --Blob SDK--> <sessionId>.json
#
# Every subcommand is idempotent (safe to run again): existing resources are kept.
#
# Usage:
#   ./scripts/deploy-module6.sh providers          # register the resource providers (new subscription)
#   ./scripts/deploy-module6.sh acr                # permanent_rg + ACR (Basic, admin user) - shared by modules
#   ./scripts/deploy-module6.sh infra              # module RG + storage account (private) + blob container + ACA env
#   ./scripts/deploy-module6.sh build [tag]        # build + push orderitemsreserver + 4 PetStore images (default m6)
#   ./scripts/deploy-module6.sh function [tag]     # function app on Container Apps (image) + app settings + min 1 replica
#   ./scripts/deploy-module6.sh deploy [tag]       # 4 PetStore apps (back-ends internal, web external, ORDERITEMSRESERVER_URL)
#   ./scripts/deploy-module6.sh test               # POST a sample order to the function and list the blobs
#   ./scripts/deploy-module6.sh verify <session>   # show name/eTag/time/size + content of <session>.json
#   ./scripts/deploy-module6.sh scale <min>        # min replicas for the 4 PetStore apps (0 = scale to zero)
#   ./scripts/deploy-module6.sh status             # URLs, images, blobs
#   ./scripts/deploy-module6.sh cleanup            # delete the module resource group (ACR in permanent_rg is kept)
#
# Git Bash on Windows: run `export MSYS_NO_PATHCONV=1` first.
# =============================================================================
set -euo pipefail

# ---------- configuration (override with env vars) ----------
RG="${RG:-module6-rg}"
LOCATION="${LOCATION:-eastus}"
SHARED_RG="${SHARED_RG:-permanent_rg}"
ACR_NAME="${ACR_NAME:-ajitjhacloudxacr2}"
ACR_SERVER="${ACR_NAME}.azurecr.io"
ST="${ST:-ajitjhacloudxm6st2}"                     # storage account (3-24 lowercase letters/digits, global)
BLOB_CONTAINER="${BLOB_CONTAINER:-order-reservations}"
ENV_NAME="${ENV_NAME:-module6-env}"
FUNC="${FUNC:-orderitemsreserver-ajit}"
DOCKER="${DOCKER:-wsl docker}"                       # Docker runs in WSL on this laptop
CPU="0.5"; MEMORY="1.0Gi"
APIS=(petstorepetservice petstoreproductservice petstoreorderservice)
WEB=petstoreapp
TAGS="course=cloudx module=6 owner=ajit"

log()    { echo -e "\n==> $*"; }
exists() { az containerapp show -n "$1" -g "$RG" -o none 2>/dev/null; }
fqdn()   { az containerapp show -n "$1" -g "$RG" --query properties.configuration.ingress.fqdn -o tsv; }
conn()   { az storage account show-connection-string -n "$ST" -g "$RG" --query connectionString -o tsv; }
func_host() { az functionapp show -n "$FUNC" -g "$RG" --query defaultHostName -o tsv; }
acr_creds() {
  ACR_USER=$(az acr credential show -n "$ACR_NAME" --query username -o tsv)
  ACR_PASS=$(az acr credential show -n "$ACR_NAME" --query "passwords[0].value" -o tsv)
}

providers() {
  for p in Microsoft.Storage Microsoft.ContainerRegistry Microsoft.App Microsoft.OperationalInsights Microsoft.Web Microsoft.Insights; do
    log "Register $p"
    az provider register --namespace "$p" --wait
  done
}

acr() {
  log "Shared RG $SHARED_RG + ACR $ACR_NAME"
  az group create -n "$SHARED_RG" -l "$LOCATION" --tags course=cloudx purpose=shared -o none
  az acr show -n "$ACR_NAME" -o none 2>/dev/null || \
    az acr create -n "$ACR_NAME" -g "$SHARED_RG" -l "$LOCATION" --sku Basic --admin-enabled true -o none
  acr_creds
  echo "$ACR_PASS" | $DOCKER login "$ACR_SERVER" -u "$ACR_USER" --password-stdin
}

infra() {
  log "Resource group $RG ($LOCATION)"
  az group create -n "$RG" -l "$LOCATION" --tags $TAGS -o none

  if ! az storage account show -n "$ST" -g "$RG" -o none 2>/dev/null; then
    log "Storage account $ST (Standard_LRS, StorageV2, Hot, HTTPS only, TLS1.2, no public blob access)"
    az storage account create -n "$ST" -g "$RG" -l "$LOCATION" --sku Standard_LRS --kind StorageV2 \
      --access-tier Hot --min-tls-version TLS1_2 --https-only true --allow-blob-public-access false -o none
  fi
  log "Private blob container $BLOB_CONTAINER"
  az storage container-rm show --storage-account "$ST" -g "$RG" -n "$BLOB_CONTAINER" -o none 2>/dev/null || \
    az storage container-rm create --storage-account "$ST" -g "$RG" -n "$BLOB_CONTAINER" --public-access off -o none

  if ! az containerapp env show -n "$ENV_NAME" -g "$RG" -o none 2>/dev/null; then
    log "Container Apps environment $ENV_NAME (creates a Log Analytics workspace)"
    az containerapp env create -n "$ENV_NAME" -g "$RG" -l "$LOCATION" -o none
  fi
}

build() {
  local tag="${1:-m6}"
  for s in orderitemsreserver "$WEB" "${APIS[@]}"; do
    log "Build + push $ACR_SERVER/$s:$tag"
    $DOCKER build -t "$ACR_SERVER/$s:$tag" "$s"
    $DOCKER push "$ACR_SERVER/$s:$tag"
  done
}

function_app() {
  local tag="${1:-m6}"
  acr_creds
  if ! az functionapp show -n "$FUNC" -g "$RG" -o none 2>/dev/null; then
    log "Function app $FUNC on Container Apps env $ENV_NAME (image orderitemsreserver:$tag)"
    az functionapp create -n "$FUNC" -g "$RG" --environment "$ENV_NAME" --storage-account "$ST" \
      --functions-version 4 --runtime java --image "$ACR_SERVER/orderitemsreserver:$tag" \
      --registry-server "$ACR_SERVER" --registry-username "$ACR_USER" --registry-password "$ACR_PASS" -o none
  else
    log "Function app exists - updating image to orderitemsreserver:$tag"
    az functionapp config container set -n "$FUNC" -g "$RG" --image "$ACR_SERVER/orderitemsreserver:$tag" \
      --registry-server "$ACR_SERVER" --registry-username "$ACR_USER" --registry-password "$ACR_PASS" -o none
  fi
  log "App settings for the Blob upload (values are not printed)"
  az functionapp config appsettings set -n "$FUNC" -g "$RG" \
    --settings "ORDER_RESERVATIONS_STORAGE=$(conn)" "ORDER_RESERVATIONS_CONTAINER=$BLOB_CONTAINER" -o none
  log "Keep 1 replica warm (avoids Java cold start > PetStore Feign 5 s timeout)"
  az functionapp config container set -n "$FUNC" -g "$RG" --min-replicas 1 --max-replicas 2 -o none
  echo "Function URL: https://$(func_host)/api/reserve"
}

create_app() {  # name ingress image env-vars...
  local name="$1" ingress="$2" image="$3"; shift 3
  if exists "$name"; then
    log "Update $name ($image)"
    az containerapp update -n "$name" -g "$RG" --image "$image" --set-env-vars "$@" -o none
  else
    log "Create $name ($ingress ingress, $image)"
    az containerapp create -n "$name" -g "$RG" --environment "$ENV_NAME" --image "$image" \
      --registry-server "$ACR_SERVER" --registry-username "$ACR_USER" --registry-password "$ACR_PASS" \
      --target-port 8080 --ingress "$ingress" --min-replicas 1 --max-replicas 1 \
      --cpu "$CPU" --memory "$MEMORY" --env-vars "$@" -o none
  fi
}

deploy() {
  local tag="${1:-m6}"
  acr_creds
  create_app petstorepetservice     internal "$ACR_SERVER/petstorepetservice:$tag"     APPLICATIONINSIGHTS_ENABLED=false
  create_app petstoreproductservice internal "$ACR_SERVER/petstoreproductservice:$tag" APPLICATIONINSIGHTS_ENABLED=false
  local product; product=$(fqdn petstoreproductservice)
  create_app petstoreorderservice   internal "$ACR_SERVER/petstoreorderservice:$tag"   APPLICATIONINSIGHTS_ENABLED=false \
    "PETSTOREPRODUCTSERVICE_URL=https://$product"
  create_app "$WEB" external "$ACR_SERVER/$WEB:$tag" APPLICATIONINSIGHTS_ENABLED=false PETSTORE_SIMULATE_ERROR=false \
    "PETSTOREPETSERVICE_URL=https://$(fqdn petstorepetservice)" \
    "PETSTOREPRODUCTSERVICE_URL=https://$product" \
    "PETSTOREORDERSERVICE_URL=https://$(fqdn petstoreorderservice)" \
    "ORDERITEMSRESERVER_URL=https://$(func_host)"
  echo "PetStore UI: https://$(fqdn "$WEB")"
}

test_function() {
  local host; host=$(func_host)
  log "POST sample order to https://$host/api/reserve"
  curl -s -X POST "https://$host/api/reserve" -H "Content-Type: application/json" \
    -d '{"id":"SCRIPTTEST0123456789ABCDEF012345","products":[{"id":1,"name":"Ball","quantity":1}]}'
  echo
  az storage blob list -c "$BLOB_CONTAINER" --connection-string "$(conn)" \
    --query "[].{name:name, size:properties.contentLength, modified:properties.lastModified}" -o table
}

verify() {
  local session="${1:?usage: verify <sessionId>}" cs; cs=$(conn)
  az storage blob show -c "$BLOB_CONTAINER" -n "$session.json" --connection-string "$cs" \
    --query "{name:name, etag:properties.etag, modified:properties.lastModified, size:properties.contentLength, type:properties.contentSettings.contentType}" -o json
  local out; out=$(mktemp)
  local target="$out"; command -v cygpath >/dev/null && target=$(cygpath -w "$out")
  az storage blob download -c "$BLOB_CONTAINER" -n "$session.json" --connection-string "$cs" --file "$target" --no-progress -o none
  cat "$out"; rm -f "$out"
}

scale() {
  local min="${1:?usage: scale <min>}"
  for a in "${APIS[@]}" "$WEB"; do
    log "$a min replicas $min"
    az containerapp update -n "$a" -g "$RG" --min-replicas "$min" -o none
  done
}

status() {
  az containerapp list -g "$RG" --query "[].{name:name, image:properties.template.containers[0].image, fqdn:properties.configuration.ingress.fqdn}" -o table
  az functionapp show -n "$FUNC" -g "$RG" --query "{name:name, kind:kind, image:siteConfig.linuxFxVersion, host:defaultHostName}" -o table
  az storage blob list -c "$BLOB_CONTAINER" --connection-string "$(conn)" \
    --query "[].{name:name, size:properties.contentLength, modified:properties.lastModified}" -o table
}

cleanup() {
  log "Delete resource group $RG (ACR in $SHARED_RG is kept)"
  az group delete -n "$RG" --yes --no-wait
  echo "Check later: az group exists -n $RG"
}

case "${1:-}" in
  providers) providers ;;
  acr)       acr ;;
  infra)     infra ;;
  build)     build "${2:-m6}" ;;
  function)  function_app "${2:-m6}" ;;
  deploy)    deploy "${2:-m6}" ;;
  test)      test_function ;;
  verify)    verify "${2:-}" ;;
  scale)     scale "${2:-}" ;;
  status)    status ;;
  cleanup)   cleanup ;;
  *) sed -n '2,24p' "$0"; exit 1 ;;
esac
