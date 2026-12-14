<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore;

use Closure;
use InvalidArgumentException;
use OpenTelemetry\Context\Context;
use OpenTelemetry\Context\ContextInterface;
use OpenTelemetry\Context\ContextKeyInterface;
use OpenTelemetry\Context\ImplicitContextKeyedInterface;
use OpenTelemetry\Context\ScopeInterface;

/**
 * Attributes added to every Firestore span started while they are in the context.
 *
 * Moves in and out of the context like OpenTelemetry's Baggage
 * (getCurrent, fromContext, storeInContext, activate), and reads and
 * writes attributes like a PSR-7 ServerRequestInterface
 * (getAttribute, getAttributes, withAttribute, withoutAttribute).
 * Instances are immutable: the with* methods return a new instance.
 *
 *     FirestoreAttributes::getCurrent()
 *         ->withAttribute('app.tenant_id', $tenantId)
 *         ->run(fn () => $doc->snapshot());
 *
 * These attributes take precedence over the ones the instrumentation sets.
 */
final class FirestoreAttributes implements ImplicitContextKeyedInterface
{
    /**
     * @param array<non-empty-string, bool|int|float|string|array<mixed>|null> $attributes
     */
    private function __construct(private readonly array $attributes) {}

    public static function getEmpty(): self
    {
        static $empty;

        return $empty ??= new self([]);
    }

    /** The attributes in the current context. */
    public static function getCurrent(): self
    {
        return self::fromContext(Context::getCurrent());
    }

    public static function fromContext(ContextInterface $context): self
    {
        return $context->get(self::contextKey()) ?? self::getEmpty();
    }

    public function getAttribute(string $name, mixed $default = null): mixed
    {
        return array_key_exists($name, $this->attributes) ? $this->attributes[$name] : $default;
    }

    /**
     * @return array<non-empty-string, bool|int|float|string|array<mixed>|null>
     */
    public function getAttributes(): array
    {
        return $this->attributes;
    }

    /**
     * @param non-empty-string $name
     * @param bool|int|float|string|array<mixed>|null $value
     */
    public function withAttribute(string $name, bool|int|float|string|array|null $value): self
    {
        // @phpstan-ignore identical.alwaysFalse (runtime guard for untyped callers)
        if ($name === '') {
            throw new InvalidArgumentException('Attribute name must not be empty.');
        }

        return new self([$name => $value] + $this->attributes);
    }

    public function withoutAttribute(string $name): self
    {
        $attributes = $this->attributes;
        unset($attributes[$name]);

        return new self($attributes);
    }

    public function storeInContext(ContextInterface $context): ContextInterface
    {
        return $context->with(self::contextKey(), $this);
    }

    /**
     * Makes these attributes current. Call detach() on the returned scope,
     * in a finally block, to restore the previous context.
     */
    public function activate(): ScopeInterface
    {
        return Context::storage()->attach($this->storeInContext(Context::getCurrent()));
    }

    /**
     * Runs $closure with these attributes current, and returns its result.
     *
     * The closure form of activate(), like OpenTelemetry\API\Trace\trace() for spans.
     *
     * @template R
     * @param Closure(): R $closure
     * @return R
     */
    public function run(Closure $closure): mixed
    {
        $scope = $this->activate();

        try {
            return $closure();
        } finally {
            $scope->detach();
        }
    }

    /**
     * @return ContextKeyInterface<self>
     */
    private static function contextKey(): ContextKeyInterface
    {
        static $key;

        return $key ??= Context::createKey(self::class);
    }
}
