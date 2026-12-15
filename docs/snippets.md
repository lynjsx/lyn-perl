# Common Snippets & Cookbook (Lyn Perl)

Copy-pasteable patterns for everyday tasks in `.lynp` files.

## 1. Counter with Derived State & Reactive Title

```perl
sub Counter($initial = 0) {
    my $count  = state($initial);
    my $double = $count * 2;
    Page->title("Count: $count");

    return (
        <div>
            <p>{$count} &times; 2 = {$double}</p>
            <button onClick={sub { $count++; }}>+1</button>
            <button onClick={sub { $count = 0; }}>Reset</button>
        </div>
    );
}
```

## 2. Form Submit with Server Validation (`eval { ... }; if ($@)`)

```perl
sub create_contact($name, $email) {
    my $clean = validate({ name => $name, email => $email }, { name => 'required|min:2', email => 'required|email' });
    return Contact->create({ name => $clean->{name}, email => $clean->{email} });
}

sub ContactForm() {
    my $name  = state('');
    my $email = state('');
    my $error = state('');
    my $saved = state(0);

    return (
        <form onSubmit={sub ($e) {
            $e->preventDefault();
            $error = '';
            eval {
                create_contact($name, $email);
                $saved = 1;
                $name  = '';
                $email = '';
            };
            if ($@) {
                $error = $@;
            }
        }}>
            <input value={$name} placeholder="Name" onInput={sub ($e) { $name = $e->target->value; }} />
            <input value={$email} placeholder="Email" onInput={sub ($e) { $email = $e->target->value; }} />
            {length($error) ? <p class="err">{$error}</p> : ''}
            {$saved ? <p class="ok">Saved!</p> : ''}
            <button type="submit">Save Contact</button>
        </form>
    );
}
```

## 3. Shallow URL Filter (History API, No Reload)

```perl
sub TaskFilter() {
    my $prio = state('all');
    return (
        <div>
            {map {
                my $p = $_;
                <button class={$prio eq $p ? 'active' : ''}
                        onClick={sub { $prio = $p; navigate($p eq 'all' ? '/' : "/?priority=$p", shallow => 1); }}>
                    {uc($p)}
                </button>
            } ('all', 'high', 'low')}
        </div>
    );
}
```

## 4. Background Job with Live Progress Bar

```perl
sub start_import($filename) {
    return dispatch_job('import_csv', { file => $filename });
}

sub JobProgressCard($id = '') {
    my $info = live("job:$id", job_progress($id));
    my $pct  = defined($info) ? $info->{percent} : 0;
    return (
        <div>
            <p>{defined($info) ? $info->{message} : 'Queued...'} ({$pct}%)</p>
            <div style={"width: $pct%; height: 8px; background: #10b981"}></div>
        </div>
    );
}
```

## 5. File Upload with Live 0–100% Progress (`call()`)

```perl
sub AvatarUploader() {
    my ($data, $status, $err, $loading, $upload, $progress) =
        call('/api/upload', method => 'POST', lazy => 1);

    return (
        <div>
            <input type="file" onChange={sub ($e) {
                my $f = $e->target->files->[0];
                $upload->($f) if defined($f);
            }} />
            <p>{$status} — {$progress}%</p>
            {defined($data) ? <p>Uploaded: {$data->{filename}}</p> : ''}
        </div>
    );
}
```

## 6. Stacking Modal with Semantic `z_index`

```perl
sub ConfirmModal() {
    my $open = state(0);
    my $z    = state(1300);
    return (
        <div>
            <button onClick={sub { $z = z_index_next('modal'); $open = 1; }}>Open</button>
            {$open ? (
                <div class="backdrop" style={"z-index: $z"}>
                    <div class="dialog">
                        <p>Confirm action?</p>
                        <button onClick={sub { z_index_release('modal', $z); $open = 0; }}>Close</button>
                    </div>
                </div>
            ) : ''}
        </div>
    );
}
```
