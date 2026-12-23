package Lyn::Compiler::PerlEmitter;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Lyn::Errors;
use Lyn::Compiler::Analyzer;
use Lyn::Compiler::Flow;

my %VOID_TAGS = map { $_ => 1 } qw(
    area base br col embed hr img input link meta param source track wbr
);
my %RAW_TEXT_TAGS = map { $_ => 1 } qw(script style textarea title);    # (see _raw_text_children)

sub new ($class, $analysis, %opts) {
    return bless {
        analysis => $analysis,
        pkg      => $opts{package} // 'Lyn::Compiled::File',
        jsx      => $analysis->{jsx_nodes} // [],
        file     => $analysis->{file},
    }, $class;
}

# --- Source mapping -------------------------------------------------------------------------------
# Generated Perl carries `#line N "file"` directives so `die`, warnings and `caller` report the .lynp
# file and line instead of `(eval 57) line 12`. Directives must sit alone on a line; `_at` wraps one in
# newlines for use inside an expression. After each JSX placeholder is expanded we resync to the line
# where that JSX ended, since the expansion's own line count never matches the source.

sub _line_dir ($self, $line) {
    return '' unless defined($line) && $line =~ /\A\d+\z/ && $line > 0;
    my $f = $self->{file} // '';
    return "#line $line" unless length $f;
    $f =~ s/["\r\n]/_/g;
    return qq{#line $line "$f"};
}

sub _at ($self, $line) {
    my $dir = $self->_line_dir($line);
    return length($dir) ? "\n$dir\n" : ' ';
}

sub _expand_jsx ($self, $code, $cb) {
    $code =~ s{__lyn_jsx__\((\d+)\)(\n*)}{
        my ($node, $nls) = ($self->{jsx}[$1], $2);
        my $end = ref($node) eq 'HASH' ? $node->{end_line} : undef;
        $cb->($node) . (defined($end) ? $self->_at($end) : $nls)
    }ge;
    return $code;
}

sub _static_jsx_in ($self, $code) {
    return $self->_expand_jsx($code, sub ($node) { $self->_emit_static_jsx($node) });
}

# `do { CODE }` with CODE mapped to the source line it came from
sub _do_block ($self, $code, $line) {
    return 'do {' . $self->_at($line) . "$code }";
}

sub emit ($self) {
    my $a   = $self->{analysis};
    my $pkg = $self->{pkg};

    my @lines = (
        "package $pkg;",
        "use v5.34;",
        "use strict;",
        "use warnings;",
        "use feature 'signatures';",
        "no warnings 'experimental::signatures';",
        "use JSON::PP ();",
        "use Lyn::Runtime::Helpers;",
        "use Lyn::Runtime::ComponentContext;",
        "",
    );

    # Emit top-level statements (`use ...;`, `our ...;`, etc.)
    if (ref($a->{top_level}) eq 'ARRAY' && @{ $a->{top_level} }) {
        for my $item (@{ $a->{top_level} }) {
            my $dir = $self->_line_dir($item->{line});
            push @lines, $dir if length $dir;
            push @lines, $self->_static_jsx_in($item->{code});
        }
        push @lines, "";
    } elsif (length($a->{top_level_code} // '')) {
        push @lines, $a->{top_level_code}, "";
    }

    # Emit lowercase helper / server / endpoint functions
    for my $fn (@{ $a->{functions} }) {
        push @lines, $self->_emit_function($fn), "";
    }

    # Emit components + collect binding plans for JsEmitter
    my %plans;
    for my $comp (@{ $a->{components} }) {
        my ($perl_code, $plan) = $self->_emit_component($comp);
        $plans{ $comp->{name} } = $plan;
        push @lines, $perl_code, "";
    }

    push @lines, "1;";
    return {
        package   => $pkg,
        perl_code => join("\n", @lines) . "\n",
        plans     => \%plans,
    };
}

sub _emit_function ($self, $fn) {
    my $sig = _build_perl_sig($fn->{params});
    # Replace any JSX placeholders inside helper functions as static HTML
    my $body = $self->_static_jsx_in($fn->{body});
    my $dir  = $self->_line_dir($fn->{body_line} // $fn->{line});
    $dir .= "\n" if length $dir;
    return "sub $fn->{name} ($sig) {\n$dir$body\n}";
}

sub _emit_component ($self, $comp) {
    my $name = $comp->{name};
    my $is_interactive = $comp->{is_interactive} ? 1 : 0;
    my $flow = $self->{flow} = $comp->{flow};

    my %state_set = map { $_->{name} => 1 } @{ $comp->{state_vars} }, @{ $comp->{context_vars} }, @{ $comp->{live_vars} };
    for my $cs (@{ $comp->{call_specs} }) {
        $state_set{$_} = 1 for grep { defined } @{ $cs->{vars} }{qw(data status error loading progress errorData code)};
    }

    my $plan = {
        name           => $name,
        is_interactive => $is_interactive,
        flow           => $flow,
        context_vars   => $comp->{context_vars},
        live_vars      => $comp->{live_vars},
        call_specs     => $comp->{call_specs},
        page_bindings  => $comp->{page_bindings},
        uses_page_path => $comp->{uses_page_path},
        uses_nav       => $comp->{uses_nav},
        variants       => [],
        events         => [],
        texts          => [],
        attrs          => [],
        blocks         => [],
        el_seq         => 0,
        text_seq       => 0,
        block_seq      => 0,
        kept           => {},
        tests          => {},
        site_code      => [],
    };

    # Component receives `%__lyn_p` (hashref of props) so named props & defaults work cleanly
    my @header;
    my $sub_dir = $self->_line_dir($comp->{line});
    push @header, $sub_dir if length $sub_dir;
    push @header, "sub $name (\$__lyn_props = {}) {";
    push @header, "    \$__lyn_props = {} unless ref(\$__lyn_props) eq 'HASH';";
    for my $p (@{ $comp->{params} }) {
        my $pn = $p->{name};
        my $def = defined($p->{default}) ? $p->{default} : 'undef';
        push @header, "    my \$$pn = exists \$__lyn_props->{'$pn'} ? \$__lyn_props->{'$pn'} : ($def);";
    }

    # Component-level `permission(...)` enforcement
    for my $perm (@{ $comp->{permissions} // [] }) {
        next unless ref($perm) eq 'HASH';
        next if exists($perm->{enforce}) && !$perm->{enforce};
        my $pkey = _perl_sq($perm->{key} // '');
        my $fb   = _perl_sq($perm->{fallback} // '');
        push @header, "    return _lyn_html($fb) unless Lyn::Permissions::allowed($pkey);";
    }

    # The same for `auth(...)`. Pages and layouts are refused before they render (Lyn::Http::App): this is for the
    # components inside them.
    if (defined $comp->{auth}) {
        my $ability = defined($comp->{auth}{ability}) ? _perl_sq($comp->{auth}{ability}) : 'undef';
        push @header, "    return _lyn_html('') unless Lyn::Runtime::Helpers::_lyn_authorized($ability);";
    }

    if ($is_interactive) {
        push @header, "    my \$__lyn_ctx = Lyn::Runtime::ComponentContext->current;";
        push @header, "    my \$__lyn_id  = \$__lyn_ctx ? \$__lyn_ctx->next_island_id : 'i1';";
        push @header, "    my \%__lyn_live = ();";
        # What the server decided (the conditions that read no state), values kept for later, and what the browser
        # code of the rendered markup reads
        push @header, "    my (\@__lyn_c, \%__lyn_v, \%__lyn_cap, \%__lyn_ctxkey);";
        push @header, "    my \$__lyn_title = Lyn::Runtime::Page->title;" if $self->_sets_title($plan);
    }

    # Pre-declare reactive variables so $__lyn_finish closure captures all of them cleanly
    my @state_names = sort keys %state_set;
    if ($is_interactive && @state_names) {
        push @header, "    my (" . join(', ', map { "\$$_" } @state_names) . ");";
    }

    push @header, $self->_keep_lines($flow->{param_values}, $plan) if $is_interactive;
    my $body = join("\n", $self->_emit_nodes($flow->{nodes}, $plan));
    return (join("\n", @header, $body, '}'), $plan) unless $is_interactive;

    my $answers = $self->_site_answers($comp, $plan);
    $body =~ s/__LYN_SITE_(\d+)__/$answers->[$1]/g;
    $body =~ s/__LYN_COMP_(\d+)__/$plan->{comp_names}{$1} \/\/ $name/ge;
    my $head = join("\n", @header, $self->_finish_sub($name, \@state_names, $self->_sets_title($plan)));
    for ($head, $body) {
        s/__LYN_IF_(\d+)__(.*?)__LYN_IF_END_\1__/$plan->{tests}{$1}{used} ? "(\$__lyn_c[$1] = ($2) ? 1 : 0)" : $2/gse;
        s/__LYN_NOTE_(\d+)__(.*?)__LYN_NOTE_END__/$self->_note_answers($plan->{notes}[$1], $2)/gse;
        s/^[ ]*__LYN_KEEP_(\d+)__\n?/$self->_keep($plan->{kept}{$1})/gme;
        s/__LYN_KEEP_IN_(\d+)__/$flow->{kept}{$1} ? "\$__lyn_v{$1} = (" : '('/ge;
    }
    return ("$head\n$body\n}", $plan);
}

# Builds $__lyn_finish, which every return of an island goes through: its markup with the island's attributes, and
# the island's state and props as the browser code of this return reads them
sub _finish_sub ($self, $name, $state_names, $title) {
    my $pkg = $self->{pkg};
    return (
        '    my $__lyn_finish = sub ($__how, $__out, $__more) {',
        '        my $__html = _lyn_render_child($__out);',
        '        my %__got = (%__lyn_cap, %$__more);',
        $title ? (
            '        # The title the page has when this component gives it none (nothing to go back to when it gave none now)',
            q(        $__got{'p.__title'} = $__how->{title} ne $__lyn_title ? $__lyn_title : undef if exists $__got{'p.__title'};),
        ) : (),
        '        my $__root = qq{data-pe-id="$__lyn_id" data-pe-comp="$__how->{comp}"};',
        '        if (defined $__how->{block}) {',
        '            # What is returned depends on state: one block, rendered again by the browser',
        '            $__html = qq{<div $__root style="display:contents"><!--pe:b:$__how->{block}-->$__html<!--/pe:b:$__how->{block}--></div>};',
        '        } elsif (!$__how->{tagged}) {',
        '            # Not one element: the island gets a root of its own',
        '            $__html = qq{<div $__root>$__html</div>};',
        '        } elsif (index($__html, $__root) < 0) {',
        '            return _lyn_html($__html);    # (nothing was rendered)',
        '        }',
        '        if ($__lyn_ctx) {',
        "            my \$__meta = \$${pkg}::__LYN_META{'$name'} || {};",
        '            my %__state;',
        (map { "            \$__state{'$_'} = \$$_ if \$__got{'s.$_'};" } @$state_names),
        '            # (a context value the policy of its key keeps from this user: see Lyn::Context)',
        '            $__state{$_} = Lyn::Runtime::ContextStore->client_value($__lyn_ctxkey{$_}, $__state{$_}, $__lyn_ctx->user)',
        '                for grep { exists $__state{$_} } keys %__lyn_ctxkey;',
        '            delete $__lyn_live{$_} for grep { !$__got{"s.$_"} } keys %__lyn_live;',
        '            $__lyn_ctx->register_island(',
        '                id      => $__lyn_id,',
        "                comp    => '$name',",
        '                state   => \%__state,',
        '                props   => { map { /\Ap\.(.+)\z/s ? ($1 => $__got{$_}) : () } keys %__got },',
        '                live    => \%__lyn_live,',
        '                modules => $__meta->{modules} || [],',
        '                pl      => $__meta->{pl}      || [],',
        '            );',
        '        }',
        '        return _lyn_html($__html);',
        '    };',
    );
}

# Whether state decides the page's title here
sub _sets_title ($self, $plan) { return grep({ $_->{kind} eq 'title' } @{ $plan->{page_bindings} }) ? 1 : 0 }

# Perl for a value some conditions test, which also notes their answers
sub _note_answers ($self, $conds, $code) {
    my @used = grep { $_->{used} } @$conds or return $code;
    my $set = join(' ', map {
        "\$__lyn_c[$_->{id}] = (" . ($_->{test} ? Lyn::Compiler::Flow::_test_code($_->{test}, '$__is') : '$__is') . ') ? 1 : 0;'
    } @used);
    return "do { my \$__is = ($code); $set \$__is }";
}

# Places where the server can keep a variable's value for the browser, filled in when something needs it
sub _keep_lines ($self, $values, $plan) {
    return map { $plan->{kept}{ $_->{id} } = $_; "    __LYN_KEEP_$_->{id}__" } @{ $values // [] };
}

sub _keep ($self, $v) {
    return '' unless $self->{flow}{kept}{ $v->{id} };
    my $n = $v->{sname};
    return "    \$__lyn_v{$v->{id}} = " . ($n =~ /\A\$/ ? $n : $n =~ /\A\@/ ? "[ $n ]" : "{ $n }") . ";\n";
}

# The component's statements as Perl
sub _emit_nodes ($self, $nodes, $plan) {
    my $on = $plan->{is_interactive};
    my @out;
    my $prev;
    for my $n (@$nodes) {
        my $dir = $self->_line_dir($n->{line});
        my $k = $n->{k};
        if ($k eq 'ret') {
            # (a static component without a return has the value of its last statement, unless that is an if or a loop)
            next if $n->{end} && ($n->{site}{dead} || (!$on && ($prev // '') !~ /\A(?:if|loop|block)\z/));
            push @out, $dir if length $dir;
            push @out, $self->_emit_return($n->{site}, $plan);
            next;
        }
        $prev = $k;
        if ($k eq 'if') {
            for my $b (@{ $n->{branches} }) {
                if (defined $b->{cond}) {
                    my $cond = $on ? $self->_branch_test($b, $plan) : $b->{cond};
                    push @out, "    $b->{kw} (" . $self->_at($b->{line}) . $self->_static_jsx_in($cond) . "\n    ) {";
                } else {
                    push @out, '    else {';
                }
                push @out, $self->_keep_lines($b->{inner}, $plan) if $on;
                push @out, $self->_emit_nodes($b->{body}, $plan), '    }';
            }
        } elsif ($k eq 'loop' || $k eq 'block') {
            push @out, $dir if length $dir;
            push @out, '    ' . ($k eq 'loop' ? $self->_static_jsx_in($n->{head}) : '') . '{;';    # (';': never a hash)
            push @out, $self->_keep_lines($n->{inner}, $plan) if $on;
            push @out, $self->_emit_nodes($n->{body}, $plan), '    }';
        } else {
            push @out, $dir if length $dir;
            push @out, $self->_emit_statement($n, $plan);
        }
        push @out, $self->_keep_lines($n->{snaps}, $plan) if $on;
    }
    return @out;
}

# An if's condition, with a place to record each part of it that the server decides for the browser
sub _branch_test ($self, $b, $plan) {
    my $mark = sub ($c, $code) {
        $plan->{tests}{ $c->{id} } = $c;
        return "__LYN_IF_$c->{id}__" . $code . "__LYN_IF_END_$c->{id}__";
    };
    return $b->{cond} if $b->{c}{held};
    return $mark->($b->{c}, $b->{cond}) if $b->{c}{t} eq 'k';
    return $b->{cond} if $b->{raw};
    my $emit;
    $emit = sub ($c) {
        return $c->{held} if $c->{held};
        return $mark->($c, $c->{code}) if $c->{t} eq 'k';
        return $c->{code} if $c->{t} eq 'code';
        my @list = map { '(' . $emit->($_) . ')' } @{ $c->{list} };
        return $c->{t} eq 'not' ? "!$list[0]" : join($c->{t} eq 'and' ? ' && ' : ' || ', @list);
    };
    my $code = $emit->($b->{c});
    undef $emit;
    return $code;
}

sub _emit_return ($self, $site, $plan) {
    my $code = length($site->{code} =~ s/\s+//gr) ? $site->{code} : '';
    my $at = $site->{vline} != $site->{line} ? $self->_at($site->{vline}) : '';
    my $static = length($code) ? '_lyn_html(_lyn_render_child(' . $at . $self->_static_jsx_in($code) . '))' : "_lyn_html('')";
    return "    return $static;" if !$plan->{is_interactive} || $site->{dead};

    my $group = $site->{group};
    if ($group->{block}) {
        $self->_check_block_root($site);
        $group->{slot} //= ++$plan->{block_seq};
        push @{ $plan->{site_code} }, { site => $site, how => "block => $group->{slot}", code => $at . $self->_static_jsx_in($code) };
    } else {
        my $items = sub { scalar(map { @{ $plan->{$_} } } qw(events texts attrs blocks)) };
        my $before = $items->();
        my $shape = $self->{flow}->root_shape($code);
        # (one that may return nothing still needs a root when it sets the page's title)
        my $tagged = $shape && (grep { defined } @$shape) && !(@{ $plan->{page_bindings} } && grep { !defined } @$shape) ? 1 : 0;
        my $out = $self->_expand_jsx($code, sub ($node) { $self->_emit_interactive_jsx($node, $plan, $site, $tagged) });
        push @{ $plan->{site_code} }, { site => $site, how => $tagged ? 'tagged => 1' : '', code => $at . $out, static => $static,
            live => $items->() > $before ? 1 : 0 };
    }
    return "    return __LYN_SITE_$#{ $plan->{site_code} }__;";
}

# Elements that can't be inside the <div> a block needs around it
my %NO_BLOCK_ROOT = map { $_ => 1 } qw(html head body tr td th tbody thead tfoot caption col colgroup option optgroup);

sub _check_block_root ($self, $site) {
    my $shape = $self->{flow}->root_shape($site->{code}) // return;
    for my $node (grep { defined } @$shape) {
        next unless $NO_BLOCK_ROOT{ lc $node->{tag} };
        die Lyn::CompileError->new("What this component returns depends on state, so the browser renders it again in an element of its own, and "
            . "<$node->{tag}> can't be inside one: return one <$node->{tag}>, and put the condition inside it", file => $self->{file},
            line => $site->{line}, col => 1);
    }
    return;
}

# The Perl of each return of an interactive component: an island with what its browser code reads, or plain HTML for
# one that has none
sub _site_answers ($self, $comp, $plan) {
    my $flow = $self->{flow};
    my @codes = @{ $plan->{site_code} };
    my $name = $plan->{name};
    my @calls = @{ $plan->{call_specs} };

    for my $c (@codes) {
        my $site = $c->{site};
        $c->{seen} = {};
        $c->{pairs} = [];
        push @{ $c->{pairs} }, $flow->flow_pairs($site->{group}{flow}, $site, $c->{seen}) if $site->{group}{block};
        for my $e (@{ $plan->{page_bindings} }) {
            $c->{live} = 1 if Lyn::Compiler::Flow::prune($e->{value}, $site)->{react};
        }
        $c->{live} = 1 if $site->{group}{block};
        # (state, context and call() variables declared before this return)
        for my $v (grep { defined } map { $site->{ctx}{store}{$_} } values %{ $site->{ctx}{scope} }) {
            $c->{reached}{"s.$v->{name}"} = 1 if $v->{k} eq 'state';
            my $i = $v->{k} eq 'runner' ? $v->{idx} : $v->{call};
            $c->{reached}{"c.$i"} = 1 if defined $i;
        }
    }
    $_->{live} = 1 for grep { @codes == 1 } @codes;
    # What Page->title and the others read, for an island
    my $effects = sub ($c) {
        return if !$c->{live} || $c->{effects}++;
        push @{ $c->{pairs} }, map { $flow->value_pairs($_->{value}, $_->{value}{ctx}, $c->{site}, $c->{seen}) } @{ $plan->{page_bindings} };
    };
    $effects->($_) for @codes;

    # call(): one that a return's markup reads runs there, and what its URL or callback reads goes with it. One that
    # nothing reads runs wherever it is declared.
    my %all = map { %{ $_->{site}{group}{mention} } } @codes;
    my $needs = sub ($c, $what) { $c->{site}{group}{mention}{$what} || (!$all{$what} && $c->{reached}{$what}) };
    for (0 .. @calls) {
        for my $c (@codes) {
            for my $i (grep { $needs->($c, "c.$_") && !$c->{calls}{$_} } 0 .. $#calls) {
                my $spec = $calls[$i];
                $c->{calls}{$i} = 1;
                $c->{live} = 1;
                $effects->($c);
                push @{ $c->{pairs} }, map { $flow->code_pairs($_, $spec->{ctx}, $c->{site}, $c->{seen}, 1) } $spec->{target}, values %{ $spec->{options} // {} };
            }
        }
        %all = map { %{ $_->{site}{group}{mention} } } @codes;
    }

    my %context = map { $_->{name} => 1 } @{ $plan->{context_vars} };
    my (@answers, %group_ready);
    for my $c (@codes) {
        my $g = $c->{site}{group};
        if (!$c->{live}) {
            push @answers, $c->{static};
            next;
        }
        # State no browser code reads is sent as it always was; what only other returns read is not. A context
        # variable the island has is always sent: the page's islands share it.
        my %state = map { $_ => 1 } grep { /\As\./ && !$all{$_} } keys %{ $c->{reached} };
        for my $i (keys %{ $c->{calls} // {} }) {
            my $vars = $calls[$i]{vars};
            $state{"s.$_"} = 1 for grep { defined } map { $vars->{$_} } grep { $_ ne 'run' } keys %$vars;
        }
        $state{"s.$_"} = 1 for grep { $g->{mention}{"s.$_"} } keys %context;
        push @{ $c->{pairs} }, map { "'$_' => 1" } sort keys %state;
        # An island without some of the component's contexts and calls has a definition of its own
        my @no_context = grep { !$state{"s.$_"} } sort keys %context;
        my @no_call = grep { !$c->{calls}{$_} } 0 .. $#calls;
        if ((@no_context || @no_call) && !$group_ready{ $g->{id} }++) {
            $plan->{comp_names}{ $g->{id} } = "$name~$g->{id}";
            push @{ $plan->{variants} }, { name => "$name~$g->{id}", group => $g, no_context => { map { $_ => 1 } @no_context },
                no_call => { map { $_ => 1 } @no_call } };
        }
        my $pairs = $self->_static_jsx_in(Lyn::Compiler::Flow::_pairs(@{ $c->{pairs} }));
        my $how = join(', ', "comp => '__LYN_COMP_$g->{id}__'", length($c->{how}) ? $c->{how} : (),
            $self->_sets_title($plan) ? 'title => Lyn::Runtime::Page->title' : ());
        push @answers, "\$__lyn_finish->({ $how }, [ $c->{code} ], { $pairs })";
    }
    for my $c (@codes) {
        $flow->note_all($c->{site}, sub ($here) {
            $flow->flow_pairs($c->{site}{group}{flow}, $here, {}) if $c->{site}{group}{block};
            $flow->value_pairs($_->{value}, $_->{value}{ctx}, $here, {}) for @{ $plan->{page_bindings} };
            for my $spec (@calls) { $flow->code_pairs($_, $spec->{ctx}, $here, {}, 1) for $spec->{target}, values %{ $spec->{options} // {} }; }
        });
    }
    return \@answers;
}

sub _emit_statement ($self, $n, $plan) {
    my $t = $n->{t} // '';
    my $vn = $n->{name};

    # `my ($d, $st, $e, $l, $run, $prog, $err_data, $code) = call(...);`
    if ($t eq 'call') {
        my $v = $n->{spec}{vars};
        my %first = (data => 'undef', status => "'idle'", error => 'undef', loading => 'JSON::PP::false', progress => 0, errorData => 'undef', code => 0);
        return ((map { defined $v->{$_} ? "    \$$v->{$_} = $first{$_};" : () } qw(data status error loading progress errorData code)),
            defined $v->{run} ? "    my \$$v->{run} = sub { undef };" : ());
    }
    return "    \$$vn = (" . $self->_static_jsx_in($n->{init}) . ');' if $t eq 'state';
    if ($t eq 'context') {
        my $key_code = $n->{parts}[0] // "''";
        my $def_code = $n->{parts}[1] // 'undef';
        return ("    \$$vn = (\$__lyn_ctx ? \$__lyn_ctx->context_store->get($key_code, $def_code) : ($def_code));",
            ($plan->{is_interactive} ? ("    \$__lyn_ctxkey{'$vn'} = ($key_code);") : ()),
            "    \$__lyn_ctx->context_store->set($key_code, \$$vn) if \$__lyn_ctx && !\$__lyn_ctx->context_store->exists_key($key_code);");
    }
    # `my $x = live('chan', fn(...));` or `my $x = live(fn(...));`
    if ($t eq 'live') {
        my @parts = @{ $n->{parts} };
        my ($ch_code, $init_code) = @parts >= 2 ? ($parts[0], $parts[1]) : (undef, $parts[0]);
        my ($rpc_name, $rpc_args_code) = _extract_rpc_call($init_code);
        # job_progress() is no server function of the app: a job's events carry its progress (Lyn::Queue::_publish),
        # so the browser takes the event's payload, on the job's channel
        if (defined($rpc_name) && $rpc_name eq 'job_progress') {
            $ch_code //= "'job:' . ($rpc_args_code)";
            $rpc_name = undef;
        }
        my $ch_expr = defined($ch_code) ? "($ch_code)" : defined($rpc_name) ? "'$rpc_name'" : "'$vn'";
        my $rpc_val = defined($rpc_name) ? "'$rpc_name'" : 'undef';
        my $args_val = defined($rpc_args_code) ? "[$rpc_args_code]" : '[]';
        return ("    \$$vn = ($init_code);",
            "    \$__lyn_live{'$vn'} = { channels => [ $ch_expr ], rpc => $rpc_val, args => $args_val, cursor => (\$__lyn_ctx ? \$__lyn_ctx->live_from : 0) };");
    }
    # Handler closures don't run on the server
    return "    $vn = sub {};" if $t eq 'handler';

    my $code = $n->{code};
    if ($t eq 'page' && $plan->{is_interactive} && defined $n->{value}{id}) {
        my $v = $n->{value};
        $plan->{kept}{ $v->{id} } = $v;
        my $at = index($code, $n->{expr}, $n->{at});
        substr($code, $at, length $n->{expr}) = "__LYN_KEEP_IN_$v->{id}__$n->{expr})" if $at >= 0;
    }
    if ($plan->{is_interactive} && (my @noted = $self->{flow}->noted($n->{gives}))) {
        my $from = rindex($code, $n->{gives}{code});
        for my $part ($from < 0 ? () : sort { length($b->[0]) <=> length($a->[0]) } @noted) {
            my ($raw, @conds) = @$part;
            my $i = index($code, $raw, $from);
            next if $i < 0 || substr($code, $i) =~ /\A[^\x{1}]*\x{2}/;    # (inside one that is noted)
            $plan->{notes}[ my $k = @{ $plan->{notes} // [] } ] = \@conds;
            $plan->{tests}{ $_->{id} } = $_ for @conds;
            substr($code, $i, length $raw) = "\x{1}${k}:$raw\x{2}";
        }
        $code =~ s/\x{1}(\d+):/__LYN_NOTE_$1__/g;
        $code =~ s/\x{2}/__LYN_NOTE_END__/g;
    }
    return '    ' . $self->_static_jsx_in($code) . ';';
}

# Perl that notes what the browser code of the markup being rendered reads (see $__lyn_finish). Nothing is noted for
# markup a condition leaves out.
sub _note ($self, $here, $code, $closed = 0) {
    my $pairs = Lyn::Compiler::Flow::_pairs($self->{flow}->code_pairs($code, $here->{ctx}, $here, {}, $closed));
    $self->{flow}->note_all($here, sub ($site) { $self->{flow}->code_pairs($code, $here->{ctx}, $site, {}, $closed) });
    return '' unless length $pairs;
    return 'do { my %__c = (' . $self->_static_jsx_in($pairs) . "); \@__lyn_cap{keys %__c} = values %__c; '' }";
}

sub _emit_static_jsx ($self, $node) {
    return "_lyn_html('')" unless ref($node) eq 'HASH';
    my $t = $node->{type};

    if ($t eq 'text') {
        return "_lyn_html(" . _perl_sq(_escape_static_text($node->{text})) . ")";
    }
    if ($t eq 'expr') {
        my $c = $self->_static_jsx_in($node->{code});
        return "_lyn_render_child(" . $self->_do_block($c, $node->{code_line} // $node->{line}) . ")";
    }
    if ($t eq 'fragment') {
        my @parts = map { $self->_emit_static_jsx($_) } @{ $node->{children} };
        return "_lyn_html(" . (@parts ? join(' . ', @parts) : "''") . ")";
    }
    if ($t eq 'element') {
        my $tag = $node->{tag};
        my ($perm_attr, @rest_attrs) = _extract_permission_attr($node->{attrs});
        my @parts = (_perl_sq("<$tag"));
        my $html_attr_expr;
        my $value_expr = $self->_take_textarea_value($tag, \@rest_attrs);
        my $chosen     = $self->_take_select_value($tag, \@rest_attrs);

        for my $a (@rest_attrs) {
            next if $a->{name} =~ /\Aon[A-Z]/;
            if ($a->{name} eq 'html') {
                $html_attr_expr = $a->{kind} eq 'string'
                    ? _perl_sq($a->{value})
                    : $self->_do_block($self->_static_jsx_in($a->{value}), $a->{code_line} // $a->{line});
                # Marks the content, so that the browser never takes island markers inside it for the page's own
                # (sanitized HTML keeps data-* attributes); applyAttr in runtime/lyn.js does the same
                push @parts, _perl_sq(' data-pe-html');
                next;
            }
            if ($a->{kind} eq 'bool') {
                my $an = $a->{name} eq 'className' ? 'class' : ($a->{name} eq 'htmlFor' ? 'for' : $a->{name});
                push @parts, _perl_sq(" $an");
            } elsif ($a->{kind} eq 'string') {
                my $an = $a->{name} eq 'className' ? 'class' : ($a->{name} eq 'htmlFor' ? 'for' : $a->{name});
                push @parts, _perl_sq(qq{ $an="} . _escape_attr_static($a->{value}) . '"');
            } else {
                my $vc = $self->_static_jsx_in($a->{value});
                push @parts, "_lyn_render_attr(" . _perl_sq($a->{name}) . ", scalar(" . $self->_do_block($vc, $a->{code_line} // $a->{line}) . "))";
            }
        }
        push @parts, _perl_sq(">");

        if (!$VOID_TAGS{ lc($tag) }) {
            if (defined $html_attr_expr) {
                push @parts, "(scalar($html_attr_expr) // '')";
            } elsif (defined $value_expr) {
                push @parts, $value_expr;
            } elsif ($RAW_TEXT_TAGS{ lc $tag }) {
                push @parts, $self->_raw_text_children($node);
            } else {
                push @parts, _with_chosen($chosen, map { $self->_emit_static_jsx($_) } @{ $node->{children} });
            }
            push @parts, _perl_sq("</$tag>");
        }
        my $el_expr = "_lyn_html(" . join(' . ', @parts) . ")";
        return $self->_wrap_permission_guard($perm_attr, $el_expr);
    }
    if ($t eq 'component') {
        return $self->_emit_component_call($node, undef, undef, 0);
    }
    return "_lyn_html('')";
}

# $here: the return this markup is in (Lyn::Compiler::Flow's site). $is_root: the element is the island's root.
sub _emit_interactive_jsx ($self, $node, $plan, $here, $is_root) {
    return "_lyn_html('')" unless ref($node) eq 'HASH';
    my $t = $node->{type};

    if ($t eq 'text') {
        return "_lyn_html(" . _perl_sq(_escape_static_text($node->{text})) . ")";
    }
    if ($t eq 'fragment') {
        my @parts = map { $self->_emit_interactive_jsx($_, $plan, $here, 0) } @{ $node->{children} };
        return "_lyn_html(" . (@parts ? join(' . ', @parts) : "''") . ")";
    }
    if ($t eq 'expr') {
        my $code = $node->{code};
        my $has_jsx  = $self->{flow}->gives_markup($code, $here->{ctx});
        my $is_react = $self->_expr_reactive($code, $here);

        my $src_line = $node->{code_line} // $node->{line};

        if ($has_jsx) {
            # Dynamic JSX block (e.g. map/grep/ternary rendering elements)
            if ($is_react || $self->_expr_has_events($code)) {
                my $bid = ++$plan->{block_seq};
                push @{ $plan->{blocks} }, { slot => $bid, code => $code, line => $src_line, here => $here };
                my $ssr_code = $self->_static_jsx_in($code);
                my $note = $self->_note($here, $code);
                return "_lyn_html(" . (length $note ? "$note . " : '') . _perl_sq("<!--pe:b:$bid-->") . " . _lyn_render_child([ " . $self->_do_block($ssr_code, $src_line) . " ]) . " . _perl_sq("<!--/pe:b:$bid-->") . ")";
            }
            my $ssr_code = $self->_expand_jsx($code, sub ($n) { $self->_emit_interactive_jsx($n, $plan, $here, 0) });
            return "_lyn_render_child([ " . $self->_do_block($ssr_code, $src_line) . " ])";
        }

        if ($is_react) {
            my $tid = ++$plan->{text_seq};
            push @{ $plan->{texts} }, { slot => $tid, code => $code, line => $src_line, here => $here };
            my $note = $self->_note($here, $code);
            # The closing marker keeps the slot its own text node: static text after it would otherwise merge into it
            # and be overwritten by the first browser update
            return "_lyn_html(" . (length $note ? "$note . " : '') . _perl_sq("<!--pe:t:$tid-->") . " . _lyn_render_child(scalar(" . $self->_do_block($code, $src_line) . ")) . " . _perl_sq("<!--/pe:t:$tid-->") . ")";
        }

        return "_lyn_render_child(scalar(" . $self->_do_block($code, $src_line) . "))";
    }
    if ($t eq 'element') {
        my $tag = $node->{tag};
        my ($perm_attr, @rest_attrs) = _extract_permission_attr($node->{attrs});
        my @parts = (_perl_sq("<$tag"));

        # Tag root element with island data attributes
        if ($is_root) {
            push @parts, qq{' data-pe-id="' . \$__lyn_id . '" data-pe-comp="__LYN_COMP_$here->{group}{id}__"'};
        }

        # Check if this element needs a data-pe-e ID (has events or reactive attributes)
        my (@ev_attrs, @react_attrs);
        for my $a (@rest_attrs) {
            if ($a->{name} =~ /\Aon([A-Z]\w*)\z/) {
                push @ev_attrs, [ lc($1), $a ];
            } elsif ($a->{kind} eq 'expr' && $self->_expr_reactive($a->{value}, $here)) {
                push @react_attrs, $a;
            }
        }

        # A <textarea> whose text reads state: the browser sets its value (its text is only the initial value)
        if (lc($tag) eq 'textarea' && !grep({ $_->{name} eq 'value' } @rest_attrs) && grep { $_->{type} eq 'expr' && $self->_expr_reactive($_->{code}, $here) } @{ $node->{children} }) {
            my $code = join(' . ', map {
                $_->{type} eq 'expr' ? "($_->{code})" : $_->{type} eq 'text' ? _perl_sq(_decode_text_entities($_->{text})) : "''"
            } @{ $node->{children} });
            push @react_attrs, { name => 'value', kind => 'expr', value => $code, line => $node->{line} };
        }

        my $el_id;
        if (@ev_attrs || @react_attrs) {
            $el_id = ++$plan->{el_seq};
            push @parts, _perl_sq(qq{ data-pe-e="$el_id"});
            for my $ev (@ev_attrs) {
                my ($ev_name, $attr) = @$ev;
                push @{ $plan->{events} }, { el => $el_id, event => $ev_name, code => $attr->{value}, line => $attr->{code_line} // $attr->{line} // $node->{line}, here => $here };
                my $note = $self->_note($here, $attr->{value}, 1);
                push @parts, $note if length $note;
            }
            for my $ra (@react_attrs) {
                push @{ $plan->{attrs} }, { el => $el_id, attr => $ra->{name}, code => $ra->{value}, line => $ra->{code_line} // $ra->{line} // $node->{line}, here => $here };
                my $note = $self->_note($here, $ra->{value});
                push @parts, $note if length $note;
            }
        }

        my $html_attr_expr;
        my $value_expr = $self->_take_textarea_value($tag, \@rest_attrs);
        my $chosen     = $self->_take_select_value($tag, \@rest_attrs);
        for my $a (@rest_attrs) {
            next if $a->{name} =~ /\Aon[A-Z]/;
            if ($a->{name} eq 'html') {
                $html_attr_expr = $a->{kind} eq 'string'
                    ? _perl_sq($a->{value})
                    : $self->_do_block($self->_static_jsx_in($a->{value}), $a->{code_line} // $a->{line});
                # Marks the content, so that the browser never takes island markers inside it for the page's own
                # (sanitized HTML keeps data-* attributes); applyAttr in runtime/lyn.js does the same
                push @parts, _perl_sq(' data-pe-html');
                next;
            }
            if ($a->{kind} eq 'bool') {
                my $an = $a->{name} eq 'className' ? 'class' : ($a->{name} eq 'htmlFor' ? 'for' : $a->{name});
                push @parts, _perl_sq(" $an");
            } elsif ($a->{kind} eq 'string') {
                my $an = $a->{name} eq 'className' ? 'class' : ($a->{name} eq 'htmlFor' ? 'for' : $a->{name});
                push @parts, _perl_sq(qq{ $an="} . _escape_attr_static($a->{value}) . '"');
            } else {
                my $vc = $self->_static_jsx_in($a->{value});
                push @parts, "_lyn_render_attr(" . _perl_sq($a->{name}) . ", scalar(" . $self->_do_block($vc, $a->{code_line} // $a->{line}) . "))";
            }
        }
        push @parts, _perl_sq(">");

        if (!$VOID_TAGS{ lc($tag) }) {
            if (defined $html_attr_expr) {
                push @parts, "(scalar($html_attr_expr) // '')";
            } elsif (defined $value_expr) {
                push @parts, $value_expr;
            } elsif ($RAW_TEXT_TAGS{ lc $tag }) {
                push @parts, $self->_raw_text_children($node);
            } else {
                push @parts, _with_chosen($chosen, map { $self->_emit_interactive_jsx($_, $plan, $here, 0) } @{ $node->{children} });
            }
            push @parts, _perl_sq("</$tag>");
        }
        my $el_expr = "_lyn_html(" . join(' . ', @parts) . ")";
        return $self->_wrap_permission_guard($perm_attr, $el_expr);
    }
    if ($t eq 'component') {
        # A component given state (`<Badge label={$n . ' items'} />`) is rendered again by the browser when it
        # changes: a block of its own
        if (!$is_root && $self->_stateless_here($node->{name}) && $self->_jsx_reactive($node, $here)) {
            push @{ $self->{jsx} }, $node;
            my $bid = ++$plan->{block_seq};
            my $code = '__lyn_jsx__(' . $#{ $self->{jsx} } . ')';
            push @{ $plan->{blocks} }, { slot => $bid, code => $code, line => $node->{line}, here => $here };
            my $note = $self->_note($here, $code);
            return "_lyn_html(" . (length $note ? "$note . " : '') . _perl_sq("<!--pe:b:$bid-->") . " . " . $self->_emit_component_call($node, $plan, $here, 0)
                . " . " . _perl_sq("<!--/pe:b:$bid-->") . ")";
        }
        return $self->_emit_component_call($node, $plan, $here, 1);
    }
    return "_lyn_html('')";
}

sub _emit_component_call ($self, $node, $plan, $here, $is_interactive) {
    my $cname = $node->{name};
    my ($perm_attr, @rest_attrs) = _extract_permission_attr($node->{attrs});
    my @pairs;
    for my $a (@rest_attrs) {
        my $k = _perl_sq($a->{name});
        my $v;
        if ($a->{kind} eq 'bool') {
            $v = 'JSON::PP::true';
        } elsif ($a->{kind} eq 'string') {
            $v = _perl_sq($a->{value});
        } else {
            my $vc = $self->_static_jsx_in($a->{value});
            $v = "scalar(" . $self->_do_block($vc, $a->{code_line} // $a->{line}) . ")";
        }
        push @pairs, "$k => $v";
    }
    if (@{ $node->{children} }) {
        my @kids = map {
            $is_interactive
                ? $self->_emit_interactive_jsx($_, $plan, $here, 0)
                : $self->_emit_static_jsx($_)
        } @{ $node->{children} };
        push @pairs, "'children' => _lyn_html(" . join(' . ', @kids) . ")";
    }
    my $call = "Lyn::Project::render_component(" . _perl_sq($cname) . ", { " . join(', ', @pairs) . " })";
    return $self->_wrap_permission_guard($perm_attr, $call);
}

sub _extract_permission_attr ($attrs) {
    my ($perm, @rest);
    for my $a (@{ $attrs // [] }) {
        if ($a->{name} eq 'permission' && !defined($perm)) {
            $perm = $a;
        } else {
            push @rest, $a;
        }
    }
    return ($perm, @rest);
}

sub _wrap_permission_guard ($self, $perm_attr, $expr) {
    return $expr unless defined $perm_attr;
    my $key_expr;
    if ($perm_attr->{kind} eq 'string') {
        $key_expr = _perl_sq($perm_attr->{value});
    } elsif ($perm_attr->{kind} eq 'expr') {
        my $vc = $self->_static_jsx_in($perm_attr->{value});
        $key_expr = "scalar(" . $self->_do_block($vc, $perm_attr->{code_line} // $perm_attr->{line}) . ")";
    } else {
        return $expr;
    }
    return "(Lyn::Permissions::allowed($key_expr) ? ($expr) : _lyn_html(''))";
}

# <textarea value={...}>: browsers show its text, and know no such attribute. Takes the attribute off the list and
# returns the code of the text, or undef where there is none; children don't count then, as in the browser's part.
sub _take_textarea_value ($self, $tag, $attrs) {
    return undef unless lc($tag) eq 'textarea';
    my ($value) = grep { $_->{name} eq 'value' } reverse @$attrs or return undef;
    @$attrs = grep { $_->{name} ne 'value' } @$attrs;
    return "''" if $value->{kind} eq 'bool';
    my $code = $value->{kind} eq 'string' ? _perl_sq(_decode_text_entities($value->{value}))
        : 'scalar(' . $self->_do_block($self->_static_jsx_in($value->{value}), $value->{code_line} // $value->{line}) . ')';
    return "Lyn::Runtime::Helpers::_lyn_textarea_text($code)";
}

# <select value={...}>: HTML has no such attribute, the option to show is the one with `selected`. Takes the attribute
# off the list and returns the code of its value, or undef where there is none.
sub _take_select_value ($self, $tag, $attrs) {
    return undef if lc($tag) ne 'select' || grep { $_->{name} eq 'html' } @$attrs;
    my ($value) = grep { $_->{name} eq 'value' && $_->{kind} ne 'bool' } reverse @$attrs or return undef;
    @$attrs = grep { $_->{name} ne 'value' } @$attrs;
    return $value->{kind} eq 'string' ? _perl_sq(_decode_text_entities($value->{value}))
        : 'scalar(' . $self->_do_block($self->_static_jsx_in($value->{value}), $value->{code_line} // $value->{line}) . ')';
}

sub _with_chosen ($chosen, @children) {
    return @children unless defined $chosen;
    return "Lyn::Runtime::Helpers::_lyn_select_options($chosen, " . join(' . ', "''", @children) . ')';
}

# Elements whose content is text, not markup: <script> and <style> (raw: not escaped, with </ written <\/), <textarea>
# and <title> (escaped). No island markers go inside them: the browser would show or run them.
sub _raw_text_children ($self, $node) {
    my $raw = lc($node->{tag}) =~ /\A(?:script|style)\z/ ? 1 : 0;
    my @parts;
    for my $ch (@{ $node->{children} }) {
        my $t = $ch->{type} // '';
        if ($t eq 'text') {
            push @parts, _perl_sq($raw ? $ch->{text} : _escape_static_text($ch->{text}));
        } elsif ($t eq 'expr') {
            my $code = $self->_do_block($self->_static_jsx_in($ch->{code}), $ch->{code_line} // $ch->{line});
            push @parts, $raw ? "Lyn::Runtime::Helpers::_lyn_raw_text(scalar($code))" : "_lyn_render_child(scalar($code))";
        } else {
            push @parts, $self->_emit_static_jsx($ch);
        }
    }
    return @parts ? '(' . join(' . ', @parts) . ')' : "''";
}

sub _decode_text_entities ($s) {
    my %e = (amp => '&', lt => '<', gt => '>', quot => '"', apos => "'", nbsp => "\x{A0}");
    $s =~ s/&#(\d+);/chr($1)/ge;
    $s =~ s/&#x([0-9a-fA-F]+);/chr(hex $1)/ge;
    $s =~ s/&([a-z]+);/exists $e{$1} ? $e{$1} : "&$1;"/ge;
    return $s;
}

# Whether a component of this file, without state of its own (the browser can render it again in a block)
sub _stateless_here ($self, $name) {
    my ($c) = grep { $_->{name} eq $name } @{ $self->{analysis}{components} // [] } or return 0;
    return (@{ $c->{state_vars} } || @{ $c->{context_vars} } || @{ $c->{live_vars} } || @{ $c->{call_specs} }) ? 0 : 1;
}

sub _expr_reactive ($self, $code, $here) { return $self->{flow}->react($code, $here->{ctx}) }
sub _jsx_reactive ($self, $node, $here)  { return $self->{flow}->jsx_react($node, $here->{ctx}) }

sub _expr_has_events ($self, $code) {
    while ($code =~ /__lyn_jsx__\((\d+)\)/g) {
        return 1 if $self->_jsx_has_events($self->{jsx}[$1]);
    }
    return 0;
}

sub _jsx_has_events ($self, $node) {
    return 0 unless ref($node) eq 'HASH';
    if ($node->{type} eq 'element' || $node->{type} eq 'component') {
        for my $a (@{ $node->{attrs} }) {
            return 1 if $a->{name} =~ /\Aon[A-Z]/;
        }
        for my $c (@{ $node->{children} }) {
            return 1 if $self->_jsx_has_events($c);
        }
    } elsif ($node->{type} eq 'fragment') {
        for my $c (@{ $node->{children} }) {
            return 1 if $self->_jsx_has_events($c);
        }
    } elsif ($node->{type} eq 'expr') {
        return $self->_expr_has_events($node->{code});
    }
    return 0;
}

sub _extract_rpc_call ($code) {
    $code //= '';
    $code =~ s/^\s+|\s+$//g;
    if ($code =~ /\A([a-z_][A-Za-z0-9_]*)\s*\((.*)\)\z/s) {
        return ($1, $2);
    }
    return (undef, undef);
}

sub _build_perl_sig ($params) {
    my @out;
    for my $p (@$params) {
        my $s = $p->{sigil} . $p->{name};
        $s .= ' = ' . $p->{default} if defined $p->{default};
        push @out, $s;
    }
    return join(', ', @out);
}

sub _escape_static_text ($text) {
    $text =~ s/&(?!#?[A-Za-z0-9]+;)/&amp;/g;
    $text =~ s/</&lt;/g;
    $text =~ s/>/&gt;/g;
    return $text;
}

sub _escape_attr_static ($text) {
    $text =~ s/&(?!#?[A-Za-z0-9]+;)/&amp;/g;
    $text =~ s/"/&quot;/g;
    $text =~ s/</&lt;/g;
    $text =~ s/>/&gt;/g;
    return $text;
}

sub _perl_sq ($str) {
    my $s = defined($str) ? "$str" : '';
    $s =~ s/\\/\\\\/g;
    $s =~ s/'/\\'/g;
    return "'$s'";
}

1;
