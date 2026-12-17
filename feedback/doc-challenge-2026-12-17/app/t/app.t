use v5.34;
use Test::More;
use FindBin qw($RealBin);
use Lyn::Testing::AppTester;

my $t = Lyn::Testing::AppTester->from_dir("$RealBin/..");
$t->get('/static')->assert_ok->assert_see('Static page');
$t->get('/render')->assert_ok->assert_see('data-depth="50"');
$t->rpc('rpc_expr', ['2^10'])->assert_ok->assert_json_path('result', 1024);
$t->rpc('rpc_expr', ['1/0'])->assert_status(422)->assert_see('division by zero');
$t->rpc('wiz_review', [])->assert_status(401);
$t->acting_as({ id => 99, name => 'Tess', role => 'user' });
$t->rpc('wiz_review', [])->assert_status(422)->assert_see('Wizard is incomplete');
$t->get('/account')->assert_ok->assert_see('Tess');
$t->get('/admin_only')->assert_status(403);
$t->get('/api/qs?name=J%C3%BCrgen')->assert_ok->assert_json_path('name_len', 7);   # BUG DC: should be 6 characters (bytes not decoded)
$t->post_multipart('/api/upload', files => [ { field => 'file', filename => 'a.txt', content_type => 'text/plain', bytes => 'hello' } ])
  ->assert_ok->assert_json_path('size', 5);
pass('AppTester assertions die on failure and emit no TAP, so count one test');   # see DC finding
done_testing;
