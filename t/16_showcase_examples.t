use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Test::More;
BEGIN { plan skip_all => 'needs the sqlite3 command-line tool' unless grep { -x "$_/sqlite3" } split /:/, $ENV{PATH} // '' }
use File::Temp qw(tempdir);
use File::Spec;
use Cwd qw(abs_path);
use File::Basename qw(dirname);

use lib File::Spec->catdir(dirname(abs_path(__FILE__)), '..', 'lib');

use Lyn::Config;
use Lyn::Http::App;
use Lyn::Testing::AppTester;

my $ROOT = abs_path(File::Spec->catdir(dirname(abs_path(__FILE__)), '..'));

my @warnings;
local $SIG{__WARN__} = sub ($w) {
    push @warnings, $w;
};

# Isolate SQLite DBs in temp dir so running tests never mutates working tree
my $tmp_roster = tempdir(CLEANUP => 1);
my $tmp_coop   = tempdir(CLEANUP => 1);
local $ENV{ROSTER_DATA_DIR} = $tmp_roster;
local $ENV{COOP_DATA_DIR}   = $tmp_coop;

# ================================================================================================
# 1. examples/site — Tea & Craft Storefront (Production mode: dev => 0, studio => 0, admin => 0)
# ================================================================================================
subtest 'examples/site production smoke test' => sub {
    my $dir = File::Spec->catdir($ROOT, 'examples', 'site');
    my $cfg = Lyn::Config->load($dir, dev => 0, studio => 0, admin => 0);
    my $app = Lyn::Http::App->new(config => $cfg);
    my $t   = Lyn::Testing::AppTester->new(app => $app);

    # Home
    $t->get('/')->assert_ok
      ->assert_see('Tea &amp; Craft')
      ->assert_see('Shizuoka First-Flush Sencha')
      ->assert_see('/site.css');

    # Catalog + query filtering
    $t->get('/products')->assert_ok
      ->assert_see('Tea &amp; Ceramics Catalog')
      ->assert_see('Uji Ceremonial Matcha')
      ->assert_see('Tokoname Clay Kyusu Teapot');

    $t->get('/products?q=matcha&sort=price_asc')->assert_ok
      ->assert_see('Uji Ceremonial Matcha')
      ->assert_see('Kuro-Raku Matcha Chawan');

    # Product detail via both /products/:sku and /product?sku=...
    $t->get('/products/sencha-shizuoka')->assert_ok
      ->assert_see('Shizuoka First-Flush Sencha')
      ->assert_see('Shizuoka, Japan')
      ->assert_see('$18.50');

    $t->get('/product?sku=kyusu-teapot')->assert_ok
      ->assert_see('Tokoname Clay Kyusu Teapot')
      ->assert_see('$68.00');

    # Static zero-JS /about page
    $t->get('/about')->assert_ok
      ->assert_see('Our Roastery &amp; Kiln Philosophy')
      ->assert_see('0 bytes of page component JavaScript');
    my $about_meta = $app->project->components->{About}{meta};
    is($about_meta->{interactive}, 0, 'site /about component is static (0 B component JS)');

    # 404 route
    $t->get('/nowhere')->assert_status(404)->assert_see('404 Not Found');

    # Static CSS & runtime JS
    $t->get('/site.css')->assert_ok;
    like($t->header('Content-Type'), qr{text/css}, 'site.css served with text/css');
    $t->get('/_lyn/assets/lyn.js')->assert_ok;
    like($t->header('Content-Type'), qr{javascript}, 'lyn.js served cleanly');

    # Studio & Admin disabled in production mode
    $t->get('/_lyn/studio')->assert_status(404);
    $t->get('/_lyn/admin')->assert_status(404);

    # Real POST /_lyn/rpc mutation: site_checkout
    $t->rpc('site_checkout', [[
        { sku => 'sencha-shizuoka', qty => 2 },
        { sku => 'stoneware-mug',   qty => 1 },
    ]])->assert_ok;
    my $order = $t->json_body;
    is($order->{ok}, JSON::PP::true, 'site_checkout RPC succeeded');
    is($order->{result}{item_count}, 3, 'verified item count');
    is($order->{result}{subtotal_cents}, 1850 * 2 + 3400, 'server verified subtotal cents');
    is($order->{result}{shipping_cents}, 0, 'free shipping applied over $60');
    is($order->{result}{total_cents}, 7100, 'verified total cents');
    like($order->{result}{order_id}, qr/\ATC-\d+\z/, 'generated order ID');

    # Empty cart rejected with 422
    $t->rpc('site_checkout', [[]])->assert_status(422);
};

# ================================================================================================
# 2. examples/roster — ShiftGrid Hospital Roster (Production mode)
# ================================================================================================
subtest 'examples/roster production smoke test' => sub {
    my $dir = File::Spec->catdir($ROOT, 'examples', 'roster');
    my $cfg = Lyn::Config->load($dir, dev => 0, studio => 0, admin => 0);
    my $app = Lyn::Http::App->new(config => $cfg);
    my $t   = Lyn::Testing::AppTester->new(app => $app);

    ok(-f File::Spec->catfile($tmp_roster, 'roster.sqlite'), 'roster.sqlite auto-created and seeded');

    # Weekly Schedule Grid
    $t->get('/')->assert_ok
      ->assert_see('ShiftGrid')
      ->assert_see('Weekly Shift Schedule')
      ->assert_see('Emergency Room')
      ->assert_see('Intensive Care')
      ->assert_see('Pediatrics')
      ->assert_see('Surgery')
      ->assert_see('/style.css');

    # Requests page
    $t->get('/requests')->assert_ok
      ->assert_see('Swap &amp; Time-Off Approvals')
      ->assert_see('Priya Nair');

    # Staff Directory page (with >40h overtime badge)
    $t->get('/staff')->assert_ok
      ->assert_see('Clinical Staff Directory')
      ->assert_see('Dr. Sarah Chen')
      ->assert_see('Overtime &gt;40h');

    # Static CSS & runtime JS
    $t->get('/style.css')->assert_ok;
    like($t->header('Content-Type'), qr{text/css}, 'roster style.css served with text/css');
    $t->get('/_lyn/assets/lyn.js')->assert_ok;

    # RPC mutations: add shift -> claim open shift -> unassign -> delete
    my $before_snap = Roster::Store->schedule_snapshot;
    my $orig_total  = $before_snap->{summary}{total_shifts};
    my $orig_open   = $before_snap->{summary}{open_shifts};
    ok($orig_open >= 3, 'seeded open shifts ready to claim');

    $t->rpc('roster_add_shift', ['ER', 2, 0, 'night', 8, 'Smoke test float'])->assert_ok;
    my $added_res = $t->json_body->{result};
    is($added_res->{summary}{total_shifts}, $orig_total + 1, 'roster_add_shift inserted shift');
    is($added_res->{summary}{open_shifts},  $orig_open  + 1, 'new unassigned shift counts as open');

    my ($new_shift) = grep { ($_->{notes} // '') eq 'Smoke test float' } @{ $added_res->{shifts} };
    ok($new_shift && $new_shift->{id}, 'located newly created shift ID');

    # Claim the open shift
    $t->rpc('roster_claim_shift', [$new_shift->{id}, 1])->assert_ok;
    my $claimed_res = $t->json_body->{result};
    is($claimed_res->{summary}{open_shifts}, $orig_open, 'roster_claim_shift filled the open shift');

    # Unassign then delete
    $t->rpc('roster_unassign_shift', [$new_shift->{id}])->assert_ok;
    is($t->json_body->{result}{summary}{open_shifts}, $orig_open + 1, 'roster_unassign_shift reopened shift');

    $t->rpc('roster_delete_shift', [$new_shift->{id}])->assert_ok;
    is($t->json_body->{result}{summary}{total_shifts}, $orig_total, 'roster_delete_shift removed shift');

    # Requests RPC: create then approve
    my $req_before = Roster::Store->pending_count;
    $t->rpc('roster_create_request', ['time_off', 'Smoke test PTO day', 'Coverage confirmed'])->assert_ok;
    my $req_res = $t->json_body->{result};
    is($req_res->{pending_count}, $req_before + 1, 'roster_create_request incremented pending count');

    my $created_req_id = $req_res->{items}[0]{id};
    $t->rpc('roster_decide_request', [$created_req_id, 'approved'])->assert_ok;
    is($t->json_body->{result}{pending_count}, $req_before, 'roster_decide_request approved and decremented pending count');

    # Staff RPC + Role Switcher RPC
    $t->rpc('roster_add_staff', ['Dr. Liam Park', 'liam.park@shiftgrid.med', 'ICU', 'staff', 'ICU Fellow', 'ACLS, CCRN'])->assert_ok;
    $t->get('/staff')->assert_ok->assert_see('Dr. Liam Park');

    $t->rpc('roster_switch_persona', [3])->assert_ok;
    is($t->json_body->{result}{name}, 'Priya Nair', 'role switcher updated active persona');
};

# ================================================================================================
# 3. examples/coop — BayaniCoop Member Portal (Production mode)
# ================================================================================================
subtest 'examples/coop production smoke test' => sub {
    my $dir = File::Spec->catdir($ROOT, 'examples', 'coop');
    my $cfg = Lyn::Config->load($dir, dev => 0, studio => 0, admin => 0);
    my $app = Lyn::Http::App->new(config => $cfg);
    my $t   = Lyn::Testing::AppTester->new(app => $app);

    ok(-f File::Spec->catfile($tmp_coop, 'coop.sqlite'), 'coop.sqlite auto-created and seeded');

    # Dashboard (auto-active as Elena Santos on first visit!)
    $t->get('/')->assert_ok
      ->assert_see('BayaniCoop')
      ->assert_see('Elena Santos')
      ->assert_see('Share Capital (CBU)')
      ->assert_see('Savings Balance')
      ->assert_see('Active Loans')
      ->assert_see('Estimated Dividend')
      ->assert_see('/style.css');

    # Savings page
    $t->get('/savings')->assert_ok
      ->assert_see('Savings &amp; Share Capital (CBU)')
      ->assert_see('Deposit or Withdraw');

    # Loans page
    $t->get('/loans')->assert_ok
      ->assert_see('Member Loans &amp; Applications')
      ->assert_see('Select Co-Maker (Guarantor)');

    # Approvals page
    $t->get('/approvals')->assert_ok
      ->assert_see('Officer Approvals Queue')
      ->assert_see('Approve &amp; Disburse');

    # Persona switcher login page (Elena, Marco, Carla, David)
    $t->get('/login')->assert_ok
      ->assert_see('One-Click Demo Persona Switcher')
      ->assert_see('Elena Santos')
      ->assert_see('Marco Reyes')
      ->assert_see('Carla Mendoza')
      ->assert_see('David Lim');

    # Static CSS & runtime JS
    $t->get('/style.css')->assert_ok;
    like($t->header('Content-Type'), qr{text/css}, 'coop style.css served with text/css');
    $t->get('/_lyn/assets/lyn.js')->assert_ok;

    # Savings Deposit & Withdrawal RPCs
    my $elena_before = Coop::Store->active_member;
    my $sav_before   = $elena_before->{regular_savings};

    $t->rpc('coop_post_savings', ['regular_savings', 'deposit', '3500', 'Smoke test deposit'])->assert_ok;
    is($t->json_body->{result}{member}{regular_savings}, $sav_before + 3500, 'deposit updated regular savings');

    $t->rpc('coop_post_savings', ['regular_savings', 'withdrawal', '1500', 'Smoke test withdrawal'])->assert_ok;
    is($t->json_body->{result}{member}{regular_savings}, $sav_before + 2000, 'withdrawal updated regular savings');

    $t->get('/savings')->assert_ok->assert_see('Smoke test deposit')->assert_see('Smoke test withdrawal');

    # Loan application RPC with Co-Maker (David Lim = id 4)
    my $pend_before = Coop::Store->pending_approvals_count;
    $t->rpc('coop_apply_loan', ['Salary Loan', '20000', 12, 4, 'Smoke test appliance upgrade'])->assert_ok;
    my $loan_res = $t->json_body->{result};
    is($loan_res->{pending_approvals}, $pend_before + 1, 'coop_apply_loan added pending loan');
    my $new_loan_id = $loan_res->{loans}[0]{id};

    # Switch to Carla (non-officer) and confirm approvals guard rejects with 422
    $t->rpc('coop_switch_persona', [3])->assert_ok;
    is($t->json_body->{result}{name}, 'Carla Mendoza', 'switched persona to Carla Mendoza');
    $t->get('/')->assert_ok->assert_see('Carla Mendoza');
    $t->rpc('coop_decide_loan', [$new_loan_id, 'approve'])->assert_status(422);

    # Switch back to Elena (Board Chairperson) and approve the pending loan
    $t->rpc('coop_switch_persona', [1])->assert_ok;
    $t->rpc('coop_decide_loan', [$new_loan_id, 'approve'])->assert_ok;
    is($t->json_body->{result}{pending_approvals}, $pend_before, 'officer approval decremented pending queue');

    # Record monthly payment on the newly approved loan
    $t->rpc('coop_pay_loan', [$new_loan_id])->assert_ok;
    my ($paid_loan) = grep { $_->{id} == $new_loan_id } @{ $t->json_body->{result}{loans} };
    ok($paid_loan && $paid_loan->{balance} < 20000, 'coop_pay_loan reduced loan balance');
};

is(scalar(@warnings), 0, 'zero Perl warnings emitted across all 3 production smoke tests')
    or diag("Captured warnings:\n" . join('', @warnings));

done_testing();
