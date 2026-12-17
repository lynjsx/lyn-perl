use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;

use Lyn::Compiler::FileCompiler;
use Lyn::Compiler::JsxParser;
use Lyn::Compiler::Analyzer;
use Lyn::Compiler::PerlEmitter;
use Lyn::Compiler::JsEmitter;
use Lyn::Compiler::PerlToJs;

# ---------------------------------------------------------------------------
# 1. JsxParser: heredocs, quote-like ops, fragments, HTML comments, error paths
# ---------------------------------------------------------------------------
subtest 'JsxParser heredocs, quote ops, fragments, comments, and errors' => sub {
    my $src = <<'LYNP';
sub DocComp () {
    my $hd = <<'EOF';
<div>not jsx inside heredoc</div>
EOF
    my $thd = <<~'END';
        <span>indented heredoc</span>
    END
    my $q1 = q[hello [nested] world];
    my $q2 = qq(a (b) c);
    my $q3 = qw{one two};
    my $q4 = qr/foo\/bar/;
    return <>
        <!-- HTML comment ignored -->
        <div title="escaped \"quote\"">{$q1} {$q2} {$q3->[0]}</div>
    </>;
}
LYNP
    my $parsed = Lyn::Compiler::JsxParser->new($src, file => 'doc.lynp')->parse;
    ok(scalar(@{ $parsed->{nodes} }) >= 1, 'parsed fragment with comments and escaped attr');
    is($parsed->{nodes}[0]{type}, 'fragment', 'root is fragment');
    like($parsed->{perl_source}, qr/not jsx inside heredoc/, 'heredoc preserved verbatim');
    like($parsed->{perl_source}, qr/indented heredoc/, 'tilde heredoc preserved verbatim');

    # Error cases
    for my $case (
        [ 'html attr with children',  'sub A () { return <div html={$x}>child</div>; }', qr/cannot have children/ ],
        [ 'bad attr value',           'sub A () { return <div id=123 />; }',            qr/expects a string or \{expression\}/ ],
        [ 'bad fragment close',       'sub A () { return <>hi</div; }',                 qr/Expected '<\/>' to close fragment/ ],
        [ 'unterminated comment',     'sub A () { return <div><!-- oops</div>; }',      qr/Unterminated HTML comment/ ],
        [ 'unclosed element',         'sub A () { return <div><span>hi; }',             qr/Unclosed JSX tag/ ],
        [ 'unclosed fragment',        'sub A () { return <><span>hi</span>; }',         qr/Unclosed JSX tag <>/ ],
    ) {
        my ($label, $code, $re) = @$case;
        eval { Lyn::Compiler::JsxParser->new($code, file => 'err.lynp')->parse };
        like($@, $re, "JsxParser error: $label");
    }
    eval { Lyn::Compiler::JsxParser->new('<div', file => 'err.lynp')->_parse_jsx_node };
    like($@, qr/Expected '>' or '\/>'/, 'JsxParser error: unclosed tag header');
    eval { Lyn::Compiler::JsxParser->new('1bad', file => 'err.lynp')->_parse_jsx_tag_name };
    like($@, qr/Invalid JSX tag name/, 'JsxParser _parse_jsx_tag_name invalid');
};

# ---------------------------------------------------------------------------
# 2. Analyzer: comment annotations, literal parsing, 1-arg live(), errors
# ---------------------------------------------------------------------------
subtest 'Analyzer comment annotations, literals, live(), and errors' => sub {
    my $src = <<'LYNP';
# @[Permission('orders.manage', desc: 'Manage orders')]
# @[Admin(label => "Line1\nLine2\t\r\"\\", rate => 1.5, kind => Lyn::Admin::TABLE, extra => { 'a', 1, 'b', 2 }, note: 'colon')]
route('/orders', methods => 'POST');
sub manage_orders ($x) {
    my $s = (
        # comment inside statement
        'a\'b'
    );
    return { x => $x, s => $s };
}

auth('editor');
permission('p.one', 'group', 'core');
admin('label', 'Demo');
sub other_fn () {
    return 1;
}

sub LiveFrag ($prefix = 'hi') {
    my $items = live([1, 2, 3]);
    my ($d, $st, $er, $ld, $go) = call('other_fn', 'auto', 1);
    my $n = state(0);
    my $lbl = uc($prefix);
    return <>
        <span>{$lbl}: {scalar(@$items)}</span>
        <button onClick={sub { $n++ }}>+</button>
    </>;
}
LYNP
    my $analyzed = Lyn::Compiler::Analyzer->new($src, file => 'ann.lynp')->analyze;

    my ($fn1) = grep { $_->{name} eq 'manage_orders' } @{ $analyzed->{functions} };
    ok($fn1, 'analyzed manage_orders');
    is_deeply($fn1->{route}{methods}, ['POST'], 'single string method normalized to array');
    is($fn1->{permissions}[0]{key}, 'orders.manage', 'comment @[Permission] parsed');
    is($fn1->{permissions}[0]{desc}, 'Manage orders', 'colon syntax in permission parsed');
    is($fn1->{admin}{rate}, 1.5, 'float literal in admin parsed');
    is($fn1->{admin}{kind}, 'table', 'Lyn::Admin::TABLE constant resolved');
    is($fn1->{admin}{extra}{a}, 1, 'comma-pair hash literal parsed');
    like($fn1->{admin}{label}, qr/Line1\nLine2\t\r"\\/, 'double-quoted escapes parsed');

    my ($fn2) = grep { $_->{name} eq 'other_fn' } @{ $analyzed->{functions} };
    is($fn2->{auth}{ability}, 'editor', 'auth comma pair parsed');
    is($fn2->{admin}{label}, 'Demo', 'admin comma pair parsed');

    my ($comp) = grep { $_->{name} eq 'LiveFrag' } @{ $analyzed->{components} };
    ok($comp->{is_interactive}, 'fragment with onClick makes component interactive');
    is($comp->{live_vars}[0]{channel_code}, undef, '1-arg live() has undef channel_code');

    is(Lyn::Compiler::Analyzer::_parse_annotation('nonexistent', 'nonexistent(1);'), undef, 'unknown annotation returns undef');
    is(Lyn::Compiler::Analyzer::_parse_perl_literal('bareword_val'), 'bareword_val', 'fallback literal unquotes bareword');
    is(Lyn::Compiler::Analyzer::_find_matching_brace('{ no close', 0), -1, 'unmatched brace returns -1');

    # Unclosed sub block error
    eval {
        Lyn::Compiler::Analyzer->new("sub Broken () {\n  my \$x = 1;\n", file => 'bad.lynp')->analyze;
    };
    like($@, qr/Unclosed block for sub Broken/, 'Analyzer dies on unclosed sub block');

    # _split_args with escaped quotes
    my @args = Lyn::Compiler::Analyzer::_split_args(q{'a\'b', "c\"d"});
    is(scalar(@args), 2, '_split_args handles backslash escapes');
};

# ---------------------------------------------------------------------------
# 3. PerlEmitter + JsEmitter + FileCompiler full compilation & execution
# ---------------------------------------------------------------------------
subtest 'PerlEmitter and JsEmitter edge branches' => sub {
    my $src = <<'LYNP';
my $TOP_CONST = 'top-val';

sub ChildComp ($title = '', $active = 0, $children = '') {
    return <div class="child">{$title}: {$children}</div>;
}

sub StaticImplicit ($raw = '<b>hi</b>', $pkey = 'x.y') {
    <>
        <div html={$raw} />
        <ChildComp title={$TOP_CONST} active><span>kid</span></ChildComp>
        <span permission={$pkey}>gated</span>
        <em permission>bool-perm</em>
    </>
}

sub InteractiveImplicit ($raw = '<i>ok</i>') {
    my $n = state(0);
    my ($d, $st, $er, $ld, $cb_runner) = call(sub ($x) { $n = $x; });
    my $p = Page->path;
    <>
        <div html={$raw} />
        <ChildComp title={$p} active><span>{$n}</span></ChildComp>
        <button onClick={$cb_runner}>run</button>
    </>
}
LYNP
    my $compiled = Lyn::Compiler::FileCompiler->compile_source($src, file => 'emit.lynp');
    like($compiled->{perl_code}, qr/\$TOP_CONST = 'top-val'/, 'top-level code emitted');
    like($compiled->{perl_code}, qr/data-pe-id=/, 'interactive fragment wrapped in island root div');
    my $js_all = join("\n", values %{ $compiled->{js_components} });
    like($js_all, qr/fn:\s*async\s/, 'callback call() emits async fn');
    like($js_all, qr/nav:\s*true/, 'Page->path emits nav: true');
    ok((grep { $_ eq 'nav' } @{ $compiled->{meta}{InteractiveImplicit}{modules} // [] }), 'nav module registered');

    # Direct emitter fallback checks
    my $pe = Lyn::Compiler::PerlEmitter->new({ jsx_nodes => [] }, package => 'Lyn::Compiled::CovTest');
    is($pe->_emit_static_jsx({ type => 'unknown' }), "_lyn_html('')", '_emit_static_jsx unknown fallback');
    is($pe->_emit_interactive_jsx({ type => 'unknown' }, {}, {}, 0), "_lyn_html('')", '_emit_interactive_jsx unknown fallback');
    my $frag_node = {
        type     => 'fragment',
        children => [ { type => 'expr', code => '$n' }, { type => 'element', tag => 'button', attrs => [ { name => 'onClick', kind => 'expr', value => 'sub {}' } ], children => [] } ],
    };
    $pe->{flow} = Lyn::Compiler::Flow->new;
    my $n_is_state = { ctx => { scope => { '$n' => 1 }, store => { 1 => { k => 'state', name => 'n', react => 1 } } } };
    ok($pe->_jsx_reactive($frag_node, $n_is_state), '_jsx_reactive inspects fragment');
    ok($pe->_jsx_has_events($frag_node), '_jsx_has_events inspects fragment');
    my ($rfn, $rargs) = Lyn::Compiler::PerlEmitter::_extract_rpc_call('123');
    is($rfn, undef, '_extract_rpc_call returns undef for non-call');
};

# ---------------------------------------------------------------------------
# 4. PerlToJs: handlers, eval/try, list ops, Page->*, exists, Permissions, JSX vnodes
# ---------------------------------------------------------------------------
subtest 'PerlToJs comprehensive translation coverage' => sub {
    my $src = <<'LYNP';
sub save_it ($v) { return $v; }

sub ChildComp ($label = '', $active = 0, $children = '') { return <b>{$label}{$children}</b>; }

sub Widget ($items = [], $obj = {}, $perm = 'a.b') {
    my $count = state(0);
    my $show  = state(1);
    my ($d, $st, $er, $ld, $runner) = call('save_it');
    my $inc = sub {
        eval { $count++; };
        Page->title('New Title');
        Page->head('<meta name="a" content="1">');
        Page->redirect('/home');
        my $cur = Page->path;
        my $ok1 = exists($obj->{key});
        my $ok2 = exists($obj->{$perm});
        my $p1  = Permissions->allowed('x.y');
        my $p2  = Lyn::Permissions::allowed('z.w');
        my $len = scalar(grep { $_ > 0 } @$items);
        my $m1  = [ map { $_ * 2 } grep { $_ > 0 } @{$items} ];
        my $m2  = [ map { uc($_) } ('a', 'b') ];
        my $m3  = [ map { $_ } $obj->{list}[0] ];
        my $m4  = [ map { $_ } $obj->items ];
        my $m5  = [ @$items ];
        my $r   = $runner->($count);
        my $ref = $runner;
        my $inline1 = join(',', map { $_ * 2 } grep { $_ > 0 } @{$items});
        my $inline2 = join(',', map { uc($_) } ('a', 'b'));
        my $inline3 = join(',', map { $_ } @$items);
        my $inline4 = join(',', map { $_ } $obj->{list}[0]);
        my $inline5 = join(',', map { $_ } $obj->items);
    };
    return <div>
        <button onClick={$runner}>call-ref</button>
        <button onClick={$inc}>handler-ref</button>
        {$show ? <>
            <ChildComp label="hi" active permission="view.ok" onClick={sub { $count++ }}><span>nested</span></ChildComp>
            <ChildComp permission={$perm} />
            <ChildComp label="plain" />
            <div onClick={$inc} disabled />
        </> : <span />}
    </div>;
}
LYNP
    my $compiled = Lyn::Compiler::FileCompiler->compile_source($src, file => 'p2j.lynp');
    my $js = $compiled->{js_components}{Widget} // '';
    like($js, qr/try\s*\{.*\}\s*catch\s*\(__err\)/s, 'eval block -> try/catch');
    like($js, qr/document\.title\s*=/, 'Page->title translated');
    like($js, qr/__lyn\.head\(/, 'Page->head translated');
    like($js, qr/__lyn\.navigate\(/, 'Page->redirect translated');
    like($js, qr/location\.pathname/, 'Page->path translated');
    like($js, qr/__pe\.pl\.exists\(/, 'exists() translated');
    like($js, qr/__pe\.pl\.is_allowed\(/, 'Permissions->allowed translated');
    like($js, qr/__pe\.pl\.scalar\(/, 'scalar(grep ...) translated');
    like($js, qr/__pe\.frag\(/, 'fragment JSX vnode translated');
    like($js, qr/__pe\.c\(__pe\.cmp\.ChildComp, /, 'component JSX vnode translated');
    like($compiled->{js_browser_fn}, qr/__pe\.cmp = __pe\.cmp \|\| \{\}\)\.ChildComp = \{ name: "ChildComp"/, 'with its browser render');
    like($js, qr/s\.__call\(/, 'call_runner direct ref and invocation translated');

    # Direct unit tests for PerlToJs internal helpers & edge cases
    my $p2j = Lyn::Compiler::PerlToJs->new(
        state_vars     => { count => 1 },
        prop_vars      => { obj => 1 },
        call_runners   => { run => 0 },
        local_handlers => { h => 'sub { $count++ }' },
        jsx_nodes      => [ { type => 'text', text => 'hi' } ],
    );
    is($p2j->needs_async, 0, 'needs_async getter');
    like($p2j->emit_expr('$run'), qr/s\.__call\(0/, 'call_runner bare var emits wrapper');
    like($p2j->emit_expr('0 || __lyn_jsx__(0)'), qr/"hi"/, 'inline __lyn_jsx__ placeholder emitted');
    is($p2j->emit_jsx_vnode({ type => 'unknown' }), 'null', 'unknown jsx vnode returns null');
    # Element with non-expr onClick attribute
    my $v_null_ev = $p2j->emit_jsx_vnode({
        type     => 'element',
        tag      => 'button',
        attrs    => [ { name => 'onClick', kind => 'string', value => 'bad' } ],
        children => [],
    });
    like($v_null_ev, qr/"onClick":\s*null/, 'non-expr event attr emits null');

    # Perl the browser can't run is a compile error, not JS that does something else
    ok(!eval { $p2j->emit_expr('$obj->+1'); 1 }, 'arrow followed by an operator is a compile error');
    like($@, qr/in browser code/, '... that says so');

    # Inline map/grep inside expressions (hits scanner loop + _read_list_target)
    like($p2j->emit_expr('0 + map { $_ * 2 } grep { $_ > 0 } @{$count}'), qr/__pe\.pl\.map/, 'inline chained map/grep over @{$count}');
    like($p2j->emit_expr('0 + map { $_ } (1, 2)'), qr/__pe\.pl\.map/, 'inline map over paren list');
    like($p2j->emit_expr('0 + map { $_ } @$count'), qr/__pe\.pl\.map/, 'inline map over @$count');
    like($p2j->emit_expr('0 + map { $_ } $count->{a}->[0]->x'), qr/__pe\.pl\.map/, 'inline map over $count->{a}->[0]->x');
    like($p2j->emit_expr('foo(@$count, %$count)'), qr/await __lyn\.callServer\("foo", \[\.\.\.__pe\.pl\.list\(s\.count\)/,
        'a function of no sub here: a server function of another file, called with a list');
    is_deeply($p2j->extern_calls, { foo => 1 }, '... which the project checks (Lyn::Project::_check_extern_calls)');
    ok(!eval { $p2j->emit_expr('localtime(1)'); 1 }, 'a Perl builtin the browser has not is a compile error');
    like($@, qr/localtime\(\.\.\.\) is not supported/, '... naming it');
    like($p2j->emit_expr('join(",", @$count, %$count)'), qr/__pe\.pl\.list\(s\.count\).*__pe\.pl\.pairs\(s\.count\)/, 'inline @$count and %$count deref');

    # _read_list_target edge cases
    my ($t_eof, $p_eof) = Lyn::Compiler::PerlToJs::_read_list_target('', 0);
    is($t_eof, undef, '_read_list_target at EOF returns undef');
    my ($t_bad, $p_bad) = Lyn::Compiler::PerlToJs::_read_list_target('123', 0);
    is($t_bad, undef, '_read_list_target non-list returns undef');

    # _balanced_braces
    ok(Lyn::Compiler::PerlToJs::_balanced_braces('{a{b}}'), '_balanced_braces true');
    ok(!Lyn::Compiler::PerlToJs::_balanced_braces('{a'), '_balanced_braces unclosed');
    ok(!Lyn::Compiler::PerlToJs::_balanced_braces('}{'), '_balanced_braces negative depth');

    # _emit_if_chain invalid continuation returns undef
    is($p2j->_emit_if_chain('if ($count) { 1 } bogus', 0), undef, '_emit_if_chain invalid returns undef');
};

done_testing;
