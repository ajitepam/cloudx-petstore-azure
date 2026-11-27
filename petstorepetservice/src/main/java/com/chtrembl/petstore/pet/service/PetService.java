    package com.chtrembl.petstore.pet.service;

import com.chtrembl.petstore.pet.model.Pet;
import com.chtrembl.petstore.pet.repository.PetRepository;
import lombok.RequiredArgsConstructor;
import lombok.extern.slf4j.Slf4j;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

import java.util.List;
import java.util.Objects;
import java.util.Optional;

// Module 7: reads pets from Azure Database for PostgreSQL instead of the in-memory list (DataPreload).
@Service
@Slf4j
@RequiredArgsConstructor
@Transactional(readOnly = true)
public class PetService {

    private final PetRepository petRepository;

    public List<Pet> findPetsByStatus(List<String> status) {
        log.info("Finding pets with status: {}", status);

        List<Pet.Status> statuses = status.stream()
                .map(PetService::toStatus)
                .filter(Objects::nonNull)
                .toList();
        if (statuses.isEmpty()) {
            return List.of();
        }
        return petRepository.findByStatusInOrderByIdAsc(statuses);
    }

    public Optional<Pet> findPetById(Long petId) {
        log.info("Finding pet with id: {}", petId);
        return petRepository.findById(petId);
    }

    public List<Pet> getAllPets() {
        log.info("Getting all pets");
        return petRepository.findAllByOrderByIdAsc();
    }

    public int getPetCount() {
        return (int) petRepository.count();
    }

    // Unknown status values are ignored (same result as the old in-memory filter: no match).
    private static Pet.Status toStatus(String value) {
        try {
            return Pet.Status.fromValue(value);
        } catch (IllegalArgumentException e) {
            log.warn("Ignoring unknown pet status '{}'", value);
            return null;
        }
    }
}
