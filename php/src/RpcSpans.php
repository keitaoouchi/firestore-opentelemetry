<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore;

/**
 * How RPCs are recorded.
 */
enum RpcSpans: string
{
    /** Each RPC attempt gets its own client span, a child of the operation span. */
    case Span = 'span';

    /** RPCs are recorded as events on the operation span, like the Node.js client. */
    case Event = 'event';
}
