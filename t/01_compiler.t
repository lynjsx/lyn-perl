use v5.34;
use strict;
use warnings;
use Test::More;

use Lyn::Compiler::FileCompiler;
use Lyn::Runtime::ComponentContext;
use Lyn::Runtime::BrowserRuntime;

# 1. Static component -> 0 JS, entities preserved, dynamic values escaped
{
    my $src = <<'LYNP';
sub Card($title = 'Hi', $body = '') {
    return (
        <article class="card">
            <h2>{$title}</h2>
            <p>Tom &amp; Jerry &rarr; {$body}</p>
        </article>
    );
}
LYNP
    my $c = Lyn::Compiler::FileCompiler->compile_source($src, file => 'card.lynp');
    is($c->{js_components}{Card}, '', 'Static component emits 0 bytes JS');
    is($c->{meta}{Card}{interactive}, 0, 'Static component marked non-interactive');

    eval $c->{perl_code} or BAIL_OUT("Eval failed: $@");
    my $ctx = Lyn::Runtime::ComponentContext->new;
    my $html = Lyn::Runtime::ComponentContext->with_context($ctx, sub {
        no strict 'refs';
        &{"$c->{package}::Card"}({ title => '<b>Safe</b>', body => 'a < b & c' });
    });
    ok(!$ctx->has_islands, 'Static render registers 0 islands');
    like("$html", qr/&lt;b&gt;Safe&lt;\/b&gt;/, 'Dynamic text auto-escaped');
    like("$html", qr/Tom &amp; Jerry &rarr; a &lt; b &amp; c/, 'Static HTML entities preserved without double-escaping');
}

# 2. Interactive component: state, derived vars, context, live, 6-slot call, eval/$@, Page->title, z_index
{
    my $src = <<'LYNP';
sub save_item($title) {
    return { saved => $title };
}

sub Widget($start = 2) {
    my $count  = state($start);
    my $double = $count * 2;
    my $theme  = context('theme', 'dark');
    my $items  = live('items', list_items());
    my ($up, $st, $err, $loading, $run, $progress) = call('/api/upload', method => 'POST', lazy => 1);
    Page->title("Count: $count");

    return (
        <div class={"w-$theme"}>
            <span>{$count} / {$double}</span>
            <button onClick={sub { $count++; }}>+1</button>
            <button onClick={sub {
                eval { $items = save_item("item-$count"); };
                if ($@) { $err = $@; }
            }}>Save</button>
            <ul>
                {map {
                    my $it = $_;
                    <li>{uc($it->{name})}</li>
                } grep { $_->{ok} } @{$items}}
            </ul>
        </div>
    );
}

sub list_items() {
    return [ { name => 'perl', ok => 1 }, { name => 'skip', ok => 0 } ];
}
LYNP
    my $c = Lyn::Compiler::FileCompiler->compile_source($src, file => 'widget.lynp');
    my $js = $c->{js_components}{Widget};
    is($c->{meta}{Widget}{interactive}, 1, 'Widget is interactive');
    like($js, qr/context:\s*\{\s*"theme":\s*"theme"\s*\}/, 'Context binding emitted');
    like($js, qr/calls:\s*\[\s*\{/, 'call() spec emitted');
    like($js, qr/"progress":\s*"progress"/, '6th progress slot emitted');
    like($js, qr/await __lyn\.callServer\("save_item"/, 'Server RPC auto-awaited without async/await');
    like($js, qr/try\s*\{.*?\}\s*catch\s*\(__err\)/, 'Perl eval/$@ compiles to JS try/catch');
    like($js, qr/__pe\.pl\.map\(__pe\.pl\.grep\(/, 'Chained map/grep compiles cleanly');
    like($js, qr/page:\s*\[\s*\{\s*kind:\s*"title"/, 'Reactive Page->title binding emitted');

    # Verify JS syntax with node --check if node is present
    if (`which node 2>/dev/null`) {
        open my $pipe, '|-', 'node', '--check' or die $!;
        binmode($pipe, ':encoding(UTF-8)');
        print $pipe $js;
        ok(close($pipe), 'Generated Widget JS passes node --check');
    }

    # Verify SSR rendering & state script
    eval $c->{perl_code} or BAIL_OUT("Eval failed: $@");
    my $ctx = Lyn::Runtime::ComponentContext->new;
    my $html = Lyn::Runtime::ComponentContext->with_context($ctx, sub {
        no strict 'refs';
        &{"$c->{package}::Widget"}({ start => 5 });
    });
    ok($ctx->has_islands, 'Interactive Widget registered island');
    like("$html", qr/data-pe-id="i1" data-pe-comp="Widget"/, 'Island root markers emitted');
    like("$html", qr/<!--pe:t:1-->5<!--\/pe:t:1--> \/ <!--pe:t:2-->10<!--\/pe:t:2-->/, 'Reactive text slots match SSR values, each closed so following text stays separate');
    like("$html", qr/<li>PERL<\/li>/, 'SSR rendered filtered map list');
    unlike("$html", qr/SKIP/, 'SSR excluded falsy grep item');
    my $state_html = $ctx->render_state_scripts;
    like($state_html, qr/"count":5/, 'State JSON serialized initial count');
    like($state_html, qr/"channels":\["items"\]/, 'Live channel serialized in state script');
}

# 3. Tree-shaken Perl helpers bundle via BrowserRuntime
{
    my $bundle = Lyn::Runtime::BrowserRuntime->emit_perl_helpers([ 'uc', 'grep' ]);
    like($bundle, qr/\buc:/, 'Requested uc helper included');
    like($bundle, qr/\bgrep:/, 'Requested grep helper included');
    like($bundle, qr/\btruthy:/, 'Transitive dependency truthy included for grep');
    like($bundle, qr/function toStr/, 'Transitive helper toStr included for uc');
    unlike($bundle, qr/z_index_release/, 'Unused helpers tree-shaken out');
}

# 4. Syntax error produces Lyn::CompileError with line number
{
    eval {
        Lyn::Compiler::FileCompiler->compile_source("sub Broken() {\n    return <div><span>unclosed</div>;\n}\n", file => 'broken.lynp');
    };
    my $err = $@;
    ok(ref($err) && $err->isa('Lyn::CompileError'), 'Mismatched JSX tag throws Lyn::CompileError');
    like($err->message, qr/Mismatched closing tag/, 'Clear mismatch diagnostic');
}

# 5. Multi-parameter local handler sub preserves all parameters in JS emission
{
    my $src = <<'LYNP';
sub MultiParamCard() {
    my $emp  = state(0);
    my $dept = state(1);
    my $day  = state(0);
    my $open_modal = sub ($emp_id, $dept_id, $day_idx) {
        $emp  = $emp_id;
        $dept = $dept_id;
        $day  = $day_idx;
    };
    return (
        <div>
            <button type="button" onClick={sub { $open_modal->(7, 3, 2); }}>Add</button>
            <span>{$emp}:{$dept}:{$day}</span>
        </div>
    );
}
LYNP
    my $cf = Lyn::Compiler::FileCompiler->compile_source($src, file => 'multi_param.lynp');
    my $js = $cf->{js_components}{MultiParamCard};
    like($js, qr/\(s, p, \$emp_id, \$dept_id, \$day_idx\) =>/, 'All 3 local handler parameters preserved in JS');
    like($js, qr/\(s, p, 7, 3, 2\)/, 'All 3 arguments forwarded to local handler');
}

done_testing;
