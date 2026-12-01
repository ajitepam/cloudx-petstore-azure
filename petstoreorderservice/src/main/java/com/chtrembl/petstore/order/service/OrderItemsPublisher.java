package com.chtrembl.petstore.order.service;

import com.azure.messaging.servicebus.ServiceBusMessage;
import com.azure.messaging.servicebus.ServiceBusSenderClient;
import com.chtrembl.petstore.order.model.Order;
import com.fasterxml.jackson.databind.ObjectMapper;
import lombok.RequiredArgsConstructor;
import lombok.extern.slf4j.Slf4j;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.stereotype.Service;

import java.util.UUID;

/**
 * Module 9: producer side of the PetStore -> Service Bus -> OrderItemsReserver flow.
 *
 * The ServiceBusSenderClient bean is auto-configured by spring-cloud-azure-starter-servicebus from
 * spring.cloud.azure.servicebus.* (connection string of the Send-only policy + queue "orderitems").
 * When Service Bus is disabled there is no bean, and publish() only logs (the cart keeps working).
 *
 * Message = the saved order as JSON (id = session ID, email, status, complete, products with name/quantity/photoURL).
 * Best effort, like the Module 6 HTTP call: a send failure is logged and never breaks the cart update.
 */
@Service
@Slf4j
@RequiredArgsConstructor
public class OrderItemsPublisher {

    private final ObjectProvider<ServiceBusSenderClient> senderProvider;
    private final ObjectMapper objectMapper;

    public void publish(Order order) {
        ServiceBusSenderClient sender = senderProvider.getIfAvailable();
        if (sender == null) {
            log.info("Service Bus is disabled - order {} not sent to OrderItemsReserver", order.getId());
            return;
        }
        try {
            ServiceBusMessage message = new ServiceBusMessage(objectMapper.writeValueAsString(order));
            message.setContentType("application/json");
            message.setSubject("order-updated");
            message.setMessageId(order.getId() + "-" + UUID.randomUUID());   // unique per cart update
            message.getApplicationProperties().put("sessionId", order.getId());
            message.getApplicationProperties().put("productCount", order.getProducts().size());

            sender.sendMessage(message);   // synchronous: returns when Service Bus has stored the message

            log.info("Sent order {} to Service Bus queue {} (messageId {}, {} products)",
                    order.getId(), sender.getEntityPath(), message.getMessageId(), order.getProducts().size());
        } catch (Exception e) {
            log.error("Could not send order {} to Service Bus (cart update still succeeded): {}",
                    order.getId(), e.getMessage(), e);
        }
    }
}
