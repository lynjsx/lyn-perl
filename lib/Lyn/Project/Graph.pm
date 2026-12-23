package Lyn::Project::Graph;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# The component graph Lyn Studio draws (Lyn::Project->graph): every component with its props, the components it
# renders (and the props it passes them), the pages and layouts, and the contexts each component reads or writes:
# shared state (`my $cart = context('cart', [])`) and the values the server gives a key (`Lyn::Context->define/set`).
# Read from the compiler's own parse (Lyn::Compiler::Analyzer and its JSX tree), so a file that doesn't compile is
# reported and the rest is still drawn; nothing is run.

use File::Spec;
use File::Basename qw(basename);
use JSON::PP ();
use Lyn::Errors;
use Lyn::Compiler::Analyzer;

sub build ($class, $project) {
    my $config = $project->config;
    my $root = $config->root;
    $root =~ s{/*\z}{/};
    my $display = sub ($path) { index($path, $root) == 0 ? substr($path, length($root)) : $path };
    my $pages_dir = $project->_pages_dir;

    my (%files, @problems);
    for my $path (@{ $project->_discover_files }) {
        my $analysis = eval {
            open my $fh, '<:encoding(UTF-8)', $path or die "Cannot read $path: $!\n";
            local $/;
            my $src = <$fh>;
            close $fh;
            Lyn::Compiler::Analyzer->new($src, file => $path)->analyze;
        };
        if (!$analysis) {
            my $err = $@;
            my $compile = ref($err) && $err->can('raw_message');
            push @problems, {
                file    => $display->($path),
                line    => $compile ? $err->line // 0 : 0,
                message => $compile ? $err->raw_message : "$err" =~ s/\s+\z//r,
            };
            next;
        }
        $files{$path} = { compiled => $analysis };
    }

    # A component is known by its name in the whole app; of two with one name (an error the project reports, so is it here)
    # the second gets an id of its own, or the page would draw both as one box
    my (%id_of, %first, %ids_in);
    for my $path (sort keys %files) {
        for my $c (@{ $files{$path}{compiled}{components} }) {
            my $where = $display->($path);
            my ($id) = grep { !$first{$_} } $c->{name}, "$c->{name} ($where)", "$c->{name} ($where:$c->{line})";
            next unless defined $id;    # (one line, twice)
            push @problems, { file => $where, line => $c->{line}, message => "<$c->{name}> is also defined at $first{ $c->{name} }. Give one of them another name" }
                if $id ne $c->{name};
            $first{$id} = "$where:$c->{line}";
            $id_of{$c} = $id;
            $ids_in{$path}{ $c->{name} } //= $id;
        }
    }
    my %by_id = map { my $path = $_; ($path => { compiled => { components => [ map { { name => $id_of{$_} } } grep { defined $id_of{$_} } @{ $files{$path}{compiled}{components} } ] } }) } keys %files;

    # Pages and layouts, found the way Lyn::Project routes them: route('/path'); above a sub, and under ui/pages/ the
    # last component of a file (layout.lynp: the layout of its folder and the folders below; not_found.lynp: the page
    # for any other URL)
    my (%route_of, %layouts_of, %is_layout);
    for my $path (sort keys %files) {
        my $comps = [ grep { defined $id_of{$_} } @{ $files{$path}{compiled}{components} } ];
        my $explicit = 0;
        for my $c (grep { defined $_->{route} } @$comps) {
            $route_of{ $id_of{$c} } = $c->{route}{path};
            $explicit = 1;
        }
        next if !@$comps || !defined $pages_dir;
        my $rel = File::Spec->abs2rel($path, $pages_dir);
        next if $rel =~ /\A\.\./;
        my $base = basename($path, '.lynp');
        if ($base eq 'layout') {
            $is_layout{ $id_of{ $comps->[-1] } } = 1;
            next;
        }
        next if $explicit && $base ne 'not_found';
        $route_of{ $id_of{ $comps->[-1] } } = $base eq 'not_found' ? '/*' : Lyn::Project::_page_url($rel);
        $layouts_of{ $id_of{ $comps->[-1] } } = $project->_layouts_for_file($path, \%by_id);
    }

    my (@components, %contexts);
    my $use_context = sub ($kind, $key, $who, $access, $default = undef) {
        my $id = "$kind:$key";
        my $ctx = $contexts{$id} //= { id => $id, key => $key, kind => $kind, default => undef, readers => [], writers => [] };
        $ctx->{default} //= $default;
        my $list = $ctx->{ $access eq 'write' ? 'writers' : 'readers' };
        push @$list, $who unless grep { $_ eq $who } @$list;
    };

    for my $path (sort keys %files) {
        my $analysis = $files{$path}{compiled};
        my $jsx = $analysis->{jsx_nodes} // [];

        # Server functions can set the server's value of a key too
        for my $fn (@{ $analysis->{functions} }) {
            $use_context->('server', $_->[0], $fn->{name}, $_->[1]) for _server_context_uses($fn->{body} . "\n" . join("\n", _jsx_code($fn->{body}, $jsx)));
        }

        for my $comp (@{ $analysis->{components} }) {
            my $name = $id_of{$comp} // next;
            my @renders;
            my $code = join("\n", $comp->{body}, _jsx_code($comp->{body}, $jsx, sub ($tag) {
                my @props = map { $_->{name} } grep { $_->{name} ne 'permission' } @{ $tag->{attrs} };    # (a guard, not a prop)
                push @props, 'children' if @{ $tag->{children} };
                my %seen;
                push @renders, {
                    component => $ids_in{$path}{ $tag->{name} } // ($first{ $tag->{name} } ? $tag->{name} : undef),
                    tag       => $tag->{name},
                    props     => [ grep { !$seen{$_}++ } @props ],
                    line      => $tag->{line},
                };
            }));

            my @uses;
            for my $cv (@{ $comp->{context_vars} // [] }) {
                my $key = Lyn::Compiler::Analyzer::_quoted($cv->{key_code}) // next;    # (a key computed at run time)
                my $default = ($cv->{default_code} // 'undef') eq 'undef' ? undef : $cv->{default_code};
                my $access = _writes_variable($code, $cv->{name}) ? 'write' : 'read';
                $use_context->('client', $key, $name, 'read', $default);
                $use_context->('client', $key, $name, 'write') if $access eq 'write';
                push @uses, { id => "client:$key", key => $key, kind => 'client', access => $access, variable => "\$$cv->{name}" };
            }
            for my $use (_server_context_uses($code)) {
                $use_context->('server', $use->[0], $name, $use->[1]);
                push @uses, { id => "server:$use->[0]", key => $use->[0], kind => 'server', access => $use->[1] };
            }

            my $types = $comp->{param_types} // {};
            push @components, {
                id       => $name,
                name     => $comp->{name},
                file     => $display->($path),
                line     => $comp->{line},
                kind     => defined $route_of{$name} ? 'page' : $is_layout{$name} ? 'layout' : 'component',
                route    => $route_of{$name},
                layouts  => $layouts_of{$name} // [],
                props    => [ map { {
                    name     => $_->{name},
                    type     => $types->{ $_->{name} } // '',
                    required => !$_->{optional} && $_->{sigil} eq '$' ? JSON::PP::true : JSON::PP::false,
                    default  => $_->{default},
                } } @{ $comp->{params} // [] } ],
                renders  => \@renders,
                contexts => \@uses,
            };
        }
    }

    # What app/boot.pl gives every request (Lyn::Context->define / set)
    my $boot = $config->bootstrap;
    if (defined $boot && -f $boot && open(my $fh, '<:encoding(UTF-8)', $boot)) {
        my $src = do { local $/; <$fh> };
        close $fh;
        $use_context->('server', $_->[0], $display->(File::Spec->rel2abs($boot)), $_->[1]) for _server_context_uses($src);
    }

    # context('key') renders on the server with the value the server gives that key: a component that reads or writes
    # a key the server defines or sets reads that value too
    for my $comp (@components) {
        for my $use (grep { $_->{kind} eq 'client' } @{ $comp->{contexts} }) {
            my $server = $contexts{"server:$use->{key}"} or next;
            next if grep { $_->{id} eq $server->{id} } @{ $comp->{contexts} };
            $use_context->('server', $use->{key}, $comp->{id}, 'read');
            push @{ $comp->{contexts} }, { id => $server->{id}, key => $use->{key}, kind => 'server', access => 'read' };
        }
    }

    @components = sort { $a->{file} cmp $b->{file} || $a->{line} <=> $b->{line} } @components;
    return {
        components => \@components,
        contexts   => [ map { $contexts{$_} } sort keys %contexts ],
        problems   => \@problems,
    };
}

# The code of the markup in $code (attribute values and {...}, nested markup included), calling $on_tag for every
# component tag on the way, outer tags first
sub _jsx_code ($code, $jsx, $on_tag = undef) {
    my @out;
    my $walk;
    my $in_code = sub ($c) {
        $walk->($jsx->[$1]) while $c =~ /__lyn_jsx__\((\d+)\)/g;
    };
    $walk = sub ($node) {
        return unless ref($node) eq 'HASH';
        my $t = $node->{type} // '';
        if ($t eq 'component' || $t eq 'element') {
            $on_tag->($node) if $on_tag && $t eq 'component';
            for my $attr (grep { $_->{kind} eq 'expr' } @{ $node->{attrs} }) {
                push @out, $attr->{value};
                $in_code->($attr->{value});
            }
            $walk->($_) for @{ $node->{children} };
        } elsif ($t eq 'fragment') {
            $walk->($_) for @{ $node->{children} };
        } elsif ($t eq 'expr') {
            push @out, $node->{code};
            $in_code->($node->{code});
        }
    };
    $in_code->($code);
    undef $walk;    # (the closure refers to itself)
    return @out;
}

# Whether code changes $name after declaring it: assigns to it or to what it refers to ($cart = ..., $cart->{n} += 1,
# @{$cart} = ..., $n++), or pushes, splices or deletes in it (push @{$cart}, $sku)
sub _writes_variable ($code, $name) {
    my $v = quotemeta $name;
    $code =~ s/\bmy\s+\$$v\b//g;    # (the declaration)
    my $sub = qr/(?:\[[^\]\n]*\]|\{[^}\n]*\})/;
    my $ref = qr/(?:\$$v\b(?:\s*->\s*$sub(?:\s*(?:->)?\s*$sub)*)?|\$\$$v\b$sub*|\$\{\s*\$$v\s*\}$sub+|[\@%]\{\s*\$$v\s*\}|[\@%]\$$v\b|\$$v\s*->\s*[\@%]\*)/;
    return 1 if $code =~ /$ref\s*(?:\*\*|\|\||&&|\/\/|<<|>>|[-+*\/.%x|&^])?=(?![=~>])/;
    return 1 if $code =~ /$ref\s*(?:\+\+|--)|(?:\+\+|--)\s*$ref/;
    return 1 if $code =~ /\b(?:push|unshift|pop|shift|splice)\s*\(?\s*(?:\@\{\s*\$$v\s*\}|\@\$$v\b|\$$v\s*->\s*\@\*)/;
    return 1 if $code =~ /\bdelete\s*\(?\s*(?:local\s+)?(?:\$$v\s*->|\$\$$v\b|\$\{\s*\$$v\s*\})/;
    return 0;
}

# [key, 'write'] for each Lyn::Context->define / set with a literal key
sub _server_context_uses ($code) {
    my (%seen, @out);
    while ($code =~ /\bLyn::Context\s*->\s*(?:define|set)\s*\(\s*(['"])([^'"\$\@]+)\1/g) {
        push @out, [ $2, 'write' ] unless $seen{$2}++;
    }
    return @out;
}

1;
