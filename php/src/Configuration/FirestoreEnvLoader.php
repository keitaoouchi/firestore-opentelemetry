<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Configuration;

use OpenTelemetry\API\Configuration\ConfigEnv\EnvComponentLoader;
use OpenTelemetry\API\Configuration\ConfigEnv\EnvComponentLoaderRegistry;
use OpenTelemetry\API\Configuration\ConfigEnv\EnvResolver;
use OpenTelemetry\API\Configuration\Context;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\InstrumentationConfiguration;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreConfiguration;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreInstrumentation;

/**
 * Reads the configuration from environment variables.
 *
 * @implements EnvComponentLoader<InstrumentationConfiguration>
 */
final class FirestoreEnvLoader implements EnvComponentLoader
{
    public const RECORD_DOCUMENT_PATHS = 'OTEL_PHP_INSTRUMENTATION_FIRESTORE_RECORD_DOCUMENT_PATHS';
    public const PEER_SERVICE = 'OTEL_PHP_INSTRUMENTATION_FIRESTORE_PEER_SERVICE';

    public function load(EnvResolver $env, EnvComponentLoaderRegistry $registry, Context $context): InstrumentationConfiguration
    {
        $disabled = $env->list('OTEL_PHP_DISABLED_INSTRUMENTATIONS') ?? [];

        return new FirestoreConfiguration(
            enabled: !in_array('all', $disabled, true) && !in_array(FirestoreInstrumentation::NAME, $disabled, true),
            recordDocumentPaths: $env->bool(self::RECORD_DOCUMENT_PATHS) ?? false,
            peerService: $env->string(self::PEER_SERVICE),
        );
    }

    public function name(): string
    {
        return FirestoreConfiguration::class;
    }
}
