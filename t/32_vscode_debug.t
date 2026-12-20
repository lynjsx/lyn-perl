use v5.34;
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib";
use Cwd qw(realpath);
use File::Find;
use File::Temp qw(tempdir);
use HTTP::Tiny;
use IO::Select;
use IO::Socket::INET;
use JSON::PP qw(decode_json);
use MIME::Base64 qw(decode_base64);

# Debugging in VS Code (docs/cli.md, "Debug in VS Code"): source maps of the dev server's browser code, compiled Perl
# that perl -d can set breakpoints in, the .vscode files of `lynp new`, and `lynp serve --reuse`.

BEGIN {
    delete @ENV{qw(LYN_ENV PLACK_ENV MOJO_MODE LYN_SPLIT_ROLE PERLDB_OPTS PERL5DB)};
    $ENV{LYN_APP_SECRET} = 's' x 40;
}
use Lyn::Cli;
use Lyn::Compiler::DebugCode;
use Lyn::Compiler::FileCompiler;
use Lyn::Http::App;
use Lyn::Http::Request;

my $CLI = realpath("$Bin/../bin/lynp");
my $DIR = realpath(tempdir(CLEANUP => 1));
my (@pids, @open);
END { local $?; kill KILL => @pids; waitpid($_, 0) for @pids }

my $PAGE = <<'LYNP';
my $API_KEY = 'server-only-key';

sub save_note($text) {
    my $clean = $text . substr($API_KEY, 0, 0);
    return $clean;
}

sub shout($text) {
    my $loud = uc($text);
    return $loud;
}

sub Index() {
    my $count = state(0);
    my $said = state('');
    my $size = 2;
    my $reset = sub {
        $count = 0;
    };
    my ($data, $status, $err, $loading, $run) = call(
        sub { $said = 'called'; return 1; }, lazy => 1);

    return (
        <main>
          <p>{$size}é</p>
          <b>{shout("c$count")}</b>
          <button
            id="add"
            onClick={sub {
              # one more
              $count++;
              if ($count > 1) {
                $said = "N$count";
              } else {
                $said = "first";
              }
              for my $x (1, 2) { $count += 0 * $x; }
              eval {
                $said = $said . '';
              };
              if ($@) { $said = 'failed'; }
            }}>{$count}</button>
          <button id="one" onClick={sub { $count += 10; $said = save_note('x') }}>{$said}</button>
          <button id="reset" onClick={$reset}>reset</button>
          <ul>{map { my $i = $_; <li onClick={sub { $count = $i }}>{$i + $count}</li> } (1, 2)}</ul>
        </main>
    );
}
LYNP
my @SRC = split /\n/, $PAGE, -1;

sub write_file ($path, $text) {
    open my $fh, '>:encoding(UTF-8)', $path or die "$path: $!";
    print $fh $text;
    close $fh;
}

mkdir "$DIR/$_" for qw(site site/ui site/ui/pages);
write_file("$DIR/site/lyn.json", '{"navigation":"spa"}');
write_file("$DIR/site/ui/pages/index.lynp", $PAGE);

sub page ($dev) {
    my $res = Lyn::Http::App->from_dir("$DIR/site", dev => $dev)->handle(Lyn::Http::Request->new(method => 'GET', path => '/'));
    is($res->status, 200, 'the page renders') or diag substr($res->body, 0, 600);
    return $res->body;
}
sub scripts ($body) { return $body =~ m{<script data-lyn-components>(.*?)</script>}sg }

sub vlq ($text) {
    my %digit; @digit{ 'A' .. 'Z', 'a' .. 'z', 0 .. 9, '+', '/' } = 0 .. 63;
    my (@out, $value, $shift);
    for my $c (split //, $text) {
        $value += ($digit{$c} & 31) << ($shift // 0);
        $shift += 5;
        next if $digit{$c} & 32;
        push @out, $value & 1 ? -($value >> 1) : $value >> 1;
        ($value, $shift) = (0, 0);
    }
    return @out;
}

# ([[generated line, the .lynp line it is from or undef], ...], the map)
sub decoded ($script) {
    my $map  = decode_json(decode_base64($script =~ m{base64,([A-Za-z0-9+/=]+)} ? $1 : ''));
    my $line = 0;
    my @from = map {
        my @fields = vlq($_);
        @fields >= 4 ? do { $line += $fields[2]; $line + 1 } : undef;
    } split /;/, $map->{mappings}, -1;
    my @lines = split /\n/, $script, -1;
    return ([ map { [ $lines[$_], $from[$_] ] } 0 .. $#from ], $map);
}

# --- Browser --------------------------------------------------------------------------------------------------------

my $dev  = page(1);
my $prod = page(0);

subtest 'a handler maps to its lines and shares none with code that runs when the page loads' => sub {
    my ($script) = grep { /__lyn\.register\("Index"/ } scripts($dev);
    my ($lines, $map) = decoded($script);
    like($script, qr{\n//# sourceURL=lyn:///index\.lynp\.Index\.js\n}, 'a script of its own in the debugger');
    is_deeply($map->{sources}, ["file://$DIR/site/ui/pages/index.lynp"], 'the file');
    for (
        [ 's.count = __pe.pl.inc(s.count);', '$count++' ],
        [ 'if ((__pe.pl.num(s.count) > 1))', 'if ($count > 1)' ],
        [ 's.said = ("N"',       '$said = "N$count"' ],
        [ 's.said = "first"',    '$said = "first"' ],
        [ 'for (const $x',       'for my $x' ],
        [ 'try {',               'eval {' ],
        [ 's.said = (__pe.pl.str(s.said)', '$said = $said' ],
        [ 's.said = "failed"',   '$said = \'failed\'' ],
        [ 's.count = (__pe.pl.num(s.count) + 10)', '$count += 10' ],
        [ 'save_note',           'save_note(' ],
        [ 's.count = 0;',        '$count = 0;' ],
        [ 's.count = $i;',       '$count = $i' ],
        [ 's.said = "called"',   'called' ],
    ) {
        my ($js, $perl) = @$_;
        my ($at) = grep { index($_->[0], $js) >= 0 } @$lines;
        ok($at && $at->[1] && index($SRC[ $at->[1] - 1 ], $perl) >= 0, "$js is from: $perl")
            or diag explain $lines;
    }
    my @mapped = grep { defined $_->[1] } @$lines;
    ok(@mapped > 12, 'lines with a source');
    ok(!(grep { $_->[0] =~ /__lyn\.register|texts:|blocks:|\(s, p\) =>/ } @mapped), 'none of them has code that runs at load');
};

subtest 'a helper is a script of its own' => sub {
    my ($script) = grep { /\A\n__pe\.fn\.shout/ } scripts($dev);
    like($script, qr{//# sourceURL=lyn:///index\.lynp\.shout\.js}, 'its name');
    my ($lines) = decoded($script);
    is_deeply([ grep { defined } map { $_->[1] } @$lines ], [ 9, 10 ], 'its lines');
};

subtest 'the maps have no server code' => sub {
    my @maps = map { decode_base64($_) } $dev =~ m{base64,([A-Za-z0-9+/=]+)}g;
    ok(@maps >= 2, 'maps');
    ok(!(grep { exists decode_json($_)->{sourcesContent} } @maps), 'no text of the file');
    unlike(join('', $dev, @maps), qr/server-only-key/, 'no secret');
};

subtest 'production has no map, and the same code' => sub {
    unlike($prod, qr/sourceMappingURL|sourceURL|[\x01\x02]/, 'nothing for debuggers');
    my $c = Lyn::Compiler::FileCompiler->compile_file("$DIR/site/ui/pages/index.lynp");
    ok(!exists $c->{debug_js}, 'only made when asked for');
    my @scripts = grep { !/\A\n__pe\.pl=/ } scripts($prod);
    is_deeply(\@scripts, [ map { "\n$_\n" } $c->{js_browser_fn}, $c->{js_components}{Index} ], 'the code as it was');
    local $ENV{LYN_ENV} = 'production';
    local $SIG{__WARN__} = sub { };    # (that it ignores dev => 1)
    unlike(page(1), qr/sourceMappingURL|sourceURL/, 'LYN_ENV=production');
};

subtest 'compiling for debuggers changes nothing else' => sub {
    my @files;
    find({ no_chdir => 1, wanted => sub { push @files, $_ if /\.lynp\z/ } }, "$Bin/../examples", "$Bin/../lib");
    ok(@files > 20, scalar(@files) . ' files');
    for my $file (@files) {
        my $plain = Lyn::Compiler::FileCompiler->compile_file($file);
        my $debug = Lyn::Compiler::FileCompiler->compile_file($file, debug => 1);
        my $js    = delete $debug->{debug_js};
        my @bad   = grep { JSON::PP->new->canonical->allow_nonref->encode($plain->{$_} // '') ne JSON::PP->new->canonical->allow_nonref->encode($debug->{$_} // '') }
            qw(perl_code js_components js_browser_fn meta);
        # (code without a map is code whose marks could not be taken out again)
        push @bad, grep { length $plain->{js_components}{$_} && $js->{components}{$_} !~ /sourceMappingURL/ } keys %{ $plain->{js_components} };
        push @bad, 'a function' if grep { !/sourceMappingURL/ } @{ $js->{functions} };
        is("@bad", '', $file);
    }
};

SKIP: {
    skip 'node not installed', 1 if system('node -v >/dev/null 2>&1');
    subtest 'the code for debuggers runs' => sub {
        my $js = join "\n;", scripts($dev);
        write_file("$DIR/run.cjs", <<'JS' . "\n$js\n" . <<'JS');
const defs = {};
globalThis.window = globalThis;
globalThis.__pe = { fn: {}, php: { strval: String } };
globalThis.__lyn = { register: (n, d) => { defs[n] = d; }, callServer: async (f, a) => `${f}:${a[0]}` };
JS
(async () => {
  const d = defs.Index, s = { count: 0, said: '' };
  const click = async (i) => { await d.events[i].fn(s, {}, {}); };
  const seen = [];
  await click(0); seen.push([s.count, s.said]);
  await click(0); seen.push([s.count, s.said]);
  await click(1); seen.push([s.count, s.said]);
  await click(2); seen.push([s.count]);
  console.log(JSON.stringify(seen));
})();
JS
        my $out = `node $DIR/run.cjs 2>&1`;
        is($out, qq{[[1,"first"],[2,"N2"],[12,"save_note:x"],[0]]\n}, 'its handlers');
    };
}

# --- lynp new -------------------------------------------------------------------------------------------------------

sub quiet ($code) {
    open my $old, '>&', \*STDOUT or die $!;
    open STDOUT, '>', '/dev/null' or die $!;
    my $res = $code->();
    open STDOUT, '>&', $old or die $!;
    return $res;
}
sub slurp ($path) { open my $fh, '<:raw', $path or die "$path: $!"; local $/; return <$fh> }

is(quiet(sub { Lyn::Cli->run('new', "$DIR/app") }), 0, 'lynp new');
my %vs = map { $_ => decode_json(slurp("$DIR/app/.vscode/$_")) } qw(launch.json tasks.json settings.json);
my ($serve_task, $wait_task) = @{ $vs{'tasks.json'}{tasks} };
my $ready = qr/$serve_task->{problemMatcher}{background}{endsPattern}/;

subtest 'the files of lynp new fit together' => sub {
    my %label = map { $_->{label} => 1 } @{ $vs{'tasks.json'}{tasks} };
    my @conf  = @{ $vs{'launch.json'}{configurations} };
    my %name  = map { $_->{name} => 1 } @conf;
    is_deeply([ map { $_->{name} } @conf ], [ 'Lyn: browser only', 'Lyn: server only', 'Lyn: browser at 8090' ], 'the options');
    ok($label{ $_->{preLaunchTask} }, "task $_->{preLaunchTask}") for grep { $_->{preLaunchTask} } @conf;
    is_deeply([ map { $_->{name} } @{ $vs{'launch.json'}{compounds} } ], ['Lyn: full stack (server + browser)'], 'the compound');
    ok($name{$_}, "option $_") for map { @{ $_->{configurations} } } @{ $vs{'launch.json'}{compounds} };
    is_deeply($vs{'settings.json'}, { 'debug.allowBreakpointsEverywhere' => JSON::PP::true }, 'settings');
    my ($server) = grep { $_->{type} eq 'perl' } @conf;
    ok(-f $server->{program} =~ s/\$\{workspaceFolder\}/$DIR\/app/r, 'the program that the server option runs');
};

subtest 'lynp new keeps files that are there' => sub {
    write_file("$DIR/app/.vscode/launch.json", 'mine');
    unlink "$DIR/app/.vscode/tasks.json";
    quiet(sub { Lyn::Cli->run('new', "$DIR/app") });
    is(slurp("$DIR/app/.vscode/launch.json"), 'mine', 'launch.json');
    ok(-f "$DIR/app/.vscode/tasks.json", 'the missing one is written');
};

subtest 'the documented files are the ones lynp new writes' => sub {
    my $docs = slurp("$Bin/../docs/cli.md");
    my @json = grep { defined } map { eval { decode_json($_) } } $docs =~ /^```json\n(.*?)^```/msg;
    my $text = JSON::PP->new->canonical;
    for my $file (sort keys %vs) {
        ok(scalar(grep { $text->encode($_) eq $text->encode($vs{$file}) } @json), $file);
    }
    ok(index($docs, "```perl\n" . slurp("$DIR/app/.vscode/serve.pl") . '```') >= 0, 'serve.pl');
};

# --- lynp serve -----------------------------------------------------------------------------------------------------

sub free_port () { return IO::Socket::INET->new(LocalHost => '127.0.0.1', LocalPort => 0, Listen => 1)->sockport }

sub lynp (@args) {
    my $pid = open my $out, '-|';
    if (!$pid) { open STDERR, '>&', \*STDOUT; exec $^X, $CLI, @args; exit 127 }
    my $said = do { local $/; <$out> };
    close $out;
    return ($said, $? >> 8);
}

# Starts a program and gives what it prints until $until comes
sub start ($until, @cmd) {
    my $pid = open my $out, '-|';
    if (!$pid) { open STDERR, '>&', \*STDOUT; exec @cmd; exit 127 }
    push @pids, $pid;
    push @open, $out;    # (closing it would wait for the program)
    return ($out, defined($until) ? read_until($out, $until) : '');
}

sub read_until ($fh, $until, $seconds = 30) {
    my ($said, $end) = ('', time() + $seconds);
    while ($said !~ $until) {
        my $left = $end - time();
        last if $left <= 0 || !IO::Select->new($fh)->can_read($left) || !sysread($fh, $said, 4096, length $said);
    }
    return $said;
}

subtest 'lynp serve --reuse' => sub {
    my $port = free_port();
    my ($out, $said) = start(qr/admin\n/, $^X, $CLI, 'serve', "$DIR/site", '--port', $port);
    like($said, $ready, 'the task sees that the server runs, as soon as it does');

    ($said, my $status) = lynp('serve', "$DIR/site", '--reuse', '--port', $port);
    is($status, 0, 'this project: fine');
    like($said, $ready, 'the task sees it');

    ($said, $status) = lynp('serve', "$DIR/site", '--port', $port);
    is($status, 1, 'without --reuse: an error');
    like($said, qr/\A127\.0\.0\.1:$port is already in use by another program/, 'that says why');
    unlike($said, $ready, 'and not that it runs');

    ($said, $status) = lynp('serve', "$DIR/app", '--reuse', '--port', $port);
    is($status, 1, 'another project: an error');
    like($said, qr/already in use by another server/, 'that says why');
    unlike($said, $ready, 'and not that it runs');

    my @wait = map { s/8090/$port/gr } $wait_task->{command} eq 'perl' ? $^X : $wait_task->{command}, @{ $wait_task->{args} };
    is(system(@wait), 0, 'the wait of the full stack option');
};

subtest 'the project is named by a hash, in development only' => sub {
    my $get = sub (%opts) {
        return Lyn::Http::App->from_dir("$DIR/site", %opts)->handle(Lyn::Http::Request->new(method => 'GET', path => '/_lyn/hmr', remote_addr => '127.0.0.1'));
    };
    like($get->(dev => 1)->header('X-Lyn-Project'), qr/\A[0-9a-f]{16}\z/, 'development');
    is($get->(dev => 0)->header('X-Lyn-Project'), undef, 'production');
};

# --- Server ---------------------------------------------------------------------------------------------------------

# What the Perl Debug extension does: the debugger connects to a port, and gets the extension's commands
subtest 'breakpoints stop in components and server functions' => sub {
    my $listen = IO::Socket::INET->new(LocalHost => '127.0.0.1', LocalPort => 0, Listen => 1) or die $!;
    my $port   = free_port();
    rename "$DIR/app/.vscode/serve.pl", "$DIR/site/serve.pl" or die $!;
    my $cwd = Cwd::getcwd();
    chdir "$DIR/site" or die $!;
    my ($out) = do {
        local $ENV{PERLDB_OPTS} = 'RemotePort=localhost:' . $listen->sockport;
        local $ENV{PERL5LIB}    = join ':', realpath("$Bin/../lib"), $ENV{PERL5LIB} // ();
        start(undef, $^X, '-d', "$DIR/site/serve.pl", '--port', $port);
    };
    chdir $cwd or die $!;
    ok(IO::Select->new($listen)->can_read(30), 'the debugger connects') or return;
    my $db = $listen->accept;
    my $prompt = qr/DB<+\d+>+ \z/;
    my $ask = sub ($command) { syswrite $db, "$command\n"; return read_until($db, $prompt) };
    read_until($db, $prompt);

    $ask->($_) for 'o warnLevel=0', '$DB::single = 1;';
    unlike($ask->('f ui/pages/index.lynp'), qr/No file matching/, 'the page is known before the program runs');
    unlike($ask->('b 16'), qr/not breakable/, 'a breakpoint in the component');
    $ask->('b 5');
    syswrite $db, "c\n";
    like(read_until($out, $ready), $ready, 'the server runs');

    my $request = sub (@args) {
        my $pid = open my $fh, '-|';
        if (!$pid) {
            my $http = HTTP::Tiny->new(timeout => 60);
            my $res  = @args ? $http->post("http://127.0.0.1:$port/_lyn/rpc",
                { headers => { 'Content-Type' => 'application/json', 'X-Lyn-Rpc' => 1 }, content => $args[0] }) : $http->get("http://127.0.0.1:$port/");
            print "$res->{status} $res->{content}";
            close STDOUT;
            require POSIX;
            POSIX::_exit(0);
        }
        return $fh;
    };
    my $rest = sub ($fh) { local $/; my $got = <$fh>; close $fh; return $got };

    my $page = $request->();
    like(read_until($db, $prompt), qr{\(\Q$DIR\E/site/ui/pages/index\.lynp:16\)}, 'it stops in the component');
    like($ask->('p "<$count>"'), qr/<0>/, 'a variable');
    syswrite $db, "c\n";
    like($rest->($page), qr/\A200 .*<p>2\xC3\xA9</s, 'and goes on');

    my $rpc = $request->('{"fn":"save_note","args":["hi"]}');
    like(read_until($db, $prompt), qr{index\.lynp:5\)}, 'it stops in a server function');
    like($ask->('p "<$clean>"'), qr/<hi>/, 'its variable');

    # Saved while it runs: the breakpoints hold in the new code
    write_file("$DIR/site/ui/pages/index.lynp", $PAGE =~ s/my \$size = 2;/my \$size = 345;/r);
    syswrite $db, "c\n";
    like($rest->($rpc), qr/\A200 .*hi/s, 'and goes on');
    $page = $request->();
    like(read_until($db, $prompt), qr{index\.lynp:16\)}, 'after a hot reload too');
    $ask->('n');
    like($ask->('p "<$size>"'), qr/<345>/, 'in the new code');
    $ask->('f ui/pages/index.lynp');
    $ask->('B 16');
    syswrite $db, "c\n";
    like($rest->($page), qr/345/, 'the new page');
    like($rest->($request->()), qr/\A200 .*345/s, 'a breakpoint that is taken away no longer stops it');
};

done_testing;
