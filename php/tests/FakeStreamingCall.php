<?php

declare(strict_types=1);

namespace OpenTelemetry\Tests\Contrib\Instrumentation\Firestore;

use Google\ApiCore\ApiException;
use Google\ApiCore\ServerStreamingCallInterface;
use Google\Protobuf\Internal\Message;
use Google\Rpc\Code;
use stdClass;

/**
 * A finished server stream: its responses, then an OK status or an error.
 */
final class FakeStreamingCall implements ServerStreamingCallInterface
{
    /**
     * @param list<Message>|ApiException $responses
     */
    public function __construct(private readonly array|ApiException $responses)
    {
    }

    public function start($data, array $metadata = [], array $options = [])
    {
    }

    public function responses()
    {
        yield from $this->responses instanceof ApiException ? [] : $this->responses;
    }

    public function getStatus()
    {
        $status = new stdClass();
        $status->code = $this->responses instanceof ApiException ? $this->responses->getCode() : Code::OK;
        $status->details = $this->responses instanceof ApiException ? $this->responses->getBasicMessage() : '';
        $status->metadata = [];

        return $status;
    }

    public function getMetadata()
    {
        return [];
    }

    public function getTrailingMetadata()
    {
        return [];
    }

    public function getPeer()
    {
        return 'fake';
    }

    public function cancel()
    {
    }

    public function setCallCredentials($call_credentials)
    {
    }
}
