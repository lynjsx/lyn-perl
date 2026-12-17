use v5.34;
use strict;
use warnings;
use feature "signatures";
no warnings "experimental::signatures";
use FindBin qw($RealBin);
use Lyn::Http::App;
use Lyn::Auth;

my $app = Lyn::Http::App->from_dir($RealBin);
$app->use(Lyn::Auth->session_middleware(cookie_name => "lyn_session"));
$app->use(sub ($req, $next) {
    my $res = $next->($req);
    $res->headers->{'X-Chal-Mw'} = 'psgi';
    return $res;
});
$app->to_psgi;
