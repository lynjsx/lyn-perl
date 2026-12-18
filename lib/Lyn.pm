package Lyn;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

our $VERSION = '0.11.0';

use Lyn::Errors;
use Lyn::Env;
use Lyn::Config;
use Lyn::Db;
use Lyn::Cache;
use Lyn::Queue;
use Lyn::Schedule;
use Lyn::Storage;
use Lyn::Mail;
use Lyn::Auth;
use Lyn::Events;
use Lyn::Service;
use Lyn::Permissions;
use Lyn::Admin;

sub version ($class = 'Lyn') { $VERSION }

1;

__END__

=head1 NAME

Lyn - Zero-CPAN-dependency JSX-in-Perl (.lynp) reactive web framework

=head1 SYNOPSIS

    use Lyn::Config;
    use Lyn::Http::App;

    my $app = Lyn::Http::App->from_dir('.');
    my $psgi = $app->to_psgi;

=head1 DESCRIPTION

Lyn lets you write reactive full-stack web applications using JSX directly
inside modern Perl 5.34+ subroutines (C<.lynp> files) with zero CPAN
runtime dependencies. Static components ship 0 bytes of JavaScript,
interactive islands hydrate surgically, and server functions called from
event handlers are auto-awaited over JSON RPC without writing a single
line of JavaScript.

=head1 LICENSE

MIT License.

=cut
