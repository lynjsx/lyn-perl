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
    die "M4" if $ENV{LYN_T4};
    return (
        <div>
            <button onClick={sub { $n++ }}>
                {$label}
            </button>
            <span title={$ENV{LYN_T5} ? die("M5") : 'ok'}>{$n}</span>
            <Child name={$ENV{LYN_T6} ? die("M6") : 'kid'} />
            {$ENV{LYN_T7} ? die("M7") : $n}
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
my $err = error_of(sub { $proj->server_registry->invoke('rpc_fail', [1]) });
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

done_testing;
