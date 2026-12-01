package com.chtrembl.petstore.orderitemsreserver;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ArrayNode;
import com.fasterxml.jackson.databind.node.ObjectNode;
import com.microsoft.azure.functions.ExecutionContext;
import com.microsoft.azure.functions.annotation.FunctionName;
import com.microsoft.azure.functions.annotation.ServiceBusQueueTrigger;

import java.time.Instant;
import java.util.logging.Logger;
import java.util.regex.Pattern;

/**
 * Module 9: OrderItemsReserver with a Service Bus QUEUE trigger (Module 6 used an HTTP trigger).
 * PetStoreOrderService sends the saved order (full cart) to queue "orderitems" after every cart update.
 * The Functions host receives the message in peek-lock mode and calls this method with the body.
 * The function builds an order request and uploads it to Blob Storage as {sessionId}.json
 * (same session ID = same blob name = the file is overwritten on every update).
 *
 * Settlement (host.json "autoCompleteMessages": true):
 *   method returns normally -> message COMPLETED (removed from the queue)
 *   method throws           -> message ABANDONED; queue maxDeliveryCount = 1 -> message moves to the DLQ,
 *                              where the Logic App picks it up and emails the manager.
 *
 * App setting "ServiceBusConnection" = connection string of the queue's Listen-only policy (reserver-listen).
 */
public class OrderItemsReserverFunction {

    // Session IDs are hex strings; allow only safe characters so the value can't change the blob path.
    private static final Pattern SAFE_SESSION_ID = Pattern.compile("^[A-Za-z0-9_-]{1,128}$");
    private static final ObjectMapper MAPPER = new ObjectMapper();

    @FunctionName("reserve")
    public void reserve(
            @ServiceBusQueueTrigger(name = "message",
                    queueName = "orderitems",
                    connection = "ServiceBusConnection")
            String message,
            final ExecutionContext context) {

        Logger log = context.getLogger();

        // 1) Validate. A broken message will never succeed, so it is NOT retried:
        //    throwing here sends it straight to the DLQ (and to the manager by email).
        JsonNode order;
        try {
            order = MAPPER.readTree(message);
        } catch (Exception e) {
            throw new IllegalArgumentException("Message body is not valid JSON; no retry, message goes to the DLQ", e);
        }

        // In PetStore the order id IS the HTTP session id.
        String sessionId = order.path("id").asText("");
        if (!SAFE_SESSION_ID.matcher(sessionId).matches()) {
            throw new IllegalArgumentException("Order 'id' (session ID) is missing or invalid; no retry, message goes to the DLQ");
        }
        String blobName = sessionId + ".json";
        log.info(String.format("OrderItemsReserver: received order update for session %s (%d products)",
                sessionId, order.path("products").size()));

        // 2) Build the order request + upload it, with the retry policy (1 try + up to 3 retries).
        //    If every attempt fails, UploadFailedException is thrown -> message abandoned -> DLQ.
        BlobUploadResult result = UploadRetryPolicy.fromEnvironment().execute(
                "upload " + blobName,
                () -> BlobStorageService.getInstance().uploadJson(blobName, buildReservation(order, sessionId)),
                log);

        log.info(String.format("OrderItemsReserver: uploaded %s/%s (eTag %s) for session %s",
                result.container(), blobName, result.eTag(), sessionId));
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
}
