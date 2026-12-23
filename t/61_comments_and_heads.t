use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use LynTest::App qw(app_dir ask);
use Lyn::Config;
use Lyn::Http::App;

# Comments in markup and in a sub's head, whatever quotes and brackets they hold, and text that looks like Perl
delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};

sub page ($source) {
    my $res = ask(Lyn::Http::App->new(config => Lyn::Config->load(app_dir('lyn.json' => '{}', 'ui/pages/index.lynp' => $source))), GET => '/');
    return $res->{body} =~ s/<!--.*?-->//gsr;
}

subtest 'comments in markup' => sub {
    for my $comment ('{/* hi */}', q({/* it's */}), '{/* a "b */}', '{/* {x} */}', "{/* two\nlines, it's */}", "{# it's\n}") {
        my $html = page("sub Index() { my \$n = state(0); return <p onClick={sub { \$n++ }}>a${comment}b{\$n}</p>; }\n");
        like($html, qr{>ab0</p>}, "$comment is left out");
    }
};

subtest 'a head over several lines, with comments and calls' => sub {
    my $html = page(<<'P');
use POSIX qw(
    floor
); # it's a comment behind an import
# and "one" below it

sub Child(
    $n = 5, # it's five, (really)
    $text = 'a, b)',
    $at = int(7.5),
    $l = ['x', 'y'],
) # it's the end
{
    return <b>{$n}|{$text}|{$at}|{join('+', @{$l})}</b>;
}

sub Index() { return <main><Child /><Child n={floor(1.5)} text="t" /></main>; }
P
    like($html, qr{<b[^>]*>5\|a, b\)\|7\|x\+y</b>}, 'every default counts');
    like($html, qr{<b[^>]*>1\|t\|7\|x\+y</b>},      'and only where nothing is given');
};

subtest 'text that starts like Perl, and backslashes' => sub {
    my $html = page(<<'P');
sub Index() {
    return (
        <main>
use Column::Zero as text;
package zero
require zero
sub text here
            <input pattern="\d+" />
        </main>
    );
}
P
    like($html, qr/use Column::Zero as text;\s+package zero\s+require zero\s+sub text here/, 'the text stays');
    like($html, qr/pattern="\\d\+"/, 'and so does the backslash');
};

done_testing;
