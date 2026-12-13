<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Configuration;

use OpenTelemetry\API\Configuration\Config\ComponentProvider;
use OpenTelemetry\API\Configuration\Config\ComponentProviderRegistry;
use OpenTelemetry\API\Configuration\Context;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\InstrumentationConfiguration;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreConfiguration;
use OpenTelemetry\Contrib\Instrumentation\Firestore\RpcSpans;
use Symfony\Component\Config\Definition\Builder\ArrayNodeDefinition;
use Symfony\Component\Config\Definition\Builder\NodeBuilder;

/**
 * Reads the configuration from the SDK's configuration file:
 *
 *     instrumentation/development:
 *       php:
 *         firestore:
 *           rpc_spans: event
 *
 * @implements ComponentProvider<InstrumentationConfiguration>
 */
final class FirestoreComponentProvider implements ComponentProvider
{
    /**
     * @param array{
     *     enabled: bool,
     *     rpc_spans: 'span'|'event',
     *     record_document_paths: bool,
     *     peer_service: ?string,
     * } $properties
     */
    #[\Override]
    public function createPlugin(array $properties, Context $context): InstrumentationConfiguration
    {
        return new FirestoreConfiguration(
            enabled: $properties['enabled'],
            rpcSpans: RpcSpans::from($properties['rpc_spans']),
            recordDocumentPaths: $properties['record_document_paths'],
            peerService: $properties['peer_service'],
        );
    }

    #[\Override]
    public function getConfig(ComponentProviderRegistry $registry, NodeBuilder $builder): ArrayNodeDefinition
    {
        $node = $builder->arrayNode('firestore');
        $node
            ->canBeDisabled()
            ->children()
                ->enumNode('rpc_spans')->values(array_column(RpcSpans::cases(), 'value'))->defaultValue(RpcSpans::Span->value)->end()
                ->booleanNode('record_document_paths')->defaultFalse()->end()
                ->scalarNode('peer_service')
                    ->defaultNull()
                    ->beforeNormalization()
                        ->ifTrue(static fn(mixed $value): bool => $value === '')
                        ->then(static fn(): mixed => null)
                    ->end()
                    ->validate()
                        ->ifTrue(static fn(mixed $value): bool => $value !== null && !is_string($value))
                        ->thenInvalid('peer_service must be a string or null.')
                    ->end()
                ->end()
            ->end();

        return $node;
    }
}
