use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use Lyn::Http::App;
use LynTest::App qw(app_dir ask spew);

# What a visitor typed or chose in a served page before its scripts ran, in inputs inside a block: it stays when the
# server wrote the input for the state's value. t/js/typed-before.cjs, whose cases are lyn-php's, runs the page in the
# small DOM of fake-dom.cjs and in jsdom, which has a browser's own rules for inputs.
plan skip_all => 'node is not available' if !$ENV{CI} && system('node --version >/dev/null 2>&1') != 0;

# The inputs in a block (IN: keep) and in one inside another (copy)
my $FIELDS = <<'LYNP';
<input id="IN-text" value={$text} onInput={sub ($ev) { $text = $ev->{target}{value} }}/>
<input id="IN-search" type="search" value={$text}/>
<input id="IN-email" type="email" value={$mail}/>
<input id="IN-number" type="number" value={$num} onInput={sub ($ev) { $num = int($ev->{target}{value}) }}/>
<input id="IN-range" type="range" value={$num}/>
<input id="IN-date" type="date" value={$day}/>
<input id="IN-null" value={$none}/>
<input id="IN-false" value={$no}/>
<input id="IN-zero" value={$zero}/>
<input id="IN-true" value={$yes}/>
<input id="IN-free" type="range"/>
<input id="IN-hidden" type="hidden" value={$text}/>
<input id="IN-file" type="file"/>
<input id="IN-on" type="checkbox" value={$text} checked={$yes} onChange={sub ($ev) { $yes = $ev->{target}{checked} }}/>
<input id="IN-off" type="checkbox" value={$none} checked={$no}/>
<input id="IN-left" type="checkbox" checked={$yes}/>
<input id="IN-alone" type="radio" value={$none} checked={$yes}/>
<input id="IN-a" type="radio" name="IN" value="a" checked={$pick eq 'a'}/>
<input id="IN-b" type="radio" name="IN" value="b" checked={$pick eq 'b'}/>
<input id="IN-c" type="radio" name="IN" value="c" checked={$pick eq 'c'}/>
LYNP
my ($keep, $copy) = map { $FIELDS =~ s/\bIN\b/$_/gr } qw(keep copy);

my $app = Lyn::Http::App->from_dir(app_dir('lyn.json' => '{"navigation": "mpa"}', 'ui/pages/index.lynp' => <<"LYNP"));
use JSON::PP;

sub Index() {
    my \$n = state(0);
    my \$open = state(JSON::PP::true);
    my \$text = state('saved');
    my \$mail = state('saved\@example.com');
    my \$num = state(5);
    my \$day = state('2026-01-02');
    my \$none = state(undef);
    my \$no = state(JSON::PP::false);
    my \$zero = state(0);
    my \$yes = state(JSON::PP::true);
    my \$pick = state('a');
    my \$rows = state([1, 2, 3]);
    return (<form>
        <p id="n">{\$n}</p>
        <div>{\$open ? <section>{\$n}$keep<input id="both-keep" type="radio" name="both" checked={\$pick eq 'b'}/></section> : ''}</div>
        <div>{\$open ? <section><b>x</b><i>{\$n}</i>{\$n >= 0 ? <u>$copy<input id="both-copy" type="radio" name="both" checked={\$pick eq 'a'}/></u> : ''}</section> : ''}</div>
        <ul>{map { my \$r = \$_; <li key={\$r}><b>{\$n}</b>{\$r > 0 ? <u><input id={'row-' . \$r} type="radio" name="row" checked={\$r == \$zero + 1}/></u> : undef}</li> } \@\$rows}</ul>
    </form>);
}
LYNP

my $page = ask($app, GET => '/');
is($page->{status}, 200, 'the page') or diag $page->{body};
like($page->{body}, qr/<input id="keep-text"[^>]* value="saved"/, 'the server fills the inputs in');
# (with the runtime's scripts in it instead of their addresses)
my $html = $page->{body} =~ s{<script\b([^>]*?) src="([^"]*)"([^>]*)></script>}{
    my $script = ask($app, GET => $2);
    is($script->{status}, 200, 'a script of the page');
    '<script>' . ($script->{body} =~ s{</script}{<\\/script}gr) . '</script>';
}ger;
my $file = app_dir('page.html' => $html) . '/page.html';

my $have = -d "$RealBin/../node_modules/jsdom";
ok($have, 'CI has jsdom (npm ci --ignore-scripts)') if $ENV{CI};
diag 'Not run with jsdom: npm ci --ignore-scripts' unless $have;
for my $dom ('fake', $have ? 'jsdom' : ()) {
    for my $case (qw(inputs untouched typed reported chosen anotherState anotherChoice chosenFile)) {
        open my $out, '-|', 'node', "$RealBin/js/typed-before.cjs", $file, $case, $dom or die $!;
        my $said = do { local $/; <$out> } // '';
        close $out;
        is($said, "$case: ok\n", "$case in $dom");
    }
}
done_testing;
