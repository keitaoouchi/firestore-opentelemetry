<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

/**
 * How an operation's span lines up with the method call.
 *
 * @internal
 */
enum Shape
{
    /** The span covers the call. */
    case Call;

    /** The method returns an ItemIterator; the span covers its iteration, when the RPCs run. */
    case Lazy;

    /** FirestoreClient::runTransaction: the span covers every attempt. */
    case Transaction;
}
