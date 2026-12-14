<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore;

use Composer\InstalledVersions;
use Nevay\SPI\ServiceProviderDependency\ExtensionDependency;
use OpenTelemetry\API\Configuration\ConfigProperties;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\Context;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\HookManagerInterface;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\Instrumentation;
use OpenTelemetry\Contrib\Instrumentation\Firestore\Internal\Hooks;
use OpenTelemetry\Contrib\Instrumentation\Firestore\Internal\Recorder;
use OpenTelemetry\SemConv\Version;

/**
 * Traces google/cloud-firestore: an operation span per public API call, and
 * an RPC span per request.
 *
 * The SDK registers this automatically (OTEL_PHP_AUTOLOAD_ENABLED=true).
 * Applications that build the SDK themselves can call register() directly.
 * Calling it again replaces the tracer provider and configuration; it never
 * records an operation twice.
 */
#[ExtensionDependency('opentelemetry', '^1.0')]
final class FirestoreInstrumentation implements Instrumentation
{
    public const NAME = 'firestore';
    public const SCOPE = 'io.opentelemetry.contrib.php.firestore';

    public function register(HookManagerInterface $hookManager, ConfigProperties $configuration, Context $context): void
    {
        $config = $configuration->get(FirestoreConfiguration::class) ?? new FirestoreConfiguration();
        if (!$config->enabled) {
            Hooks::uninstall();

            return;
        }

        $tracer = $context->tracerProvider->getTracer(
            self::SCOPE,
            self::version(),
            Version::VERSION_1_38_0->url(),
        );
        Hooks::install($hookManager, new Recorder($tracer, $config));
    }

    private static function version(): ?string
    {
        if (!class_exists(InstalledVersions::class) || !InstalledVersions::isInstalled('keitaoouchi/firestore-opentelemetry')) {
            return null;
        }

        return InstalledVersions::getPrettyVersion('keitaoouchi/firestore-opentelemetry');
    }
}
