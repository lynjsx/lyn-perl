#!/usr/bin/env perl
# Line coverage of lib/ from a Devel::Cover database, and the minimum CI asks for.
#
#   HARNESS_PERL_SWITCHES='-MDevel::Cover=-db,cover_db,-silent,1,-select,lib/Lyn,-ignore,^t/,-coverage,statement' prove -l t
#   perl tools/coverage.pl cover_db [--min 90] [--file lib/Lyn/Studio.pm=95]... [--missing lib/Lyn/Studio.pm]
#
# A line counts when a Perl statement starts on it, and is covered when any test ran one of them.
use strict;
use warnings;
use Devel::Cover::DB;
use File::Find qw(find);

my $dir = shift @ARGV // die "usage: coverage.pl <cover_db> [--min N] [--file path=N] [--missing path]\n";
my ($min, %file_min, %missing);
while (@ARGV) {
    my $arg = shift @ARGV;
    if ($arg eq '--min') { $min = shift @ARGV }
    elsif ($arg eq '--file') { my ($p, $n) = split /=/, shift @ARGV; $file_min{$p} = $n }
    elsif ($arg eq '--missing') { $missing{ shift @ARGV } = 1 }
    else { die "unknown option $arg\n" }
}

my $db = Devel::Cover::DB->new(db => $dir);
$db = $db->merge_runs->cover if $db->can('merge_runs');
my %lines;
for my $file ($db->items) {
    my ($rel) = $file =~ m{((?:\A|(?<=/))lib/Lyn(?:/.*)?\.pm)\z};
    next unless defined $rel;
    my $statements = $db->file($file)->statement or next;
    for my $line ($statements->items) {
        my $hits = 0;
        $hits += $_->covered // 0 for @{ $statements->location($line) || [] };
        $lines{$rel}{$line} = ($lines{$rel}{$line} // 0) + $hits;
    }
}

my ($all, $all_hit, @below) = (0, 0);
# (a module no test loads isn't in the database at all: without this it would count for nothing)
find({ no_chdir => 1, wanted => sub { push @below, "$_ is loaded by no test" if /\.pm\z/ && !$lines{$_} } }, 'lib') if defined $min && -d 'lib';
for my $file (sort keys %lines) {
    my @lines = keys %{ $lines{$file} };
    my $hit   = grep { $lines{$file}{$_} } @lines;
    my $pct   = @lines ? 100 * $hit / @lines : 100;
    $all += @lines;
    $all_hit += $hit;
    printf "%-46s %5d/%-5d %6.2f%%\n", $file, $hit, scalar @lines, $pct;
    if ($missing{$file}) {
        print '    not run: ', join(', ', grep { !$lines{$file}{$_} } sort { $a <=> $b } @lines), "\n";
    }
    push @below, sprintf('%s is at %.2f%%, the minimum is %s%%', $file, $pct, $file_min{$file})
        if defined $file_min{$file} && $pct < $file_min{$file};
}
die "No covered file found in $dir\n" unless $all;
my $total = 100 * $all_hit / $all;
printf "%-46s %5d/%-5d %6.2f%%\n", 'lib/ (all .pm files)', $all_hit, $all, $total;
push @below, "$_ has no coverage data" for grep { !$lines{$_} } sort keys %file_min;
push @below, sprintf('the library is at %.2f%%, the minimum is %s%%', $total, $min) if defined $min && $total < $min;
print "\n", map { "TOO LOW: $_\n" } @below if @below;
exit(@below ? 1 : 0);
