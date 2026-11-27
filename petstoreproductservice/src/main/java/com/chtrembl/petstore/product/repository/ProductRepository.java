package com.chtrembl.petstore.product.repository;

import com.chtrembl.petstore.product.model.Product;
import org.springframework.data.jpa.repository.EntityGraph;
import org.springframework.data.jpa.repository.JpaRepository;

import java.util.Collection;
import java.util.List;
import java.util.Optional;

// Module 7: Spring Data JPA creates the implementation at start-up.
// @EntityGraph loads each product with its category and tags in ONE SQL query (no N+1 queries).
public interface ProductRepository extends JpaRepository<Product, Long> {

    @EntityGraph(attributePaths = {"category", "tags"})
    List<Product> findAllByOrderByIdAsc();

    @EntityGraph(attributePaths = {"category", "tags"})
    List<Product> findByStatusInOrderByIdAsc(Collection<Product.Status> statuses);

    @Override
    @EntityGraph(attributePaths = {"category", "tags"})
    Optional<Product> findById(Long id);
}
