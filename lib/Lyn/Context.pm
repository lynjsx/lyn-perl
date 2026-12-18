package Lyn::Context;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Lyn::Runtime::ContextStore;

# Server context for context('key', $default), from bootstrap.pl:
#
#   Lyn::Context->define('cart', resolve => sub ($req, $user) { Cart->for($user) });     # a value per request
#   Lyn::Context->define('plan', default => 'free', allow => ['billing.view']);           # who sees it in the browser
#   Lyn::Context->define('tenant', resolve => sub ($req, $user) { ... }, server_only => 1);   # never sent
#   Lyn::Context->strict(1);                                                              # undefined keys die
#   Lyn::Context->set('theme', 'dark');                                                   # this request (a middleware)
my %KNOWN = map { $_ => 1 } qw(default resolve server_only allow guard);

sub define ($class, $key, %opts) {
    my ($bad) = grep { !$KNOWN{$_} } sort keys %opts;
    die "Lyn::Context->define('$key'): unknown option $bad (default, resolve, server_only, allow, guard)\n" if defined $bad;
    for my $cb (qw(resolve guard)) {
        die "Lyn::Context->define('$key'): $cb must be a sub\n" if defined($opts{$cb}) && ref($opts{$cb}) ne 'CODE';
    }
    $Lyn::Runtime::ContextStore::POLICIES{$key} = { %opts };
    return $class;
}

sub strict ($class, $on = 1) { $Lyn::Runtime::ContextStore::STRICT = $on ? 1 : 0; return $class }
sub set ($class, $key, $value) { $Lyn::Runtime::ContextStore::REQUEST{$key} = $value; return $value }
sub reset ($class) {
    %Lyn::Runtime::ContextStore::POLICIES = ();
    %Lyn::Runtime::ContextStore::REQUEST  = ();
    $Lyn::Runtime::ContextStore::STRICT   = 0;
    return 1;
}

1;
