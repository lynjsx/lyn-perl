use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Basename qw(dirname);
use FindBin;
use JSON::PP ();

use Lyn::Compiler::FileCompiler;
use Lyn::Http::App;
use Lyn::Http::Request;

# call()'s 7th and 8th slots: the error's data (a 422's errors by field) and the HTTP status code, from an endpoint and
# from a server function. The browser part runs in Node, against runtime/dist and a small DOM (t/js), with the
# responses the app itself gives.

delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'call-slots-test-secret-0123456789abcdef';

my ($NODE) = grep { -x $_ } map { "$_/node" } split /:/, $ENV{PATH} // '';
my $DIST = "$FindBin::Bin/../runtime/dist";
my $JSON = JSON::PP->new->utf8->canonical->allow_nonref;

sub app_dir ($files) {
    my $dir = tempdir(CLEANUP => 1);
    for my $path (keys %$files) {
        make_path(dirname("$dir/$path"));
        open my $fh, '>:encoding(UTF-8)', "$dir/$path" or die "$path: $!";
        print $fh $files->{$path};
        close $fh;
    }
    return $dir;
}

# A response the app gave, as t/js/fake-browser.cjs serves it
sub served ($res) {
    my %h = %{ $res->headers // {} };
    return { status => $res->status, headers => { 'Content-Type' => $h{'Content-Type'} // 'application/json' }, body => $res->body };
}

# Runs a scenario in the fake browser (t/js/fake-browser.cjs), as t/24 and t/25 do
sub browser ($name, $pages, $start, $scenario) {
    SKIP: {
        skip 'node is not installed', 1 unless $NODE;
        my $dir = tempdir(CLEANUP => 1);
        my %in = (lib => "$FindBin::Bin/js/fake-browser.cjs", dist => $DIST, start => $start, pages => $pages);
        open my $fh, '>:raw', "$dir/scenario.cjs" or die $!;
        print $fh 'const IN = ', $JSON->encode(\%in), ";\n", <<'JS', "(async () => {\n", $scenario, <<'JS';
const assert = require('assert');
const { installBrowser, settle } = require(IN.lib);
const pages = IN.pages;
console.error = () => {};
const b = installBrowser(pages, IN.start);
const { $, errors } = b;
function start() { b.start(IN.dist); }
JS
})().then(() => { require('fs').writeSync(1, 'ok'); process.exit(0); }, (e) => { require('fs').writeSync(1, String((e && e.stack) || e)); process.exit(1); });
JS
        close $fh;
        open my $out, '-|', $NODE, "$dir/scenario.cjs" or die "node: $!";
        my $got = do { local $/; <$out> } // '';
        close $out;
        is($got, 'ok', $name);
    }
}

my $API = <<'LYNP';
sub save_contact($draft = {}) {
    my $clean = validate($draft, { name => 'required', email => 'required|email' });
    return { id => 7, %$clean };
}

route('/api/contacts', methods => ['POST']);
sub api_contacts($req) {
    my $clean = validate(eval { $req->json } // {}, { name => 'required' });
    return Lyn::Http::Response->json({ id => 8, %$clean }, status => 201);
}
LYNP

my $PAGE = <<'LYNP';
sub Index() {
    my ($saved, $status, $err, $loading, $save, undef, $err_data, $code) =
        call(sub { save_contact({ name => '', email => 'nope' }) }, lazy => 1);
    my ($made, $made_status, $made_err, $made_loading, $make, undef, $made_err_data, $made_code) =
        call('/api/contacts', method => 'POST', body => { name => '' }, lazy => 1);
    return (<div>
        <button id="save" onClick={sub { $save->(); }}>save</button>
        <p id="status">{$status}</p>
        <p id="code">{$code}</p>
        <p id="err">{$err}</p>
        <p id="name-error">{$err_data ? $err_data->{errors}{name} : '-'}</p>
        <p id="email-error">{$err_data ? $err_data->{errors}{email} : '-'}</p>
        <button id="make" onClick={sub { $make->(); }}>make</button>
        <p id="made-status">{$made_status}</p>
        <p id="made-code">{$made_code}</p>
        <p id="made-error">{$made_err_data ? $made_err_data->{errors}{name} : '-'}</p>
        <p id="made-id">{$made ? $made->{id} : '-'}</p>
    </div>);
}
LYNP

subtest 'the compiler binds the 7th and 8th slots as errorData and code' => sub {
    my $out = Lyn::Compiler::FileCompiler->compile_source($PAGE, file => 'index.lynp');
    my $js = $out->{js_components}{Index};
    like($js, qr/vars: \{ "data": "saved", "status": "status", "error": "err", "loading": "loading", "errorData": "err_data", "code": "code" \}/,
        'a callback call');
    like($js, qr/"errorData": "made_err_data", "code": "made_code" \}/, 'a URL call');
    unlike($js, qr/"progress":/, 'a slot left out (undef) is not bound');
    like($js, qr/fn: async \(s, p, \.\.\.__args\) => \{[^\n]*?\}, lazy: \(s, p\) => \(1\) \}/, 'a lazy callback waits for its run');
};

subtest 'a 422 with errors by field, and the status code, in the browser' => sub {
    my $dir = app_dir({ 'ui/api/contacts.lynp' => $API, 'ui/pages/index.lynp' => $PAGE });
    my $app = Lyn::Http::App->new(root => $dir, dev => 0);
    my $page = $app->handle(Lyn::Http::Request->new(path => '/'));
    is($page->status, 200, 'the page renders') or diag($page->body);
    like($page->body, qr{id="code"[^>]*>(?:<!--[^>]*-->)?0<}, 'the server renders the code as 0');
    like($page->body, qr{id="name-error"[^>]*>(?:<!--[^>]*-->)?-<}, 'and no error data');

    my $json = { 'content-type' => 'application/json', 'x-lyn-rpc' => '1' };
    my $rpc = $app->handle(Lyn::Http::Request->new(method => 'POST', path => '/_lyn/rpc', headers => $json,
        body => '{"fn":"save_contact","args":[{"name":"","email":"nope"}]}'));
    is($rpc->status, 422, 'the server function answers 422');
    is_deeply($JSON->decode($rpc->body)->{data}, { errors => { name => 'name is required', email => 'email must be a valid email' } },
        'with its errors by field as data.errors, which the browser reads')
        or diag($rpc->body);
    my $endpoint = $app->handle(Lyn::Http::Request->new(method => 'POST', path => '/api/contacts', headers => $json, body => '{"name":""}'));
    is($endpoint->status, 422, 'the endpoint answers 422');
    my $created = $app->handle(Lyn::Http::Request->new(method => 'POST', path => '/api/contacts', headers => $json, body => '{"name":"Ann"}'));
    is($created->status, 201, 'and 201 for a good one');

    my $pages = {
        '/'              => { status => 200, headers => { 'Content-Type' => 'text/html; charset=utf-8' }, body => $page->body },
        '/_lyn/rpc'      => served($rpc),
        '/api/contacts'  => served($endpoint),
        '/api/created'   => served($created),
    };
    browser('errorData and code from a server function and from an endpoint', $pages, '/', <<'JS');
start();
await settle();
assert.strictEqual($('#code').textContent, '0');
// Waits (under load too) until the page shows what it should; then the assertions say what it shows
const until = async (fn) => { for (let i = 0; i < 1000 && !fn(); i++) await settle(5); };
// A response is held back while a gate is set, so the loading state shows
const fetch_ = global.fetch;
let gate = null;
global.fetch = async (...a) => { if (gate) await gate.held; return fetch_(...a); };
const hold = () => { let open; gate = { held: new Promise((r) => (open = r)), release: () => { gate = null; open(); } }; return gate; };

$('#save').click();
await until(() => $('#status').textContent === 'error');
assert.strictEqual($('#status').textContent, 'error');
assert.strictEqual($('#code').textContent, '422', "the server function's status");
assert.match($('#err').textContent, /Name is required\./, 'the message, as $@ has it');
assert.strictEqual($('#name-error').textContent, 'name is required', 'its errors by field');
assert.strictEqual($('#email-error').textContent, 'email must be a valid email');

$('#make').click();
await until(() => $('#made-code').textContent !== '0');
assert.strictEqual($('#made-code').textContent, '422', "the endpoint's status");
assert.strictEqual($('#made-error').textContent, 'name is required', "the 422 body's errors by field");

// A call that starts again: no error data and no code while it loads; then the new response's code
pages['/api/contacts'] = pages['/api/created'];
const g = hold();
$('#make').click();
await until(() => $('#made-error').textContent === '-');
assert.strictEqual($('#made-error').textContent, '-', 'the error data is reset when the call starts');
assert.strictEqual($('#made-code').textContent, '0', 'and the code is 0 while it loads');
g.release();
await until(() => $('#made-code').textContent !== '0');
assert.strictEqual($('#made-code').textContent, '201');
assert.strictEqual($('#made-id').textContent, '8');
assert.strictEqual($('#made-error').textContent, '-');

// A network error: code 0
global.fetch = async () => { throw new TypeError('Failed to fetch'); };
$('#make').click();
await until(() => $('#made-status').textContent === 'error');
assert.strictEqual($('#made-status').textContent, 'error');
assert.strictEqual($('#made-code').textContent, '0', 'no response: 0');
assert.strictEqual($('#made-error').textContent, '-');
JS
};

done_testing;
