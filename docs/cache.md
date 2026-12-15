# Cache & Zero-Dep Redis Driver

`Lyn::Cache` offers a clean caching API backed by **MemoryStore**, **FileStore**, or a **pure-Perl `IO::Socket::INET` RESP2 `RedisStore`** — with zero CPAN Redis dependencies.

## Basic Operations

```perl
# Store for 5 minutes (300 seconds)
Lyn::Cache->put('stats:home', { users => 420 }, ttl => 300);

# Fetch
my $stats = Lyn::Cache->get('stats:home');

# Cache-aside `remember`
my $posts = Lyn::Cache->remember('posts:latest', sub {
    return Lyn::Db->table('posts')->order_by('id', 'DESC')->limit(10)->get;
}, ttl => 60);

# Atomic counter
my $hits = Lyn::Cache->increment('hits:/pricing', 1, ttl => 3600);

# Invalidate
Lyn::Cache->forget('stats:home');
Lyn::Cache->flush;
```

## Choosing a Cache Driver

### 1. In-Memory Store (Default)

```perl
Lyn::Cache->use_store(Lyn::Cache::MemoryStore->new);
```

### 2. File Store (Multi-Worker Safe on Starman/Gazelle)

Persists JSON cache entries with SHA-1 filenames and TTL expiration:

```perl
Lyn::Cache->use_store(Lyn::Cache::FileStore->new('tmp/lyn-cache'));
```

### 3. Pure-Perl RESP2 Redis Store (Zero CPAN Deps)

Connect directly to Redis, Valkey, or KeyDB over core `IO::Socket::INET`:

```perl
Lyn::Cache->use_store(Lyn::Cache::RedisStore->new(
    host     => Lyn::Env->get('REDIS_HOST', '127.0.0.1'),
    port     => Lyn::Env->int('REDIS_PORT', 6379),
    password => Lyn::Env->get('REDIS_PASSWORD'),
    prefix   => 'myapp:',
));
```

Run raw Redis commands directly with `$store->command('PING')` or `$store->command('PUBLISH', 'events', $json)`.
