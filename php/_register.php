<?php

/**
 * Registers the instrumentation with the SDK's autoloader.
 *
 * Composer runs this file whenever vendor/autoload.php is loaded. The SDK
 * then registers every instrumentation it finds here, when
 * OTEL_PHP_AUTOLOAD_ENABLED=true. This file must only register SPI
 * components: the tbachert/spi plugin may prune it.
 */

declare(strict_types=1);

use Nevay\SPI\ServiceLoader;
use OpenTelemetry\API\Configuration\Config\ComponentProvider;
use OpenTelemetry\API\Configuration\ConfigEnv\EnvComponentLoader;
use OpenTelemetry\API\Instrumentation\AutoInstrumentation\Instrumentation;
use OpenTelemetry\Contrib\Instrumentation\Firestore\Configuration\FirestoreComponentProvider;
use OpenTelemetry\Contrib\Instrumentation\Firestore\Configuration\FirestoreEnvLoader;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreInstrumentation;

ServiceLoader::register(Instrumentation::class, FirestoreInstrumentation::class);
ServiceLoader::register(ComponentProvider::class, FirestoreComponentProvider::class);
ServiceLoader::register(EnvComponentLoader::class, FirestoreEnvLoader::class);
