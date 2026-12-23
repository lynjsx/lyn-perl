use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use utf8;
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use Lyn::Compiler::FileCompiler;
use Lyn::Http::App;
use LynTest::App qw(app_dir ask spew);

# Event handlers must be subs, and <select value={...}> shows its option without JavaScript too
binmode Test::More->builder->$_, ':encoding(UTF-8)' for qw(output failure_output todo_output);
$ENV{LYN_APP_SECRET} = 'handlers-test-secret-0123456789abcdef';

sub compiled ($source) {
    my @warned;
    local $SIG{__WARN__} = sub { push @warned, @_ };
    my $c = eval { Lyn::Compiler::FileCompiler->compile_source($source, file => 'Page.lynp') };
    return ($c, $@, "@warned");
}

subtest 'a handler that is no sub' => sub {
    for my $code ('$n++', '$n = 5', '\&foo', '"x"', '$save', 'foo()', '$n ? sub { $n++; } : undef', '$h{click}', 'sub', '{ $n++; }') {
        my ($c, $err, $warned) = compiled("sub foo { return 1; }\nsub Page() {\n    my \$n = state(1);\n    return <button onClick={$code}>{\$n}</button>;\n}\n");
        ok(!$c, "onClick={$code}");
        like("$err", qr/\APage\.lynp:4:1: in browser code, `\Q$code\E` is no handler: write `sub \{ \.\.\. \}`/, 'is an error on its line that says what to write');
        is($warned, '', "and no warning from the compiler's own code");
    }
    my (undef, $err) = compiled("sub Page() { my \$n = state(1); return <button onClick={" . join(' + ', ('$n') x 40) . "}>{\$n}</button>; }\n");
    like("$err", qr/`\$n \+ [^`]{55,60}\.\.\.` is no handler/, 'a long one is cut short');
    for my $code ('sub { $n++; }', 'sub ($ev) { $n = $ev->{target}{value}; }', '$save', '$either', '$run', 'undef') {
        my ($c, $err, $warned) = compiled(<<"LYNP");
sub Page() {
    my \$n = state(1);
    my \$save = sub { \$n = 2; };
    my \$either = sub { \$n = 3; };
    if (\$n > 1) { \$either = sub { \$n = 2; }; }
    my (\$data, \$status, \$error, \$loading, \$run) = call(sub { return 1; });
    return <button onClick={$code}>{\$n}</button>;
}
LYNP
        ok($c, "onClick={$code}") or diag "$err";
        is($warned, '', 'without a warning');
    }
};

sub page (%files) { return ask(Lyn::Http::App->from_dir(app_dir(%files)), GET => '/')->{body} }
sub options ($html) { return [ map { s/\s*data-pe-\w+="[^"]*"//gr } $html =~ /<option[^>]*>/g ] }

subtest 'a select shows the option of its value' => sub {
    my $select = sub ($attr, $options, $before = '') { return page('ui/pages/index.lynp' => "sub Home() { $before return <form><select $attr>$options</select></form>; }\n") };
    my $AB = '<option value="a">A</option><option value="b">B</option><option value="b">B again</option>';
    my $b  = [ '<option value="a">', '<option value="b" selected>', '<option value="b">' ];
    my $none = [ '<option value="a">', '<option value="b">', '<option value="b">' ];
    is_deeply(options($select->('value={$v}', $AB, q{my $v = 'b';})), $b, 'a value');
    is_deeply(options($select->('value="b"', $AB)), $b, 'a text');
    is_deeply(options($select->('value={$v}', $AB, q{my $v = state('b');})), $b, 'state');
    is_deeply(options($select->('value={$v} onChange={sub ($ev) { $v = $ev->{target}{value}; }}', $AB, q{my $v = state('b');})), $b, 'with a handler');
    is_deeply(options($select->('value={$v}', $AB, q{my $v = 'z';})), $none, 'one that no option has');
    is_deeply(options($select->('value={$v}', $AB, 'my $v;')), $none, 'none');
    is_deeply(options($select->('id="x"', $AB)), $none, 'a select without a value');
    unlike($select->('value={$v}', $AB, q{my $v = 'b';}), qr/<select[^>]*value=/, 'the select has no such attribute in HTML');
    like($select->('value', $AB), qr/<select value>/, 'one without a value stays');

    is_deeply(options($select->('value={$v}', '<option>A</option><option> two  <b>w</b>ords </option>', q{my $v = 'two words';})), [ '<option>', '<option selected>' ], 'an option without a value has its text as one');
    is_deeply(options($select->('value={$v}', '<option value="">choose</option><option value="0">0</option>', 'my $v;')), [ '<option value="" selected>', '<option value="0">' ], 'undef is the empty one');
    is_deeply(options($select->('value={$v}', '<option value="">choose</option><option value="0">0</option>', 'my $v = 0;')), [ '<option value="">', '<option value="0" selected>' ], 'zero is not');
    is_deeply(options($select->('value={$v}', '<option value="">choose</option><option value="0">0</option><option value="1">1</option>', "my \$v = $_->[0];")), $_->[1], "$_->[0]")
        for [ 'JSON::PP::false', [ '<option value="" selected>', '<option value="0">', '<option value="1">' ] ], [ 'JSON::PP::true', [ '<option value="">', '<option value="0">', '<option value="1" selected>' ] ];
    is_deeply(options($select->('value={$v} multiple', $AB . '<option value="c" selected>C</option>', q{my $v = ['a', 'b'];})),
        [ '<option value="a" selected>', '<option value="b" selected>', '<option value="b" selected>', '<option value="c">' ], 'a list of values, and no other');
    is_deeply(options($select->('value={$v}', '<optgroup label="g">{map { <option value={$_}>{uc $_}</option> } @o}</optgroup>', q{my $v = q(é"<&'); my @o = ('a', $v);}))->[0], '<option value="a">', 'from a list, in a group');
    like($select->('value={$v}', '<optgroup label="g">{map { <option value={$_}>{uc $_}</option> } @o}</optgroup>', q{my $v = q(é"<&'); my @o = ('a', $v);}), qr/<option value="[^">]+" selected>/, 'with letters that HTML escapes');
};

subtest 'attributes of an option' => sub {
    my $html = Lyn::Runtime::Helpers::_lyn_select_options('b', '<option value="a" selected title="is selected here > there">x</option><option data-x=" value=" value="b" selected="selected">y</option><option>&#98;</option>');
    is($html, '<option value="a" title="is selected here > there">x</option><option data-x=" value=" value="b" selected>y</option><option>&#98;</option>', 'stay as they are');
    is(Lyn::Runtime::Helpers::_lyn_unescape('&#233;&#xE9;&eacute;&AMP;&nbsp;&'), "\xE9\xE9&eacute;&\xA0&", 'escaped text');
};

done_testing;
