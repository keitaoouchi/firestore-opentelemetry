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
use OpenTelemetry\Contrib\Instrumentation\Firestore\RpcSpans;

/**
 * Reads the configuration from environment variables.
 *
 * @implements EnvComponentLoader<InstrumentationConfiguration>
 */
final class FirestoreEnvLoader implements EnvComponentLoader
{
    public const RPC_SPANS = 'OTEL_PHP_INSTRUMENTATION_FIRESTORE_RPC_SPANS';
    public const RECORD_DOCUMENT_PATHS = 'OTEL_PHP_INSTRUMENTATION_FIRESTORE_RECORD_DOCUMENT_PATHS';
    public const PEER_SERVICE = 'OTEL_PHP_INSTRUMENTATION_FIRESTORE_PEER_SERVICE';

    #[\Override]
    public function load(EnvResolver $env, EnvComponentLoaderRegistry $registry, Context $context): InstrumentationConfiguration
    {
        $disabled = $env->list('OTEL_PHP_DISABLED_INSTRUMENTATIONS') ?? [];
        $rpcSpans = $env->enum(self::RPC_SPANS, array_column(RpcSpans::cases(), 'value'));

        return new FirestoreConfiguration(
            enabled: !in_array('all', $disabled, true) && !in_array(FirestoreInstrumentation::NAME, $disabled, true),
            rpcSpans: $rpcSpans !== null ? RpcSpans::from($rpcSpans) : RpcSpans::Span,
            recordDocumentPaths: $env->bool(self::RECORD_DOCUMENT_PATHS) ?? false,
            peerService: $env->string(self::PEER_SERVICE),
        );
    }

    #[\Override]
    public function name(): string
    {
        return FirestoreConfiguration::class;
    }
}
