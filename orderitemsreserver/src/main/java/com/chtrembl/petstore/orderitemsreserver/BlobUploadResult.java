package com.chtrembl.petstore.orderitemsreserver;

/** What the upload returned: proof that the blob was written (eTag changes on every overwrite). */
public record BlobUploadResult(String container, String blobName, String eTag, String lastModified) {
}
