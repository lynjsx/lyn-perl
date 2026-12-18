use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Basename qw(dirname);
use JSON::PP ();

use Lyn::Config;
use Lyn::Project;
use Lyn::Http::App;
use Lyn::Http::Request;
use Lyn::Service;

# Bugs and gaps found by the feature alignment of the 13 Lyn ports (scratchpad align/audit/lyn-perl-gaps.md).

delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'alignment-test-secret-0123456789abcdef';
my $JSON = JSON::PP->new->utf8->canonical->allow_nonref;

sub app_dir ($files) {
    my $dir = tempdir(CLEANUP => 1);
    for my $path (keys %$files) {
        make_path(dirname("$dir/$path"));
        open my $fh, '>:encoding(UTF-8)', "$dir/$path" or die "$path: $!";
        print $fh $files->{$path};
        close $fh;
    }
    return $dir;
}
sub check_of (%files) { Lyn::Project->new(Lyn::Config->load(app_dir(\%files)))->check_all }
sub app_of (%files)   { my $d = app_dir(\%files); eval { Lyn::Http::App->new(root => $d, dev => 0) } // "$@" }
sub rpc ($app, $fn, $args = [], %o) {
    my $res = $app->handle(Lyn::Http::Request->new(method => 'POST', path => '/_lyn/rpc', remote_addr => '9.9.9.9',
        headers => { 'x-lyn-rpc' => 1, 'content-type' => 'application/json' }, body => $JSON->encode({ fn => $fn, args => $args }), %o));
    return ($res->status, eval { $JSON->decode($res->body) } // $res->body);
}

subtest 'two .lynp files with one server function or component name are a compile error' => sub {
    my %guarded = (
        'ui/api/server.lynp' => "permission('notes.delete');\nsub delete_note(\$id) {\n    return 1;\n}\n",
        'ui/pages/notes.lynp' => "sub delete_note(\$id) {\n    return 2;\n}\n\nsub Notes() {\n    return (<button onClick={sub { delete_note(1); }}>x</button>);\n}\n",
    );
    my $check = check_of(%guarded);
    is($check->{ok}, 0, 'check fails');
    my ($d) = @{ $check->{diagnostics} };
    like($d->{file}, qr{ui/pages/notes\.lynp\z}, 'at the second file');
    is($d->{line}, 1, 'at its sub');
    like($d->{message}, qr{delete_note\(\) is also defined at \S+ui/api/server\.lynp:2}, 'names the other file and line');
    like(app_of(%guarded), qr{delete_note\(\) is also defined at}, 'the app does not start');

    my $comp = check_of(
        'ui/pages/a.lynp' => "sub Counter() {\n    return (<p>a</p>);\n}\n",
        'ui/pages/b.lynp' => "\nsub Counter() {\n    return (<p>b</p>);\n}\n",
    );
    like($comp->{diagnostics}[0]{message}, qr{<Counter> is also defined at \S+ui/pages/a\.lynp:1}, 'components too');
    is($comp->{diagnostics}[0]{line}, 2, 'at the second one');

    is(check_of(
        'ui/a.lynp' => "route('/a');\nsub show(\$req) { return {}; }\nsub _helper { 1 }\n",
        'ui/b.lynp' => "route('/b');\nsub show(\$req) { return {}; }\nsub _helper { 2 }\n",
    )->{ok}, 1, 'endpoints and _private subs may share a name');
};

subtest 'only server functions some browser code calls answer at /_lyn/rpc' => sub {
    my %files = (
        'ui/api/notes.lynp' => <<'LYNP',
sub save_note($text) {
    return "saved $text";
}

sub list_notes() {
    return [ 'a' ];
}

sub purge_all() {
    return 'purged';
}

admin(group => 'Ops', type => 'action', title => 'Wipe');
sub wipe() {
    return 'wiped';
}

route('/api/ping');
sub ping($req) {
    return { pong => 1 };
}
LYNP
        'ui/pages/index.lynp' => <<'LYNP',
sub Home() {
    my $notes = live('notes', list_notes());
    my $msg = state('');
    return (<p onClick={sub { $msg = save_note('x'); }}>{$msg} {scalar(@{$notes})}</p>);
}
LYNP
    );
    my $app = app_of(%files);
    ok(ref $app, 'the app starts') or diag $app;
    is_deeply([ rpc($app, 'save_note', ['x']) ], [ 200, { ok => JSON::PP::true, result => 'saved x' } ], 'a function a handler of another file calls');
    is((rpc($app, 'list_notes'))[0], 200, 'a function live() refreshes with');
    my ($st, $body) = rpc($app, 'purge_all');
    is($st, 404, 'a function no browser code calls: as unknown as a name no file has');
    is($body->{error}, 'Unknown server function: purge_all', '(same message)');
    is((rpc($app, 'purge_all', [], user => { id => 1, role => 'admin' }))[0], 404, 'also for a signed-in admin');
    is((rpc($app, 'wipe', [], user => { id => 1, role => 'admin' }))[0], 404, 'an admin() function: only in the admin console');
    is((rpc($app, 'ping', [ {} ]))[0], 404, 'a route() function: only at its route');
    ok($app->project->admin_functions->{wipe}, 'wipe is in the admin console');
    is_deeply([ map { $_->{name} } @{ $app->project->server_registry->callable } ], [qw(list_notes save_note)], 'callable()');
    like($app->project->server_registry->get('save_note')->{callers}[0], qr{ui/pages/index\.lynp\z}, 'with the files that call it');

    {
        local $ENV{LYN_SERVICE_SECRET} = 's' x 32;
        my $svc = app_of(%files);
        my $body = $JSON->encode({ fn => 'purge_all', args => [] });
        my $h = Lyn::Service->signed_headers($body, 's' x 32, method => 'POST', path => '/_lyn/rpc');
        my $res = $svc->handle(Lyn::Http::Request->new(method => 'POST', path => '/_lyn/rpc', remote_addr => '10.0.0.2',
            headers => { %$h, 'content-type' => 'application/json' }, body => $body));
        is($res->status, 200, "a signed call from another of the app's services may call any server function");
        is((rpc($svc, 'purge_all'))[0], 404, 'an unsigned one may not');
    }
};

subtest 'an admin() function a handler calls is a server function too, with its guards' => sub {
    my $app = app_of(
        'ui/api/ops.lynp' => "admin(group => 'Ops', type => 'action', title => 'Wipe', ability => 'ops');\nsub wipe() {\n    return 'wiped';\n}\n",
        'ui/pages/index.lynp' => "sub Home() {\n    return (<button onClick={sub { wipe(); }}>x</button>);\n}\n",
    );
    is((rpc($app, 'wipe'))[0], 401, 'a visitor is refused');
    is((rpc($app, 'wipe', [], user => { id => 1, role => 'ops' }))[0], 200, 'the ability may');
};

done_testing;
