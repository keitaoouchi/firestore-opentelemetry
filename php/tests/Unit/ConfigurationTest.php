<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\Unit;

use Nevay\SPI\ServiceLoader;
use OpenTelemetry\API\Configuration\ConfigEnv\EnvComponentLoader;
use OpenTelemetry\API\Configuration\Context;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\Instrumentation;
use OpenTelemetry\Contrib\Instrumentation\Firestore\Configuration\FirestoreEnvLoader;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreConfiguration;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreInstrumentation;
use OpenTelemetry\SDK\Common\Configuration\EnvComponentLoaderRegistry;
use OpenTelemetry\SDK\Common\Configuration\EnvResolver;
use PHPUnit\Framework\TestCase;

final class ConfigurationTest extends TestCase
{
    private const VARIABLES = [
        'OTEL_PHP_DISABLED_INSTRUMENTATIONS',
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
        self::assertFalse($config->recordDocumentPaths);
        self::assertNull($config->peerService);
    }

    public function test_environment_variables(): void
    {
        putenv(FirestoreEnvLoader::RECORD_DOCUMENT_PATHS . '=true');
        putenv(FirestoreEnvLoader::PEER_SERVICE . '=firestore-main');

        $config = $this->fromEnv();

        self::assertTrue($config->recordDocumentPaths);
        self::assertSame('firestore-main', $config->peerService);
    }

    public function test_empty_peer_service_is_normalized_to_null(): void
    {
        $config = new FirestoreConfiguration(peerService: '');

        self::assertNull($config->peerService);
    }

    public function test_disabled_by_name_or_all(): void
    {
        putenv('OTEL_PHP_DISABLED_INSTRUMENTATIONS=pdo,firestore');
        self::assertFalse($this->fromEnv()->enabled);

        putenv('OTEL_PHP_DISABLED_INSTRUMENTATIONS=all');
        self::assertFalse($this->fromEnv()->enabled);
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
