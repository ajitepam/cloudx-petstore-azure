package com.chtrembl.petstore.orderitemsreserver;

import com.azure.core.util.BinaryData;
import com.azure.core.util.Context;
import com.azure.storage.blob.BlobClient;
import com.azure.storage.blob.BlobContainerClient;
import com.azure.storage.blob.BlobServiceClient;
import com.azure.storage.blob.BlobServiceClientBuilder;
import com.azure.storage.blob.models.BlobHttpHeaders;
import com.azure.storage.blob.models.BlockBlobItem;
import com.azure.storage.blob.options.BlobParallelUploadOptions;

/**
 * Module 6: Blob upload with the Azure Storage SDK for Java.
 * Settings (app settings / env vars):
 *   ORDER_RESERVATIONS_STORAGE   - storage account connection string (stored as a secret)
 *   ORDER_RESERVATIONS_CONTAINER - blob container name (default: order-reservations)
 * The client is created once and reused (clients are thread-safe and keep HTTP connections open).
 */
public final class BlobStorageService {

    private static volatile BlobStorageService instance;

    private final BlobContainerClient containerClient;

    private BlobStorageService() {
        String connectionString = System.getenv("ORDER_RESERVATIONS_STORAGE");
        if (connectionString == null || connectionString.isBlank()) {
            throw new IllegalStateException("App setting ORDER_RESERVATIONS_STORAGE is not set");
        }
        String containerName = System.getenv().getOrDefault("ORDER_RESERVATIONS_CONTAINER", "order-reservations");

        BlobServiceClient serviceClient = new BlobServiceClientBuilder()
                .connectionString(connectionString)
                .buildClient();
        this.containerClient = serviceClient.getBlobContainerClient(containerName);
    }

    public static BlobStorageService getInstance() {
        if (instance == null) {
            synchronized (BlobStorageService.class) {
                if (instance == null) {
                    instance = new BlobStorageService();
                }
            }
        }
        return instance;
    }

    /**
     * Uploads JSON as a block blob. No request conditions (no "If-None-Match: *"),
     * so an existing blob with the same name is OVERWRITTEN - one file per session.
     */
    public BlobUploadResult uploadJson(String blobName, String json) {
        BlobClient blobClient = containerClient.getBlobClient(blobName);

        BlobParallelUploadOptions options = new BlobParallelUploadOptions(BinaryData.fromString(json))
                .setHeaders(new BlobHttpHeaders().setContentType("application/json"));

        BlockBlobItem item = blobClient.uploadWithResponse(options, null, Context.NONE).getValue();

        return new BlobUploadResult(
                containerClient.getBlobContainerName(),
                blobName,
                item.getETag(),
                String.valueOf(item.getLastModified()));
    }
}
