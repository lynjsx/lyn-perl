# Live Updates, Server RPCs & File Uploads

## Server Functions (Auto-Awaited RPCs)

Any lowercase `sub` defined in a `.lynp` file that is called inside an event handler automatically becomes a server RPC at `POST /_lyn/rpc`. The handler may be in another `.lynp` file (a page calling a sub of `ui/api/tasks.lynp`); `lynp check` reports a call of a sub that no file has. A sub no browser code calls is not an RPC (`404`), and two server functions with one name are a compile error:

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

```perl
eval { save_note($text); };
$msg = $@ if $@;            # postfix form
my $err = $@;               # '' when the eval succeeded
```

```perl
eval { save_contact($draft); };
if ($@) {
    $status = $@->{status};                 # 422, or the status of a Lyn::RpcError / Lyn::HttpError
    $errors = $@->{data}{errors};           # validate()'s errors by field, or the error's data
    $msg    = "Could not save: $@";         # the message
}
```

`$@` is the error of the last `eval` before it in the same block; reading it with no `eval` before it is a compile error. `$@->status` and `$@->data` work too.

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

## 8-Slot `call()` & File Uploads with Progress

`call()` wraps external HTTP endpoints, multipart uploads, or server callbacks with reactive `$data`, `$status`, `$error`, `$loading`, `$run`, live 0–100% `$progress`, the error's data `$err_data` and the HTTP status `$code`. The slots are positional: bind the ones you use, and leave out the ones at the end you don't (or write `undef` for one in between).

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

### Field errors and the status code (`$err_data`, `$code`)

The 7th slot is what the server said beyond the message when the call failed. For a `validate()` failure (HTTP 422),
from an endpoint or from a server function called in a `call(sub { ... })`, it is `{ errors => { field => message } }`,
so a form can show each message next to its field. It is `undef` when the server sent nothing more, and it goes back to
`undef` each time the call starts.

The 8th slot is the HTTP status of the last response: `200`, `201`... on success, `422`, `403`, `500`... on a failure
(the server function's status, for a callback that calls one). It is `0` while the first call is loading, before any
response, and after a network error. A callback that returns anything other than a response (a server function's
result, a value) counts as `200`. A response that comes back after a newer call started, or after the call was
aborted, changes nothing.

```perl
sub ContactForm() {
    my $draft = state({ name => '', email => '' });
    my ($saved, $status, $err, $loading, $save, undef, $err_data, $code) =
        call(sub { save_contact($draft) }, lazy => 1);
    my $field_errors = $err_data ? $err_data->{errors} : {};
    return (
        <form onSubmit={sub ($e) { $e->preventDefault; $save->(); }}>
            <input value={$draft->{name}} onInput={sub ($e) { $draft = { %$draft, name => $e->target->value }; }} />
            {$field_errors->{name} ? <p class="field-error">{$field_errors->{name}}</p> : undef}
            <button disabled={$loading}>Save</button>
            {$code == 422 ? <p>Check the fields above.</p> : undef}
            {$status eq 'error' && $code != 422 ? <p>{$err} (HTTP {$code})</p> : undef}
        </form>
    );
}
```

The same works for an endpoint: `call('/api/contacts', method => 'POST', body => $draft, lazy => 1)` gets the 422
body's `errors` as `$err_data->{errors}` (see [validate()](endpoints.md#built-in-validate)).
