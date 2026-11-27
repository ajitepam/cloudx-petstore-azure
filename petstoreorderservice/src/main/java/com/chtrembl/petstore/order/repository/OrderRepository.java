package com.chtrembl.petstore.order.repository;

import com.azure.spring.data.cosmos.repository.CosmosRepository;
import com.chtrembl.petstore.order.model.Order;
import org.springframework.stereotype.Repository;

// Module 7: Spring Data Azure Cosmos creates the implementation at start-up.
// Inherited methods we use:
//   findById(id, new PartitionKey(id)) -> point read (about 1 RU for a small item)
//   save(order)                        -> upsert: insert if the id is new, replace if it exists
@Repository
public interface OrderRepository extends CosmosRepository<Order, String> {
}
