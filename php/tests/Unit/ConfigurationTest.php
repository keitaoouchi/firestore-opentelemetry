<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\Unit;

use Nevay\SPI\ServiceLoader;
use OpenTelemetry\API\Configuration\ConfigEnv\EnvComponentLoader;
use OpenTelemetry\API\Configuration\Context;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\Instrumentation;
use OpenTelemetry\Config\SDK\Configuration;
use OpenTelemetry\Contrib\Instrumentation\Firestore\Configuration\FirestoreEnvLoader;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreConfiguration;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreInstrumentation;
use OpenTelemetry\Contrib\Instrumentation\Firestore\RpcSpans;
use OpenTelemetry\SDK\Common\Configuration\EnvComponentLoaderRegistry;
use OpenTelemetry\SDK\Common\Configuration\EnvResolver;
use PHPUnit\Framework\TestCase;
use Symfony\Component\Config\Definition\Exception\InvalidConfigurationException;

final class ConfigurationTest extends TestCase
{
    private const VARIABLES = [
        'OTEL_PHP_DISABLED_INSTRUMENTATIONS',
        FirestoreEnvLoader::RPC_SPANS,
        FirestoreEnvLoader::RECORD_DOCUMENT_PATHS,
        FirestoreEnvLoader::PEER_SERVICE,
    ];

    protected function tearDown(): void
    {
        foreach (self::VARIABLES as $name) {
            putenv($name);
        }
    }

    public function test_defaults(): void
    {
        $config = $this->fromEnv();

        self::assertTrue($config->enabled);
        self::assertSame(RpcSpans::Span, $config->rpcSpans);
        self::assertFalse($config->recordDocumentPaths);
        self::assertNull($config->peerService);
    }

    public function test_environment_variables(): void
    {
        putenv(FirestoreEnvLoader::RPC_SPANS . '=event');
        putenv(FirestoreEnvLoader::RECORD_DOCUMENT_PATHS . '=true');
        putenv(FirestoreEnvLoader::PEER_SERVICE . '=firestore-main');

        $config = $this->fromEnv();

        self::assertSame(RpcSpans::Event, $config->rpcSpans);
        self::assertTrue($config->recordDocumentPaths);
        self::assertSame('firestore-main', $config->peerService);
    }

    public function test_disabled_by_name_or_all(): void
    {
        putenv('OTEL_PHP_DISABLED_INSTRUMENTATIONS=pdo,firestore');
        self::assertFalse($this->fromEnv()->enabled);

        putenv('OTEL_PHP_DISABLED_INSTRUMENTATIONS=all');
        self::assertFalse($this->fromEnv()->enabled);
    }

    public function test_configuration_file(): void
    {
        $config = Configuration::parseFile(__DIR__ . '/fixtures/otel.yaml')
            ->getInstrumentationConfig()
            ->get(FirestoreConfiguration::class);

        self::assertInstanceOf(FirestoreConfiguration::class, $config);
        self::assertTrue($config->enabled);
        self::assertSame(RpcSpans::Event, $config->rpcSpans);
        self::assertTrue($config->recordDocumentPaths);
        self::assertSame('firestore-main', $config->peerService);
    }

    public function test_configuration_file_can_disable(): void
    {
        $config = Configuration::parseFile(__DIR__ . '/fixtures/otel-disabled.yaml')
            ->getInstrumentationConfig()
            ->get(FirestoreConfiguration::class);

        self::assertInstanceOf(FirestoreConfiguration::class, $config);
        self::assertFalse($config->enabled);
    }

    public function test_configuration_file_normalizes_empty_peer_service_and_rejects_non_string(): void
    {
        $emptyFile = sys_get_temp_dir() . '/otel-' . uniqid('', true) . '.yaml';
        $invalidFile = sys_get_temp_dir() . '/otel-' . uniqid('', true) . '.yaml';

        try {
            file_put_contents($emptyFile, "file_format: '1.0'\ninstrumentation/development:\n  php:\n    firestore:\n      peer_service: ''\n");
            $config = Configuration::parseFile($emptyFile)
                ->getInstrumentationConfig()
                ->get(FirestoreConfiguration::class);
            self::assertInstanceOf(FirestoreConfiguration::class, $config);
            self::assertNull($config->peerService);

            file_put_contents($invalidFile, "file_format: '1.0'\ninstrumentation/development:\n  php:\n    firestore:\n      peer_service: 123\n");
            $this->expectException(InvalidConfigurationException::class);
            $this->expectExceptionMessage('peer_service must be a string or null.');
            Configuration::parseFile($invalidFile)->getInstrumentationConfig();
        } finally {
            @unlink($emptyFile);
            @unlink($invalidFile);
        }
    }

    public function test_the_sdk_finds_the_instrumentation_and_its_env_loader(): void
    {
        self::assertContains(FirestoreInstrumentation::class, self::providers(Instrumentation::class));
        self::assertContains(FirestoreEnvLoader::class, self::providers(EnvComponentLoader::class));
    }

    /**
     * The classes the SPI service loader registers for a service interface.
     *
     * @param class-string $service
     * @return list<class-string>
     */
    private static function providers(string $service): array
    {
        return array_map(static fn(object $o) => $o::class, iterator_to_array(ServiceLoader::load($service), false));
    }

    private function fromEnv(): FirestoreConfiguration
    {
        $config = (new FirestoreEnvLoader())->load(new EnvResolver(), new EnvComponentLoaderRegistry(), new Context());
        self::assertInstanceOf(FirestoreConfiguration::class, $config);

        return $config;
    }
}
