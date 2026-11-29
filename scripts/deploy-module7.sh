#!/usr/bin/env bash
# =============================================================================
# CloudX Module 7 - Databases: Azure Database for PostgreSQL + Azure Cosmos DB
#
# Pet + Product services  --JPA/JDBC (TLS)-->  PostgreSQL Flexible Server (2 databases)
# Order service           --Spring Data Cosmos-->  Cosmos DB for NoSQL (petstore / orders, pk /id)
# All 4 PetStore apps run on Azure Container Apps (back-ends internal, petstoreapp external).
#
# Every subcommand is idempotent (safe to run again): existing resources are kept.
#
# Usage:
#   ./scripts/deploy-module7.sh providers        # register Microsoft.DBforPostgreSQL, Microsoft.DocumentDB, Microsoft.App
#   ./scripts/deploy-module7.sh infra            # RG + PostgreSQL (region fallback) + 2 DBs + Cosmos (free tier) + DB + container + ACA env
#   ./scripts/deploy-module7.sh schema           # run the course DDL/DML scripts (temporary firewall rule for this PC, removed after)
#   ./scripts/deploy-module7.sh build [tag]      # build + push pet/product/order images (default m7)
#   ./scripts/deploy-module7.sh deploy [tag]     # 4 Container Apps with secrets (DB password, Cosmos key); ORDER_TAG=m7.1 overrides the order image
#   ./scripts/deploy-module7.sh verify           # app status, DB/Cosmos settings, a test order via the API
#   ./scripts/deploy-module7.sh scale <min>      # min replicas for the 4 apps (0 = scale to zero)
#   ./scripts/deploy-module7.sh pause | resume   # stop/start PostgreSQL compute + scale apps 0/1 (breaks)
#   ./scripts/deploy-module7.sh status           # URLs, images, revisions
#   ./scripts/deploy-module7.sh cleanup          # delete the module resource group (ACR in permanent_rg is kept)
#
# Git Bash on Windows: run `export MSYS_NO_PATHCONV=1` first.
# Secrets are never printed: the PostgreSQL admin password lives in ~/.m7-pg-pass (created if missing),
# the Cosmos key is read from Azure at deploy time and stored as a Container Apps secret.
# =============================================================================
set -euo pipefail

# ---------- configuration (override with env vars) ----------
RG="${RG:-module7-rg}"
LOCATION="${LOCATION:-centralus}"                    # eastus / eastus2 were restricted for PostgreSQL on this subscription
PG_REGIONS="${PG_REGIONS:-$LOCATION eastus2 westus2 centralindia}"
ACR_NAME="${ACR_NAME:-ajitjhacloudxacr2}"            # shared registry in permanent_rg
ACR_SERVER="${ACR_NAME}.azurecr.io"
PG="${PG:-ajitjha-m7-pg}"                            # global DNS name -> must be unique
PG_ADMIN="${PG_ADMIN:-pgadmin}"
PG_PASS_FILE="${PG_PASS_FILE:-$HOME/.m7-pg-pass}"
PG_VERSION=16
PET_DB=petstorepetservice_db
PRODUCT_DB=petstoreproductservice_db
COSMOS="${COSMOS:-ajitjha-m7-cosmos}"                # global DNS name -> must be unique, lowercase
COSMOS_DB=petstore
COSMOS_CONTAINER=orders
ENV_NAME="${ENV_NAME:-module7-env}"
DOCKER="${DOCKER:-wsl -e docker}"                    # Docker in WSL; -e = no Linux shell in between (keeps \ * quotes intact)
PSQL_CONTAINER="${PSQL_CONTAINER:-m7-postgres}"      # any running postgres container gives us psql
SQL_DIR="${SQL_DIR:-$HOME/Documents/Learning/azureIncubation/module4/module4Code/cloudx-java-azure-dev/content/modules/module-07-databases/scripts}"
CPU="0.5"; MEMORY="1.0Gi"
APIS=(petstorepetservice petstoreproductservice petstoreorderservice)
WEB=petstoreapp
WEB_TAG="${WEB_TAG:-m6}"                             # petstoreapp code is unchanged in Module 7
TAGS="course=cloudx module=7 owner=ajit"

log()  { echo -e "\n==> $*" >&2; }                # stderr: never captured by $( ) (pg_pass bug found in Module 8)
tsv()  { "$@" -o tsv | tr -d '\r'; }                 # Windows az adds \r - strip it before using a value
exists_app() { az containerapp show -n "$1" -g "$RG" -o none 2>/dev/null; }
fqdn() { tsv az containerapp show -n "$1" -g "$RG" --query properties.configuration.ingress.fqdn; }
pg_host() { echo "$PG.postgres.database.azure.com"; }

pg_pass() {
  if [ ! -s "$PG_PASS_FILE" ]; then
    log "Creating a new PostgreSQL admin password in $PG_PASS_FILE (chmod 600, outside the repo)"
    echo "$(openssl rand -base64 24 | tr -d '/+=' | cut -c1-20)Aa1" > "$PG_PASS_FILE"
    chmod 600 "$PG_PASS_FILE"
  fi
  tr -d '\r\n' < "$PG_PASS_FILE"
}

acr_creds() {
  ACR_USER=$(tsv az acr credential show -n "$ACR_NAME" --query username)
  ACR_PASS=$(tsv az acr credential show -n "$ACR_NAME" --query "passwords[0].value")
}

providers() {
  for p in Microsoft.DBforPostgreSQL Microsoft.DocumentDB Microsoft.App Microsoft.ContainerRegistry; do
    log "Register $p"
    az provider register --namespace "$p" --wait
  done
}

infra() {
  log "Resource group $RG"
  az group create -n "$RG" -l "$LOCATION" --tags $TAGS -o none

  local pass; pass=$(pg_pass)
  if ! az postgres flexible-server show -g "$RG" -n "$PG" -o none 2>/dev/null; then
    local created=""
    for r in $PG_REGIONS; do
      log "PostgreSQL Flexible Server $PG in $r (Burstable B1ms, 32 GB, v$PG_VERSION, allow Azure services)"
      if az postgres flexible-server create -g "$RG" -n "$PG" -l "$r" \
           --tier Burstable --sku-name Standard_B1ms --storage-size 32 --version "$PG_VERSION" \
           --admin-user "$PG_ADMIN" --admin-password "$pass" \
           --public-access 0.0.0.0 --backup-retention 7 --tags $TAGS --yes -o none; then
        created="$r"; break
      fi
      echo "   region $r failed (restricted / capacity) - trying the next one"
    done
    [ -n "$created" ] || { echo "No region worked for PostgreSQL"; exit 1; }
  fi
  for db in "$PET_DB" "$PRODUCT_DB"; do
    az postgres flexible-server db show -g "$RG" --server-name "$PG" --name "$db" -o none 2>/dev/null || {
      log "Database $db"
      az postgres flexible-server db create -g "$RG" --server-name "$PG" --name "$db" -o none; }
  done

  if ! az cosmosdb show -g "$RG" -n "$COSMOS" -o none 2>/dev/null; then
    log "Cosmos DB account $COSMOS (NoSQL, free tier, Session, $LOCATION)"
    az cosmosdb create -g "$RG" -n "$COSMOS" --kind GlobalDocumentDB --enable-free-tier true \
      --default-consistency-level Session \
      --locations regionName="$LOCATION" failoverPriority=0 isZoneRedundant=False --tags $TAGS -o none
  fi
  az cosmosdb sql database show -g "$RG" -a "$COSMOS" -n "$COSMOS_DB" -o none 2>/dev/null || {
    log "Cosmos database $COSMOS_DB (shared 400 RU/s - inside the free 1000 RU/s)"
    az cosmosdb sql database create -g "$RG" -a "$COSMOS" -n "$COSMOS_DB" --throughput 400 -o none; }
  az cosmosdb sql container show -g "$RG" -a "$COSMOS" -d "$COSMOS_DB" -n "$COSMOS_CONTAINER" -o none 2>/dev/null || {
    log "Cosmos container $COSMOS_CONTAINER (partition key /id)"
    az cosmosdb sql container create -g "$RG" -a "$COSMOS" -d "$COSMOS_DB" -n "$COSMOS_CONTAINER" \
      --partition-key-path /id -o none; }

  if ! az containerapp env show -n "$ENV_NAME" -g "$RG" -o none 2>/dev/null; then
    log "Container Apps environment $ENV_NAME (no Log Analytics; console log streaming still works)"
    az containerapp env create -n "$ENV_NAME" -g "$RG" -l "$LOCATION" --logs-destination none -o none
  fi
}

schema() {
  local pass ip conn; pass=$(pg_pass)
  ip=$(curl -s https://api.ipify.org)
  log "Temporary firewall rule for this PC ($ip)"
  az postgres flexible-server firewall-rule create -g "$RG" --server-name "$PG" --name allow-script-pc \
    --start-ip-address "$ip" --end-ip-address "$ip" -o none
  trap 'az postgres flexible-server firewall-rule delete -g "$RG" --server-name "$PG" --name allow-script-pc --yes -o none; echo "Temporary firewall rule removed"' EXIT   # EXIT: also runs when set -e stops the script
  conn="host=$(pg_host) port=5432 user=$PG_ADMIN sslmode=require"
  $DOCKER start "$PSQL_CONTAINER" >/dev/null 2>&1 || $DOCKER run -d --name "$PSQL_CONTAINER" -e POSTGRES_PASSWORD=unused postgres:16-alpine >/dev/null
  for pair in "$PET_DB:petservice.sql:pet" "$PRODUCT_DB:productservice.sql:product"; do
    local db="${pair%%:*}" rest="${pair#*:}"; local file="${rest%%:*}" table="${rest#*:}"
    local count
    count=$($DOCKER exec -e PGPASSWORD="$pass" "$PSQL_CONTAINER" psql "$conn dbname=$db" -tAc \
      "SELECT count(*) FROM information_schema.tables WHERE table_name='$table'" | tr -d '\r')
    if [ "$count" = "1" ]; then
      log "$db already has table $table - skipping the script"
    else
      log "Run $file in $db"
      $DOCKER exec -i -e PGPASSWORD="$pass" "$PSQL_CONTAINER" psql "$conn dbname=$db" -v ON_ERROR_STOP=1 < "$SQL_DIR/$file"
    fi
  done
}

build() {
  local tag="${1:-m7}"
  for s in "${APIS[@]}"; do
    log "Build + push $ACR_SERVER/$s:$tag"
    $DOCKER build -t "$ACR_SERVER/$s:$tag" "$s"
    $DOCKER push "$ACR_SERVER/$s:$tag"
  done
}

# create_app <name> <ingress> <image> <secrets|-> <env vars...>
create_app() {
  local name="$1" ingress="$2" image="$3" secrets="$4"; shift 4
  if exists_app "$name"; then
    log "Update $name ($image)"
    [ "$secrets" = "-" ] || az containerapp secret set -n "$name" -g "$RG" --secrets "$secrets" -o none
    az containerapp update -n "$name" -g "$RG" --image "$image" --set-env-vars "$@" -o none
  else
    log "Create $name ($ingress ingress, $image)"
    local secret_args=(); [ "$secrets" = "-" ] || secret_args=(--secrets "$secrets")
    az containerapp create -n "$name" -g "$RG" --environment "$ENV_NAME" --image "$image" \
      --registry-server "$ACR_SERVER" --registry-username "$ACR_USER" --registry-password "$ACR_PASS" \
      --target-port 8080 --ingress "$ingress" --min-replicas 1 --max-replicas 1 \
      --cpu "$CPU" --memory "$MEMORY" "${secret_args[@]}" --env-vars "$@" -o none
  fi
}

deploy() {
  local tag="${1:-m7}" pass cosmos_endpoint cosmos_key
  local order_tag="${ORDER_TAG:-$tag}"               # e.g. ORDER_TAG=m7.1 (denormalization fix)
  acr_creds; pass=$(pg_pass)
  cosmos_endpoint=$(tsv az cosmosdb show -g "$RG" -n "$COSMOS" --query documentEndpoint)
  cosmos_key=$(tsv az cosmosdb keys list -g "$RG" -n "$COSMOS" --type keys --query primaryMasterKey)

  create_app petstorepetservice internal "$ACR_SERVER/petstorepetservice:$tag" "pg-password=$pass" \
    "PETSTOREPETSERVICE_DB_URL=jdbc:postgresql://$(pg_host):5432/$PET_DB?sslmode=require" \
    "PETSTOREPETSERVICE_DB_USERNAME=$PG_ADMIN" "PETSTOREPETSERVICE_DB_PASSWORD=secretref:pg-password" \
    APPLICATIONINSIGHTS_ENABLED=false
  create_app petstoreproductservice internal "$ACR_SERVER/petstoreproductservice:$tag" "pg-password=$pass" \
    "PETSTOREPRODUCTSERVICE_DB_URL=jdbc:postgresql://$(pg_host):5432/$PRODUCT_DB?sslmode=require" \
    "PETSTOREPRODUCTSERVICE_DB_USERNAME=$PG_ADMIN" "PETSTOREPRODUCTSERVICE_DB_PASSWORD=secretref:pg-password" \
    APPLICATIONINSIGHTS_ENABLED=false
  local product; product=$(fqdn petstoreproductservice)
  create_app petstoreorderservice internal "$ACR_SERVER/petstoreorderservice:$order_tag" "cosmos-key=$cosmos_key" \
    "PETSTOREORDERSERVICE_COSMOS_ENDPOINT=$cosmos_endpoint" "PETSTOREORDERSERVICE_COSMOS_KEY=secretref:cosmos-key" \
    "PETSTOREORDERSERVICE_COSMOS_DATABASE=$COSMOS_DB" "PETSTOREPRODUCTSERVICE_URL=https://$product" \
    APPLICATIONINSIGHTS_ENABLED=false
  create_app "$WEB" external "$ACR_SERVER/$WEB:$WEB_TAG" - \
    "PETSTOREPETSERVICE_URL=https://$(fqdn petstorepetservice)" "PETSTOREPRODUCTSERVICE_URL=https://$product" \
    "PETSTOREORDERSERVICE_URL=https://$(fqdn petstoreorderservice)" \
    ORDERITEMSRESERVER_ENABLED=false PETSTORE_SIMULATE_ERROR=false APPLICATIONINSIGHTS_ENABLED=false
  echo "PetStore UI: https://$(fqdn "$WEB")"
}

verify() {
  log "PostgreSQL"
  az postgres flexible-server show -g "$RG" -n "$PG" --query "{state:state, location:location, version:version, sku:sku.name, storageGB:storage.storageSizeGb, ha:highAvailability.mode}" -o json
  log "Cosmos DB"
  az cosmosdb show -g "$RG" -n "$COSMOS" --query "{kind:kind, freeTier:enableFreeTier, consistency:consistencyPolicy.defaultConsistencyLevel, regions:locations[].locationName}" -o json
  az cosmosdb sql container show -g "$RG" -a "$COSMOS" -d "$COSMOS_DB" -n "$COSMOS_CONTAINER" --query "{container:name, partitionKey:resource.partitionKey.paths}" -o json
  log "Container Apps (secrets are shown by name only)"
  az containerapp list -g "$RG" --query "[].{name:name, running:properties.runningStatus, image:properties.template.containers[0].image, secrets:join(',', properties.configuration.secrets[].name)}" -o table
  log "Start-up lines from the back-ends"
  for a in "${APIS[@]}"; do
    az containerapp logs show -n "$a" -g "$RG" --tail 150 --format text 2>/dev/null \
      | grep -E "HikariPool-1 - Start completed|Database version|db account retrieved|Started .*Application" | cut -c1-150 || true
  done
}

scale() {
  local min="${1:?usage: scale <min>}"
  for a in "${APIS[@]}" "$WEB"; do
    log "$a min replicas $min"
    az containerapp update -n "$a" -g "$RG" --min-replicas "$min" -o none
  done
}

pause() {
  scale 0
  log "Stop PostgreSQL compute (storage is still billed; Azure auto-starts it after 7 days)"
  az postgres flexible-server stop -g "$RG" -n "$PG" -o none || true
}

resume() {
  log "Start PostgreSQL"
  az postgres flexible-server start -g "$RG" -n "$PG" -o none || true
  scale 1
}

status() {
  az containerapp list -g "$RG" --query "[].{name:name, image:properties.template.containers[0].image, revision:properties.latestRevisionName, fqdn:properties.configuration.ingress.fqdn}" -o table
  az resource list -g "$RG" --query "[].{name:name, kind:type, location:location}" -o table
}

cleanup() {
  log "Delete resource group $RG (ACR in permanent_rg is kept)"
  az group delete -n "$RG" --yes --no-wait
  echo "Check later: az group exists -n $RG"
}

case "${1:-}" in
  providers) providers ;;
  infra)     infra ;;
  schema)    schema ;;
  build)     build "${2:-m7}" ;;
  deploy)    deploy "${2:-m7}" ;;
  verify)    verify ;;
  scale)     scale "${2:-}" ;;
  pause)     pause ;;
  resume)    resume ;;
  status)    status ;;
  cleanup)   cleanup ;;
  *) sed -n '2,26p' "$0"; exit 1 ;;
esac
