package LynTest::Shop;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;

# An app with something in every section of Studio and the Admin Console, and one with nothing: what their APIs answer
# about each. The shared pages are run with these answers (t/44_pages.t).
use Encode ();
use File::Path ();
use JSON::PP ();
use Lyn::Admin;
use Lyn::Auth;
use Lyn::Cache;
use Lyn::Context;
use Lyn::Db;
use Lyn::Dev::ActivityStore;
use Lyn::Env;
use Lyn::Http::App;
use Lyn::Mail;
use Lyn::Permissions;
use Lyn::Queue;
use Lyn::Runtime::LiveHub;
use Lyn::Schedule;
use Lyn::Service;
use Lyn::Ui::RemoteRegistry;
use LynTest::App qw(app_dir spew studio admin ask json);

use constant { COMMIT => 'a1b2c3d4' x 5, BADGE => 'components/Feedback/StatusBadge' };

my @KEYS = qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE LYN_ADMIN_HOSTS LYN_ADMIN_PASSWORD LYN_ADMIN_PASSWORD_HASH LYN_ADMIN_EMAIL
    LYN_ADMIN_USER LYN_STUDIO_HOSTS APP_NAME LYN_APP_SECRET);

my %FILES = (
    'lyn.json' => '{"name": "Shop"}',
    '.env'     => "APP_NAME=Shop\nLYN_APP_SECRET=0123456789abcdef0123456789abcdef\n",
    'ui/pages/layout.lynp' => <<'LYNP',
sub Layout($children = '') {
    my $cart = context('cart', []);
    return <main><span>{scalar(@{$cart})}</span>{$children}</main>;
}
LYNP
    'ui/pages/index.lynp' => <<'LYNP',
sub Index() {
    my $cart = context('cart', []);
    return <section><Card title="Cart" count={scalar(@{$cart})}><button onClick={sub { push @{$cart}, save_card('x'); }}>Add</button></Card></section>;
}
LYNP
    'ui/components/Card.lynp' => <<'LYNP',
sub Card($title, $count = 0, $children = '') {
    my $locale = Lyn::Context->get('locale');
    return <div permission="cards.view"><h2>{$title}</h2>{$children}</div>;
}

auth('admin');
admin(group => 'Cards', type => 'action', title => 'Save a card', confirm => 'Sure?', danger => 1);
sub save_card($title, $copies = 1) { return $title x $copies; }
LYNP
    'ui/api/cards.lynp' => <<'LYNP',
admin(group => 'Cards', type => 'table', title => 'All cards', columns => ['title', 'n'], fields => {
    status => { label => 'Status', input => 'select', options => { open => 'Open', done => 'Done' }, help => 'Which ones', placeholder => 'any' },
});
auth();
route('/api/cards');
sub cards($status = 'open', $page = 1) { return { items => [ { id => 1, title => 'One', n => 5 }, { id => 2, title => 'Two', n => 7 } ] }; }

admin(group => 'Cards', type => 'import', title => 'Import cards', columns => ['title', 'n']);
route('/api/cards/import', methods => ['POST']);
sub import_cards($file, $dry_run = 0) { return { imported => 0 }; }

admin(group => 'Reports', type => 'stats', title => 'Numbers', icon => 'chart', group_order => 3);
sub card_numbers() { return { cards => 2, open => 1 }; }
LYNP
    'database/migrations/2026_01_01_000001_create_notes.pl' =>
        "return { up => 'CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)', down => 'DROP TABLE notes' };\n",
);

# Nothing is left of another app. (What a test run sends isn't kept: these apps stand for one that `lynp serve` runs.)
sub clear ($class) {
    delete @ENV{@KEYS};
    Lyn::Auth->reset; Lyn::Db->reset; Lyn::Queue->reset; Lyn::Cache->reset; Lyn::Env->reset_loaded; Lyn::Admin->reset;
    Lyn::Schedule->reset; Lyn::Mail->reset; Lyn::Service->reset; Lyn::Permissions->reset; Lyn::Runtime::LiveHub->reset;
    Lyn::Ui::RemoteRegistry->reset;
    Lyn::Dev::ActivityStore->keep_in(undef);
    return;
}

# What GitHub has: a library with one component, its demo, docs and picture
sub github ($class, @components) {
    my %files = (
        'registry.json' => JSON::PP->new->utf8->encode({ components => \@components }),
        BADGE . '/component/StatusBadge.lynp' => "sub StatusBadge(\$label) { return <span>{\$label}</span>; }\n",
        # (the cases look for these words)
        BADGE . '/demo/Demo.lynp' => "# function Demo\nsub Demo() { return <StatusBadge label=\"Online\" />; }\n",
        BADGE . '/docs/README.md' => "# StatusBadge\n\nA **pill**.\n",
        BADGE . '/faq/FAQ.md'     => "## Why?\n\nBecause.\n",
    );
    my $commit = COMMIT;
    $Lyn::Ui::RemoteRegistry::FETCHER = sub ($url) {
        return { status => 200, body => qq({"sha": "$commit"}) } if $url =~ m{/commits/};
        my $body = $url =~ m{/$commit/(.+)\z} ? $files{$1} : undef;
        return defined $body ? { status => 200, body => $body } : { status => 404, body => 'Not Found' };
    };
    return;
}

sub app ($class) {
    $class->clear;
    my $dir = app_dir(%FILES);
    Lyn::Env->load("$dir/.env");
    my $db = Lyn::Db->connect("$dir/shop.sqlite");
    $db->execute('CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, role TEXT, password TEXT)');
    for ([ 1, 'Ada', 'admin' ], [ 2, 'Bob', 'editor' ], [ 3, 'Cy', 'viewer' ]) {
        my ($id, $name, $role) = @$_;
        $db->table('users')->insert({ id => $id, name => $name, email => lc($name) . '@example.com', role => $role, password => 'x' });
    }
    Lyn::Service->register('billing', 'http://127.0.0.1:9', secret => 'a secret of more than thirty-two characters');
    Lyn::Context->define('locale', default => 'en');
    Lyn::Admin->group('Cards', icon => 'tasks', order => 1, description => 'Every card');
    Lyn::Admin->register('rebuild', sub { return { ok => 1 } }, group => 'Maintenance', title => 'Rebuild the index');
    Lyn::Cache->put('cards.all', [ 1, 2 ], ttl => 60);
    Lyn::Cache->put('cards.kept', [1]);
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    $app->use(sub ($req, $next) { return $next->($req) });

    # A job that waits, one that failed, one that says how far it is
    Lyn::Queue->define('fails', sub { die "No paper\n" }, max_attempts => 1);
    Lyn::Queue->define('counts', sub ($payload, $job) { $job->progress(50, 'Half') });
    Lyn::Queue->define('waits', sub { 1 });
    Lyn::Queue->dispatch('fails', { n => 1 });
    Lyn::Queue->dispatch('counts', { n => 2 });
    Lyn::Queue->work_all;
    Lyn::Queue->dispatch('waits', { n => 3 }, delay => 3600);

    # Roles, a group and a permission of its own
    Lyn::Permissions->save_custom_permission('cards.print', { label => 'Print cards', category => 'Cards', description => 'On paper' });
    my $role = Lyn::Permissions->create_role({ name => 'Editors', description => 'Who edit', permissions => [qw(cards.view cards.print)] });
    Lyn::Permissions->create_user_group({ name => 'Desk', description => 'The desk', roleIds => [ $role->{id} ], memberIds => [2] });

    # Events, tasks that ran, failed and can't run, and mail of every kind
    Lyn::Runtime::LiveHub->reset;    # (jobs tell of themselves there too)
    my $hub = $app->project->{live_hub} = Lyn::Runtime::LiveHub->global;
    $hub->allow('orders');
    $hub->authorize('orders:*', sub { 1 });
    $hub->notify('orders', { id => 1, note => '</script>' });
    $hub->notify('job:17', undef);
    Lyn::Dev::ActivityStore->keep_in($app->config->cache_dir)->start;
    local $ENV{HARNESS_ACTIVE};
    local $SIG{__WARN__} = sub { };
    Lyn::Schedule->daily_at('clean-up', '03:00', sub { 1 });
    Lyn::Schedule->cron('report', '0 0 31 2 *', sub { die "No space left\n" });
    Lyn::Schedule->cron('odd', 'not a cron', sub { 1 });
    Lyn::Schedule->run_now($_) for @{ Lyn::Schedule->tasks }[ 0, 1 ];
    Lyn::Mail->deliver(from => 'Shop <shop@example.com>', to => [ 'Ann <ann@example.com>', 'bob@example.com' ], subject => 'Your order', text => 'It is on its way',
        html => '<h1>Hello</h1><p><a href="https://shop.example/reset?token=abc">Choose a new password</a></p>',
        headers => { 'Reply-To' => 'Desk <desk@example.com>', 'X-Order' => '7' },
        attachments => [ { filename => 'invoice.pdf', content => '%PDF-1.7 secret content', type => 'application/pdf' } ]);
    Lyn::Mail->use_driver(bless {}, 'LynTest::Shop::Down');
    eval { Lyn::Mail->deliver(from => 'shop@example.com', to => 'eve@example.com', subject => '', text => 'Hi') };

    # Requests for the profiler: a page, a server function and one that fails
    ask($app, 'GET', '/?q=1');
    ask($app, 'POST', '/_lyn/rpc', headers => { 'X-Lyn-Rpc' => '1' }, body => '{"fn": "save_card", "args": ["x"]}');
    ask($app, 'GET', '/api/cards');

    $class->github({
        name => 'StatusBadge', version => '1.1.0', category => 'Feedback', author => 'Jane Dev', website => 'https://janedev.example',
        contributedAt => '2026-12-10', description => 'A small pill', tags => [qw(badge status)], image => BADGE . '/preview.png',
        file => BADGE . '/component/StatusBadge.lynp', demo => BADGE . '/demo/Demo.lynp', docs => BADGE . '/docs/README.md', faq => BADGE . '/faq/FAQ.md',
    });
    return ($app, $dir);
}

# Every answer the pages read, by the address they ask: { studio => { action => data }, admin => { ... } }
sub answers ($class) {
    my ($app, $dir) = $class->app;
    my $ask = sub ($action) { my ($status, $data, $res) = studio($app, $action); die "$action: $res->{body}\n" unless $status == 200; return $data };
    my %studio = map { $_ => $ask->($_) } ('overview', 'routes', 'services', 'middlewares', 'impersonation', 'db/connections', 'db/tables', 'db/rows?table=users&page=1',
        'migrations', 'queue', 'live', 'schedules', 'mail', 'cache', 'ui/catalog', 'ui/remote?repo=lynjsx/php-components&branch=main');
    $studio{"mail/message?id=$_->{id}"} = $ask->("mail/message?id=$_->{id}") for @{ $studio{mail}{messages} };
    # With a file that doesn't compile and one that uses a component there isn't
    my @extra = (spew("$dir/ui/components/Broken.lynp", "sub Broken() {\n    return <div>;\n}\n"), spew("$dir/ui/components/Lost.lynp", "sub Lost() { return <Missing title=\"x\" />; }\n"));
    $studio{$_} = $ask->($_) for qw(graph diagnostics);
    unlink @extra;
    for my $file (qw(component/StatusBadge.lynp demo/Demo.lynp docs/README.md faq/FAQ.md)) {
        my $action = 'ui/remote/preview?file=' . BADGE . "/$file&repo=lynjsx/php-components&branch=" . COMMIT;
        $studio{$action} = $ask->($action);
    }
    $studio{profiler} = $ask->('profiler');

    my ($status, $signed_in, $res) = admin($app, 'dev-login', { id => '1' });
    die "dev-login: $res->{body}\n" unless $status == 200;
    my $cookie = join '; ', map { s/;.*//sr } split /\n/, $res->{headers}{'set-cookie'};
    my %admin = ('dev-login' => $signed_in);
    for my $action ('schema', 'docs', 'rbac', 'rbac/inspect?userId=2&check=cards.view') {
        ($status, $admin{$action}, $res) = admin($app, $action, undef, headers => { Cookie => $cookie });
        die "$action: $res->{body}\n" unless $status == 200;
    }
    return { studio => \%studio, admin => \%admin };
}

# What an app with nothing in it answers: no pages, .env, jobs, mail or panels, and no database, or an empty one ($database)
sub nothing ($class, $database = undef) {
    $class->clear;
    my $dir = app_dir('lyn.json' => '{"name": "Empty"}');
    Lyn::Db->connect($database) if defined $database;
    $class->github;
    my $app = Lyn::Http::App->from_dir($dir, dev => 1);
    my %asked = (
        studio => [ qw(overview routes graph services middlewares impersonation db/connections db/tables migrations queue live schedules mail cache profiler ui/catalog
            diagnostics), 'ui/remote?repo=lynjsx/php-components&branch=main' ],
        admin => [qw(schema docs rbac)],
    );
    my %answers;
    for ([ studio => \&studio ], [ admin => \&admin ]) {
        my ($side, $call) = @$_;
        for my $action (@{ $asked{$side} }) {
            my ($status, $data, $res) = $call->($app, $action);
            die "$side $action: $res->{body}\n" unless $status == 200;
            $answers{$side}{$action} = $data;
        }
    }
    return (\%answers, $app);
}

package LynTest::Shop::Down;
sub deliver { die "smtp://app:S3cr/et\@1\@mail.example.com doesn't answer\n" }

1;
