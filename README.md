# PetStore on Azure (CloudX Modules 3-6)

Updated PetStore solution used for the EPAM CloudX "Associate MS Azure Developer (Java)" tasks:
- **Module 3** - Azure App Services
- **Module 4** - Azure Container Apps (see section below)
- **Module 5** - Monitoring and Logging with Application Insights
- **Module 6** - Azure Functions and Blob Storage (OrderItemsReserver)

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
