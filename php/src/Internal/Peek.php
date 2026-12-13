<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use ReflectionClass;
use ReflectionProperty;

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
    /** @var array<class-string, array<string, ReflectionProperty|false>> */
    private static array $properties = [];

    public static function property(object $object, string $name): mixed
    {
        $className = $object::class;
        $property = self::$properties[$className][$name] ??= self::resolve($object, $name);

        return $property !== false && $property->isInitialized($object) ? $property->getValue($object) : null;
    }

    private static function resolve(object $object, string $name): ReflectionProperty|false
    {
        for ($class = new ReflectionClass($object); $class !== false; $class = $class->getParentClass()) {
            if ($class->hasProperty($name)) {
                $property = $class->getProperty($name);
                if ($property->getDeclaringClass()->getName() === $class->getName()) {
                    return $property;
                }
            }
        }

        return false;
    }
}
