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

## Several Processes

```perl
# app/boot.pl: the web process, `lynp queue:work`, `lynp schedule:run` and every Starman worker
Lyn::Runtime::LiveHub->global->use_directory('storage/live');
```

Events go to `storage/live/events.log` (numbered under a lock, mode 0600), and every process's `/_lyn/live` reads the ones it hasn't seen. Without it, a page only gets the events of the process that serves it; one host only (no Redis or Mercure transport yet).

An event's id is the time in milliseconds, or one more than the last id if that is higher. So ids keep growing when the server restarts, and an open page hears the next event.

## Seeing the Events

[Lyn Studio](studio-lsp-testing.md#activity) → **Activity → Live Hub** lists the channels and the last 50 events, and sends one to try a page. With `use_directory` it shows those of every process.

## Built-In Scalability Architecture

- **Single multiplexed cursor poll**: Multiple `live()` islands on one page share ONE request to `GET /_lyn/live?channels=orders,jobs&cursor=N`.
- **ETag / `304 Not Modified`**: Unchanged polls return empty `304` responses with minimal CPU/bandwidth.
- **Adaptive backoff + ±15% jitter**: Automatically steps `1.5s → 3s → 5s → 10s` when idle and resets instantly on activity or tab focus.
- **Cross-tab `BroadcastChannel`**: Sibling browser tabs share event batches without redundant polling.
- **Server-Sent Events (`SSE`)**: Request `GET /_lyn/live?stream=1&channels=orders` or `Accept: text/event-stream` for push streaming.

## Channel Authorization

Channels are **deny-by-default**. `/_lyn/live` serves a channel only when one of these holds (first match wins):

1. **An `authorize()` callback** approves it for the current user:
   ```perl
   Lyn::Runtime::LiveHub->global->authorize('project:*', sub ($user, $channel, $req) {
       my ($id) = $channel =~ /\Aproject:(\d+)\z/;
       return $user && Project->find($id) && Project->find($id)->{owner_id} == $user->{id};
   });
   ```
2. **A signed grant** covers it. When a page renders `live('orders', …)`, the server signs exactly that channel list (with `LYN_APP_SECRET`) into the island state, and `live.js` sends it back on every poll. Anything a user could render, they can follow, and nothing else. The grant counts for that user only, and while they may still open the page it came from: after a sign-out, or when they lose the page's `auth()` or `permission()`, polling answers 403. Checks made in the page's own code aren't repeated; use `authorize()` for those. You don't have to configure this. (Islands embedded in Mojolicious or Dancer2 get a grant that isn't tied to a user.)
3. **It is public**, through `allow()`. Use this for channels anyone may read, including clients that poll `/_lyn/live` by hand:
   ```perl
   Lyn::Runtime::LiveHub->global->allow('news', 'status:*');
   ```

`->allow_all(1)` restores the old open behavior. Use it only for fully public data. A poll that names no channel returns no events.
