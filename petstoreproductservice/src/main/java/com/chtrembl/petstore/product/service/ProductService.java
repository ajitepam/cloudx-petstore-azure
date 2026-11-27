package com.chtrembl.petstore.product.service;

import com.chtrembl.petstore.product.model.Product;
import com.chtrembl.petstore.product.repository.ProductRepository;
import lombok.RequiredArgsConstructor;
import lombok.extern.slf4j.Slf4j;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.util.List;
import java.util.Objects;
import java.util.Optional;

// Module 7: reads products from Azure Database for PostgreSQL instead of the in-memory list (DataPreload).
@Service
@Slf4j
@RequiredArgsConstructor
@Transactional(readOnly = true)
public class ProductService {

    private final ProductRepository productRepository;

    public List<Product> findProductsByStatus(List<String> status) {
        log.info("Finding products with status: {}", status);

        List<Product.Status> statuses = status.stream()
                .map(ProductService::toStatus)
                .filter(Objects::nonNull)
                .toList();
        if (statuses.isEmpty()) {
            return List.of();
        }
        return productRepository.findByStatusInOrderByIdAsc(statuses);
    }

    public Optional<Product> findProductById(Long productId) {
        log.info("Finding product with id: {}", productId);
        return productRepository.findById(productId);
    }

    public List<Product> getAllProducts() {
        log.info("Getting all products");
        return productRepository.findAllByOrderByIdAsc();
    }

    public int getProductCount() {
        return (int) productRepository.count();
    }

    // Unknown status values are ignored (same result as the old in-memory filter: no match).
    private static Product.Status toStatus(String value) {
        try {
            return Product.Status.fromValue(value);
        } catch (IllegalArgumentException e) {
            log.warn("Ignoring unknown product status '{}'", value);
            return null;
        }
    }
}
