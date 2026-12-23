package Lyn::Dev::PortInfo;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# What Studio's and the Admin Console's pages show that differs between Lyn ports: the framework's name, language and
# file extension, the sections this port has, and the texts and code samples in Perl. The pages themselves
# (Lyn::Dev::Ui) are the same files in every port.
#
# Texts are trusted HTML written here (never user data): the pages put them in as they are. t/36_samples.t compiles
# their code.
use Lyn;
use Lyn::SourceFile;
use Lyn::Dev::Ui;
use Lyn::Env;
use Lyn::Json;

use constant COMPONENTS_REPO => 'lynjsx/perl-components';

# Every Studio section (tab.section); the page hides the ones a port leaves out
# (no mail in production: none is kept there)
sub studio_features ($class) {
    return [grep { $_ ne 'activity.mail' || !Lyn::Env->is_production } qw(
        overview.summary overview.env overview.cache
        routes.pages routes.endpoints routes.rpc routes.services routes.playground
        graph
        auth.impersonation auth.matrix auth.global auth.builtin
        activity.live activity.schedules activity.mail
        db.tables db.sql db.migrations db.queue db.connections
        ui.catalog ui.remote ui.crud ui.export ui.install
        profiler
        diagnostics diagnostics.files
    )];
}

# Every Admin Console feature; the page hides the tabs of the ones a port leaves out
sub admin_features ($class) { return [qw(groups login devLogin rbac rbac.inspect docs csv.import csv.export)] }

# (fileExt: what the generators call this project's new files)
sub framework ($class, $config = undef) {
    return {
        name           => 'Lyn Perl',
        id             => 'lyn-perl',
        lang           => 'perl',
        version        => '' . Lyn->version,
        fileExt        => '.' . ($config ? $config->extension : Lyn::SourceFile->default_extension),
        runtime        => 'Perl',
        runtimeVersion => sprintf('%vd', $^V),
        componentsRepo => COMPONENTS_REPO,
        keywords       => [qw(cpan cpanm perl lynp lpl)],
    };
}

sub studio_text ($class) {
    return {
        envEmpty           => 'No .env variables loaded via Lyn::Env-&gt;load',
        cacheEmpty         => q{Nothing is cached. Keep a slow result with <code>Lyn::Cache-&gt;remember('key', sub { ... }, ttl =&gt; 60)</code>.},
        servicesEmpty      => q{No remote microservices registered. Call <code>Lyn::Service-&gt;register('billing', 'http://...')</code> in app/boot.pl.},
        rpcPlaceholder     => 'Server function name (e.g. save_task)',
        middlewareEmpty    => 'No global middlewares registered via <code>$app-&gt;use(sub ($req, $next) { ... })</code>.',
        accountsEmpty      => 'No accounts discovered. Connect a DB with a <code>users</code> table or configure <code>Lyn::Auth-&gt;configure(accounts_resolver =&gt; sub { ... })</code>.',
        dbNotConnected     => q{No database connected. Set <code>"database": "database/app.sqlite"</code> in lyn.json, or call <code>Lyn::Db-&gt;connect('database/app.sqlite')</code> in app/boot.pl.},
        queueEmpty         => q[No active or delayed jobs in queue. Dispatch jobs with <code>Lyn::Queue-&gt;dispatch('job_name', { ... })</code>.],
        queueProgressEmpty => 'No tracked progress yet. Call <code>$job-&gt;progress($percent, $message)</code> inside a job handler.',
        liveEmpty          => q{No channels. Pages may follow the ones their components use with <code>live('orders', ...)</code>; <code>Lyn::Runtime::LiveHub-&gt;global-&gt;allow('orders')</code> in app/boot.pl lets everyone follow one.},
        liveEventsEmpty    => q[No events yet. The app sends one with <code>live_notify('orders', { id =&gt; 1 })</code>, or <code>Lyn::Runtime::LiveHub-&gt;global-&gt;notify('orders', { id =&gt; 1 })</code> outside a component.],
        schedulesEmpty     => q[No scheduled tasks. Add one with <code>Lyn::Schedule-&gt;daily_at('clean-up', '03:00', sub { ... })</code> in app/boot.pl.],
        schedulesNote      => 'Due tasks run while <code>lynp schedule:work</code> runs, or when cron calls <code>lynp schedule:run</code> every minute. The dev server doesn\'t start them. A task with <code>without_overlapping =&gt; 1</code> is held back across processes only with a cache they share (<code>Lyn::Cache::FileStore</code> or <code>RedisStore</code>).',
        mailEmpty          => q[No mail yet. Mail sent with <code>Lyn::Mail-&gt;deliver(to =&gt; '...', subject =&gt; '...', html =&gt; '...')</code> shows here; with <code>queue =&gt; 1</code> it does once <code>lynp queue:work</code> has sent it.],
        crudAuthLabel      => 'Protect with <code>auth();</code>',
        bundlePlaceholder  => '{"schema":"lyn-ui/v1","lang":"lynp","name":"MyCard","source":"sub MyCard($title) { ... }"}',
    };
}

sub admin_text ($class) {
    return {
        emptyTitle => 'Quickstart &mdash; Annotate Endpoints &amp; RPCs with admin(...)',
        emptyIntro => 'No admin endpoints or RPCs were discovered yet. Add <code>admin(...);</code> above any <code>route(...)</code> endpoint, server function, or plain lowercase <code>.lynp</code> sub (or create routes under <code>/api/admin/*</code>):',
        emptyCode  => <<'PERL' =~ s/\n\z//r,
admin(group => 'Users', type => 'table', title => 'All Users');
route('/api/admin/users');
sub list_admin_users($search = '') { ... }

admin(group => 'Users', type => 'import', title => 'Import Users CSV', columns => ['name', 'email', 'role']);
route('/api/admin/users/import', methods => ['POST']);
sub import_admin_users($file, $dry_run = 0) { ... }
PERL
        discoveryAttribute  => 'admin(...)',
        discoveryRegistered => 'Lyn::Admin-&gt;register()',
        # {name} raw; {nameJson}, {iconJson}, {descriptionJson} as JSON strings; {order}, {nextOrder} numbers;
        # {slug} the group's slug and {slugIdent} the slug with non-alphanumerics as _
        groupSnippet => <<'PERL' =~ s/\n\z//r,
# app/boot.pl: tab configuration for "{name}"
Lyn::Admin->group({nameJson}, icon => {iconJson}, order => {order}, description => {descriptionJson});

# A .lynp file: another endpoint or admin-only function for this tab
admin(group => {nameJson}, type => 'table', title => 'New Panel', order => {nextOrder});
route('/api/admin/{slug}/example');
sub example_{slugIdent}() { return { items => [] }; }
PERL
        permissionAttr    => 'permission(...)',
        rbacDbWarn        => '<strong>Database not connected:</strong> Discovered Permission Objects from <code>.lynp</code> files are shown; Roles and User Groups are kept in memory only and are gone after a restart. Connect a database (<code>"database"</code> in lyn.json, or <code>Lyn::Db-&gt;connect(...)</code>) to keep them.',
        rbacNoPermissions => q{No permission objects match. Add <code>&lt;div permission="key"&gt;</code> or <code>isAllowed('key')</code> in a <code>.lynp</code> component, or define a custom permission object in the Permission Objects tab.},
    };
}

# The Admin Console's Docs tab: { sections => [{ id, label, icon, keywords, html }] }, with the pages' tokens
sub admin_docs ($class) {
    return Lyn::Json->encoder->utf8(1)->decode(Lyn::Dev::Ui->file('admin-docs.json'));
}

# The annotations of a component, endpoint or server function as they are written: auth('admin'), rate_limit(...)
sub annotations ($class, $entry) {
    my $q = sub ($v) { return "'" . ($v =~ s/([\\'])/\\$1/gr) . "'" };
    my @out;
    if (my $auth = $entry->{auth}) {
        my $ability = $auth->{ability};
        push @out, defined($ability) && length($ability) ? 'auth(' . $q->($ability) . ')' : 'auth()';
    }
    push @out, map { 'permission(' . $q->($_->{key}) . ($_->{enforce} // 1 ? '' : ', enforce => 0') . ')' } @{ $entry->{permissions} // [] };
    if (my $rate = $entry->{rate_limit}) {
        push @out, "rate_limit(max => $rate->{max}, per => $rate->{per})";
    }
    push @out, map { 'middleware(' . $q->($_) . ')' } @{ $entry->{middleware} // [] };
    if (my $admin = $entry->{admin}) {
        my $h = ref($admin) eq 'HASH' ? $admin : {};
        push @out, 'admin(' . join(', ', map { "$_ => " . $q->($h->{$_}) } grep { defined($h->{$_}) && !ref $h->{$_} } qw(group type ability)) . ')';
    }
    return \@out;
}

1;
