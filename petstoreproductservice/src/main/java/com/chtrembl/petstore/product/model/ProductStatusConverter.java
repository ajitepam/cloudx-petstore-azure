package com.chtrembl.petstore.product.model;

import jakarta.persistence.AttributeConverter;
import jakarta.persistence.Converter;

// Module 7: maps Product.Status <-> the text stored in the status column ("available", "pending", "sold").
// The default enum mapping would store the name (AVAILABLE) or the position (0), which does not match the course data.
@Converter
public class ProductStatusConverter implements AttributeConverter<Product.Status, String> {

    @Override
    public String convertToDatabaseColumn(Product.Status status) {
        return status == null ? null : status.getValue();
    }

    @Override
    public Product.Status convertToEntityAttribute(String dbValue) {
        return dbValue == null ? null : Product.Status.fromValue(dbValue);
    }
}
