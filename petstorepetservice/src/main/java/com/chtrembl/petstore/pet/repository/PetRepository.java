package com.chtrembl.petstore.pet.repository;

import com.chtrembl.petstore.pet.model.Pet;
import org.springframework.data.jpa.repository.EntityGraph;
import org.springframework.data.jpa.repository.JpaRepository;

import java.util.Collection;
import java.util.List;
import java.util.Optional;

// Module 7: Spring Data JPA creates the implementation at start-up.
// @EntityGraph loads each pet with its category and tags in ONE SQL query (no N+1 queries).
public interface PetRepository extends JpaRepository<Pet, Long> {

    @EntityGraph(attributePaths = {"category", "tags"})
    List<Pet> findAllByOrderByIdAsc();

    @EntityGraph(attributePaths = {"category", "tags"})
    List<Pet> findByStatusInOrderByIdAsc(Collection<Pet.Status> statuses);

    @Override
    @EntityGraph(attributePaths = {"category", "tags"})
    Optional<Pet> findById(Long id);
}
