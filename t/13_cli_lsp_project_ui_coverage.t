use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use File::Spec;
use JSON::PP qw(encode_json decode_json);

use Lyn::Cli;
use Lyn::Config;
use Lyn::Db;
use Lyn::Http::DevServer;
use Lyn::Lsp::Server;
use Lyn::Project;
use Lyn::Queue;
use Lyn::Schedule;
use Lyn::Ui::Scaffold;

sub _capture_out ($code) {
    my ($out, $warn) = ('', '');
    local $SIG{__WARN__} = sub { $warn .= join('', @_) };
    open my $fh, '>', \$out or die $!;
    my $old = select($fh);
    my $rc = $code->();
    select($old);
    close $fh;
    return ($rc, $out, $warn);
}

# ---------------------------------------------------------------------------
# 1. Lyn::Project edge branches
# ---------------------------------------------------------------------------
subtest 'Project explicit route, wildcard, full-doc wrap, and error branches' => sub {
    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/ui";
    mkdir "$dir/ui/pages";

    open my $fh1, '>', "$dir/ui/pages/docs.lynp" or die $!;
    print $fh1 <<'LYNP';
route('/docs/*slug');
sub DocsPage ($slug = '') {
    my $n = state(0);
    Page->title('Docs Title');
    Page->head('<meta name="cov" content="yes">');
    return <html><head></head><div>{$slug}<button onClick={sub { $n++ }}>+</button></div></html>;
}
LYNP
    close $fh1;

    my $proj = Lyn::Project->new(Lyn::Config->new(root => $dir, dev => 0));
    $proj->load;

    my ($route, $params) = $proj->match_page('/docs/a/b/c');
    ok($route, 'wildcard route matched');
    is($params->{slug}, 'a/b/c', 'wildcard param captured');

    my $out = $proj->render_page($route, $params, path => '/docs/a/b/c', query => {});
    like($out->{html}, qr/<title>Docs Title<\/title>/, 'inserted <title> into full doc without <title>');
    like($out->{html}, qr/<meta name="cov" content="yes">/, 'injected Page->head meta');
    like($out->{html}, qr/<script/, 'appended scripts when full doc lacks </body>');

    # _eval_compiled error + _error_line fallback
    eval { $proj->_eval_compiled({ file => 'bad.lynp', perl_code => 'sub { syntax error !!!' }) };
    isa_ok($@, 'Lyn::CompileError', '_eval_compiled wraps Perl compile error in CompileError');
    is(Lyn::Project::_error_line('plain message without file', 'bad.lynp'), 1, '_error_line fallback returns 1');

    # check_all non-object error branch
    {
        no warnings 'redefine';
        local *Lyn::Compiler::FileCompiler::compile_file = sub { die "plain string failure\n" };
        my $chk = $proj->check_all;
        is($chk->{ok}, 0, 'check_all catches non-object error');
        like($chk->{diagnostics}[0]{message}, qr/plain string failure/, 'diagnostic captures plain error');
    }
};

# ---------------------------------------------------------------------------
# 2. Lyn::Lsp::Server stdio loop, shutdown/exit, diagnostics edges
# ---------------------------------------------------------------------------
subtest 'Lsp::Server run loop, read/write, shutdown, and diagnostics edges' => sub {
    my $frame = sub ($msg) {
        my $j = encode_json($msg);
        return 'Content-Length: ' . length($j) . "\r\n\r\n$j";
    };

    my $stream_in = join('',
        $frame->({ jsonrpc => '2.0', id => 1, method => 'initialize', params => {} }),
        $frame->({ jsonrpc => '2.0', method => 'textDocument/didChange', params => { textDocument => { uri => 'file:///a.lynp' }, contentChanges => [] } }),
        $frame->({ jsonrpc => '2.0', id => 2, method => 'custom/unknown', params => {} }),
        $frame->({ jsonrpc => '2.0', method => 'custom/notify', params => {} }),
        $frame->({ jsonrpc => '2.0', id => 3, method => 'shutdown' }),
        $frame->({ jsonrpc => '2.0', method => 'exit' }),
    );
    my $stream_out = '';
    open my $in_fh,  '<:raw', \$stream_in  or die $!;
    open my $out_fh, '>:raw', \$stream_out or die $!;

    my $lsp = Lyn::Lsp::Server->new(in => $in_fh, out => $out_fh);
    $lsp->run;
    close $in_fh;
    close $out_fh;

    like($stream_out, qr/"id":1/, 'initialize response written');
    like($stream_out, qr/"id":2.*"result":null/s, 'unknown request with id returns null result');
    like($stream_out, qr/"id":3/, 'shutdown response written');
    ok($lsp->{shutdown}, 'shutdown flag set');

    # _parse_perl_messages continuation line
    my @msgs = Lyn::Lsp::Server::_parse_perl_messages(
        "syntax error at test.lynp line 4, near \"foo\"\n  (Might be a runaway multi-line)\ntest.lynp had compilation errors.\n",
        'test.lynp'
    );
    is(scalar(@msgs), 1, '_parse_perl_messages parsed 1 error');
    like($msgs[0]{msg}, qr/Might be a runaway/, 'continuation line appended');

    # _perl_diagnostics fallback when error doesn't match `at <label> line N`
    {
        no warnings 'redefine';
        local *Lyn::Lsp::Server::_run_perl_check = sub { return { error => "Unmatched fatal error\n", warnings => [] } };
        my @d = $lsp->_perl_diagnostics('file:///tmp/x.lynp', "sub A () { return <div />; }\n");
        is(scalar(@d), 1, '_perl_diagnostics fallback emits diagnostic');
        like($d[0]{message}, qr/Unmatched fatal error/, 'fallback diagnostic message preserved');
    }
};

# ---------------------------------------------------------------------------
# 3. Lyn::Ui::Scaffold Model class lookup + non-SQLite DB column inference
# ---------------------------------------------------------------------------
{
    package CovScaf::Model;
    sub table_name { 'cov_scaf_tbl' }

    package CovScaf::FakeSth;
    sub new { bless { rows => $_[1] }, $_[0] }
    sub execute { 1 }
    sub fetchrow_hashref { shift @{ $_[0]->{rows} } }

    package CovScaf::FakeDbi;
    sub new { bless {}, $_[0] }
    sub prepare {
        my ($s, $sql) = @_;
        return CovScaf::FakeSth->new([]) if $sql =~ /\APRAGMA/i;
        return CovScaf::FakeSth->new([ { id => 1, title => 'Hi', amount => 9, created_at => '2025-01-01' } ]);
    }
}

subtest 'Ui::Scaffold Model class and non-SQLite column inference' => sub {
    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/ui";
    mkdir "$dir/ui/pages";

    Lyn::Db->reset;
    my $dbh = CovScaf::FakeDbi->new;
    my $conn = Lyn::Db->connect('mysql:test', native => $dbh);
    # Override driver so Scaffold takes the non-sqlite path
    $conn->{driver} = 'mysql';

    my $res = Lyn::Ui::Scaffold->generate_crud(
        'CovScaf::Model',
        pages_dir => "$dir/ui/pages",
        force     => 1,
    );
    is($res->{table}, 'cov_scaf_tbl', 'Scaffold resolved table_name from Model class');
    my %fnames = map { $_->{name} => 1 } @{ $res->{fields} };
    ok($fnames{title} && $fnames{amount}, 'Scaffold inferred non-skipped columns from sample row');
    ok(!$fnames{id} && !$fnames{created_at}, 'Scaffold skipped id and created_at');
    Lyn::Db->reset;
};

# ---------------------------------------------------------------------------
# 4. Lyn::Cli comprehensive subcommand coverage
# ---------------------------------------------------------------------------
subtest 'Cli commands, flags, errors, and wrappers' => sub {
    my ($rc, $out, $warn);

    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('version') });
    is($rc, 0, 'cli version rc=0');
    like($out, qr/lyn-perl v/, 'cli version prints version');

    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('help') });
    is($rc, 0, 'cli help rc=0');
    like($out, qr/Usage:/, 'cli help prints usage');

    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('no-such-cmd') });
    is($rc, 1, 'unknown command rc=1');
    like($warn, qr/Unknown lynp command/, 'unknown command warns');

    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('new') });
    is($rc, 1, 'new without dir rc=1');

    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('compile') });
    is($rc, 1, 'compile without file rc=1');

    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('make:crud') });
    is($rc, 1, 'make:crud without model rc=1');

    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('ui:add') });
    is($rc, 1, 'ui:add without component rc=1');

    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('ui:export') });
    is($rc, 1, 'ui:export without file rc=1');

    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('ui:install') });
    is($rc, 1, 'ui:install without bundle rc=1');

    # Set up a temp app dir for serve, list, check, compile, queue:work, schedule:run, make:crud
    my $dir = tempdir(CLEANUP => 1);
    mkdir "$dir/ui";
    mkdir "$dir/ui/pages";

    my $good_file = "$dir/ui/pages/index.lynp";
    open my $fh, '>', $good_file or die $!;
    print $fh <<'LYNP';
route('/api/ping', methods => ['GET']);
sub ping () { return { ok => 1 }; }
sub Home () {
    my $n = state(0);
    return <button onClick={sub { $n++ }}>{$n}</button>;
}
LYNP
    close $fh;

    # compile (Perl and --js)
    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('compile', $good_file) });
    is($rc, 0, 'compile perl rc=0');
    like($out, qr/sub Home/, 'compile outputs perl');

    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('compile', '--js', $good_file) });
    is($rc, 0, 'compile --js rc=0');
    like($out, qr/__lyn\.register\("Home"/, 'compile --js outputs JS');

    # list (text format)
    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('list', $dir) });
    is($rc, 0, 'list text rc=0');
    like($out, qr/Pages \(.*Endpoints \(.*Server RPCs \(/s, 'list prints pages, endpoints, and RPCs');

    # serve (with DevServer::run stubbed so it returns immediately)
    {
        no warnings 'redefine';
        local $ENV{LYN_SPLIT_ROLE};
        local *Lyn::Http::DevServer::run = sub { return 0 };
        ($rc, $out, $warn) = _capture_out(sub {
            Lyn::Cli->run('serve', $dir, '--port', 9999, '--host', '127.0.0.1', '--split=api');
        });
        is($rc, 0, 'serve --split=api rc=0');
        like($out, qr/split service role: api/, 'serve prints split role');

        ($rc, $out, $warn) = _capture_out(sub {
            Lyn::Cli->run('serve', $dir, '--only', 'ui');
        });
        is($rc, 0, 'serve --only ui rc=0');
    }

    # queue:work (--once and loop path)
    Lyn::Queue->reset;
    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('queue:work', '--once', $dir) });
    is($rc, 0, 'queue:work --once rc=0');
    like($out, qr/Processed 0 job/, 'queue:work --once prints count');
    {
        no warnings 'redefine';
        my $calls = 0;
        local *Lyn::Queue::work_next = sub {
            $calls++;
            return { id => '1' } if $calls == 1;
            die "__STOP_QUEUE__\n";
        };
        my $err;
        ($rc, $out, $warn) = _capture_out(sub {
            eval { Lyn::Cli->run('queue:work', $dir) };
            $err = $@;
            return 0;
        });
        like($err, qr/__STOP_QUEUE__/, 'queue:work loop ran and stopped cleanly');
        like($out, qr/queue worker started/, 'queue:work printed banner');
    }

    # schedule:run
    Lyn::Schedule->reset;
    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('schedule:run', $dir) });
    is($rc, 0, 'schedule:run rc=0');
    like($out, qr/No scheduled tasks due/, 'schedule:run no tasks');
    Lyn::Schedule->every_minute('tick', sub { 1 });
    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('schedule:run', $dir) });
    is($rc, 0, 'schedule:run with due task rc=0');
    like($out, qr/Ran scheduled task\(s\): tick/, 'schedule:run prints due task');
    Lyn::Schedule->reset;

    # lsp subcommand (stubbed run)
    {
        no warnings 'redefine';
        my $lsp_ran = 0;
        local *Lyn::Lsp::Server::run = sub { $lsp_ran = 1 };
        is(Lyn::Cli->run('lsp'), 0, 'cli lsp rc=0');
        is($lsp_ran, 1, 'cli lsp called Server->run');
    }

    # make:crud with broken bootstrap.pl + guessed fields warning
    open my $bfh, '>', "$dir/bootstrap.pl" or die $!;
    print $bfh "die 'broken boot';\n";
    close $bfh;
    Lyn::Db->reset;
    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('make:crud', 'Widget', $dir, '--force') });
    is($rc, 0, 'make:crud with broken bootstrap still succeeds');
    like($warn, qr/could not run.*bootstrap\.pl/s, 'make:crud warns on broken bootstrap.pl');
    like($warn, qr/no columns found for table/, 'make:crud warns when guessing placeholder fields');

    # check with diagnostics in both text and github formats
    open my $badfh, '>', "$dir/ui/pages/broken.lynp" or die $!;
    print $badfh "sub Bad () { return <div>unclosed; }\n";
    close $badfh;

    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('check', $dir) });
    is($rc, 1, 'check text returns 1 on error');
    like($out, qr/broken\.lynp:.*error:/, 'check text prints diagnostic');

    ($rc, $out, $warn) = _capture_out(sub { Lyn::Cli->run('check', '--format', 'github', $dir) });
    is($rc, 1, 'check github format returns 1 on error');
    like($out, qr/::error file=/, 'check github format prints annotation');
};

done_testing;
