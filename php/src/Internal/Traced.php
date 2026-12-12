<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

/**
 * A method that gets an operation span.
 *
 * @internal
 */
final class Traced
{
    /**
     * @param class-string $class
     * @param non-empty-string $method
     * @param non-empty-string $name Span name, shared with the Java and Node.js clients.
     * @param ?non-empty-string $inTransaction Span name when the options carry a transaction.
     * @param int $options Position of the $options parameter that may carry 'transaction'.
     * @param bool $docCount Record gcp.firestore.doc_count from the result.
     */
    public function __construct(
        public readonly string $class,
        public readonly string $method,
        public readonly string $name,
        public readonly Shape $shape = Shape::Call,
        public readonly ?string $inTransaction = null,
        public readonly int $options = 0,
        public readonly bool $docCount = false,
    ) {
    }

    /**
     * @param array<mixed> $params
     * @return non-empty-string
     */
    public function spanName(array $params): string
    {
        if ($this->inTransaction !== null && !empty($params[$this->options]['transaction'] ?? null)) {
            return $this->inTransaction;
        }

        return $this->name;
    }
}
