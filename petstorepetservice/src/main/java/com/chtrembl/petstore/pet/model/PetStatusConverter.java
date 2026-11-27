package com.chtrembl.petstore.pet.model;

import jakarta.persistence.AttributeConverter;
import jakarta.persistence.Converter;

// Module 7: maps Pet.Status <-> the text stored in the status column ("available", "pending", "sold").
// The default enum mapping would store the name (AVAILABLE) or the position (0), which does not match the course data.
@Converter
public class PetStatusConverter implements AttributeConverter<Pet.Status, String> {

    @Override
    public String convertToDatabaseColumn(Pet.Status status) {
        return status == null ? null : status.getValue();
    }

    @Override
    public Pet.Status convertToEntityAttribute(String dbValue) {
        return dbValue == null ? null : Pet.Status.fromValue(dbValue);
    }
}
