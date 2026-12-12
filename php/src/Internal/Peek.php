<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use ReflectionClass;

/**
 * Reads private properties of Firestore objects.
 *
 * The library keeps the database name and the generated client in private
 * properties. The contract tests check that the ones read here still exist.
 *
 * @internal
 */
final class Peek
{
    public static function property(object $object, string $name): mixed
    {
        for ($class = new ReflectionClass($object); $class !== false; $class = $class->getParentClass()) {
            if ($class->hasProperty($name)) {
                $property = $class->getProperty($name);
                if ($property->getDeclaringClass()->getName() === $class->getName()) {
                    return $property->isInitialized($object) ? $property->getValue($object) : null;
                }
            }
        }

        return null;
    }
}
