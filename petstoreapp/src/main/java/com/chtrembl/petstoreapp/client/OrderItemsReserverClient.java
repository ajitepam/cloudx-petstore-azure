package com.chtrembl.petstoreapp.client;

import com.chtrembl.petstoreapp.config.FeignConfig;
import org.springframework.cloud.openfeign.FeignClient;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;

/**
 * Module 6: HTTP client for the OrderItemsReserver Azure Function.
 * URL comes from env ORDERITEMSRESERVER_URL (see application.yml).
 * The function stores the order as {sessionId}.json in Blob Storage (overwritten on every update).
 */
@FeignClient(
        name = "orderitemsreserver",
        url = "${petstore.service.orderitemsreserver.url}",
        configuration = FeignConfig.class
)
public interface OrderItemsReserverClient {

    @PostMapping(value = "/api/reserve", consumes = "application/json")
    String reserve(@RequestBody String orderJson);
}
