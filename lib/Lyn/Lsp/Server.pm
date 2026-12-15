package Lyn::Lsp::Server;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP qw(encode_json decode_json);
use Lyn;
use Lyn::Compiler::Analyzer;

my @COMPLETIONS = (
    { label => 'state',           kind => 3, detail => 'my $x = state($init)',                         documentation => 'Reactive client-side state persisted across re-renders.' },
    { label => 'context',         kind => 3, detail => "my \$x = context('key', \$default)",           documentation => 'Shared reactive context synced across islands on the page.' },
    { label => 'live',            kind => 3, detail => "my \$x = live('channel', list_items())",       documentation => 'Subscribe reactive state to live server updates over SSE / ETag polling.' },
    { label => 'call',            kind => 3, detail => "my (\$d, \$st, \$e, \$l, \$run, \$p) = call(...)", documentation => 'Reactive HTTP/RPC wrapper with latest-wins race guard and upload progress.' },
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
    eval {
        Lyn::Compiler::Analyzer->new($text, file => $uri)->analyze;
    };
    if (my $err = $@) {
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
