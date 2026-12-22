package Lyn::Lsp::Server;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP qw(encode_json decode_json);
use File::Spec;
use File::Basename qw(dirname);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Encode qw(encode_utf8);
use Lyn;
use Lyn::Compiler::Analyzer;
use Lyn::Compiler::FileCompiler;

# Compile-only checker run in a child perl: reads generated Perl on STDIN, compiles it without running
# its top-level statements (`return 1;` executes first) and prints errors + compile-time warnings as JSON.
my $PERL_CHECK_DRIVER = <<'DRIVER';
use strict; use warnings; use JSON::PP ();
binmode STDIN, ':raw';
my $code = do { local $/; <STDIN> };
close STDIN;    # otherwise Perl appends ", <STDIN> line 1." to every message
utf8::decode($code);
open STDERR, '>', File::Spec->devnull if eval { require File::Spec; 1 };
my @warn;
local $SIG{__WARN__} = sub { push @warn, "$_[0]" };
my $ok = eval "return 1;\n" . $code;
my $err = $ok ? '' : ($@ // 'compile failed');
print STDOUT "LYNCHECK:" . JSON::PP->new->canonical->encode({ error => "$err", warnings => \@warn }) . "\n";
DRIVER

my @COMPLETIONS = (
    { label => 'state',           kind => 3, detail => 'my $x = state($init)',                         documentation => 'Reactive client-side state persisted across re-renders.' },
    { label => 'context',         kind => 3, detail => "my \$x = context('key', \$default)",           documentation => 'Shared reactive context synced across islands on the page.' },
    { label => 'live',            kind => 3, detail => "my \$x = live('channel', list_items())",       documentation => 'Subscribe reactive state to live server updates over SSE / ETag polling.' },
    { label => 'call',            kind => 3, detail => "my (\$d, \$st, \$e, \$l, \$run, \$p, \$err_data, \$code) = call(...)", documentation => 'Reactive HTTP/RPC wrapper with latest-wins race guard, upload progress, the error\'s data (a 422\'s {errors}) and the HTTP status code.' },
    { label => 'Page->title',     kind => 2, detail => 'Page->title($str)',                            documentation => 'Set document <title> (reactive when reading state variables).' },
    { label => 'Page->head',      kind => 2, detail => 'Page->head($html)',                            documentation => 'Inject tags into <head> during SSR or reactively in the browser.' },
    { label => 'Page->path',      kind => 2, detail => 'Page->path',                                   documentation => 'Current URL path (reactive on SPA navigation).' },
    { label => 'Page->redirect',  kind => 2, detail => 'Page->redirect($url)',                         documentation => 'Redirect during SSR or reactively on the client.' },
    { label => 'navigate',        kind => 3, detail => 'navigate($url, shallow => 1)',                 documentation => 'Client-side SPA or shallow History API navigation.' },
    { label => 'live_notify',     kind => 3, detail => "live_notify('channel', \$payload)",            documentation => 'Publish a realtime notification to all subscribed live() islands.' },
    { label => 'z_index',         kind => 3, detail => "z_index('modal', 0)",                          documentation => 'Semantic z-index layer token (base, dropdown, sticky, overlay, modal, popover, toast, tooltip).' },
    { label => 'z_index_next',    kind => 3, detail => "z_index_next('modal')",                        documentation => 'Allocate the next stacking z-index on a layer.' },
    { label => 'z_index_release', kind => 3, detail => "z_index_release('modal', \$z)",                documentation => 'Release a previously allocated stacking z-index.' },
    { label => 'validate',        kind => 3, detail => 'validate($data, { field => "required|min:2" })', documentation => 'Validate input data; dies with HTTP 422 ValidationError on failure.' },
    { label => 'raw_html',        kind => 3, detail => 'raw_html($html)',                              documentation => 'Mark trusted HTML to bypass auto-escaping.' },
    { label => 'sort_by',         kind => 3, detail => "sort_by(\$rows, 'key', 'asc')",                documentation => 'New arrayref of hashrefs ordered by a key (numbers numerically, strings case-insensitively); same on server and browser.' },
    { label => 'slice',           kind => 3, detail => 'slice($arrayref, $offset, $length)',           documentation => 'New arrayref with part of a list (negative offset counts from the end); same on server and browser.' },
    { label => 'route',           kind => 14, detail => "route('/api/path', methods => ['POST'])",     documentation => 'Attach an explicit HTTP route to a component or endpoint sub.' },
    { label => 'auth',            kind => 14, detail => "auth('admin')",                               documentation => 'Require authentication / ability before invoking this route or RPC.' },
    { label => 'rate_limit',      kind => 14, detail => 'rate_limit(max => 30, per => 60)',            documentation => 'Sliding-window rate limiter for server RPCs and endpoints.' },
);

my %HOVER_DOCS = map { $_->{label} => "**`$_->{detail}`**\n\n$_->{documentation}" } @COMPLETIONS;

sub new ($class, %opts) {
    return bless {
        in        => $opts{in}  // \*STDIN,
        out       => $opts{out} // \*STDOUT,
        documents => {},
        shutdown  => 0,
        # Perl syntax diagnostics compile the file in a child perl (runs `use`/BEGIN, like `perl -c`)
        perl_check   => $opts{perl_check} // 1,
        perl_timeout => $opts{perl_timeout} // 5,
    }, $class;
}

sub run ($self) {
    binmode($self->{in},  ':raw');
    binmode($self->{out}, ':raw');
    while (my $msg = $self->read_message) {
        my $responses = $self->handle_message($msg);
        for my $resp (@$responses) {
            $self->write_message($resp);
        }
        last if ($msg->{method} // '') eq 'exit';
    }
}

sub read_message ($self) {
    my $in = $self->{in};
    my $cl = 0;
    while (1) {
        my $line = <$in>;
        return undef unless defined $line;
        $line =~ s/\r?\n\z//;
        last if $line eq '';
        $cl = int($1) if $line =~ /\AContent-Length:\s*(\d+)/i;
    }
    return undef unless $cl > 0;
    my $buf = '';
    my $rem = $cl;
    while ($rem > 0) {
        my $chunk = '';
        my $n = read($in, $chunk, $rem);
        last unless defined($n) && $n > 0;
        $buf .= $chunk;
        $rem -= $n;
    }
    return eval { decode_json($buf) };
}

sub write_message ($self, $payload) {
    my $json = encode_json($payload);
    my $len  = length($json);
    my $out  = $self->{out};
    print $out "Content-Length: $len\r\n\r\n$json";
    $out->flush if $out->can('flush');
}

sub handle_message ($self, $msg) {
    my $method = $msg->{method} // '';
    my $id     = $msg->{id};
    my $params = $msg->{params} // {};

    if ($method eq 'initialize') {
        return [ {
            jsonrpc => '2.0',
            id      => $id,
            result  => {
                serverInfo   => { name => 'lyn-perl-lsp', version => Lyn->version },
                capabilities => {
                    textDocumentSync       => 1,
                    documentSymbolProvider => JSON::PP::true,
                    hoverProvider          => JSON::PP::true,
                    completionProvider     => { triggerCharacters => [ '>', ':', '<' ] },
                },
            },
        } ];
    }

    if ($method eq 'shutdown') {
        $self->{shutdown} = 1;
        return [ { jsonrpc => '2.0', id => $id, result => undef } ];
    }

    if ($method eq 'textDocument/didOpen') {
        my $uri  = $params->{textDocument}{uri}  // '';
        my $text = $params->{textDocument}{text} // '';
        $self->{documents}{$uri} = $text;
        return [ $self->_diagnostics_notification($uri, $text) ];
    }

    if ($method eq 'textDocument/didChange') {
        my $uri = $params->{textDocument}{uri} // '';
        my $changes = $params->{contentChanges} // [];
        if (@$changes && defined $changes->[-1]{text}) {
            $self->{documents}{$uri} = $changes->[-1]{text};
            return [ $self->_diagnostics_notification($uri, $self->{documents}{$uri}) ];
        }
        return [];
    }

    if ($method eq 'textDocument/documentSymbol') {
        my $uri  = $params->{textDocument}{uri} // '';
        my $text = $self->{documents}{$uri} // '';
        my @syms;
        eval {
            my $a = Lyn::Compiler::Analyzer->new($text, file => $uri)->analyze;
            for my $c (@{ $a->{components} }) {
                my $l = ($c->{line} || 1) - 1;
                push @syms, {
                    name           => $c->{name},
                    kind           => 5, # Class/Component
                    detail         => $c->{is_interactive} ? 'Interactive Island' : 'Static Component (0 B JS)',
                    range          => { start => { line => $l, character => 0 }, end => { line => $l, character => 40 } },
                    selectionRange => { start => { line => $l, character => 0 }, end => { line => $l, character => 40 } },
                };
            }
            for my $fn (@{ $a->{functions} }) {
                my $l = ($fn->{line} || 1) - 1;
                push @syms, {
                    name           => $fn->{name},
                    kind           => 12, # Function
                    detail         => $fn->{route} ? "Endpoint $fn->{route}{path}" : ($fn->{called_from_handlers} ? 'Server RPC' : 'Helper'),
                    range          => { start => { line => $l, character => 0 }, end => { line => $l, character => 40 } },
                    selectionRange => { start => { line => $l, character => 0 }, end => { line => $l, character => 40 } },
                };
            }
        };
        return [ { jsonrpc => '2.0', id => $id, result => \@syms } ];
    }

    if ($method eq 'textDocument/completion') {
        return [ { jsonrpc => '2.0', id => $id, result => { isIncomplete => JSON::PP::false, items => \@COMPLETIONS } } ];
    }

    if ($method eq 'textDocument/hover') {
        my $uri  = $params->{textDocument}{uri} // '';
        my $pos  = $params->{position} // { line => 0, character => 0 };
        my $text = $self->{documents}{$uri} // '';
        my @lines = split(/\n/, $text);
        my $line  = $lines[ $pos->{line} // 0 ] // '';
        my $ch    = $pos->{character} // 0;
        my $word  = _word_at($line, $ch);
        my $doc   = defined($word) ? $HOVER_DOCS{$word} : undef;
        return [ {
            jsonrpc => '2.0',
            id      => $id,
            result  => defined($doc) ? { contents => { kind => 'markdown', value => $doc } } : undef,
        } ];
    }

    return [] unless defined $id;
    return [ { jsonrpc => '2.0', id => $id, result => undef } ];
}

sub _diagnostics_notification ($self, $uri, $text) {
    my @diags;
    my $parsed = eval {
        Lyn::Compiler::Analyzer->new($text, file => $uri)->analyze;
        1;
    };
    if ($parsed && $self->{perl_check}) {
        push @diags, $self->_perl_diagnostics($uri, $text);
    } elsif (my $err = $@) {
        my $l = (ref($err) && $err->can('line') ? ($err->line || 1) : 1) - 1;
        my $c = (ref($err) && $err->can('col')  ? ($err->col  || 1) : 1) - 1;
        my $m = ref($err) && $err->can('message') ? $err->message : "$err";
        push @diags, {
            range    => { start => { line => $l, character => $c }, end => { line => $l, character => $c + 10 } },
            severity => 1,
            source   => 'lyn-perl',
            message  => $m,
        };
    }
    return {
        jsonrpc => '2.0',
        method  => 'textDocument/publishDiagnostics',
        params  => { uri => $uri, diagnostics => \@diags },
    };
}

# --- Perl syntax diagnostics ---------------------------------------------------------------------------
# The generated Perl carries `#line N "<file>"` directives (see PerlEmitter), so the compiler's messages
# already name .lynp lines; we only parse them out of the child's report.

sub _perl_diagnostics ($self, $uri, $text) {
    my $path  = _uri_to_path($uri);
    my $label = defined($path) ? $path : $uri;
    $label =~ s/["\r\n]/_/g;    # matches the sanitizing in PerlEmitter::_line_dir

    my $compiled = eval { Lyn::Compiler::FileCompiler->compile_source($text, file => $label) };
    return () unless $compiled;

    my $report = $self->_run_perl_check($compiled->{perl_code}, $path);
    return () unless $report;
    my @src_lines = split /\n/, $text, -1;

    my @out;
    my %seen;
    my $add = sub ($severity, $line, $msg) {
        $line = 1 if $line < 1;
        $line = scalar(@src_lines) if @src_lines && $line > @src_lines;
        $msg =~ s/\s*\(\@INC contains: .*?\)(?=\s*\z)//s;    # the full @INC dump is noise in an editor
        $msg =~ s/\s+\z//;
        return if $seen{"$line\0$msg"}++;
        my $l = $line - 1;
        my $len = length($src_lines[$l] // '');
        push @out, {
            range    => { start => { line => $l, character => 0 }, end => { line => $l, character => $len } },
            severity => $severity,
            source   => 'perl',
            message  => $msg,
        };
    };

    if (length($report->{error} // '')) {
        my @found = _parse_perl_messages($report->{error}, $label);
        # "Can't locate Foo.pm" depends on the editor's @INC rather than the code, so it is a warning
        $add->(($_->{msg} =~ /\ACan't locate \S+ in \@INC/ ? 2 : 1), $_->{line}, $_->{msg}) for @found;
        if (!@found) {
            (my $msg = $report->{error}) =~ s/\s+\z//;
            $add->(1, 1, $msg);
        }
    }
    for my $w (@{ $report->{warnings} // [] }) {
        $add->(2, $_->{line}, $_->{msg}) for _parse_perl_messages($w, $label);
    }
    return @out;
}

# Split a Perl error/warning dump into { line, msg } entries that point into $label
sub _parse_perl_messages ($text, $label) {
    my @msgs;
    for my $ln (split /\n/, $text) {
        if ($ln =~ /\A(.*?) at \Q$label\E line (\d+)(.*)\z/) {
            my ($head, $line, $tail) = ($1, $2, $3);
            next if $head =~ /\A(?:BEGIN not safe after errors|BEGIN failed)--compilation aborted\z/;
            $tail =~ s/\A\.\z//;
            $tail =~ s/\A,\s*/ /;    # "syntax error at F line 3, near "x"" -> "syntax error near "x""
            push @msgs, { line => $line, msg => $head . $tail };
        } elsif (@msgs && $ln =~ /\S/ && $ln !~ /\A\S.* (?:had compilation errors|has too many errors)\.\z/) {
            $msgs[-1]{msg} .= "\n$ln";    # continuation, e.g. a multi-line `near "..."`
        }
    }
    return @msgs;
}

sub _run_perl_check ($self, $code, $path) {
    my @inc = grep { !ref($_) && length($_) } @INC;
    if (defined $path) {
        # Let the file's own app modules resolve: <app>/app, <app>/lib and <app>/local/lib/perl5 (Carton)
        my $root = _app_root(dirname($path));
        if (defined $root) {
            for my $d (File::Spec->catdir($root, 'local', 'lib', 'perl5'), File::Spec->catdir($root, 'lib'), File::Spec->catdir($root, 'app')) {
                unshift @inc, $d if -d $d;
            }
        }
    }
    my ($in, $out);
    my $pid = eval { open3($in, $out, undef, $^X, (map { "-I$_" } @inc), '-e', $PERL_CHECK_DRIVER) };
    return undef unless $pid;
    binmode($in, ':raw');
    my $buf = '';
    my $ok = eval {
        local $SIG{ALRM} = sub { die "timeout\n" };
        local $SIG{PIPE} = 'IGNORE';
        alarm($self->{perl_timeout});
        print {$in} encode_utf8($code);
        close $in;
        local $/;
        $buf = <$out> // '';
        alarm(0);
        1;
    };
    alarm(0);
    kill('KILL', $pid) unless $ok;
    close $out;
    waitpid($pid, 0);
    return undef unless $ok;
    my ($json) = $buf =~ /^LYNCHECK:(.*)$/m or return undef;
    return eval { decode_json($json) };
}

sub _uri_to_path ($uri) {
    return undef unless defined($uri) && $uri =~ m{\Afile://(?:localhost)?(/.*)\z}i;
    my $p = $1;
    $p =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
    $p =~ s{\A/([A-Za-z]:)}{$1};    # file:///C:/... on Windows
    return $p;
}

# Nearest ancestor holding lyn.json or a ui/ directory
sub _app_root ($dir) {
    for (1 .. 12) {
        return $dir if -f File::Spec->catfile($dir, 'lyn.json') || -d File::Spec->catdir($dir, 'ui');
        my $up = dirname($dir);
        last if $up eq $dir;
        $dir = $up;
    }
    return undef;
}

sub _word_at ($line, $col) {
    return undef if $col < 0 || $col > length($line);
    my $left  = substr($line, 0, $col);
    my $right = substr($line, $col);
    my ($l) = $left  =~ /([A-Za-z_][A-Za-z0-9_>-]*)\z/;
    my ($r) = $right =~ /\A([A-Za-z0-9_>-]*)/;
    my $w = ($l // '') . ($r // '');
    return length($w) ? $w : undef;
}

1;
