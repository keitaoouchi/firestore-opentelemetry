<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\Unit;

use OpenTelemetry\Context\Context;
use OpenTelemetry\Contrib\Instrumentation\Firestore\FirestoreAttributes;
use OpenTelemetry\Tests\Contrib\Instrumentation\Firestore\TestCase;

final class FirestoreAttributesTest extends TestCase
{
    public function test_run_adds_attributes_to_every_firestore_span_inside(): void
    {
        $db = $this->client();

        $result = FirestoreAttributes::getCurrent()
            ->withAttribute('app.tenant_id', 't-1')
            ->run(static fn() => $db->document('cities/tokyo')->set(['n' => 1]));

        // @phpstan-ignore staticMethod.alreadyNarrowedType (checks at runtime that run() returns the callback's value)
        self::assertIsArray($result);
        foreach ($this->spans() as $span) {
            self::assertSame('t-1', $span->getAttributes()->get('app.tenant_id'), $span->getName());
        }
        self::assertSame([], FirestoreAttributes::getCurrent()->getAttributes(), 'run() restores the context');
    }

    public function test_activate_and_detach(): void
    {
        $scope = FirestoreAttributes::getCurrent()->withAttribute('app.job', 'nightly')->activate();

        try {
            $this->client()->collection('cities')->documents();
        } finally {
            $scope->detach();
        }

        self::assertSame('nightly', $this->span('Query.Get')->getAttributes()->get('app.job'));
        self::assertSame('nightly', $this->span('RunQuery')->getAttributes()->get('app.job'));
    }

    public function test_user_attributes_win(): void
    {
        FirestoreAttributes::getCurrent()
            ->withAttribute('db.collection.name', 'overridden')
            ->run(fn() => $this->client()->collection('cities')->documents());

        self::assertSame('overridden', $this->span('Query.Get')->getAttributes()->get('db.collection.name'));
    }

    public function test_values_are_immutable_and_live_in_a_context(): void
    {
        $empty = FirestoreAttributes::getCurrent();
        $one = $empty->withAttribute('a', 1);
        $two = $one->withAttribute('b', 2)->withAttribute('a', 3);

        self::assertSame([], $empty->getAttributes());
        self::assertSame(['a' => 1], $one->getAttributes());
        self::assertSame(['a' => 3, 'b' => 2], $two->getAttributes());
        self::assertSame(['b' => 2], $two->withoutAttribute('a')->getAttributes());
        self::assertSame('fallback', $one->getAttribute('missing', 'fallback'));

        $context = $two->storeInContext(Context::getCurrent());
        self::assertSame($two, FirestoreAttributes::fromContext($context));
        self::assertSame([], FirestoreAttributes::getCurrent()->getAttributes(), 'storeInContext() leaves the current context alone');
    }
}
