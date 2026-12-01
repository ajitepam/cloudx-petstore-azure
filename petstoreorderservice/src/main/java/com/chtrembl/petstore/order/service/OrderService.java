package com.chtrembl.petstore.order.service;

import com.azure.cosmos.models.PartitionKey;
import com.chtrembl.petstore.order.exception.OrderNotFoundException;
import com.chtrembl.petstore.order.model.Order;
import com.chtrembl.petstore.order.model.Product;
import com.chtrembl.petstore.order.repository.OrderRepository;
import lombok.RequiredArgsConstructor;
import lombok.extern.slf4j.Slf4j;
import org.springframework.stereotype.Service;

import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import java.util.stream.Collectors;

@Service
@Slf4j
@RequiredArgsConstructor
// Module 7: orders are stored in Azure Cosmos DB (container "orders", partition key /id)
// instead of the in-memory "orders" cache. Pattern for every change: point read -> change -> upsert.
public class OrderService {

    private final OrderRepository orderRepository;
    private final ProductService productService;
    // Module 9: publishes every saved order to Service Bus (queue "orderitems") for OrderItemsReserver
    private final OrderItemsPublisher orderItemsPublisher;

    /** Builds a new, empty order object (not saved yet). */
    public Order createOrder(String orderId) {
        log.info("Creating new order object with id: {}", orderId);
        return Order.builder()
                .id(orderId)
                .products(new ArrayList<>())
                .status(Order.Status.PLACED)
                .complete(false)
                .build();
    }

    /**
     * Retrieves an existing order by ID. Does NOT create a new order if not found.
     *
     * @param orderId the order ID to retrieve
     * @return the existing order
     * @throws OrderNotFoundException if order does not exist
     */
    public Order getOrderById(String orderId) {
        log.info("Retrieving order from Cosmos DB: {}", orderId);

        // Validate orderId (not covered by Bean Validation for path variables)
        if (orderId == null || orderId.trim().isEmpty()) {
            throw new IllegalArgumentException("Order ID cannot be null or empty");
        }

        // Point read: id + partition key (both = order id) -> about 1 RU
        return findOrder(orderId)
                .orElseThrow(() -> {
                    log.warn("Order not found: {}", orderId);
                    return new OrderNotFoundException("Order with ID " + orderId + " not found");
                });
    }

    /**
     * Gets an existing order from Cosmos DB, or a new empty order object if it doesn't exist.
     * The new object is NOT saved here: only a real order change (updateOrder) writes to Cosmos DB,
     * so simply opening the cart page does not create empty items.
     */
    public Order getOrCreateOrder(String orderId) {
        log.info("Getting or creating order: {}", orderId);

        return findOrder(orderId)
                .map(existing -> {
                    log.info("Found existing order in Cosmos DB: {}", orderId);
                    return existing;
                })
                .orElseGet(() -> createOrder(orderId));
    }

    private Optional<Order> findOrder(String orderId) {
        return orderRepository.findById(orderId, new PartitionKey(orderId));
    }

    public Order updateOrder(Order order) {
        log.info("Updating order: {}", order.getId());

        // Validate products exist before processing order
        if (order.getProducts() != null && !order.getProducts().isEmpty()) {
            List<Product> availableProducts = productService.getAvailableProducts();
            validateProductsExist(order.getProducts(), availableProducts);
        }

        // Use getOrCreateOrder for updates (allows creation)
        Order cachedOrder = getOrCreateOrder(order.getId());

        // Update basic fields
        cachedOrder.setEmail(order.getEmail());

        // Update status only if new status is provided
        if (order.getStatus() != null) {
            cachedOrder.setStatus(order.getStatus());
        }

        // Handle completion status
        Boolean isComplete = order.getComplete();
        if (isComplete != null && isComplete) {
            log.info("Completing order {} - clearing products", order.getId());
            cachedOrder.setProducts(new ArrayList<>());
            cachedOrder.setComplete(true);
        } else {
            cachedOrder.setComplete(isComplete != null ? isComplete : false);
            updateOrderProducts(cachedOrder, order.getProducts());
        }

        // Module 7: denormalize - copy product name/photo into the order BEFORE saving,
        // so the Cosmos item is complete on its own (no lookup needed to show it later).
        if (!cachedOrder.getProducts().isEmpty()) {
            enrichOrderWithProductDetails(cachedOrder, productService.getAvailableProducts());
        }

        // Upsert into Cosmos DB: insert if the order id is new, replace if it exists
        Order savedOrder = orderRepository.save(cachedOrder);
        log.info("Saved order {} to Cosmos DB (status={}, complete={}, products={})",
                savedOrder.getId(), savedOrder.getStatus(), savedOrder.getComplete(), savedOrder.getProducts().size());

        // Module 9: only AFTER a successful save, send the complete order (details + product list)
        // to the Service Bus queue. OrderItemsReserver turns it into {sessionId}.json in Blob Storage.
        orderItemsPublisher.publish(savedOrder);

        return savedOrder;
    }

    /**
     * Validates that all products in the order exist in the available products list
     *
     * @param orderProducts List of products from the order
     * @param availableProducts List of available products from Product Service
     * @throws IllegalArgumentException if any product is not found
     */
    private void validateProductsExist(List<Product> orderProducts, List<Product> availableProducts) {
        if (orderProducts == null || orderProducts.isEmpty()) {
            return;
        }

        List<Long> requestedProductIds = orderProducts.stream()
                .map(Product::getId)
                .filter(id -> id != null)
                .collect(Collectors.toList());

        List<Long> availableProductIds = availableProducts.stream()
                .map(Product::getId)
                .filter(id -> id != null)
                .collect(Collectors.toList());

        List<Long> missingProductIds = requestedProductIds.stream()
                .filter(id -> !availableProductIds.contains(id))
                .collect(Collectors.toList());

        if (!missingProductIds.isEmpty()) {
            String errorMessage = String.format("Products with IDs %s are not available or do not exist",
                    missingProductIds);
            log.warn("Product validation failed for order: {}", errorMessage);
            throw new IllegalArgumentException(errorMessage);
        }

        log.debug("Product validation passed for {} products", requestedProductIds.size());
    }

    private void updateOrderProducts(Order cachedOrder, List<Product> incomingProducts) {
        if (incomingProducts == null || incomingProducts.isEmpty()) {
            return;
        }

        // Single product update (add/remove/update from product page)
        if (incomingProducts.size() == 1) {
            handleSingleProductUpdate(cachedOrder, incomingProducts.getFirst());
        }
        // Multiple products (cart update)
        else {
            cachedOrder.setProducts(new ArrayList<>(incomingProducts));
        }
    }

    private void handleSingleProductUpdate(Order cachedOrder, Product incomingProduct) {
        List<Product> existingProducts = cachedOrder.getProducts();
        if (existingProducts == null) {
            existingProducts = new ArrayList<>();
            cachedOrder.setProducts(existingProducts);
        }

        Integer quantity = incomingProduct.getQuantity();

        // Find existing product
        Optional<Product> existingProductOpt = existingProducts.stream()
                .filter(p -> p.getId().equals(incomingProduct.getId()))
                .findFirst();

        if (existingProductOpt.isPresent()) {
            // Update existing product quantity
            Product existingProduct = existingProductOpt.get();
            int currentQuantity = existingProduct.getQuantity();
            int newQuantity = currentQuantity + quantity;

            log.info("Updating product {} quantity: {} + {} = {}",
                    incomingProduct.getId(), currentQuantity, quantity, newQuantity);

            if (newQuantity <= 0) {
                existingProducts.removeIf(p -> p.getId().equals(incomingProduct.getId()));
                log.info("Removed product {} from order {} (quantity became {})",
                        incomingProduct.getId(), cachedOrder.getId(), newQuantity);
            } else if (newQuantity <= 10) { // Max quantity limit
                existingProduct.setQuantity(newQuantity);
                log.info("Updated product {} quantity to {} in order {}",
                        incomingProduct.getId(), newQuantity, cachedOrder.getId());
            } else {
                // Cap at maximum quantity
                existingProduct.setQuantity(10);
                log.warn("Quantity capped at maximum (10) for product {} in order {}",
                        incomingProduct.getId(), cachedOrder.getId());
            }
        } else {
            // Add new product only if quantity is positive
            if (quantity > 0) {
                int finalQuantity = Math.min(quantity, 10); // Ensure max limit
                existingProducts.add(Product.builder()
                        .id(incomingProduct.getId())
                        .quantity(finalQuantity)
                        .name(incomingProduct.getName())
                        .photoURL(incomingProduct.getPhotoURL())
                        .build());

                log.info("Added new product {} with quantity {} to order {}",
                        incomingProduct.getId(), finalQuantity, cachedOrder.getId());

                if (quantity > 10) {
                    log.warn("Quantity reduced to maximum (10) for new product {} in order {}",
                            incomingProduct.getId(), cachedOrder.getId());
                }
            } else {
                log.info("Ignoring request to add product {} with non-positive quantity {} to order {}",
                        incomingProduct.getId(), quantity, cachedOrder.getId());
            }
        }
    }

    public void enrichOrderWithProductDetails(Order order, List<Product> availableProducts) {
        if (order.getProducts() == null || availableProducts == null) {
            log.warn("Cannot enrich order: order.products={}, availableProducts={}",
                    order.getProducts(), availableProducts != null ? availableProducts.size() : "null");
            return;
        }

        log.info("Enriching order {} with {} available products",
                order.getId(), availableProducts.size());

        for (Product orderProduct : order.getProducts()) {
            String originalName = orderProduct.getName();
            String originalURL = orderProduct.getPhotoURL();

            Optional<Product> foundProduct = availableProducts.stream()
                    .filter(p -> p.getId().equals(orderProduct.getId()))
                    .findFirst();

            if (foundProduct.isPresent()) {
                Product availableProduct = foundProduct.get();
                orderProduct.setName(availableProduct.getName());
                orderProduct.setPhotoURL(availableProduct.getPhotoURL());

                log.info("Enriched product {}: '{}' -> '{}', URL: '{}' -> '{}'",
                        orderProduct.getId(), originalName, availableProduct.getName(),
                        originalURL, availableProduct.getPhotoURL());
            } else {
                log.warn("Product with id {} not found in available products during enrichment",
                        orderProduct.getId());
            }
        }
    }
}