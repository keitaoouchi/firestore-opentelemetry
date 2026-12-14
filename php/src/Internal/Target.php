<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use Google\Cloud\Firestore\CollectionReference;
use Google\Cloud\Firestore\DocumentReference;
use Google\Cloud\Firestore\FirestoreClient;
use Google\Cloud\Firestore\V1\Client\FirestoreClient as GapicClient;
use Google\Protobuf\Internal\Message;
use WeakMap;

/**
 * Where a call goes: the parts of the client settings every span carries.
 *
 * @internal
 */
final class Target
{
    public const DEFAULT_HOST = 'firestore.googleapis.com:443';

    private const DATABASE = '#projects/(?P<project>[^/]+)/databases/(?P<database>[^/]+)#';
    private const SCHEME = '#^[a-zA-Z][a-zA-Z0-9+.-]*:///*#';

    /** @var ?WeakMap<GapicClient, string> */
    private static ?WeakMap $hosts = null;

    public function __construct(
        public readonly ?string $project,
        public readonly ?string $database,
        public readonly ?string $host,
    ) {}

    /** Normalizes an endpoint to the host:port format used by gRPC channels. */
    public static function normalizeHost(?string $host): ?string
    {
        if ($host === null || $host === '') {
            return null;
        }
        if (str_starts_with(strtolower($host), 'unix:')) {
            return $host;
        }
        $stripped = (string) preg_replace(self::SCHEME, '', $host);
        $authority = preg_split('~[/?#]~', $stripped, 2);
        $cleaned = $authority !== false ? $authority[0] : $stripped;
        if ($cleaned === '') {
            return null;
        }
        if (str_contains($cleaned, '@')) {
            $cleaned = substr($cleaned, strrpos($cleaned, '@') + 1);
            if ($cleaned === '') {
                return null;
            }
        }
        if (str_starts_with($cleaned, '[')) {
            return preg_match('/^\[[^\]]+\]:\d+$/', $cleaned) === 1 ? $cleaned : "{$cleaned}:443";
        }
        if (substr_count($cleaned, ':') > 1) {
            return "[{$cleaned}]:443";
        }

        return str_contains($cleaned, ':') ? $cleaned : "{$cleaned}:443";
    }

    /** Remembers the endpoint a generated client was created with. */
    public static function rememberHost(GapicClient $client, string $host): void
    {
        $normalized = self::normalizeHost($host);
        if ($normalized === null) {
            return;
        }
        self::$hosts ??= new WeakMap();
        self::$hosts[$client] = $normalized;
    }

    public static function hostOf(?object $client): ?string
    {
        if (!$client instanceof GapicClient) {
            return null;
        }
        if (self::$hosts !== null && isset(self::$hosts[$client])) {
            return self::$hosts[$client];
        }
        $transport = Peek::property($client, 'transport');
        if (!is_object($transport)) {
            return null;
        }
        $hostname = Peek::property($transport, 'hostname');
        $normalized = is_string($hostname) ? self::normalizeHost($hostname) : null;
        if ($normalized !== null) {
            self::rememberHost($client, $normalized);
        }

        return $normalized;
    }

    /**
     * From a handwritten object: a client, reference, query, batch or transaction.
     */
    public static function of(object $object): self
    {
        $gapic = Peek::property($object, 'gapicClient');
        $host = is_object($gapic) ? self::hostOf($gapic) : null;
        if ($object instanceof FirestoreClient) {
            $project = Peek::property($object, 'projectId');
            $database = Peek::property($object, 'database');

            return new self(is_string($project) ? $project : null, is_string($database) ? $database : null, $host);
        }
        if ($object instanceof DocumentReference || $object instanceof CollectionReference) {
            if (preg_match(self::DATABASE, $object->name(), $m)) {
                return new self($m['project'], $m['database'], $host);
            }
        }
        // Queries name their parent; batches and transactions name their database.
        foreach (['parentName', 'database'] as $property) {
            $value = Peek::property($object, $property);
            if (is_string($value) && preg_match(self::DATABASE, $value, $m)) {
                return new self($m['project'], $m['database'], $host);
            }
        }

        return new self(null, null, $host);
    }

    /**
     * From a request of the generated client. Every Firestore request names
     * its database in database, parent or name.
     */
    public static function ofRequest(?Message $request, ?string $host): self
    {
        if ($request !== null) {
            foreach (['getDatabase', 'getParent', 'getName'] as $getter) {
                if (method_exists($request, $getter)) {
                    $value = $request->$getter();
                    if (is_string($value) && preg_match(self::DATABASE, $value, $m)) {
                        return new self($m['project'], $m['database'], $host);
                    }
                }
            }
        }

        return new self(null, null, $host);
    }
}
