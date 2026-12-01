# Module 6/9: OrderItemsReserver - Azure Function (Java 21, Service Bus trigger since Module 9) packaged as a container
# Stage 1: build with Maven (no Java/Maven needed on the laptop)
FROM maven:3.9.9-eclipse-temurin-21-alpine AS build
WORKDIR /app
COPY pom.xml .
RUN mvn -B dependency:go-offline
COPY host.json .
COPY src ./src
RUN mvn -B clean package

# Stage 2: official Azure Functions runtime image for Java 21
FROM mcr.microsoft.com/azure-functions/java:4-java21
ENV AzureWebJobsScriptRoot=/home/site/wwwroot \
    AzureFunctionsJobHost__Logging__Console__IsEnabled=true
COPY --from=build /app/target/azure-functions/orderitemsreserver/ /home/site/wwwroot
