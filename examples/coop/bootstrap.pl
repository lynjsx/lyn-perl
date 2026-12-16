package Coop::Store;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Spec;
use POSIX qw(strftime);

use Lyn::Db;
use Lyn::Errors;

use constant CONN_NAME => 'coop';

sub _db ($class = __PACKAGE__) {
    return Lyn::Db->connection(CONN_NAME);
}

sub _tbl ($class, $name) {
    return Lyn::Db->table($name, CONN_NAME);
}

sub init_db ($class = __PACKAGE__) {
    my $root = dirname(File::Spec->rel2abs(__FILE__));
    my $data_dir = $ENV{COOP_DATA_DIR};
    $data_dir = File::Spec->catdir($root, 'data') unless defined($data_dir) && length($data_dir);
    make_path($data_dir) unless -d $data_dir;
    my $db_path = File::Spec->catfile($data_dir, 'coop.sqlite');

    if (!Lyn::Db->has_connection(CONN_NAME)) {
        Lyn::Db->connect($db_path, name => CONN_NAME, wal => 1);
    }

    my $conn = $class->_db;
    $conn->execute(<<'SQL');
CREATE TABLE IF NOT EXISTS members (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    member_no TEXT NOT NULL UNIQUE,
    name TEXT NOT NULL,
    email TEXT NOT NULL UNIQUE,
    role TEXT NOT NULL DEFAULT 'member',
    role_label TEXT NOT NULL DEFAULT 'Regular Member',
    is_officer INTEGER NOT NULL DEFAULT 0,
    share_capital REAL NOT NULL DEFAULT 0,
    regular_savings REAL NOT NULL DEFAULT 0,
    time_deposit REAL NOT NULL DEFAULT 0,
    joined_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS ledger (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    member_id INTEGER NOT NULL,
    account_type TEXT NOT NULL,
    txn_type TEXT NOT NULL,
    amount REAL NOT NULL,
    balance_after REAL NOT NULL,
    note TEXT NOT NULL DEFAULT '',
    created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS loans (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    loan_no TEXT NOT NULL UNIQUE,
    borrower_id INTEGER NOT NULL,
    comaker_id INTEGER NOT NULL,
    loan_type TEXT NOT NULL,
    principal REAL NOT NULL,
    balance REAL NOT NULL,
    term_months INTEGER NOT NULL,
    monthly_payment REAL NOT NULL,
    purpose TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL DEFAULT 'pending',
    reviewed_by TEXT NOT NULL DEFAULT '',
    created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS coop_prefs (
    k TEXT PRIMARY KEY,
    v TEXT NOT NULL
);
SQL

    if (!$class->_tbl('members')->count) {
        $class->_seed;
    }
    return 1;
}

sub _seed ($class) {
    my @seed_members = (
        [ 'BC-2021-001', 'Elena Santos',  'elena@coop.local', 'chair',        'Board Chairperson', 1, 125000.00, 84500.00, 50000.00, '2021-03-14' ],
        [ 'BC-2021-002', 'Marco Reyes',   'marco@coop.local', 'loan_officer', 'Loan Officer',      1,  68000.00, 42300.00, 20000.00, '2021-06-02' ],
        [ 'BC-2022-014', 'Carla Mendoza', 'carla@coop.local', 'member',       'Regular Member',    0,  35000.00, 29400.00, 10000.00, '2022-08-19' ],
        [ 'BC-2021-003', 'David Lim',     'david@coop.local', 'treasurer',    'Board Treasurer',   1, 110000.00, 96000.00, 75000.00, '2021-04-05' ],
    );

    my %mid;
    for my $m (@seed_members) {
        my $id = $class->_tbl('members')->insert({
            member_no       => $m->[0],
            name            => $m->[1],
            email           => $m->[2],
            role            => $m->[3],
            role_label      => $m->[4],
            is_officer      => $m->[5],
            share_capital   => $m->[6],
            regular_savings => $m->[7],
            time_deposit    => $m->[8],
            joined_at       => $m->[9],
        });
        $mid{ $m->[2] } = $id;
    }

    my $elena = $mid{'elena@coop.local'};
    my $marco = $mid{'marco@coop.local'};
    my $carla = $mid{'carla@coop.local'};
    my $david = $mid{'david@coop.local'};

    my @seed_ledger = (
        [ $elena, 'share_capital',   'cbu_contribution', 10000.00, 125000.00, 'Q4 Share Capital build-up',         '2026-12-01 09:15' ],
        [ $elena, 'regular_savings', 'deposit',          15000.00,  89500.00, 'Payroll savings remittance',        '2026-12-05 14:20' ],
        [ $elena, 'regular_savings', 'withdrawal',       -5000.00,  84500.00, 'ATM withdrawal - holiday budget',   '2026-12-10 11:05' ],
        [ $elena, 'loan',            'loan_payment',     -3600.00,  22000.00, 'Monthly amortization LN-2026-101',  '2026-12-12 08:30' ],

        [ $marco, 'regular_savings', 'deposit',           8500.00,  42300.00, 'Semi-monthly payroll deposit',      '2026-12-06 10:00' ],
        [ $marco, 'share_capital',   'cbu_contribution',  5000.00,  68000.00, 'Annual CBU retention credit',       '2026-12-09 16:40' ],

        [ $carla, 'regular_savings', 'deposit',           6400.00,  29400.00, 'Member counter deposit',            '2026-12-07 13:10' ],
        [ $carla, 'loan',            'loan_payment',     -2750.00,   9500.00, 'Monthly amortization LN-2026-102',  '2026-12-11 09:45' ],

        [ $david, 'regular_savings', 'deposit',          22000.00,  96000.00, 'Treasury dividend reinvestment',    '2026-12-08 15:25' ],
        [ $david, 'share_capital',   'cbu_contribution', 15000.00, 110000.00, 'Board share capital top-up',        '2026-12-11 11:15' ],
    );

    for my $l (@seed_ledger) {
        $class->_tbl('ledger')->insert({
            member_id     => $l->[0],
            account_type  => $l->[1],
            txn_type      => $l->[2],
            amount        => $l->[3],
            balance_after => $l->[4],
            note          => $l->[5],
            created_at    => $l->[6],
        });
    }

    my @seed_loans = (
        [ 'LN-2026-101', $elena, $david, 'Multi-Purpose Loan', 40000.00, 22000.00, 12, 3600.00, 'Home solar backup installation',         'active',  'David Lim',   '2026-07-10' ],
        [ 'LN-2026-102', $carla, $marco, 'Emergency Loan',     15000.00,  9500.00,  6, 2650.00, 'Family clinic diagnostics',              'active',  'Elena Santos','2026-09-18' ],
        [ 'LN-2026-103', $carla, $marco, 'Salary Loan',        45000.00, 45000.00, 12, 4050.00, 'Tuition & laptop upgrade for semester',  'pending', '',            '2026-12-13' ],
        [ 'LN-2026-104', $marco, $david, 'Livelihood Loan',    60000.00, 60000.00, 18, 3733.33, 'Community coffee kiosk equipment',       'pending', '',            '2026-12-14' ],
    );

    for my $ln (@seed_loans) {
        $class->_tbl('loans')->insert({
            loan_no         => $ln->[0],
            borrower_id     => $ln->[1],
            comaker_id      => $ln->[2],
            loan_type       => $ln->[3],
            principal       => $ln->[4],
            balance         => $ln->[5],
            term_months     => $ln->[6],
            monthly_payment => $ln->[7],
            purpose         => $ln->[8],
            status          => $ln->[9],
            reviewed_by     => $ln->[10],
            created_at      => $ln->[11],
        });
    }

    # Auto-active as Elena Santos on first visit
    $class->_db->execute(
        'INSERT OR REPLACE INTO coop_prefs (k, v) VALUES (?, ?);',
        [ 'active_member_id', "$elena" ],
    );
}

sub _normalize_member ($m) {
    return undef unless ref($m) eq 'HASH';
    my $cbu = ($m->{share_capital}   // 0) + 0;
    my $reg = ($m->{regular_savings} // 0) + 0;
    my $td  = ($m->{time_deposit}    // 0) + 0;
    my $est_div = sprintf('%.2f', ($cbu * 0.085) + (($reg + $td) * 0.025)) + 0;
    return {
        %$m,
        id              => int($m->{id}),
        is_officer      => int($m->{is_officer} // 0),
        share_capital   => $cbu,
        regular_savings => $reg,
        time_deposit    => $td,
        total_savings   => $reg + $td,
        est_dividend    => $est_div,
    };
}

sub all_members ($class = __PACKAGE__) {
    my $rows = $class->_tbl('members')->order_by('id', 'asc')->get;
    return [ map { _normalize_member($_) } @$rows ];
}

sub active_member ($class = __PACKAGE__) {
    my $pref = $class->_db->query_one('SELECT v FROM coop_prefs WHERE k = ?;', ['active_member_id']);
    my $uid  = $pref ? int($pref->{v}) : 0;
    my $row  = $uid ? $class->_tbl('members')->where('id', $uid)->first : undef;
    $row   //= $class->_tbl('members')->where('email', 'elena@coop.local')->first;
    $row   //= $class->_tbl('members')->order_by('id', 'asc')->first;
    return _normalize_member($row);
}

sub switch_member ($class, $member_id) {
    my $row = $class->_tbl('members')->where('id', int($member_id // 0))->first
        or die Lyn::ValidationError->new('Demo persona not found.');
    $class->_db->execute(
        'INSERT OR REPLACE INTO coop_prefs (k, v) VALUES (?, ?);',
        [ 'active_member_id', "$row->{id}" ],
    );
    return _normalize_member($row);
}

sub pending_approvals_count ($class = __PACKAGE__) {
    return $class->_tbl('loans')->where('status', 'pending')->count;
}

sub _enrich_loans ($class, $rows) {
    my $members = $class->all_members;
    my %m_by_id = map { $_->{id} => $_ } @$members;
    return [ map {
        my $b = $m_by_id{ int($_->{borrower_id}) };
        my $c = $m_by_id{ int($_->{comaker_id}) };
        +{
            %$_,
            id              => int($_->{id}),
            borrower_id     => int($_->{borrower_id}),
            comaker_id      => int($_->{comaker_id}),
            principal       => ($_->{principal}       // 0) + 0,
            balance         => ($_->{balance}         // 0) + 0,
            term_months     => int($_->{term_months}  // 12),
            monthly_payment => ($_->{monthly_payment} // 0) + 0,
            borrower_name   => $b ? $b->{name}      : 'Member',
            borrower_no     => $b ? $b->{member_no} : '',
            comaker_name    => $c ? $c->{name}      : 'Co-Maker',
        }
    } @$rows ];
}

sub dashboard_data ($class = __PACKAGE__) {
    my $member = $class->active_member;
    my $ledger = $class->_tbl('ledger')
        ->where('member_id', $member->{id})
        ->order_by('id', 'desc')
        ->limit(12)
        ->get;
    my $my_loans_raw = $class->_tbl('loans')
        ->where('borrower_id', $member->{id})
        ->order_by('id', 'desc')
        ->get;
    my $my_loans = $class->_enrich_loans($my_loans_raw);

    my $active_loan_balance = 0;
    my $active_loan_count   = 0;
    for my $ln (@$my_loans) {
        if ($ln->{status} eq 'active') {
            $active_loan_balance += $ln->{balance};
            $active_loan_count++;
        }
    }

    return {
        member              => $member,
        members             => $class->all_members,
        ledger              => [ map { { %$_, id => int($_->{id}), amount => ($_->{amount} // 0) + 0, balance_after => ($_->{balance_after} // 0) + 0 } } @$ledger ],
        loans               => $my_loans,
        active_loan_balance => $active_loan_balance,
        active_loan_count   => $active_loan_count,
        pending_approvals   => $class->pending_approvals_count,
    };
}

sub savings_data ($class = __PACKAGE__) {
    my $member = $class->active_member;
    my $ledger = $class->_tbl('ledger')
        ->where('member_id', $member->{id})
        ->order_by('id', 'desc')
        ->limit(25)
        ->get;
    return {
        member => $member,
        ledger => [ map { { %$_, id => int($_->{id}), amount => ($_->{amount} // 0) + 0, balance_after => ($_->{balance_after} // 0) + 0 } } @$ledger ],
    };
}

sub post_savings_txn ($class, $account_type, $txn_type, $amount_raw, $note = '') {
    my $member = $class->active_member;
    my $acct   = lc($account_type // 'regular_savings');
    die Lyn::ValidationError->new('Account must be regular_savings or share_capital.')
        unless $acct eq 'regular_savings' || $acct eq 'share_capital';

    my $kind = lc($txn_type // 'deposit');
    die Lyn::ValidationError->new('Transaction type must be deposit or withdrawal.')
        unless $kind eq 'deposit' || $kind eq 'withdrawal';

    my $amt_s = $amount_raw // '';
    $amt_s =~ s/^\s+|\s+$//g;
    die Lyn::ValidationError->new('Enter a valid positive amount (e.g. 2500).')
        unless $amt_s =~ /\A\d+(?:\.\d{1,2})?\z/ && ($amt_s + 0) > 0;

    my $amount = sprintf('%.2f', $amt_s + 0) + 0;
    die Lyn::ValidationError->new('Maximum single counter transaction is PHP 500000.')
        if $amount > 500000;

    if ($acct eq 'share_capital' && $kind eq 'withdrawal') {
        die Lyn::ValidationError->new('Share Capital (CBU) cannot be withdrawn without board exit clearance. Withdraw from Regular Savings instead.');
    }

    my $col = $acct eq 'share_capital' ? 'share_capital' : 'regular_savings';
    my $cur = ($member->{$col} // 0) + 0;
    my $signed = $kind eq 'withdrawal' ? -$amount : $amount;
    my $next_bal = sprintf('%.2f', $cur + $signed) + 0;

    if ($next_bal < 0) {
        die Lyn::ValidationError->new(sprintf('Insufficient balance. Available in Regular Savings: PHP %.2f.', $cur));
    }

    $class->_tbl('members')->where('id', $member->{id})->update({ $col => $next_bal });
    $class->_tbl('ledger')->insert({
        member_id     => $member->{id},
        account_type  => $acct,
        txn_type      => ($acct eq 'share_capital' ? 'cbu_contribution' : $kind),
        amount        => $signed,
        balance_after => $next_bal,
        note          => ($note // '') || ($kind eq 'deposit' ? 'Online member deposit' : 'Online member withdrawal'),
        created_at    => strftime('%Y-%m-%d %H:%M', gmtime()),
    });

    return $class->savings_data;
}

sub loans_data ($class = __PACKAGE__) {
    my $member = $class->active_member;
    my $all_m  = $class->all_members;
    my $comakers = [ grep { $_->{id} != $member->{id} } @$all_m ];
    my $rows   = $class->_tbl('loans')
        ->where('borrower_id', $member->{id})
        ->order_by('id', 'desc')
        ->get;
    my $loans  = $class->_enrich_loans($rows);

    my $active_bal = 0;
    for my $ln (@$loans) {
        $active_bal += $ln->{balance} if $ln->{status} eq 'active';
    }

    return {
        member            => $member,
        comakers          => $comakers,
        loans             => $loans,
        active_balance    => $active_bal,
        pending_approvals => $class->pending_approvals_count,
    };
}

sub apply_loan ($class, $loan_type, $principal_raw, $term_months, $comaker_id, $purpose = '') {
    my $member = $class->active_member;

    my $ltype = $loan_type // 'Salary Loan';
    die Lyn::ValidationError->new('Select a valid loan product.')
        unless grep { $_ eq $ltype } ('Salary Loan', 'Multi-Purpose Loan', 'Emergency Loan', 'Livelihood Loan');

    my $p_str = $principal_raw // '';
    $p_str =~ s/^\s+|\s+$//g;
    die Lyn::ValidationError->new('Enter a loan amount between PHP 5000 and PHP 300000.')
        unless $p_str =~ /\A\d+(?:\.\d{1,2})?\z/ && ($p_str + 0) >= 5000 && ($p_str + 0) <= 300000;
    my $principal = sprintf('%.2f', $p_str + 0) + 0;

    my $term = int($term_months // 12);
    die Lyn::ValidationError->new('Loan term must be 6, 12, 18, or 24 months.')
        unless grep { $_ == $term } (6, 12, 18, 24);

    my $cid = int($comaker_id // 0);
    die Lyn::ValidationError->new('Please choose a Co-Maker other than yourself.')
        if $cid <= 0 || $cid == $member->{id};
    my $cm = $class->_tbl('members')->where('id', $cid)->first
        or die Lyn::ValidationError->new('Selected Co-Maker was not found.');

    my $purp = $purpose // '';
    $purp =~ s/^\s+|\s+$//g;
    die Lyn::ValidationError->new('Please describe the loan purpose (at least 4 characters).')
        if length($purp) < 4;

    # Simple 0.8% monthly add-on cooperative rate
    my $total_payable = $principal * (1 + 0.008 * $term);
    my $monthly = sprintf('%.2f', $total_payable / $term) + 0;

    my $cnt = $class->_tbl('loans')->count;
    my $loan_no = sprintf('LN-2026-%d', 101 + $cnt);

    $class->_tbl('loans')->insert({
        loan_no         => $loan_no,
        borrower_id     => $member->{id},
        comaker_id      => int($cm->{id}),
        loan_type       => $ltype,
        principal       => $principal,
        balance         => $principal,
        term_months     => $term,
        monthly_payment => $monthly,
        purpose         => $purp,
        status          => 'pending',
        reviewed_by     => '',
        created_at      => strftime('%Y-%m-%d', gmtime()),
    });

    return $class->loans_data;
}

sub pay_loan ($class, $loan_id) {
    my $member = $class->active_member;
    my $ln = $class->_tbl('loans')->where('id', int($loan_id // 0))->first
        or die Lyn::ValidationError->new('Loan not found.');
    die Lyn::ValidationError->new('Only active loans can accept amortization payments.')
        unless ($ln->{status} // '') eq 'active';

    my $bal = ($ln->{balance} // 0) + 0;
    my $pay = ($ln->{monthly_payment} // 0) + 0;
    $pay = $bal if $pay > $bal;
    my $next_bal = sprintf('%.2f', $bal - $pay) + 0;
    my $next_status = $next_bal <= 0 ? 'paid' : 'active';

    $class->_tbl('loans')->where('id', int($ln->{id}))->update({
        balance => $next_bal,
        status  => $next_status,
    });
    $class->_tbl('ledger')->insert({
        member_id     => int($ln->{borrower_id}),
        account_type  => 'loan',
        txn_type      => 'loan_payment',
        amount        => -$pay,
        balance_after => $next_bal,
        note          => "Amortization payment for $ln->{loan_no}",
        created_at    => strftime('%Y-%m-%d %H:%M', gmtime()),
    });

    return $class->loans_data;
}

sub approvals_data ($class = __PACKAGE__) {
    my $rows = $class->_tbl('loans')->order_by('id', 'desc')->get;
    my $loans = $class->_enrich_loans($rows);
    return {
        member            => $class->active_member,
        items             => $loans,
        pending_approvals => $class->pending_approvals_count,
    };
}

sub decide_loan ($class, $loan_id, $decision) {
    my $officer = $class->active_member;
    die Lyn::ValidationError->new('Only Cooperative Officers (Elena, Marco, or David) can approve or decline loans.')
        unless $officer->{is_officer};

    my $d = lc($decision // '');
    die Lyn::ValidationError->new('Decision must be approve or decline.')
        unless $d eq 'approve' || $d eq 'decline';

    my $ln = $class->_tbl('loans')->where('id', int($loan_id // 0))->first
        or die Lyn::ValidationError->new('Loan application not found.');
    die Lyn::ValidationError->new('This loan application has already been processed.')
        unless ($ln->{status} // '') eq 'pending';

    my $next_status = $d eq 'approve' ? 'active' : 'declined';
    $class->_tbl('loans')->where('id', int($ln->{id}))->update({
        status      => $next_status,
        reviewed_by => $officer->{name},
    });

    if ($next_status eq 'active') {
        my $borrower = $class->_tbl('members')->where('id', int($ln->{borrower_id}))->first;
        if ($borrower) {
            my $new_sav = sprintf('%.2f', (($borrower->{regular_savings} // 0) + ($ln->{principal} // 0))) + 0;
            $class->_tbl('members')->where('id', int($borrower->{id}))->update({
                regular_savings => $new_sav,
            });
            $class->_tbl('ledger')->insert({
                member_id     => int($borrower->{id}),
                account_type  => 'regular_savings',
                txn_type      => 'loan_disbursement',
                amount        => ($ln->{principal} // 0) + 0,
                balance_after => $new_sav,
                note          => "Loan proceeds credited ($ln->{loan_no}, approved by $officer->{name})",
                created_at    => strftime('%Y-%m-%d %H:%M', gmtime()),
            });
        }
    }

    return $class->approvals_data;
}

our $_BOOTSTRAPPED;
if (!$_BOOTSTRAPPED++) {
    __PACKAGE__->init_db;
}

1;
