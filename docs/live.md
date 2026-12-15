# Realtime `live()` Subscriptions & LiveHub

Subscribe reactive UI state to server-pushed updates with `live()`—zero WebSocket boilerplate, zero hand-written JS, and scalable polling/SSE built into `runtime/live.js`.

## Subscribing in `.lynp` Components

```perl
# Explicit channel name
sub OrderBoard() {
    my $orders = live('orders', list_orders());
    return <ul>{map { <li>{$_->{title}}</li> } @{$orders}}</ul>;
}

# Parameterized channel (e.g. per-project or per-job progress)
sub ProjectBoard($project_id = 1) {
    my $tasks = live("project:$project_id", list_project_tasks($project_id));
    return <div>{scalar(@{$tasks})} tasks</div>;
}

# Single-argument form (channel inferred automatically from RPC name)
sub LiveFeed() {
    my $items = live(list_feed());
    return <div>{scalar(@{$items})} events</div>;
}
```

## Publishing Updates from the Server

Call `live_notify` from any server RPC, HTTP endpoint, `Lyn::Db::Model` (`live_channel`), or background `Lyn::Queue` job:

```perl
live_notify('orders', { action => 'created', id => $order->{id} });
live_notify("project:$project_id", { action => 'moved' });
```

## Built-In Scalability Architecture

- **Single multiplexed cursor poll**: Multiple `live()` islands on one page share ONE request to `GET /_lyn/live?channels=orders,jobs&cursor=N`.
- **ETag / `304 Not Modified`**: Unchanged polls return empty `304` responses with minimal CPU/bandwidth.
- **Adaptive backoff + ±15% jitter**: Automatically steps `1.5s → 3s → 5s → 10s` when idle and resets instantly on activity or tab focus.
- **Cross-tab `BroadcastChannel`**: Sibling browser tabs share event batches without redundant polling.
- **Server-Sent Events (`SSE`)**: Request `GET /_lyn/live?stream=1&channels=orders` or `Accept: text/event-stream` for push streaming.

## Channel Authorization

Restrict allowed channels in `bootstrap.pl`:

```perl
Lyn::Runtime::LiveHub->global->allow('orders', 'tasks', 'project:*', 'job:*', 'jobs');
```
