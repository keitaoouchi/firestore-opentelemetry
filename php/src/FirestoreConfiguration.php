<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore;

use OpenTelemetry\API\Instrumentation\AutoInstrumentation\InstrumentationConfiguration;

/**
 * Settings for the Firestore instrumentation.
 *
 * Read from environment variables (OTEL_PHP_INSTRUMENTATION_FIRESTORE_*) or
 * from the SDK's configuration file (instrumentation/development.php.firestore).
 */
final class FirestoreConfiguration implements InstrumentationConfiguration
{
    public function __construct(
        public readonly bool $enabled = true,
        public readonly RpcSpans $rpcSpans = RpcSpans::Span,
        /** Adds gcp.firestore.document_path. Off by default: paths often contain user IDs. */
        public readonly bool $recordDocumentPaths = false,
        /** Value for the peer.service attribute. */
        public readonly ?string $peerService = null,
    ) {
    }
}
