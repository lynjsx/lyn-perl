use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);

use Lyn::Http::App;
use Lyn::Project;
use Lyn::Auth;

# Runtime and compile errors in .lynp code must name the .lynp file and source line (via `#line` directives in
# the generated Perl), not `(eval N) line M`, including code that follows multi-line JSX.
Lyn::Auth->secret('test-secret-0123456789abcdef0123456789abcdef');

sub write_file ($path, $content) {
    open my $fh, '>', $path or die "$path: $!";
    print {$fh} $content;
    close $fh;
}

my $dir = tempdir(CLEANUP => 1);
make_path("$dir/ui/pages", "$dir/ui/components");
my $page = "$dir/ui/pages/index.lynp";
my $src = <<'LYNP';
our $FLAG = 1;

sub card_html($t) {
    my $h = (
        <div class="card">
            <b>{$t}</b>
            <i>x</i>
        </div>
    );
    die "M1" if $t eq 'm1';
    return $h;
}

sub rpc_fail(
    $x
) {
    my $y = $x * 2;
    die "M2";
}

sub Static() {
    my $who = 'world';
    return (
        <section>
            <p>Hello
               multi-line text {$who}</p>
            <ul>
                {map {
                    <li>{$_}</li>
                } (1, 2)}
            </ul>
            <p>{
                $ENV{LYN_T3} ? die("M3") : 'ok'
            }</p>
        </section>
    );
}

sub Inter() {
    my $n = state(0);
    my $label = 'go';
    my $t = { 5 => $ENV{LYN_T5}, 6 => $ENV{LYN_T6}, 7 => $ENV{LYN_T7} };
    die "M4" if $ENV{LYN_T4};
    return (
        <div>
            <button onClick={sub { $n++ }}>
                {$label}
            </button>
            <span title={$t->{5} ? die("M5") : 'ok'}>{$n}</span>
            <Child name={$t->{6} ? die("M6") : 'kid'} />
            {$t->{7} ? die("M7") : $n}
        </div>
    );
}

sub Home() { return (<p>home</p>); }
LYNP
write_file($page, $src);
write_file("$dir/ui/components/Child.lynp", "sub Child(\$name = '') {\n    return (<em>{\$name}</em>);\n}\n");

my @lines = split /\n/, $src;
sub line_of ($marker) {
    for my $i (0 .. $#lines) { return $i + 1 if $lines[$i] =~ /"\Q$marker\E"/ }
    die "no marker $marker";
}

my $app  = Lyn::Http::App->from_dir($dir);
my $proj = $app->{project};
local $Lyn::Project::ACTIVE_PROJECT = $proj;
my $pkg = $proj->components->{Static}{package};

sub error_of ($code) {
    local $@;
    return eval { $code->(); 1 } ? '' : "$@";
}

sub is_at ($err, $marker) {
    like($err, qr/\A\Q$marker\E at \Q$page\E line (\d+)\./, "$marker names the .lynp file");
    my ($got) = $err =~ / line (\d+)\./;
    is($got, line_of($marker), "$marker reports source line " . line_of($marker));
}

{
    no strict 'refs';
    is_at(error_of(sub { &{"${pkg}::card_html"}('m1') }), 'M1');   # after multi-line JSX in a helper
    is_at(error_of(sub { &{"${pkg}::rpc_fail"}(1) }),     'M2');   # multi-line signature
}
is_at(error_of(sub { local $ENV{LYN_T3} = 1; Lyn::Project::render_component('Static', {}) }), 'M3');
is_at(error_of(sub { local $ENV{"LYN_T$_"} = 1; Lyn::Project::render_component('Inter', {}) }), "M$_") for 4 .. 7;

# RPC errors surface the mapped location in dev
# (no browser code calls rpc_fail: as a signed call between services, it answers)
my $err = error_of(sub { $proj->server_registry->invoke('rpc_fail', [1], service => 1) });
like($err, qr/M2 at \Q$page\E line ${\ line_of('M2') }\./, 'RPC invocation error is mapped to the .lynp line');

# Rendering still works when nothing throws
like(Lyn::Project::render_component('Static', {}), qr{<li>1</li><li>2</li>}, 'static component renders');
like(Lyn::Project::render_component('Inter', {}), qr{<span title="ok"}, 'interactive component renders');

# Compile errors (`lynp check`, LSP diagnostics) carry the real line instead of line 1
my $bad_dir = tempdir(CLEANUP => 1);
make_path("$bad_dir/ui/pages");
write_file("$bad_dir/ui/pages/index.lynp", <<'LYNP');
sub Home() {
    return (
        <div>
            <p>x</p>
        </div>
    );
}

sub broken($a) {
    my $y = $a + ;
    return $y;
}
LYNP
my $bad = Lyn::Project->new(Lyn::Config->load($bad_dir));
my ($diag) = @{ $bad->check_all->{diagnostics} };
ok($diag, 'syntax error is reported');
is($diag->{line}, 10, 'syntax error diagnostic points at the .lynp line');
like($diag->{message}, qr/line 10\b/, 'diagnostic message names the .lynp line');
unlike($diag->{message}, qr/\(eval \d+\)/, 'diagnostic message has no (eval N) location');

# --- LSP: Perl syntax diagnostics -----------------------------------------------------------------------
{
    require Lyn::Lsp::Server;
    require Time::HiRes;
    my $lsp = Lyn::Lsp::Server->new;
    my $open = sub ($uri, $text, $srv = $lsp) {
        my $r = $srv->handle_message({ jsonrpc => '2.0', method => 'textDocument/didOpen',
                                      params => { textDocument => { uri => $uri, text => $text } } });
        return $r->[0]{params}{diagnostics};
    };

    my $app_dir = tempdir(CLEANUP => 1);
    make_path("$app_dir/ui/pages", "$app_dir/lib/My");
    write_file("$app_dir/lib/My/Helper.pm", "package My::Helper; sub hi { 'hi' } 1;\n");
    my $file = "$app_dir/ui/pages/index.lynp";
    my $text = <<'LYNP';
use My::Helper;

sub label() {
    my @a = (1, 2);
    my $x = @a[0];
    return "h\x{e9}llo $x";
}

sub Home() {
    my $t = label();
    return (
        <div title={$t}>
            <p>{$t}</p>
        </div>
    );
}

sub broken($a) {
    my $y = $a + ;
    return $y;
}
LYNP
    my $d = $open->("file://$file", $text);
    my %by_line = map { ($_->{range}{start}{line} + 1) => $_ } @$d;
    ok($by_line{19} && $by_line{19}{severity} == 1, 'LSP: Perl syntax error reported as an error');
    like($by_line{19}{message} // '', qr/\Asyntax error\b/, 'LSP: syntax error message');
    unlike(join("\n", map { $_->{message} } @$d), qr/ at \S+ line \d|\(eval \d+\)|<STDIN>/, 'LSP: messages carry no file/eval/STDIN location noise');
    if ($] < 5.038) {
        ok($by_line{20} && $by_line{20}{message} =~ /Global symbol "\$y"/, 'LSP: strict error on the following line');
    } else {
        # Perl 5.38+ stops compiling at the first syntax error, so the follow-on strict error isn't reported
        ok(!$by_line{20}, 'LSP: no follow-on error after the syntax error (Perl 5.38+ stops at it)');
    }
    ok($by_line{5} && $by_line{5}{severity} == 2, 'LSP: compile-time warning reported as a warning');
    is($by_line{5}{range}{end}{character}, length('    my $x = @a[0];'), 'LSP: range spans the source line');
    ok(!grep({ $_->{message} =~ /My::Helper|My\/Helper/ } @$d), "LSP: the app's lib/ is on \@INC");
    is($by_line{1}, undef, 'LSP: no diagnostic for the resolvable use line');

    is_deeply($open->("file://$file", <<'LYNP'), [], 'LSP: a clean file has no diagnostics');
sub Home() {
    my $n = state(0);
    return (<button onClick={sub { $n++ }}>{$n}</button>);
}
LYNP

    my $missing = $open->("file://$app_dir/ui/pages/m.lynp", "use No::Such::Lyn::Module;\nsub M() { return (<p>x</p>); }\n");
    is(scalar(@$missing), 1, 'LSP: one diagnostic for a missing module');
    is($missing->[0]{severity}, 2, 'LSP: a missing module is a warning (editor @INC may differ)');
    unlike($missing->[0]{message}, qr/\@INC contains/, 'LSP: @INC dump trimmed');

    my $untitled = $open->('untitled:Untitled-1', "sub f() {\n    my \$q = (1 + ;\n}\n");
    ok((grep { $_->{range}{start}{line} == 1 && $_->{severity} == 1 } @$untitled), 'LSP: unsaved buffers are checked too');

    # Top-level code is compiled, never run; a hanging BEGIN is cut off by the timeout
    my $marker = "$app_dir/ran";
    $open->("file://$app_dir/ui/pages/r.lynp", "open my \$fh, '>', '$marker';\nsub R() { return (<p>x</p>); }\n");
    ok(!-e $marker, 'LSP: top-level statements are not executed');
    my $slow = Lyn::Lsp::Server->new(perl_timeout => 1);
    my $t0 = Time::HiRes::time();
    my $hang = $open->("file://$app_dir/ui/pages/h.lynp", "BEGIN { sleep 30 }\nsub H() { return (<p>x</p>); }\n", $slow);
    ok(Time::HiRes::time() - $t0 < 5, 'LSP: a hanging compile is killed after the timeout');
    is_deeply($hang, [], 'LSP: no diagnostics when the check times out');

    my $off = Lyn::Lsp::Server->new(perl_check => 0);
    is_deeply($open->("file://$file", $text, $off), [], 'LSP: perl_check => 0 disables Perl diagnostics');
}

done_testing;
