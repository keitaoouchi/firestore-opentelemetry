<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore;

use OpenTelemetry\API\Instrumentation\AutoInstrumentation\InstrumentationConfiguration;

/**
 * Settings for the Firestore instrumentation.
 *
 * Read from environment variables (OTEL_PHP_INSTRUMENTATION_FIRESTORE_*) or
 * passed programmatically when registering the instrumentation.
 */
final class FirestoreConfiguration implements InstrumentationConfiguration
{
    /** Value for the peer.service attribute. */
    public readonly ?string $peerService;

    public function __construct(
        public readonly bool $enabled = true,
        /** Adds gcp.firestore.document_path. Off by default: paths often contain user IDs. */
        public readonly bool $recordDocumentPaths = false,
        ?string $peerService = null,
    ) {
        $this->peerService = ($peerService === null || $peerService === '') ? null : $peerService;
    }
}
