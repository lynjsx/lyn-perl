# Durable Job Queue, Live `job_progress()` & Cron Scheduler

Offload long-running work (CSV imports, report generation, emails, webhooks) to `Lyn::Queue` with retries, dead-letter tracking, and **realtime browser progress bars** via `job_progress()` + `live()`.

## Defining & Dispatching Durable Jobs

```perl
# bootstrap.pl
Lyn::Queue->use_directory('storage/queue');

Lyn::Queue->define('import_csv', sub ($payload, $job) {
    my $rows = $payload->{rows} // [];
    my $n = scalar(@$rows);
    for (my $i = 0; $i < $n; $i++) {
        # ... process $rows->[$i] ...
        my $pct = int((($i + 1) / $n) * 100);
        $job->progress($pct, "Imported " . ($i + 1) . "/$n rows");
    }
    return { imported => $n };
}, max_attempts => 3);
```

Dispatch from any server RPC or endpoint:

```perl
sub start_import($rows) {
    return dispatch_job('import_csv', { rows => $rows });
}
```

## Live Progress Bar in UI Components

Every `$job->progress($pct, $msg)` call broadcasts automatically on `job:$id` and `jobs` via `LiveHub`:

```perl
sub JobBanner($job_id = '') {
    my $info = live("job:$job_id", job_progress($job_id));
    my $pct  = defined($info) ? $info->{percent} : 0;
    return (
        <div class="card">
            <strong>{defined($info) ? $info->{status} : 'queued'}</strong>
            {" — "}{defined($info) ? $info->{message} : 'Waiting...'} ({$pct}%)
            <div style={"height:6px;background:#10b981;width:$pct%"}></div>
        </div>
    );
}
```

`job_progress($id)` reads the job's file, and the page takes the progress from the job's events: no RPC. With a worker in another process, share the events:

```perl
# bootstrap.pl
Lyn::Queue->use_directory('storage/queue');
Lyn::Runtime::LiveHub->global->use_directory('storage/live');
```

## Running the Worker

```bash
# Drain all currently queued jobs and exit
lynp queue:work . --once

# Continuous worker daemon
lynp queue:work .
```

Several workers can share one queue directory: each job is reserved under a lock, so one worker runs it. In production `job_progress` and the live channels only say that a job failed; `failed_jobs` has the error text.

### Unique jobs, leases, failed jobs

```perl
my $id = dispatch_job('rebuild_index', {}, unique => 'index');   # queued or running with this key: its id
Lyn::Queue->define('import_csv', $cb, max_attempts => 3, lease => 600);
Lyn::Queue->use_directory('storage/queue');                        # default lease 300 s
```

```bash
lynp queue:status .            # queued 0  running 1  completed 12  failed 1
lynp queue:failed .            # job_9f…  import_csv  3 attempt(s)  Bad row 17
lynp queue:retry all .         # or one id
```

A worker holds its job for the lease, and each `$job->progress` renews it. When a worker dies, another one takes the job after the lease; with no attempts left it is failed.

Monitor queued, running, completed, and failed jobs live inside **Lyn Studio → Jobs & Queue** (`/_lyn/studio`).

## Cron Task Scheduler (`Lyn::Schedule`)

Register recurring tasks with fluent helpers or standard 5-field cron expressions (`min hour day month weekday`):

```perl
# bootstrap.pl
Lyn::Schedule->every_minute('heartbeat', sub { Lyn::Cache->put('heartbeat', time()) });
Lyn::Schedule->hourly('prune_cache', sub { Lyn::Cache->flush }, minute => 15);
Lyn::Schedule->daily_at('nightly_digest', '02:30', sub { dispatch_job('send_digest') });
Lyn::Schedule->weekly('sunday_backup', sub { dispatch_job('backup_db') }, day => 0, hhmm => '03:00');
Lyn::Schedule->cron('every_10m', '*/10 * * * *', sub { Lyn::Events->emit('metrics.flush') });
```

Expressions are read in the local time zone (`TZ`). Daylight-saving changes follow Vixie cron: a fixed-time task (`30 1 * * *`) runs once when the clocks go back, and in the first minute after the change when its time is skipped going forward (`30 2 * * *` runs at 03:00); tasks whose minute or hour starts with `*` follow the real clock.

```perl
Lyn::Schedule->daily_at('nightly_digest', '02:30', $cb, without_overlapping => 1);   # or seconds for the lock
```

A run that starts while the last one goes on is skipped. The lock is in `Lyn::Cache`: use a FileStore or Redis store for several hosts or processes.

```bash
lynp schedule:work .     # runs due tasks every minute, no system cron
lynp schedule:list .     # 30 2 * * *   nightly_digest   next 2026-12-19 02:30  (without overlapping)
```

Or invoke every minute from system cron:

```cron
* * * * * cd /srv/myapp && lynp schedule:run . >> log/schedule.log 2>&1
```
