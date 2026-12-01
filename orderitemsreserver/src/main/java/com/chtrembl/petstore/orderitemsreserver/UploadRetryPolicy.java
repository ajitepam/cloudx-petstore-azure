package com.chtrembl.petstore.orderitemsreserver;

import java.time.Duration;
import java.util.logging.Logger;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Module 9: retry policy for the Blob Storage upload.
 * 1 first try + up to MAX_RETRIES (default 3) retries, with exponential backoff (2 s, 4 s, 8 s).
 * It wraps the whole step (build the JSON + upload), so it covers storage errors AND processing exceptions.
 * If the last attempt also fails it throws UploadFailedException: the Functions host then abandons the
 * Service Bus message, and because the queue has maxDeliveryCount = 1 the message goes to the dead-letter queue.
 *
 * Settings (app settings / env vars):
 *   UPLOAD_MAX_RETRIES      - number of retries after the first try (default 3)
 *   UPLOAD_RETRY_DELAY_MS   - delay before the first retry; doubles every retry (default 2000)
 */
public final class UploadRetryPolicy {

    /** One attempt of the work; may throw any exception. */
    @FunctionalInterface
    public interface Attempt<T> {
        T run() throws Exception;
    }

    /** Thrown when all attempts failed. */
    public static final class UploadFailedException extends RuntimeException {
        public UploadFailedException(String message, Throwable cause) {
            super(message, cause);
        }
    }

    // e.g. <Error><Code>ContainerNotFound</Code> inside a BlobStorageException message
    private static final Pattern XML_ERROR_CODE = Pattern.compile("<Code>([^<]+)</Code>");

    private final int maxRetries;
    private final Duration initialDelay;

    public UploadRetryPolicy(int maxRetries, Duration initialDelay) {
        this.maxRetries = Math.max(0, maxRetries);
        this.initialDelay = initialDelay;
    }

    public static UploadRetryPolicy fromEnvironment() {
        int retries = intEnv("UPLOAD_MAX_RETRIES", 3);
        long delayMs = intEnv("UPLOAD_RETRY_DELAY_MS", 2000);
        return new UploadRetryPolicy(retries, Duration.ofMillis(delayMs));
    }

    public <T> T execute(String operation, Attempt<T> attempt, Logger log) {
        int totalAttempts = maxRetries + 1;
        Exception lastError = null;

        for (int i = 1; i <= totalAttempts; i++) {
            try {
                T result = attempt.run();
                if (i > 1) {
                    log.info(String.format("RetryPolicy: %s succeeded on attempt %d/%d", operation, i, totalAttempts));
                }
                return result;
            } catch (Exception e) {
                lastError = e;
                if (i == totalAttempts) {
                    log.severe(String.format("RetryPolicy: %s failed on attempt %d/%d (no retries left): %s",
                            operation, i, totalAttempts, shortMessage(e)));
                    break;
                }
                long delayMs = initialDelay.toMillis() * (1L << (i - 1));   // 2 s, 4 s, 8 s ...
                log.warning(String.format("RetryPolicy: %s failed on attempt %d/%d: %s - retry %d/%d in %d ms",
                        operation, i, totalAttempts, shortMessage(e), i, maxRetries, delayMs));
                sleep(delayMs);
            }
        }
        throw new UploadFailedException(String.format("%s failed after %d attempts (1 try + %d retries)",
                operation, totalAttempts, maxRetries), lastError);
    }

    private static void sleep(long ms) {
        try {
            Thread.sleep(ms);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new UploadFailedException("Retry wait was interrupted", e);
        }
    }

    /**
     * Storage SDK messages are long, multi-line and contain the raw XML error body.
     * Keep "Status code 404, ContainerNotFound" style text: first line + the <Code> value if present.
     */
    private static String shortMessage(Exception e) {
        String msg = String.valueOf(e.getMessage());
        Matcher code = XML_ERROR_CODE.matcher(msg);
        if (code.find()) {
            int comma = msg.indexOf(',');
            String status = comma > 0 ? msg.substring(0, comma) : "Storage error";
            return e.getClass().getSimpleName() + ": " + status.trim() + ", " + code.group(1);
        }
        int newline = msg.indexOf('\n');
        if (newline >= 0) {
            msg = msg.substring(0, newline);
        }
        if (msg.length() > 200) {
            msg = msg.substring(0, 200) + "...";
        }
        return e.getClass().getSimpleName() + ": " + msg.trim();
    }

    private static int intEnv(String name, int defaultValue) {
        String value = System.getenv(name);
        if (value == null || value.isBlank()) {
            return defaultValue;
        }
        try {
            return Integer.parseInt(value.trim());
        } catch (NumberFormatException e) {
            return defaultValue;
        }
    }
}
