package Lyn::Compiler::FileCompiler;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Digest::SHA qw(sha1_hex);
use Encode qw(encode_utf8);
use Lyn::Compiler::Analyzer;
use Lyn::Compiler::PerlEmitter;
use Lyn::Compiler::JsEmitter;
use Lyn::Compiler::DebugCode;

sub compile_source ($class, $source, %opts) {
    my $file = $opts{file} // '<eval>';
    my $pkg  = $opts{package} // ('Lyn::Compiled::F_' . substr(sha1_hex($file . "\0" . length($source)), 0, 12));

    my $analysis = Lyn::Compiler::Analyzer->new($source, file => $file)->analyze;
    my $emitted  = Lyn::Compiler::PerlEmitter->new($analysis, package => $pkg)->emit;
    my $js       = Lyn::Compiler::JsEmitter->new($analysis, $emitted->{plans})->emit;

    # Append %__LYN_META table into the generated Perl package so components know their runtime modules + perl helpers
    my $meta_perl = _emit_meta_perl($js->{meta});
    my $perl_code = $emitted->{perl_code};
    $perl_code =~ s/\n1;\n\z/\n$meta_perl\n1;\n/;

    return {
        $opts{debug} ? (debug_js => _debug_js($js, $file, $analysis, $emitted->{plans})) : (),
        file           => $file,
        package        => $pkg,
        hash           => sha1_hex(encode_utf8($source)),
        perl_code      => $perl_code,
        js_components  => $js->{components},
        js_browser_fn  => $js->{browser_fn},
        extern_calls   => $js->{extern_calls} // {},    # other files' server functions the browser calls (Lyn::Project checks them)
        browser_calls  => _browser_calls($js, $analysis),   # every server function the browser calls: the RPCs to open
        meta           => $js->{meta},
        components     => $analysis->{components},
        functions      => $analysis->{functions},
    };
}

sub compile_file ($class, $path, %opts) {
    open my $fh, '<:encoding(UTF-8)', $path or die "Cannot read $path: $!";
    local $/;
    my $src = <$fh>;
    close $fh;
    return $class->compile_source($src, file => $path, %opts);
}

# The browser code again as the dev server sends it, for debuggers (Lyn::Compiler::DebugCode): the components' by name,
# and a list of the functions'
sub _debug_js ($js, $file, $analysis, $plans) {
    my $debug = Lyn::Compiler::JsEmitter->new($analysis, $plans, debug => 1)->emit;
    my ($base) = $file =~ m{([^/\\]+)\z};
    my $ready = sub ($name, $code, $plain) {
        return $plain if Lyn::Compiler::DebugCode::strip($code) ne $plain;    # (never other code than production has)
        return Lyn::Compiler::DebugCode::browser($code, $file, "lyn:///$base.$name.js");
    };
    my %components = map { $_ => length $js->{components}{$_} ? $ready->($_, $debug->{components}{$_}, $js->{components}{$_}) : '' } keys %{ $js->{components} };
    my @functions  = map { $ready->(@{ $debug->{fn_parts}[$_] }, $js->{fn_parts}[$_][1]) } 0 .. $#{ $js->{fn_parts} };
    return { components => \%components, functions => \@functions };
}

# The names of the server functions this file's browser code calls over /_lyn/rpc: those its JS calls, and those
# live() refreshes with (job_progress takes the job's events: see PerlEmitter)
sub _browser_calls ($js, $analysis) {
    my %calls;
    $calls{$_} = 1 for join("\n", values %{ $js->{components} // {} }, $js->{browser_fn} // '') =~ /__lyn\.callServer\("([A-Za-z_]\w*)"/g;
    for my $comp (@{ $analysis->{components} // [] }) {
        for my $lv (@{ $comp->{live_vars} // [] }) {
            my ($rpc) = Lyn::Compiler::PerlEmitter::_extract_rpc_call($lv->{init_code});
            $calls{$rpc} = 1 if defined($rpc) && $rpc ne 'job_progress';
        }
    }
    return \%calls;
}

sub _emit_meta_perl ($meta) {
    my @entries;
    for my $cname (sort keys %$meta) {
        my $m = $meta->{$cname};
        my $mods = join(', ', map { "'$_'" } @{ $m->{modules} // [] });
        my $pls  = join(', ', map { "'$_'" } @{ $m->{pl}      // [] });
        push @entries, "    '$cname' => { modules => [$mods], pl => [$pls] },";
    }
    return "our \%__LYN_META = (\n" . join("\n", @entries) . "\n);\n";
}

1;
