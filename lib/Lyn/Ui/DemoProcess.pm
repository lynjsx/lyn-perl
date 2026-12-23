package Lyn::Ui::DemoProcess;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use B ();
use Carp ();
use Data::Dumper ();
use Encode ();
use Encode::Unicode ();
use Errno ();
use Exporter::Heavy ();
use JSON::PP ();
use List::Util ();
use Opcode ();
use POSIX ();
use Scalar::Util ();
use Tie::Hash::NamedCapture ();
use Time::Local ();

use Lyn::Compiler::FileCompiler;
use Lyn::Config;
use Lyn::Http::Response;
use Lyn::Project;
use Lyn::Runtime::BrowserRuntime;
use Lyn::Runtime::Helpers;
use Lyn::Ui::DemoFilter;

# The process of a remote component's demo: see Lyn::Ui::RemoteDemo, which starts it. It does everything that needs a
# file first (loads Lyn, reads the sources, turns them into Perl), then gives up what that code must not have, and only
# then compiles and runs it.

# The operators the demo's code may use: Perl's own work on data. Everything Opcode knows besides (open, stat, unlink,
# socket, system, exec, fork, kill, getpwnam, ...) is a compile error in it.
my @ALLOWED = (qw(:base_core :base_mem :base_loop :base_math :base_io :base_orig sort tied pack unpack caller entereval hintseval time sleep require runcv lock));
my @EXCEPT  = qw(dbmopen dbmclose sselect select pipe_op sockpair getppid getpgrp setpgrp getpriority setpriority);

# The packages whose functions it may call; of those, not the ones that open files or start programs themselves.
# (POSIX: only what is in @POSIX. JSON::PP asks B whether a value is a number.)
my %PACKAGE = map { $_ => 1 } qw(
    Lyn::Auth Lyn::CompileError Lyn::Context Lyn::Env Lyn::Error Lyn::HttpError Lyn::Json Lyn::Permissions Lyn::ValidationError
    Lyn::Compiler::Analyzer Lyn::Config Lyn::Http::Response Lyn::Project
    Lyn::Runtime::BrowserRuntime Lyn::Runtime::ComponentContext Lyn::Runtime::ContextStore Lyn::Runtime::Helpers
    Lyn::Runtime::LiveHub Lyn::Runtime::Page Lyn::Runtime::RawHtml Lyn::Runtime::ServerRegistry Lyn::Runtime::ZIndex
    Carp Carp::Heavy Data::Dumper Digest::SHA Encode Encode::Alias Encode::Unicode Encode::XS Encode::utf8 Encode::Encoding Errno Exporter Exporter::Heavy
    JSON::PP JSON::PP::Boolean JSON::PP::IncrParser List::Util MIME::Base64 PerlIO Regexp Scalar::Util Sub::Util
    Tie::Hash::NamedCapture Time::HiRes Time::Local UNIVERSAL attributes builtin bytes constant experimental feature integer
    mro overload overloading re strict utf8 vars version warnings warnings::register
);
# (These read files, but only their own and before this.)
my %FUNCTION = map { $_ => 1 } qw(Lyn::Db::has_connection B::svref_2object B::SV::FLAGS Lyn::Runtime::BrowserRuntime::version Lyn::Runtime::BrowserRuntime::perl_spec);
my @POSIX = qw(import load_imports ceil floor fmod fmax fmin round trunc lround pow log10 log2 strftime mktime strtol strtod INT_MAX INT_MIN DBL_MAX DBL_MIN);

# What a process does with $ARGV[0], the folder of the run, and $ARGV[1], what keeps it in ("sandbox": it was started in
# one, "filter": it has to shut itself in): prints the page and ends with 0, or says why not and ends with 1
sub main ($class) {
    my $exit = \&POSIX::_exit;    # (no END blocks or destructors of the demo's)
    # What the demo prints itself would come before the page
    open my $out, '>&', \*STDOUT and open STDOUT, '>', '/dev/null' or die "The demo's process has no output: $!\n";
    my ($dir, $by) = @ARGV;
    my $done = eval {
        my $html = document($dir, sub { lock_down($by) });
        utf8::encode($html);
        print {$out} $html and close $out;
    };
    my $error = $@;
    print {*STDERR} ref($error) && $error->can('message') ? $error->message : $error, "\n" unless $done;
    $exit->($done ? 0 : 1);
}

# The page of the demo in $dir. $lock_down is called once everything is loaded and before any of its code is compiled.
sub document ($dir, $lock_down) {
    my $run = JSON::PP->new->utf8->decode(do { open my $fh, '<:raw', "$dir/demo.json" or die "demo.json: $!\n"; local $/; <$fh> });
    my $config  = Lyn::Config->new(root => $dir, title => $run->{title}, navigation => 'mpa', dev => 0);
    my $project = Lyn::Project->new($config);
    my @compiled = map { Lyn::Compiler::FileCompiler->compile_source($run->{ $_->[0] }, file => $_->[1], package => "Lyn::Compiled::$_->[2]") }
        ['component', 'component.lynp', 'Component'], ['demo', 'demo.lynp', 'Demo'];
    die "The demo file has no component named Demo\n" unless grep { $_->{name} eq 'Demo' } @{ $compiled[1]{components} };

    # Files the page needs, read now
    Lyn::Runtime::BrowserRuntime->version;
    Lyn::Runtime::BrowserRuntime->perl_spec;
    my %script = map { $_ => Lyn::Runtime::BrowserRuntime->asset_js($_) } qw(lyn blocks components context server live call nav);
    my ($now, $random) = (scalar localtime, rand);    # (the time zone's file, the seed of the random numbers)

    my $held = $lock_down->();
    for my $file (@compiled) {
        $project->_eval_compiled($file);
        for my $c (@{ $file->{components} }) {
            $project->{components}{ $c->{name} } = {
                name       => $c->{name},
                sub        => $file->{package}->can($c->{name}),
                js         => $file->{js_components}{ $c->{name} } // '',
                browser_fn => $file->{js_browser_fn} // '',
                meta       => $file->{meta}{ $c->{name} } // { modules => [], pl => [] },
                file       => $file->{file},
            };
        }
    }
    my $html = $project->render_page({ comp => 'Demo', layouts => [] })->{html};
    # One page without a server behind it: the browser's part of Lyn goes into it
    $html =~ s{<script src="[^"]*/(\w+)\.js[^"]*" data-lyn-runtime></script>}{
        my $js = Encode::decode('UTF-8', $script{$1} // '') =~ s{</(script)}{<\\/$1}gir;
        "<script data-lyn-runtime>\n$js\n</script>"
    }ge;
    # (clean space around it inside Studio's frame)
    $html =~ s{<body>}{<body style="margin:0;padding:16px;background:#f8fafc;font-family:ui-sans-serif,system-ui,sans-serif">};
    return $html;
}

# Gives up, for the rest of this process, what somebody else's code must not have. Returns what has to stay in a
# variable of the caller's until the end: the open files that keep others from being opened.
sub lock_down ($by) {
    die "Nothing keeps this demo in\n" unless $by eq 'sandbox' || $by eq 'filter';
    my $held = hold_descriptors();
    # What it prints itself would come before the page
    my $mask    = \&Opcode::opmask_add;
    my $denied  = Opcode::invert_opset(Opcode::opset(allowed_ops()));
    my %opens   = map { $_ => 1 } grep { $_ ne 'require' } Opcode::opset_to_ops($denied);
    my @replace = grep { !may_call(@$_, \%opens) } functions();
    {
        no strict 'refs';
        no warnings qw(redefine prototype);
        for my $f (@replace) {
            my $name = "$f->[0]::$f->[1]";
            *{$name} = sub { die "A demo can't use $name\n" };
        }
    }
    %SIG = ();
    @INC = (sub ($self, $file) { die "A demo can't load $file\n" });
    $_   = 'lib' for values %INC;
    @ARGV = ();
    ($0, $^X) = ('demo', 'perl');
    Lyn::Ui::DemoFilter->apply if $by eq 'filter';
    $mask->($denied);
    return $held;
}

sub allowed_ops { return (@ALLOWED, map { "!$_" } @EXCEPT) }

# Every descriptor the process may have, in use: from here on the system itself refuses to open anything, whoever asks
sub hold_descriptors {
    my @held = (*STDIN{IO}, *STDOUT{IO}, *STDERR{IO});
    while (open my $fh, '<', '/dev/null') {
        push @held, $fh;
        die "The number of files a demo may open can't be limited on this system\n" if @held > 1000;
    }
    return \@held;
}

# [package, name] of every function there is
sub functions {
    my (@found, %seen);
    my @todo = 'main';
    while (defined(my $package = shift @todo)) {
        no strict 'refs';
        for my $name (keys %{"${package}::"}) {
            if ($name =~ /\A(.+)::\z/s) {
                my $inner = $package eq 'main' ? $1 : "${package}::$1";
                push @todo, $inner unless $inner =~ /(?:\A|::)main\z/ || $seen{$inner}++;
            } elsif (defined &{"${package}::$name"}) {
                push @found, [ $package, $name ];
            }
        }
    }
    return @found;
}

# Whether somebody else's code may call a function that is loaded already
sub may_call ($package, $name, $opens) {
    return scalar grep { $_ eq $name } @POSIX if $package eq 'POSIX';
    return 1 if $FUNCTION{"${package}::$name"};
    return 0 unless $PACKAGE{$package} || $name eq 'DESTROY';
    no strict 'refs';
    return !_uses_op(B::svref_2object(\&{"${package}::$name"}), $opens, {});
}

# Whether a function, or one inside it, has one of these operators
sub _uses_op ($cv, $ops, $seen) {
    return 0 if ref($cv) ne 'B::CV' || $seen->{$$cv}++ || ref($cv->ROOT) eq 'B::NULL' || ref($cv->ROOT) eq 'B::SPECIAL';
    my @todo = $cv->ROOT;
    while (my $op = pop @todo) {
        next unless $$op;
        return 1 if $ops->{ $op->name };
        push @todo, $op->sibling;
        push @todo, $op->first if $op->flags & B::OPf_KIDS();
        push @todo, $op->pmreplroot if ref($op) eq 'B::PMOP' && ref($op->pmreplroot) =~ /\AB::\w*OP\z/;
    }
    my $pad = $cv->PADLIST;
    my $values = $pad->can('ARRAYelt') ? $pad->ARRAYelt(1) : ($pad->ARRAY)[1];
    return scalar grep { _uses_op($_, $ops, $seen) } ref($values) =~ /\AB::(?:PAD|AV)\z/ ? $values->ARRAY : ();
}

1;
