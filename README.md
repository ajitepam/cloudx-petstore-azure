# PetStore on Azure (CloudX Modules 3-9)

Updated PetStore solution used for the EPAM CloudX "Associate MS Azure Developer (Java)" tasks:
- **Module 3** - Azure App Services
- **Module 4** - Azure Container Apps (see section below)
- **Module 5** - Monitoring and Logging with Application Insights
- **Module 6** - Azure Functions and Blob Storage (OrderItemsReserver)
- **Module 7** - Databases: Azure Database for PostgreSQL (Pet/Product) + Azure Cosmos DB for NoSQL (Orders)

---

## Module 3 - App Services

## Services
| Service | Folder | Azure web app |
|---|---|---|
| Web (UI) | `petstoreapp` | `ajitjha-petstoreapp-r1` (Central US, + `staging` slot), `ajitjha-petstoreapp-r2` (West US 3) |
| Pet API | `petstorepetservice` | `ajitjha-petservice` (Central US) |
| Product API | `petstoreproductservice` | `ajitjha-productservice` (Central US) |
| Order API | `petstoreorderservice` | `ajitjha-orderservice` (Central US) |

Images: `ajitjhacloudxacr.azurecr.io/<service>:v1` (and `petstoreapp:v2` for the slot demo).

## Changes for Module 3
- `petstoreapp/src/main/resources/templates/home.html` - v2 text used to demonstrate the staging slot, continuous deployment and swap.
- `k6/load-test.js` - load test used to trigger CPU-based autoscale of the APIs.
- `scripts/deploy-module3.sh` - optional Azure CLI automation (plans, web apps, app settings, autoscale, slot, Traffic Manager; `cleanup` argument deletes the resource group).

## Configuration notes
- Every web app: `WEBSITES_PORT=8080` (Spring Boot listens on 8080).
- Web: `PETSTOREPETSERVICE_URL`, `PETSTOREPRODUCTSERVICE_URL`, `PETSTOREORDERSERVICE_URL` (https URLs).
- OrderService also needs `PETSTOREPRODUCTSERVICE_URL` (it calls ProductService).

## Run locally
```bash
cp .env.sample .env
docker compose up -d --build   # http://localhost:8080
```

---

## Module 4 - Azure Container Apps

All four services run as separate Container Apps in one environment (`module4-env`, East US, resource group `module4-rg`), pulling images from `ajitjhacloudxacr.azurecr.io`.

| Container App | Image | Ingress | Scale (HTTP, 10 concurrent requests) |
|---|---|---|---|
| `petstorepetservice` | `petstorepetservice:v1` | external, port 8080 | min 1 / max 4 |
| `petstoreproductservice` | `petstoreproductservice:v1` | external, port 8080 | min 1 / max 4 |
| `petstoreorderservice` | `petstoreorderservice:v1` | external, port 8080 | min 1 / max 4 |
| `petstoreapp` (Web) | `petstoreapp:v1` -> `v2` | external, port 8080 | min 1 / max 2, **Multiple revision mode** |

Environment variables (https FQDNs of the APIs):
- `petstoreapp`: `PETSTOREPETSERVICE_URL`, `PETSTOREPRODUCTSERVICE_URL`, `PETSTOREORDERSERVICE_URL`
- `petstoreorderservice`: `PETSTOREPRODUCTSERVICE_URL`

### Files added for Module 4
- `k6/load-test-module4.js` - ramps to 100 virtual users and calls the three APIs in parallel (`http.batch`) to trigger HTTP autoscaling. Result: each API scaled 1 -> 4 replicas in ~45 s, 202k requests, 0% errors, p95 251 ms.
- `scripts/deploy-module4.sh` - Azure CLI automation:
  ```bash
  export MSYS_NO_PATHCONV=1            # Git Bash on Windows
  ./scripts/deploy-module4.sh deploy                    # env + 3 APIs + web (v1), env vars, autoscaling
  ./scripts/deploy-module4.sh new-revision v2           # new web revision, 0% traffic
  ./scripts/deploy-module4.sh canary <blueRev> <greenRev> 20
  ./scripts/deploy-module4.sh bluegreen <greenRev> <blueRev>
  ./scripts/deploy-module4.sh rollback <blueRev> <greenRev>
  ./scripts/deploy-module4.sh status
  ./scripts/deploy-module4.sh cleanup
  ```

### Revisions / traffic
- `petstoreapp--0000001` (image v1, label `blue`) and `petstoreapp--v2` (image v2, label `green`).
- Canary: 80% blue / 20% green. Blue/Green: 100% green, blue deactivated (kept for rollback).
- Verify which revision serves the main URL (revision name is printed in the page footer):
  ```bash
  for i in $(seq 1 50); do curl -s https://petstoreapp.<env-domain>/ | grep -o 'petstoreapp--[a-z0-9]*' | head -1; done | sort | uniq -c
  ```

## Module 5 - Monitoring and Logging (Application Insights)

Hosting: **Azure Container Apps** (same pattern as Module 4) in resource group `module5-rg`, environment `petstore-env` (East US).
Container Apps has no codeless Java agent, so every service attaches the **Application Insights Java agent 3.7.1** itself
(runtime attach as the first statement of `main()`), and all four services send telemetry to **one** workspace-based
Application Insights resource (`petstore-ai` -> Log Analytics `petstore-law`, retention 30 days, daily cap 1 GB).

| Container App | Image | Ingress | App Insights role name |
|---|---|---|---|
| `petstoreproductservice` | `petstoreproductservice:m5` | internal | `petstoreproductservice` |
| `petstorepetservice` | `petstorepetservice:m5` | internal | `petstorepetservice` |
| `petstoreorderservice` | `petstoreorderservice:m5` | internal | `petstoreorderservice` |
| `petstoreapp` (Web) | `petstoreapp:m5` -> `m5-err` | external | `petstoreapp` |

Every app gets `APPLICATIONINSIGHTS_CONNECTION_STRING` from the Container Apps **secret** `ai-conn` and its own
`APPLICATIONINSIGHTS_ROLE_NAME` (separate nodes on the Application Map).

### Code changes for Module 5
- `petstorepetservice`, `petstoreproductservice`, `petstoreorderservice`:
  - `pom.xml`: `com.microsoft.azure:applicationinsights-runtime-attach:3.7.1`.
  - `*Application.java`: `attachApplicationInsights()` before Spring starts (same `APPLICATIONINSIGHTS_ENABLED` switch as petstoreapp).
  - `Dockerfile`: runtime image `eclipse-temurin:21-jdk-alpine` (was `-jre-alpine`) - runtime attach needs the JDK Attach API.
- `petstoreapp` - `ProductManagementService#getProductsByCategory()`:
  - custom event `ProductsByCategoryRequested` with properties `username`, `session_Id`, `category` (who is requesting);
  - log line + custom metric `ProductsReturnedCount` (how many products were returned);
  - intentional error `throw new Exception("Cannot move further")` (on by default, `PETSTORE_SIMULATE_ERROR=false` switches it off);
    the method and `PetStoreFacadeService#getProducts()` declare `throws Exception`.

### Issues found and fixed
1. **Runtime attach failed on the JRE image** for the back-ends (`No compatible attachment provider is available`).
   petstoreapp worked because its Azure SDK dependencies bring JNA (ByteBuddy's emulated attach). Fix: JDK runtime image.
2. **Misleading success message**: `ApplicationInsights.attach()` does not throw on failure, so "enabled successfully"
   was printed even when the agent did not start. Fix: message now points to the agent's own
   `Application Insights Java Agent ... started successfully` line.

### Files added for Module 5
- `scripts/deploy-module5.sh` - idempotent Azure CLI automation:
  ```bash
  export MSYS_NO_PATHCONV=1                       # Git Bash on Windows
  ./scripts/deploy-module5.sh infra               # RG + Log Analytics + App Insights
  ./scripts/deploy-module5.sh build m5            # build + push the 4 images (WSL Docker)
  ./scripts/deploy-module5.sh deploy m5           # ACA env + 4 apps (secret, role names)
  ./scripts/deploy-module5.sh verify              # agent start line per container
  ./scripts/deploy-module5.sh web m5-err          # deploy the version with the error
  ./scripts/deploy-module5.sh kql-session <id>    # telemetry of one session
  ./scripts/deploy-module5.sh kql-errors          # count "Cannot move further" (last hour)
  ./scripts/deploy-module5.sh metric              # ProductsReturnedCount
  ./scripts/deploy-module5.sh scale 0             # scale to zero overnight
  ./scripts/deploy-module5.sh cleanup             # delete module5-rg
  ```
- `kql/module5-queries.kql` - the KQL queries (session filter, exception count, custom event and metric).

---

## Module 6 - Functions and Storage (OrderItemsReserver)

Every cart update in PetStore now also sends the **full order** to a new Azure Function, which writes it to Blob Storage
as `<sessionId>.json`. The same session always uses the same file name, so the file is **overwritten** on every update.

```
Browser -> petstoreapp --(Feign HTTP POST /api/reserve)--> orderitemsreserver (Azure Function, Java 21)
                       \-> petstoreorderservice            \--(Azure Blob SDK, overwrite)--> order-reservations/<sessionId>.json
```

| Resource | Name | Notes |
|---|---|---|
| Resource group | `module6-rg` (East US) | deleted after the task |
| Container Apps environment | `module6-env` | PetStore apps + the function app |
| Function app | `orderitemsreserver-ajit` | **container deployment** `orderitemsreserver:m6`, hosted on Container Apps, HTTP trigger, min 1 replica |
| Storage account | `ajitjhacloudxm6st2` | Standard_LRS, StorageV2, Hot, HTTPS only, TLS 1.2, no anonymous access |
| Blob container | `order-reservations` | private; one JSON file per session |
| Container registry | `ajitjhacloudxacr2` (`permanent_rg`) | shared by all modules |
| PetStore apps | `petstoreapp` (external), `petstorepetservice`, `petstoreproductservice`, `petstoreorderservice` (internal) | images `:m6` |

### New service: `orderitemsreserver/`
- `OrderItemsReserverFunction.java` - `@FunctionName("reserve")`, `@HttpTrigger` POST `/api/reserve`. Validates the body,
  takes the session ID from the order `id` (safe-character check, so it cannot change the blob path), builds the reservation
  (session ID, email, status, `reservedAt`, `totalItems`, product list) and returns the blob name + eTag.
- `BlobStorageService.java` - Azure Storage Blob SDK (`azure-storage-blob`), one reused `BlobContainerClient`,
  `uploadWithResponse` with content type `application/json` and **no request conditions -> overwrite**.
  Settings: `ORDER_RESERVATIONS_STORAGE` (connection string, app setting) and `ORDER_RESERVATIONS_CONTAINER`.
- `pom.xml` (Java 21, `azure-functions-java-library`, `azure-storage-blob`, `azure-functions-maven-plugin`), `host.json`,
  multi-stage `Dockerfile` (Maven build -> `mcr.microsoft.com/azure-functions/java:4-java21`).

### Changes in `petstoreapp`
- `client/OrderItemsReserverClient.java` - Feign client, URL from `ORDERITEMSRESERVER_URL`.
- `service/OrderManagementService.java` - after the order service returns the updated order, `reserveOrderItems()` posts it
  to the function. **Best effort**: errors are logged and tracked, the cart never breaks.
- `application.yml` - `petstore.service.orderitemsreserver.url` / `.enabled` (`ORDERITEMSRESERVER_ENABLED`).

### Issues found and fixed
1. `SubscriptionNotFound` on storage account create - `Microsoft.Storage` provider not registered -> `az provider register`.
2. `wsl docker run -e "...=$CS"` split the connection string at `;` (bash command separator) -> `--env-file`.
3. Local container stopped with exit code 255 - WSL VM shut down when idle -> keep a `wsl` shell open while testing.
4. With `MSYS_NO_PATHCONV=1`, Windows `az` got `/c/...` paths -> `cygpath -w`.
5. `AADSTS530035` (security defaults, MFA required) blocked CLI and portal on the new tenant -> Microsoft Authenticator + two-step verification.
6. First cart update timed out (`Read timed out` in petstoreapp) - function scaled to zero, Java cold start > Feign 5 s ->
   `az functionapp config container set --min-replicas 1`.

### Automation: `scripts/deploy-module6.sh`
```bash
export MSYS_NO_PATHCONV=1                  # Git Bash on Windows
./scripts/deploy-module6.sh providers      # register resource providers (new subscription)
./scripts/deploy-module6.sh acr            # permanent_rg + ACR + docker login
./scripts/deploy-module6.sh infra          # module6-rg + storage + private container + ACA env
./scripts/deploy-module6.sh build m6       # build + push 5 images (WSL Docker)
./scripts/deploy-module6.sh function m6    # function app (container) + app settings + min 1 replica
./scripts/deploy-module6.sh deploy m6      # 4 PetStore apps with ORDERITEMSRESERVER_URL
./scripts/deploy-module6.sh test           # sample POST + blob list
./scripts/deploy-module6.sh verify <id>    # eTag/time/size + JSON of <id>.json
./scripts/deploy-module6.sh cleanup        # delete module6-rg
```

## Module 7 - Databases (Azure Database for PostgreSQL + Azure Cosmos DB)

The in-memory storage is gone: the **Pet** and **Product** services read from **Azure Database for PostgreSQL Flexible Server**,
and the **Order** service stores every order as one JSON item in **Azure Cosmos DB for NoSQL**. `petstoreapp` is unchanged.

```
Browser -> petstoreapp --> petstorepetservice     --(Spring Data JPA, TLS)--> PostgreSQL  petstorepetservice_db
                       --> petstoreproductservice --(Spring Data JPA, TLS)--> PostgreSQL  petstoreproductservice_db
                       --> petstoreorderservice   --(Spring Data Cosmos)----> Cosmos DB   petstore / orders (pk /id)
```

| Resource | Name | Notes |
|---|---|---|
| Resource group | `module7-rg` | deleted after the task |
| PostgreSQL Flexible Server | `ajitjha-m7-pg` (Central US) | Burstable B1ms, 32 GB, PostgreSQL 16, public access + "allow Azure services" rule, TLS required; DBs `petstorepetservice_db`, `petstoreproductservice_db` (course DDL/DML scripts) |
| Cosmos DB account | `ajitjha-m7-cosmos` (Central US) | API for NoSQL, free tier, Session consistency, provisioned throughput |
| Cosmos database / container | `petstore` / `orders` | shared 400 RU/s; partition key `/id` (= order id = user session id) |
| Container Apps environment | `module7-env` | no Log Analytics (`--logs-destination none`) |
| PetStore apps | `petstoreapp` (external, `:m6`), `petstorepetservice`, `petstoreproductservice` (`:m7`), `petstoreorderservice` (`:m7.1`) | back-ends internal; secrets `pg-password`, `cosmos-key` |
| Container registry | `ajitjhacloudxacr2` (`permanent_rg`) | shared by all modules |

### Pet + Product services (PostgreSQL)
- `pom.xml` - `spring-boot-starter-data-jpa` + `org.postgresql:postgresql` (runtime).
- `application.yml` - `spring.datasource.url/username/password` from `PETSTORE{PET,PRODUCT}SERVICE_DB_*` (password has no default),
  `jpa.open-in-view=false`, `hibernate.ddl-auto=validate` (the course scripts own the schema); the `data:` list was removed.
- `model/Pet|Product`, `Category`, `Tag` - JPA entities: `@ManyToOne(LAZY)` category, `@ManyToMany(LAZY)` tags via `pet_tag` / `product_tag`,
  `@Column(name = "photourl")` (unquoted DDL identifier is folded to lowercase), Lombok `@Getter/@Setter` instead of `@Data`.
- `model/*StatusConverter` - `AttributeConverter` for the lowercase `available/pending/sold` values.
- `repository/*Repository` - `JpaRepository` + derived queries (`findAllByOrderByIdAsc`, `findByStatusInOrderByIdAsc`, `findById`)
  with `@EntityGraph({"category","tags"})` -> one SQL query with joins (no N+1).
- `service/*Service` - repository instead of `DataPreload`, `@Transactional(readOnly = true)`; `DataPreload` deleted.

### Order service (Cosmos DB)
- `pom.xml` - `spring-cloud-azure-starter-data-cosmos` + BOM `spring-cloud-azure-dependencies` **6.6.0** (6.x targets Spring Boot 3.5; 7.x needs Boot 4).
- `application.yml` - `spring.cloud.azure.cosmos.endpoint/key/database` from `PETSTOREORDERSERVICE_COSMOS_*` (key = Container Apps secret).
- `model/Order` - `@Container(containerName = "orders", autoCreateContainer = false)`, `@Id` + `@PartitionKey` on `id`.
- `repository/OrderRepository` - `CosmosRepository<Order, String>`: `findById(id, new PartitionKey(id))` = point read, `save` = upsert.
- `service/OrderService` - cache replaced by **point read -> change -> upsert**; GET never creates data; product name/photo are
  **denormalized** into the order before saving (`:m7.1`); only the product list is still cached.

### Issues found and fixed
1. `The location is restricted from performing this operation` (PostgreSQL in eastus/eastus2, free subscription) -> region fallback loop -> `centralus`; Cosmos + ACA env in the same region.
2. Azure CLI flag changes: `--high-availability` not accepted (HA is off by default), `firewall-rule ... --server-name`, `db create --name`.
3. `psql -c "\dt"` -> `syntax error at or near "dt"`: `wsl <cmd>` runs through a Linux shell that removes `\` from unquoted args -> `wsl -e`.
4. Local containers stopped (exit 255) - WSL shut down when idle -> keep a second `wsl` window open.
5. Lost lines in a long pasted `az containerapp create` -> missing env var fixed with `az containerapp update --set-env-vars` (new revision).
6. Order items stored `name/photoURL = null` (enrichment ran after save, response only) -> enrich before `save()` (denormalization), image `:m7.1`.

### Automation: `scripts/deploy-module7.sh`
```bash
export MSYS_NO_PATHCONV=1                   # Git Bash on Windows
./scripts/deploy-module7.sh providers       # DBforPostgreSQL, DocumentDB, App, ContainerRegistry
./scripts/deploy-module7.sh infra           # RG + PostgreSQL (region fallback) + 2 DBs + Cosmos (free tier) + petstore/orders + ACA env
./scripts/deploy-module7.sh schema          # course DDL/DML via psql, temporary single-IP firewall rule (removed after)
./scripts/deploy-module7.sh build m7        # build + push pet/product/order images (WSL Docker)
ORDER_TAG=m7.1 ./scripts/deploy-module7.sh deploy m7   # 4 Container Apps with secrets
./scripts/deploy-module7.sh verify          # settings + start-up log lines (secrets by name only)
./scripts/deploy-module7.sh pause | resume  # stop/start PostgreSQL + scale apps 0/1
./scripts/deploy-module7.sh cleanup         # delete module7-rg
```

## Module 8 - Azure Key Vault (database credentials via managed identity)

The PostgreSQL **URL, username and password** of the Pet and Product services now live only in **Azure Key Vault**.
Each of the two apps has a **system-assigned managed identity**; a **Key Vault access policy** lets it read secrets.
Container Apps resolves the secrets at revision start, so **no code changed**: `application.yml` already reads
`spring.datasource.url/username/password` from `PETSTORE{PET,PRODUCT}SERVICE_DB_*`.

```
petstorepetservice     env PETSTOREPETSERVICE_DB_URL      = secretref:petservice-db-url
  (system identity)        app secret petservice-db-url   = keyvaultref:https://ajitjha-m8-kv.vault.azure.net/secrets/petservice-db-url,identityref:system
                                                               |  Entra ID token of the app's managed identity
                                                               v
                       Key Vault ajitjha-m8-kv (access policies)  -- policy: secrets get,list --> value --> HikariCP --> PostgreSQL
(same for ..._USERNAME / ..._PASSWORD and for petstoreproductservice with productservice-db-*)
```

| Resource | Name | Notes |
|---|---|---|
| Resource group | `module8-rg` | deleted after the task |
| Key Vault | `ajitjha-m8-kv` (Central US) | Standard, **access-policy model** (`--enable-rbac-authorization false`; new vaults default to RBAC), soft delete 7 days, no purge protection |
| Secrets | `petservice-db-url/-username/-password`, `productservice-db-url/-username/-password` | content types `jdbc-url` / `username` / `password`; referenced by **versionless** URI (latest version) |
| Managed identities | system-assigned on `petstorepetservice`, `petstoreproductservice` | access policy: secrets **get, list** only (least privilege) |
| PostgreSQL / Cosmos / ACA env / apps | `ajitjha-m8-pg`, `ajitjha-m8-cosmos`, `module8-env`, 4 apps | Module 7 stack recreated with `deploy-module7.sh` (images `m7`, order `m7.1`, web `m6`) |

### What changed
- **Code:** nothing (the env-var based `application.yml` from Module 7 is reused as is).
- **Container Apps config:** app secrets are Key Vault references (`keyvaultref:<uri>,identityref:system`), the three DB env vars are
  `secretref:` entries, the old plain secret `pg-password` was removed -> a new revision per app (`--0000001`), Healthy,
  log `HikariPool-1 - Added connection ... Start completed`.
- `scripts/deploy-module7.sh` - two bug fixes found while recreating the stack (see below).
- `scripts/deploy-module8.sh` - new automation script.

### Issues found and fixed
1. `password authentication failed for user "pgadmin"` on a fresh setup: `pass=$(pg_pass)` captured the `log` message printed by
   `pg_pass` (stdout) together with the password, so the server got "message + password" -> password reset to the file value;
   fix: `log` writes to **stderr**.
2. The temporary firewall rule stayed after that failure: `trap ... RETURN` does not run when `set -e` exits the script -> `trap ... EXIT`.
3. A long multi-line paste (loop with `\` continuations) arrived out of order in Git Bash (`syntax error near unexpected token 'do'`),
   nothing was changed -> single-line commands per app.
4. Portal UI: Container App *Identity* is under **Security**, not Settings.

### Automation: `scripts/deploy-module8.sh` (idempotent)
```bash
export MSYS_NO_PATHCONV=1                   # Git Bash on Windows
./scripts/deploy-module8.sh providers       # KeyVault, ManagedIdentity, App, DBforPostgreSQL, DocumentDB, ContainerRegistry
./scripts/deploy-module8.sh base            # Module 7 stack in module8-rg (infra + schema + deploy via deploy-module7.sh)
./scripts/deploy-module8.sh all             # keyvault + secrets + identity + wire + verify (a second run changes nothing)
./scripts/deploy-module8.sh verify          # vault, policies, secret URIs, identities, app secrets, env vars, revisions, Hikari lines
./scripts/deploy-module8.sh pause | resume  # stop/start PostgreSQL + scale apps 0/1
./scripts/deploy-module8.sh cleanup         # delete module8-rg, then:
./scripts/deploy-module8.sh purge           # purge the soft-deleted vault (frees the name)
```

## Module 9 - Service Bus + Service Bus trigger Function + Logic Apps fallback

Cart updates no longer call the OrderItemsReserver function over HTTP. The **Order Service** publishes every saved order to an
**Azure Service Bus queue**; the function is a **Service Bus Trigger Azure Function** (Java 21, container on Container Apps) that
uploads `<sessionId>.json` to Blob Storage with a **retry policy (1 try + 3 retries)**. If all attempts fail, the message goes to the
**dead-letter queue (DLQ)**, where a **Logic App** picks it up and emails the manager with the order details.

```
petstoreapp --HTTP--> petstoreorderservice --save--> Cosmos DB
                          | after save: ServiceBusSenderClient (Send-only key)
                          v
              Service Bus ajitjha-m9-bus (Basic) / queue orderitems  (maxDeliveryCount 1, lock 1 min, TTL 1 day, DLQ on expiry)
                          | @ServiceBusQueueTrigger (Listen-only key)
                          v
              Function ajitjha-m9-reserver (orderitemsreserver:m9.1, Functions on Container Apps)
                 build JSON -> upload <sessionId>.json (overwrite)  -- UploadRetryPolicy: 1 try + 3 retries (2 s, 4 s, 8 s)
                          | success: message completed                | all 4 tries failed: throw -> abandon -> DLQ
                          v                                           v
              Storage ajitjham9st / order-reservations        orderitems/$deadletterqueue
                                                                      | Logic App ajitjha-m9-dlq-alert (peek-lock, every 1 min)
                                                                      v
                                                    ACS Email "Send email" -> manager  ->  Complete the DLQ message
```

| Resource | Name | Notes |
|---|---|---|
| Service Bus namespace / queue | `ajitjha-m9-bus` / `orderitems` | Basic tier; queue SAS policies `petstore-send` (Send), `reserver-listen` (Listen); namespace policy `logicapp-listen-ns` (Listen) for the Logic Apps connector |
| Function app | `ajitjha-m9-reserver` | Functions on Container Apps (`kind: functionapp,linux,container,azurecontainerapps`), image `orderitemsreserver:m9.1`, App Insights for logs |
| Storage | `ajitjham9st` / `order-reservations` | one blob per session, overwritten on each cart update |
| Logic App | `ajitjha-m9-dlq-alert` | Consumption; definition in `logicapp/dlq-alert-workflow.json` |
| Email | `ajitjha-m9-acs` + `ajitjha-m9-email` | Azure Communication Services Email, Azure-managed sender domain `DoNotReply@<guid>.azurecomm.net` |
| Base stack | `ajitjha-m9-pg`, `ajitjha-m9-cosmos`, `module9-env`, 4 apps | recreated with `deploy-module7.sh`; order service `m9.1`, petstoreapp `m9` |

### What changed
- `orderitemsreserver`: `@HttpTrigger` -> `@ServiceBusQueueTrigger(queueName = "orderitems", connection = "ServiceBusConnection")`;
  new `UploadRetryPolicy` (1 try + `UPLOAD_MAX_RETRIES`=3 retries, backoff `UPLOAD_RETRY_DELAY_MS`=2000 doubling, every attempt logged);
  Storage SDK retries switched off (`maxTries = 1`) so the policy is explicit; invalid messages (bad JSON / session ID) are not retried;
  `host.json` `autoCompleteMessages: true` (return = complete, throw = abandon -> DLQ because `maxDeliveryCount = 1`).
- `petstoreorderservice`: `spring-cloud-azure-starter-servicebus` (BOM 6.6.0); `OrderItemsPublisher` sends the saved order
  (contentType `application/json`, subject `order-updated`, properties `sessionId`, `productCount`) right after `orderRepository.save()`;
  config `spring.cloud.azure.servicebus.producer.*`, disabled by default (`PETSTOREORDERSERVICE_SERVICEBUS_ENABLED`).
- `petstoreapp`: Module 6 Feign client `OrderItemsReserverClient` and `ORDERITEMSRESERVER_*` settings removed.

### Issues found and fixed
1. Service Bus namespace name `ajitjha-m9-sb` rejected: the `-sb` suffix is reserved -> `ajitjha-m9-bus` (always run `az servicebus namespace exists`).
2. Function listener "unable to start": app created before the `ServiceBusConnection` setting existed (App Insights `innermostMessage`).
3. Order Service opened receiver clients too: the global `spring.cloud.azure.servicebus.entity-name` also triggers consumer auto-config -> `producer.entity-name/entity-type`.
4. Logic App trigger `BadRequest`: the Logic Apps Service Bus connector rejects queue-level connection strings (`EntityPath`) -> namespace-level Listen policy; the connection was replaced with a REST `PUT` (`parameterValueSet: connectionstringauth`).
5. "Complete the message" failed (`No session available ...`): the action had `sessionId: None` -> removed; the designer did not save the edit, so the workflow is now managed as JSON (`az rest PUT`).
6. Outlook.com connector `429 Too many requests` after the retry loop ran overnight (Outlook.com daily limit for an unverified account) -> switched to **Azure Communication Services Email**.
7. Retry log lines contained the raw XML error body -> `shortMessage()` extracts `<Code>` (`Status code 404, ContainerNotFound`).

### How to test
- Happy path: add products in one browser session -> one blob `<sessionId>.json`, eTag changes on every cart update.
- Failure path: `az functionapp config appsettings set -n ajitjha-m9-reserver -g module9-rg --settings ORDER_RESERVATIONS_CONTAINER=missing-container`,
  enable the Logic App, update the cart -> App Insights shows attempts 1/4..4/4 -> DLQ -> Logic App run -> email; then restore `order-reservations`.

CLI automation (optional item) was not scripted for this module; every command used is listed in the module notes.

## Module 10 - Authentication with Microsoft Entra External ID

Customers sign up and sign in to **petstoreapp** through **Microsoft Entra External ID** (an *external* / CIAM tenant).
petstoreapp is a confidential web client: Spring Security `oauth2Login` runs the **OAuth 2.0 authorization code flow** with
**OpenID Connect**, swaps the code for tokens server-side with the client secret, and shows the user's name from the ID token.

```
Browser --GET /oauth2/authorization/azure--> petstoreapp (Container Apps, https ingress)
   | 302 to https://ajitjhapetstore.ciamlogin.com/ajitjhapetstore.onmicrosoft.com/oauth2/v2.0/authorize?response_type=code...
   v
External ID tenant "Ajit PetStore"  -- user flow "signupsignin" (email + password; given name, surname, display name)
   | 302 back to https://petstoreapp.<env>.centralus.azurecontainerapps.io/login/oauth2/code/azure?code=...
   v
petstoreapp --POST /oauth2/v2.0/token (code + client secret)--> External ID  -> ID token (name, given_name, family_name, email)
   -> session, "Hi <name>", Logout (POST + CSRF) -> External ID /oauth2/v2.0/logout -> back to https://<app>
```

| Item | Value |
|---|---|
| External tenant | `Ajit PetStore` / `ajitjhapetstore.onmicrosoft.com` (resource link in `entra-externalid-rg`) |
| App registration | `PetStore App`, single tenant, Web platform; optional ID-token claims `email`, `given_name`, `family_name`; Graph delegated `openid`/`profile`/`email`/`User.Read` with admin consent |
| Redirect URIs (Web) | `http://localhost:8080/login/oauth2/code/azure`, `https://petstoreapp.<env>/login/oauth2/code/azure`, `https://petstoreapp.<env>` (post-logout) |
| User flow | `signupsignin` (Sign up and sign in), linked to PetStore App |
| petstoreapp settings | `AZURE_TENANT_DOMAIN`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET=secretref:entra-client-secret` (Container Apps secret), `PETSTORE_SECURITY_ENABLED=true` |
| Base stack | `deploy-module7.sh` in `module10-rg`: pet/product `m7`, order `m9.1` (Service Bus off), petstoreapp `m10` |

### What changed (petstoreapp, image `m10`)
- `application.yml`: `server.forward-headers-strategy: framework` - TLS ends at the Container Apps ingress, so Spring must trust
  `X-Forwarded-Proto/Host` to build the **https** redirect URI (otherwise Entra returns `AADSTS50011` redirect URI mismatch).
- `WebSecurityConfiguration`: tenant read from `AZURE_TENANT_DOMAIN` (the old default `petshopdemo` sent logout to another tenant);
  post-logout URL built with `ServletUriComponentsBuilder.fromContextPath(request)` (no `:443`) and URL-encoded.
- `fragments/header.html`: Logout is a **POST** form via `th:action` (Spring Security with CSRF on only accepts POST `/logout`; `th:action` adds the `_csrf` token).

### Issues found and fixed
1. Portal client secret copied as the **Secret ID** (36-char GUID) instead of the **Value** -> token test `AADSTS7000215 Invalid client secret`;
   a new secret was created with `az ad app credential reset --append` (signed in to the external tenant with `--allow-no-subscriptions`)
   straight into a local `chmod 600` file and proven with a `client_credentials` token request (`token_type: Bearer`) - never printed.
2. https redirect URI behind the ingress, wrong logout tenant, GET logout ignored with CSRF -> the 3 code changes above.
3. The portal "Authentication" blade is now "Authentication (Preview)" (Add Redirect URI -> Web), different from the course guide.
4. Supported account types: single tenant (customers of this external tenant only) instead of the guide's multitenant + personal accounts.

### How to test
Open `https://petstoreapp.<env>` -> **Sign up/in** -> "No account? Create one" (email code, password, names) -> "Hi <name>" ->
add to cart -> complete order -> **Logout** -> External ID sign-out -> back as "Hi Guest"; sign in again with the same email (password only).

CLI automation (optional item) was not scripted for this module; the External ID tenant and user flow were created in the portal,
the client secret and Container Apps configuration with the Azure CLI (commands in the module notes).
