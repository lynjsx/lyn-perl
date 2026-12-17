# Live Updates, Server RPCs & File Uploads

## Server Functions (Auto-Awaited RPCs)

Any lowercase `sub` defined in a `.lynp` file that is called inside an event handler automatically becomes a server RPC at `POST /_lyn/rpc`. The handler may be in another `.lynp` file (a page calling a sub of `ui/api/tasks.lynp`); `lynp check` reports a call of a sub that no file has:

```perl
sub move_task($id, $col) {
    validate({ col => $col }, { col => 'required|in:todo,doing,done' });
    my $tasks = TaskBoard::Store->move($id, $col);
    live_notify('tasks', { id => $id, col => $col });
    return $tasks;
}
```

Call it in an event handler as plain synchronous Perl — no `fetch()`, no `async`, no `await`:

```perl
<button onClick={sub { $tasks = move_task($t->{id}, 'done'); }}>
    Complete
</button>
```

### Error Handling (`eval { ... }; if ($@) { ... }`)

Server validation errors (`validate(...)` -> HTTP 422) or `die` messages propagate into Perl's native `eval` / `$@` inside browser handlers:

```perl
<button onClick={sub {
    eval {
        $tasks = create_task($title);
        $title = '';
    };
    if ($@) {
        $err_msg = $@;
    }
}}>Create</button>
```

### Auth & Rate Limiting Guards

Protect any server RPC or endpoint with declarative annotations:

```perl
auth('admin');
rate_limit(max => 30, per => 60);
sub purge_archive() {
    return { purged => 1 };
}
```

Set a custom authorization callback on `$app->project->server_registry->set_auth_check(sub ($user, $ability, $req) { ... })`.

## Realtime `live()` Subscriptions

Subscribe component state to server-pushed updates with `live()`:

```perl
# Explicit channel name
my $tasks = live('tasks', list_tasks());

# Single-arg form (auto-infers channel 'list_tasks')
my $tasks = live(list_tasks());
```

Whenever any server RPC, background job, or endpoint calls:

```perl
live_notify('tasks', { action => 'move' });
```

every open tab automatically refreshes `$tasks` via:
- Multiplexed cursor polling on `GET /_lyn/live?channels=tasks&cursor=N` with **ETag / `304 Not Modified`**
- Adaptive backoff + jitter when idle
- Cross-tab **`BroadcastChannel`** deduplication
- Optional **Server-Sent Events** (`GET /_lyn/live?stream=1&channels=tasks`)

Channels a page renders are authorized automatically through signed grants. Mark channels as public, or add per-user checks, in `bootstrap.pl`:

```perl
Lyn::Runtime::LiveHub->global->allow('news');                                   # public
Lyn::Runtime::LiveHub->global->authorize('project:*', sub ($user, $ch, $req) { ... }); # per user
```

See [Channel Authorization](live.md#channel-authorization).

## 6-Slot `call()` & File Uploads with Progress

`call()` wraps external HTTP endpoints, multipart uploads, or server callbacks with reactive `$data`, `$status`, `$error`, `$loading`, `$run`, and live 0–100% `$progress`:

```perl
my ($up_data, $up_status, $up_err, $up_loading, $upload, $progress) =
    call('/api/upload', method => 'POST', lazy => 1);

return (
    <div>
        <input type="file" onChange={sub ($e) {
            my $f = $e->target->files->[0];
            $upload->($f) if defined($f);
        }} />
        <div style={"width: $progress%"}></div>
        <p>{$up_status} ({$progress}%)</p>
    </div>
);
```

Handle the multipart upload cleanly in Perl with `$req->file('file')` (`Lyn::Http::UploadedFile`):

```perl
route('/api/upload', methods => ['POST']);
sub api_upload($req) {
    my $file = $req->file('file');
    return Lyn::Http::Response->json({ error => 'No file' }, status => 400)
        unless $file;
    $file->save_to('/tmp/uploads/' . $file->safe_store_name);   # mode 0600; pass mode => 0644 if needed
    return { filename => $file->filename, size => $file->size };
}
```
