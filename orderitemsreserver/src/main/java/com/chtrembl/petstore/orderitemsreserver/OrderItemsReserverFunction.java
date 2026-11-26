package com.chtrembl.petstore.orderitemsreserver;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ArrayNode;
import com.fasterxml.jackson.databind.node.ObjectNode;
import com.microsoft.azure.functions.ExecutionContext;
import com.microsoft.azure.functions.HttpMethod;
import com.microsoft.azure.functions.HttpRequestMessage;
import com.microsoft.azure.functions.HttpResponseMessage;
import com.microsoft.azure.functions.HttpStatus;
import com.microsoft.azure.functions.annotation.AuthorizationLevel;
import com.microsoft.azure.functions.annotation.FunctionName;
import com.microsoft.azure.functions.annotation.HttpTrigger;

import java.time.Instant;
import java.util.Optional;
import java.util.regex.Pattern;

/**
 * Module 6: OrderItemsReserver.
 * HTTP trigger: PetStoreApp POSTs the current order (full cart) after every cart update.
 * The function builds an order request and uploads it to Blob Storage as {sessionId}.json.
 * Same session ID = same blob name = the file is overwritten on every update.
 */
public class OrderItemsReserverFunction {

    // Session IDs are hex strings; allow only safe characters so the value can't change the blob path.
    private static final Pattern SAFE_SESSION_ID = Pattern.compile("^[A-Za-z0-9_-]{1,128}$");
    private static final ObjectMapper MAPPER = new ObjectMapper();

    @FunctionName("reserve")
    public HttpResponseMessage reserve(
            @HttpTrigger(name = "req",
                    methods = {HttpMethod.POST},
                    route = "reserve",
                    authLevel = AuthorizationLevel.ANONYMOUS)
            HttpRequestMessage<Optional<String>> request,
            final ExecutionContext context) {

        String body = request.getBody().orElse("");
        if (body.isBlank()) {
            return badRequest(request, "Request body is empty; expected the order JSON");
        }

        JsonNode order;
        try {
            order = MAPPER.readTree(body);
        } catch (Exception e) {
            return badRequest(request, "Request body is not valid JSON");
        }

        // In PetStore the order id IS the HTTP session id.
        String sessionId = order.path("id").asText("");
        if (!SAFE_SESSION_ID.matcher(sessionId).matches()) {
            return badRequest(request, "Order 'id' (session ID) is missing or has invalid characters");
        }

        try {
            String reservationJson = buildReservation(order, sessionId);
            String blobName = sessionId + ".json";

            BlobUploadResult result = BlobStorageService.getInstance().uploadJson(blobName, reservationJson);

            context.getLogger().info(String.format(
                    "OrderItemsReserver: uploaded %s (%d bytes, eTag %s) for session %s",
                    blobName, reservationJson.length(), result.eTag(), sessionId));

            ObjectNode response = MAPPER.createObjectNode();
            response.put("sessionId", sessionId);
            response.put("container", result.container());
            response.put("blobName", blobName);
            response.put("eTag", result.eTag());
            response.put("lastModified", result.lastModified());
            return request.createResponseBuilder(HttpStatus.OK)
                    .header("Content-Type", "application/json")
                    .body(response.toString())
                    .build();
        } catch (Exception e) {
            context.getLogger().severe("OrderItemsReserver: upload failed for session "
                    + sessionId + ": " + e.getMessage());
            return request.createResponseBuilder(HttpStatus.INTERNAL_SERVER_ERROR)
                    .header("Content-Type", "application/json")
                    .body("{\"error\":\"Failed to store order reservation\"}")
                    .build();
        }
    }

    /** Order request = order details + product list (+ when it was generated and total item count). */
    static String buildReservation(JsonNode order, String sessionId) throws Exception {
        ObjectNode reservation = MAPPER.createObjectNode();
        reservation.put("sessionId", sessionId);
        reservation.put("orderId", sessionId);
        reservation.put("email", order.path("email").asText(null));
        reservation.put("status", order.path("status").asText(null));
        reservation.put("complete", order.path("complete").asBoolean(false));
        reservation.put("reservedAt", Instant.now().toString());

        ArrayNode products = MAPPER.createArrayNode();
        int totalItems = 0;
        for (JsonNode p : order.path("products")) {
            ObjectNode item = MAPPER.createObjectNode();
            item.put("id", p.path("id").asLong());
            item.put("name", p.path("name").asText(null));
            item.put("quantity", p.path("quantity").asInt(0));
            if (p.hasNonNull("photoURL")) {
                item.put("photoURL", p.get("photoURL").asText());
            }
            totalItems += p.path("quantity").asInt(0);
            products.add(item);
        }
        reservation.put("totalItems", totalItems);
        reservation.set("products", products);

        return MAPPER.writerWithDefaultPrettyPrinter().writeValueAsString(reservation);
    }

    private static HttpResponseMessage badRequest(HttpRequestMessage<Optional<String>> request, String message) {
        ObjectNode error = MAPPER.createObjectNode();
        error.put("error", message);
        return request.createResponseBuilder(HttpStatus.BAD_REQUEST)
                .header("Content-Type", "application/json")
                .body(error.toString())
                .build();
    }
}
