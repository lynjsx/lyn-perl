use v5.34;
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use JSON::PP qw(encode_json);
sub decode_json ($s) { JSON::PP->new->decode($s) }   # Response bodies are character strings

use Lyn::Env;
use Lyn::Http::App;
use Lyn::Http::Request;

# Studio's Environment view: a secret arrives with its middle hidden; Unmask and Copy fetch the full value
# from POST /_lyn/studio/api/env/reveal, which gives only values loaded from .env files.

sub write_file ($path, $content) {
    open my $fh, '>:encoding(UTF-8)', $path or die "$path: $!";
    print $fh $content;
    close $fh;
}

my $B = "\x{2022}" x 8;

# --- the masking rule, by character -----------------------------------------------------------------
is(Lyn::Env->mask_middle('sk_live_0123456789abcdef3f9a'), "sk_l${B}3f9a", 'long value keeps 4 at each end');
is(Lyn::Env->mask_middle('abcdefxyz' . 'yz'), "ab${B}yz", 'medium value keeps 2 at each end');
is(Lyn::Env->mask_middle('abcdefgh'), "ab${B}gh", '8 characters keep 2 at each end');
is(Lyn::Env->mask_middle('abcdefghijklmnop'), "abcd${B}mnop", '16 characters keep 4 at each end');
is(Lyn::Env->mask_middle('short'), $B, 'short value hidden whole');
is(Lyn::Env->mask_middle('ééabcdefüü'), "éé${B}üü", 'multibyte characters are not cut');
my $bytes = 'ééabcdefüü';
utf8::encode($bytes);
is(Lyn::Env->mask_middle($bytes), "éé${B}üü", 'a UTF-8 byte string is masked by character too');
is(Lyn::Env->mask_middle('ééé'), $B, 'three multibyte characters (6 bytes) are a short value');

# --- an app with a .env --------------------------------------------------------------------------
my $dir = tempdir(CLEANUP => 1);
make_path("$dir/ui/pages");
write_file("$dir/ui/pages/index.lynp", "sub Home() {\n    return <p>home</p>;\n}\n");
my $secret = 'sk_live_0123456789abcdef3f9a';
write_file("$dir/.env", "STUDIO_T_API_KEY=$secret\nSTUDIO_T_DB_PASSWORD=hunter2\nSTUDIO_T_EMPTY_TOKEN=\nSTUDIO_T_MODE=local\nSTUDIO_T_NAME=café\n");
Lyn::Env->reset_loaded;
Lyn::Env->load("$dir/.env", overwrite => 1);
local $ENV{LYN_STUDIO_T_SECRET} = 'process-only-secret-value-123';

is(Lyn::Env->loaded('STUDIO_T_API_KEY'), $secret, 'loaded() gives the full value from the .env file');
is(Lyn::Env->loaded('PATH'), undef, 'loaded() ignores the process environment');
is(Lyn::Env->loaded('LYN_STUDIO_T_SECRET'), undef, 'loaded() ignores LYN_ process variables');

my $app = Lyn::Http::App->from_dir($dir, dev => 1);
sub req (%o) {
    return Lyn::Http::Request->new(
        method      => $o{method} // 'GET',
        path        => $o{path},
        headers     => { Host => '127.0.0.1:8083', %{ $o{headers} // {} } },
        body        => $o{body} // '',
        remote_addr => '127.0.0.1',
    );
}

my $ov = $app->handle(req(path => '/_lyn/studio/api/overview'));
is($ov->status, 200, 'overview 200');
my $body = $ov->body;
my $data = decode_json($body);
my %rows = map { $_->{key} => $_ } @{ $data->{env} };
ok($rows{STUDIO_T_API_KEY}{masked}, 'API key marked masked');
is($rows{STUDIO_T_API_KEY}{value}, "sk_l${B}3f9a", 'API key has its middle hidden');
ok($rows{STUDIO_T_API_KEY}{fromFile}, 'API key comes from a .env file');
is($rows{STUDIO_T_DB_PASSWORD}{value}, $B, 'a short password is hidden whole');
is($rows{STUDIO_T_EMPTY_TOKEN}{value}, "$B (redacted)", 'an empty secret shows as before');
ok(!$rows{STUDIO_T_MODE}{masked}, 'a non-secret is not masked');
is($rows{STUDIO_T_MODE}{value}, 'local', 'a non-secret is sent as is');
is($rows{STUDIO_T_NAME}{value}, 'café', 'a non-secret multibyte value is sent as is');
ok($rows{LYN_STUDIO_T_SECRET}{masked}, 'a process-environment secret is masked');
ok(!$rows{LYN_STUDIO_T_SECRET}{fromFile}, 'a process-environment secret is not from a file');
unlike($body, qr/\Q$secret\E/, 'the overview never carries the full API key');
unlike($body, qr/hunter2/, 'the overview never carries the full password');
unlike($body, qr/process-only-secret-value-123/, 'the overview never carries a process secret');

# --- env/reveal -----------------------------------------------------------------------------------
my $reveal = sub (%o) {
    return $app->handle(req(
        method  => $o{method} // 'POST',
        path    => '/_lyn/studio/api/env/reveal',
        headers => { 'Content-Type' => 'application/json', %{ $o{headers} // {} } },
        body    => encode_json({ key => $o{key} // 'STUDIO_T_API_KEY' }),
    ));
};
my $shown = $reveal->(headers => { 'X-Lyn-Studio' => '1' });
is($shown->status, 200, 'reveal answers Studio');
is(decode_json($shown->body)->{value}, $secret, 'the revealed value is the full one');
is(decode_json($reveal->(headers => { 'X-Lyn-Studio' => '1' }, key => 'STUDIO_T_NAME')->body)->{value}, 'café',
    'a multibyte value comes back whole');
is($reveal->(method => 'GET', headers => { 'X-Lyn-Studio' => '1' })->status, 405, 'reveal refuses GET');
is($reveal->()->status, 403, 'reveal needs the X-Lyn-Studio header');
is($reveal->(headers => { 'X-Lyn-Studio' => '1', 'Sec-Fetch-Site' => 'cross-site' })->status, 403, 'reveal refuses another site');
is($reveal->(headers => { 'X-Lyn-Studio' => '1', Origin => 'https://evil.example' })->status, 403, 'reveal refuses another origin');
is($reveal->(headers => { 'X-Lyn-Studio' => '1' }, key => 'PATH')->status, 404, 'reveal gives no process environment value');
is($reveal->(headers => { 'X-Lyn-Studio' => '1' }, key => 'LYN_STUDIO_T_SECRET')->status, 404,
    'reveal gives no process secret shown in the view');
is($reveal->(headers => { 'X-Lyn-Studio' => '1' }, key => '')->status, 404, 'reveal needs a key');

# --- the page ------------------------------------------------------------------------------------
my $page = $app->handle(req(path => '/_lyn/studio'))->body;
like($page, qr/env\/reveal/, 'the page fetches env/reveal');
like($page, qr/Unmask/, 'the page has Unmask');
like($page, qr/execCommand\('copy'\)/, 'the page copies without the clipboard API too');

Lyn::Env->reset_loaded;
delete $ENV{$_} for grep { /\ASTUDIO_T_/ } keys %ENV;
done_testing;
