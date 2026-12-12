<?php

declare(strict_types=1);

namespace OpenTelemetry\Contrib\Instrumentation\Firestore\Internal;

use Google\Cloud\Firestore\FirestoreClient;
use Google\Cloud\Firestore\V1\Client\FirestoreClient as GapicClient;
use Google\Protobuf\Internal\Message;
use WeakMap;

/**
 * Where a call goes: the project, database and host every span carries.
 *
 * @internal
 */
final class Target
{
    public const DEFAULT_HOST = 'firestore.googleapis.com:443';

    private const DATABASE = '~projects/(?<project>[^/]+)/databases/(?<database>[^/]+)~';

    /** @var ?WeakMap<GapicClient, string> */
    private static ?WeakMap $hosts = null;

    public function __construct(
        public readonly ?string $project,
        public readonly ?string $database,
        public readonly ?string $host,
    ) {
    }

    /** Remembers the endpoint a generated client was created with. */
    public static function rememberHost(GapicClient $client, string $host): void
    {
        self::$hosts ??= new WeakMap();
        self::$hosts[$client] = $host;
    }

    public static function hostOf(?object $client): ?string
    {
        return $client instanceof GapicClient ? (self::$hosts[$client] ?? null) : null;
    }

    /**
     * From a handwritten object: a client, reference, query, batch or transaction.
     */
    public static function of(object $object): self
    {
        $host = self::hostOf(Peek::property($object, 'gapicClient'));
        if ($object instanceof FirestoreClient) {
            $project = Peek::property($object, 'projectId');
            $database = Peek::property($object, 'database');

            return new self(is_string($project) ? $project : null, is_string($database) ? $database : null, $host);
        }
        // References name themselves; queries name their parent; batches and transactions their database.
        foreach (['name', 'parentName', 'database'] as $property) {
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
        foreach (['getDatabase', 'getParent', 'getName'] as $getter) {
            if ($request !== null && method_exists($request, $getter)) {
                $value = $request->$getter();
                if (is_string($value) && preg_match(self::DATABASE, $value, $m)) {
                    return new self($m['project'], $m['database'], $host);
                }
            }
        }

        return new self(null, null, $host);
    }
}
