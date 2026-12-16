package Roster::Store;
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

use constant CONN_NAME => 'roster';

our @DAYS = (
    { idx => 0, code => 'Mon', label => 'Mon Dec 14' },
    { idx => 1, code => 'Tue', label => 'Tue Dec 15' },
    { idx => 2, code => 'Wed', label => 'Wed Dec 16' },
    { idx => 3, code => 'Thu', label => 'Thu Dec 17' },
    { idx => 4, code => 'Fri', label => 'Fri Dec 18' },
    { idx => 5, code => 'Sat', label => 'Sat Dec 19' },
    { idx => 6, code => 'Sun', label => 'Sun Dec 20' },
);

our @DEPARTMENTS = (
    { code => 'ER',   name => 'Emergency Room',  tone => 'er'   },
    { code => 'ICU',  name => 'Intensive Care',  tone => 'icu'  },
    { code => 'PEDS', name => 'Pediatrics',      tone => 'peds' },
    { code => 'SURG', name => 'Surgery',         tone => 'surg' },
);

sub _db ($class = __PACKAGE__) {
    return Lyn::Db->connection(CONN_NAME);
}

sub _tbl ($class, $name) {
    return Lyn::Db->table($name, CONN_NAME);
}

sub init_db ($class = __PACKAGE__) {
    my $root = dirname(File::Spec->rel2abs(__FILE__));
    my $data_dir = $ENV{ROSTER_DATA_DIR};
    $data_dir = File::Spec->catdir($root, 'data') unless defined($data_dir) && length($data_dir);
    make_path($data_dir) unless -d $data_dir;
    my $db_path = File::Spec->catfile($data_dir, 'roster.sqlite');

    if (!Lyn::Db->has_connection(CONN_NAME)) {
        Lyn::Db->connect($db_path, name => CONN_NAME, wal => 1);
    }

    my $conn = $class->_db;
    $conn->execute(<<'SQL');
CREATE TABLE IF NOT EXISTS staff (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    name TEXT NOT NULL,
    email TEXT NOT NULL UNIQUE,
    role TEXT NOT NULL DEFAULT 'staff',
    title TEXT NOT NULL,
    dept_code TEXT NOT NULL,
    max_hours INTEGER NOT NULL DEFAULT 40,
    skills TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS shifts (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    dept_code TEXT NOT NULL,
    staff_id INTEGER NOT NULL DEFAULT 0,
    day_index INTEGER NOT NULL,
    shift_type TEXT NOT NULL DEFAULT 'day',
    time_range TEXT NOT NULL DEFAULT '07:00-15:00',
    hours INTEGER NOT NULL DEFAULT 8,
    notes TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS requests (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    kind TEXT NOT NULL,
    staff_id INTEGER NOT NULL,
    dept_code TEXT NOT NULL,
    title TEXT NOT NULL,
    detail TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',
    created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS app_prefs (
    k TEXT PRIMARY KEY,
    v TEXT NOT NULL
);
SQL

    my $staff_count = $class->_tbl('staff')->count;
    if (!$staff_count) {
        $class->_seed;
    }
    return 1;
}

sub _seed ($class) {
    my @seed_staff = (
        [ 'Dr. Sarah Chen',  'sarah.chen@shiftgrid.med',  'manager', 'Operations Manager',     'ER',   40, 'ACLS, Triage Lead, Trauma' ],
        [ 'Marcus Vance',    'marcus.vance@shiftgrid.med','lead',    'ICU Charge Nurse',       'ICU',  40, 'CCRN, Ventilator Mgmt'     ],
        [ 'Priya Nair',      'priya.nair@shiftgrid.med',  'staff',   'Emergency RN',           'ER',   40, 'TNCC, PALS, Triage'        ],
        [ 'Tomas Herrera',   'tomas.h@shiftgrid.med',     'staff',   'Critical Care RN',       'ICU',  40, 'ECMO, CCRN, Hemodynamics'  ],
        [ 'Hannah Lind',     'hannah.lind@shiftgrid.med', 'lead',    'Pediatrics Charge RN',   'PEDS', 40, 'PALS, NICU, Family Care'   ],
        [ 'Devon Brooks',    'devon.b@shiftgrid.med',     'staff',   'Pediatric RN',           'PEDS', 40, 'PALS, IV Therapy'          ],
        [ 'Dr. Kenji Sato',  'kenji.sato@shiftgrid.med',  'lead',    'Lead Surgical Nurse',    'SURG', 40, 'CNOR, Ortho, Scrub Lead'   ],
        [ 'Nadia Okafor',    'nadia.o@shiftgrid.med',     'staff',   'Perioperative RN',       'SURG', 40, 'CNOR, PACU, Sterile Field' ],
    );

    my %sid;
    for my $s (@seed_staff) {
        my $id = $class->_tbl('staff')->insert({
            name      => $s->[0],
            email     => $s->[1],
            role      => $s->[2],
            title     => $s->[3],
            dept_code => $s->[4],
            max_hours => $s->[5],
            skills    => $s->[6],
        });
        $sid{ $s->[1] } = $id;
    }

    my $sarah  = $sid{'sarah.chen@shiftgrid.med'};
    my $marcus = $sid{'marcus.vance@shiftgrid.med'};
    my $priya  = $sid{'priya.nair@shiftgrid.med'};
    my $tomas  = $sid{'tomas.h@shiftgrid.med'};
    my $hannah = $sid{'hannah.lind@shiftgrid.med'};
    my $devon  = $sid{'devon.b@shiftgrid.med'};
    my $kenji  = $sid{'kenji.sato@shiftgrid.med'};
    my $nadia  = $sid{'nadia.o@shiftgrid.med'};

    # Seed Mon (0) .. Sun (6) shifts across ER, ICU, PEDS, SURG (with open shifts and >40h overtime examples)
    my @seed_shifts = (
        # ER (Priya = 48h overtime, Sarah = 32h, plus 2 open ER shifts)
        [ 'ER',   $sarah,  0, 'day',     '07:00-15:00',  8, 'Morning triage lead' ],
        [ 'ER',   $priya,  0, 'evening', '15:00-03:00', 12, 'Trauma bay 1'        ],
        [ 'ER',   $sarah,  1, 'day',     '07:00-15:00',  8, 'ER floor coverage'   ],
        [ 'ER',   $priya,  2, 'day',     '07:00-19:00', 12, 'Fast-track & triage' ],
        [ 'ER',   0,       3, 'night',   '19:00-07:00', 12, 'Urgent night fill'   ],
        [ 'ER',   $priya,  4, 'day',     '07:00-19:00', 12, 'Trauma bay 2'        ],
        [ 'ER',   $sarah,  4, 'evening', '15:00-23:00',  8, 'Command handoff'     ],
        [ 'ER',   $priya,  5, 'evening', '15:00-03:00', 12, 'Weekend surge'       ],
        [ 'ER',   $sarah,  6, 'day',     '07:00-15:00',  8, 'Sunday rounds'       ],
        [ 'ER',   0,       6, 'night',   '23:00-07:00',  8, 'Overnight triage'    ],

        # ICU (Tomas = 44h overtime, Marcus = 36h, plus 1 open shift)
        [ 'ICU',  $marcus, 0, 'day',     '07:00-19:00', 12, 'Charge & vent check' ],
        [ 'ICU',  $tomas,  1, 'night',   '19:00-07:00', 12, 'Beds 1-4 ECMO'       ],
        [ 'ICU',  $marcus, 2, 'day',     '07:00-19:00', 12, 'ICU rounds'          ],
        [ 'ICU',  $tomas,  3, 'day',     '07:00-19:00', 12, 'Step-down consult'   ],
        [ 'ICU',  0,       4, 'night',   '19:00-07:00', 12, 'CCRN required'       ],
        [ 'ICU',  $marcus, 5, 'day',     '07:00-19:00', 12, 'Weekend charge'      ],
        [ 'ICU',  $tomas,  5, 'night',   '19:00-07:00', 12, 'Night ICU monitor'   ],
        [ 'ICU',  $tomas,  6, 'evening', '15:00-23:00',  8, 'Extended coverage'   ],

        # PEDS (Hannah = 32h, Devon = 32h, plus 1 open shift)
        [ 'PEDS', $hannah, 0, 'day',     '07:00-15:00',  8, 'Pediatric ward A'    ],
        [ 'PEDS', $devon,  1, 'day',     '07:00-15:00',  8, 'Outpatient clinic'   ],
        [ 'PEDS', $hannah, 2, 'day',     '07:00-15:00',  8, 'NICU handoff'        ],
        [ 'PEDS', $devon,  3, 'evening', '15:00-23:00',  8, 'Evening peds floor'  ],
        [ 'PEDS', $hannah, 4, 'day',     '07:00-15:00',  8, 'Ward lead'           ],
        [ 'PEDS', 0,       5, 'day',     '07:00-15:00',  8, 'Saturday clinic'     ],
        [ 'PEDS', $devon,  5, 'evening', '15:00-23:00',  8, 'Weekend care'        ],
        [ 'PEDS', $hannah, 6, 'day',     '07:00-15:00',  8, 'Sunday rounds'       ],
        [ 'PEDS', $devon,  6, 'evening', '15:00-23:00',  8, 'Evening discharge'   ],

        # SURG (Kenji = 36h, Nadia = 24h, plus 1 open shift)
        [ 'SURG', $kenji,  0, 'day',     '07:00-19:00', 12, 'OR 1 Ortho cases'    ],
        [ 'SURG', $nadia,  1, 'day',     '07:00-15:00',  8, 'PACU recovery'       ],
        [ 'SURG', $kenji,  2, 'day',     '07:00-19:00', 12, 'OR 2 General'        ],
        [ 'SURG', $nadia,  3, 'day',     '07:00-15:00',  8, 'Pre-op prep'         ],
        [ 'SURG', $kenji,  4, 'day',     '07:00-19:00', 12, 'OR 1 Trauma call'    ],
        [ 'SURG', 0,       4, 'evening', '15:00-23:00',  8, 'PACU evening float'  ],
        [ 'SURG', $nadia,  6, 'day',     '07:00-15:00',  8, 'On-call standby'     ],
    );

    for my $sh (@seed_shifts) {
        $class->_tbl('shifts')->insert({
            dept_code  => $sh->[0],
            staff_id   => $sh->[1],
            day_index  => $sh->[2],
            shift_type => $sh->[3],
            time_range => $sh->[4],
            hours      => $sh->[5],
            notes      => $sh->[6],
        });
    }

    my $now = strftime('%Y-%m-%d %H:%M', gmtime());
    my @seed_reqs = (
        [ 'swap',     $priya,  'ER',   'Swap Sat Evening ER shift (15:00-03:00)',    'Requesting swap with Dr. Sarah Chen to stay under 40h weekly cap.',       'pending',  $now ],
        [ 'time_off', $tomas,  'ICU',  'PTO Request - Dec 22-24 (3 days)',           'Family travel after consecutive 12h ICU night blocks.',                   'pending',  $now ],
        [ 'swap',     $devon,  'PEDS', 'Swap Sun Evening PEDS shift (15:00-23:00)',  'Offering to cover Sat Morning open shift in exchange.',                   'pending',  $now ],
        [ 'time_off', $nadia,  'SURG', 'CME Workshop Leave - Dec 18',                'Perioperative sterile field recertification seminar.',                    'approved', $now ],
    );

    for my $r (@seed_reqs) {
        $class->_tbl('requests')->insert({
            kind       => $r->[0],
            staff_id   => $r->[1],
            dept_code  => $r->[2],
            title      => $r->[3],
            detail     => $r->[4],
            status     => $r->[5],
            created_at => $r->[6],
        });
    }

    $class->_db->execute(
        'INSERT OR REPLACE INTO app_prefs (k, v) VALUES (?, ?);',
        [ 'active_staff_id', "$sarah" ],
    );
}

sub personas ($class = __PACKAGE__) {
    my $rows = $class->_tbl('staff')->order_by('id', 'asc')->get;
    return [ grep { $_->{email} =~ /\A(?:sarah\.chen|marcus\.vance|priya\.nair)\@/ } @$rows ];
}

sub active_user ($class = __PACKAGE__) {
    my $pref = $class->_db->query_one('SELECT v FROM app_prefs WHERE k = ?;', ['active_staff_id']);
    my $uid  = $pref ? int($pref->{v}) : 0;
    my $u    = $uid ? $class->_tbl('staff')->where('id', $uid)->first : undef;
    $u //= $class->_tbl('staff')->order_by('id', 'asc')->first;
    return $u;
}

sub set_active_user ($class, $staff_id) {
    my $u = $class->_tbl('staff')->where('id', int($staff_id // 0))->first
        or die Lyn::ValidationError->new('Selected staff persona was not found.');
    $class->_db->execute(
        'INSERT OR REPLACE INTO app_prefs (k, v) VALUES (?, ?);',
        [ 'active_staff_id', "$u->{id}" ],
    );
    return $u;
}

sub pending_count ($class = __PACKAGE__) {
    return $class->_tbl('requests')->where('status', 'pending')->count;
}

sub _staff_hours_map ($class) {
    my $rows = $class->_db->query('SELECT staff_id, SUM(hours) AS total_hours, COUNT(*) AS shift_count FROM shifts WHERE staff_id > 0 GROUP BY staff_id;');
    my %map;
    for my $r (@$rows) {
        $map{ int($r->{staff_id}) } = {
            hours  => int($r->{total_hours} // 0),
            shifts => int($r->{shift_count} // 0),
        };
    }
    return \%map;
}

sub schedule_snapshot ($class = __PACKAGE__) {
    my $staff  = $class->_tbl('staff')->order_by('dept_code', 'asc')->order_by('name', 'asc')->get;
    my $shifts = $class->_tbl('shifts')->order_by('day_index', 'asc')->order_by('id', 'asc')->get;
    my $hmap   = $class->_staff_hours_map;
    my %s_by_id = map { int($_->{id}) => $_ } @$staff;

    my @enriched_shifts;
    my $open_count  = 0;
    my $total_hours = 0;
    for my $sh (@$shifts) {
        my $sid = int($sh->{staff_id} // 0);
        my $emp = $sid ? $s_by_id{$sid} : undef;
        $open_count++ unless $emp;
        $total_hours += int($sh->{hours} // 0);
        push @enriched_shifts, {
            %$sh,
            id          => int($sh->{id}),
            staff_id    => $sid,
            day_index   => int($sh->{day_index}),
            hours       => int($sh->{hours}),
            is_open     => $emp ? 0 : 1,
            staff_name  => $emp ? $emp->{name}  : 'Open Shift',
            staff_title => $emp ? $emp->{title} : 'Unassigned',
            day_code    => $DAYS[ int($sh->{day_index}) ]{code} // 'Mon',
        };
    }

    my $overtime_count = 0;
    my @enriched_staff;
    for my $e (@$staff) {
        my $info = $hmap->{ int($e->{id}) } // { hours => 0, shifts => 0 };
        my $ot   = $info->{hours} > int($e->{max_hours} // 40) ? 1 : 0;
        $overtime_count++ if $ot;
        push @enriched_staff, {
            %$e,
            id           => int($e->{id}),
            max_hours    => int($e->{max_hours} // 40),
            weekly_hours => $info->{hours},
            shift_count  => $info->{shifts},
            overtime     => $ot,
        };
    }

    return {
        days        => [ map { { %$_ } } @DAYS ],
        departments => [ map { { %$_ } } @DEPARTMENTS ],
        shifts      => \@enriched_shifts,
        staff       => \@enriched_staff,
        user        => $class->active_user,
        summary     => {
            total_shifts   => scalar(@enriched_shifts),
            open_shifts    => $open_count,
            total_hours    => $total_hours,
            overtime_staff => $overtime_count,
            pending_reqs   => $class->pending_count,
        },
    };
}

sub claim_shift ($class, $shift_id, $staff_id = undef) {
    my $sh = $class->_tbl('shifts')->where('id', int($shift_id // 0))->first
        or die Lyn::ValidationError->new('Shift not found.');
    my $actor = defined($staff_id) && int($staff_id) > 0
        ? $class->_tbl('staff')->where('id', int($staff_id))->first
        : $class->active_user;
    die Lyn::ValidationError->new('No active clinician found to claim this shift.') unless $actor;

    $class->_tbl('shifts')->where('id', int($sh->{id}))->update({
        staff_id => int($actor->{id}),
    });
    return $class->schedule_snapshot;
}

sub unassign_shift ($class, $shift_id) {
    my $sh = $class->_tbl('shifts')->where('id', int($shift_id // 0))->first
        or die Lyn::ValidationError->new('Shift not found.');
    $class->_tbl('shifts')->where('id', int($sh->{id}))->update({ staff_id => 0 });
    return $class->schedule_snapshot;
}

sub delete_shift ($class, $shift_id) {
    my $n = $class->_tbl('shifts')->where('id', int($shift_id // 0))->delete_count;
    die Lyn::ValidationError->new('Shift not found.') unless $n > 0;
    return $class->schedule_snapshot;
}

sub add_shift ($class, $dept_code, $day_index, $staff_id, $shift_type, $hours, $notes = '') {
    my $dept = uc($dept_code // '');
    die Lyn::ValidationError->new('Department must be ER, ICU, PEDS, or SURG.')
        unless grep { $_ eq $dept } qw(ER ICU PEDS SURG);

    my $day = int($day_index // 0);
    die Lyn::ValidationError->new('Day must be between Mon (0) and Sun (6).')
        if $day < 0 || $day > 6;

    my $type = lc($shift_type // 'day');
    die Lyn::ValidationError->new('Shift type must be day, evening, or night.')
        unless grep { $_ eq $type } qw(day evening night);

    my $hrs = int($hours // 8);
    $hrs = 8 if $hrs < 4 || $hrs > 16;

    my %ranges = (
        'day:8'      => '07:00-15:00',
        'day:12'     => '07:00-19:00',
        'evening:8'  => '15:00-23:00',
        'evening:12' => '15:00-03:00',
        'night:8'    => '23:00-07:00',
        'night:12'   => '19:00-07:00',
    );
    my $range = $ranges{"$type:$hrs"} // ($type eq 'night' ? '23:00-07:00' : $type eq 'evening' ? '15:00-23:00' : '07:00-15:00');

    my $sid = int($staff_id // 0);
    if ($sid > 0) {
        my $emp = $class->_tbl('staff')->where('id', $sid)->first
            or die Lyn::ValidationError->new('Selected clinician does not exist.');
        $sid = int($emp->{id});
    }

    $class->_tbl('shifts')->insert({
        dept_code  => $dept,
        staff_id   => $sid,
        day_index  => $day,
        shift_type => $type,
        time_range => $range,
        hours      => $hrs,
        notes      => $notes // '',
    });
    return $class->schedule_snapshot;
}

sub requests_snapshot ($class = __PACKAGE__) {
    my $staff = $class->_tbl('staff')->order_by('id', 'asc')->get;
    my %s_by_id = map { int($_->{id}) => $_ } @$staff;
    my $reqs = $class->_tbl('requests')->order_by('id', 'desc')->get;

    my @items;
    my $pending = 0;
    for my $r (@$reqs) {
        my $emp = $s_by_id{ int($r->{staff_id}) };
        $pending++ if ($r->{status} // '') eq 'pending';
        push @items, {
            %$r,
            id          => int($r->{id}),
            staff_id    => int($r->{staff_id}),
            staff_name  => $emp ? $emp->{name}  : 'Clinician',
            staff_title => $emp ? $emp->{title} : '',
        };
    }

    return {
        items         => \@items,
        pending_count => $pending,
        user          => $class->active_user,
    };
}

sub decide_request ($class, $req_id, $decision) {
    my $d = lc($decision // '');
    die Lyn::ValidationError->new('Decision must be approved or rejected.')
        unless $d eq 'approved' || $d eq 'rejected';
    my $row = $class->_tbl('requests')->where('id', int($req_id // 0))->first
        or die Lyn::ValidationError->new('Request not found.');
    $class->_tbl('requests')->where('id', int($row->{id}))->update({ status => $d });
    return $class->requests_snapshot;
}

sub create_request ($class, $kind, $title, $detail) {
    my $k = lc($kind // 'swap');
    die Lyn::ValidationError->new('Request type must be swap or time_off.')
        unless $k eq 'swap' || $k eq 'time_off';
    my $t = $title // '';
    $t =~ s/^\s+|\s+$//g;
    die Lyn::ValidationError->new('Summary must be at least 4 characters.')
        if length($t) < 4;

    my $actor = $class->active_user;
    $class->_tbl('requests')->insert({
        kind       => $k,
        staff_id   => int($actor->{id}),
        dept_code  => $actor->{dept_code} || 'ER',
        title      => $t,
        detail     => ($detail // '') || 'Submitted via ShiftGrid portal.',
        status     => 'pending',
        created_at => strftime('%Y-%m-%d %H:%M', gmtime()),
    });
    return $class->requests_snapshot;
}

sub staff_snapshot ($class = __PACKAGE__) {
    my $snap = $class->schedule_snapshot;
    return {
        departments => $snap->{departments},
        staff       => $snap->{staff},
        summary     => $snap->{summary},
        user        => $snap->{user},
    };
}

sub add_staff ($class, $name, $email, $dept_code, $role, $title, $skills = '') {
    my $n = $name // '';
    $n =~ s/^\s+|\s+$//g;
    die Lyn::ValidationError->new('Full name is required (at least 2 characters).') if length($n) < 2;

    my $e = lc($email // '');
    $e =~ s/^\s+|\s+$//g;
    die Lyn::ValidationError->new('A valid email address is required.')
        unless $e =~ /\A[^@\s]+\@[^@\s]+\.[^@\s]+\z/;

    my $d = uc($dept_code // 'ER');
    die Lyn::ValidationError->new('Department must be ER, ICU, PEDS, or SURG.')
        unless grep { $_ eq $d } qw(ER ICU PEDS SURG);

    my $r = lc($role // 'staff');
    $r = 'staff' unless grep { $_ eq $r } qw(manager lead staff);

    my $existing = $class->_tbl('staff')->where('email', $e)->first;
    die Lyn::ValidationError->new('A clinician with that email already exists.') if $existing;

    $class->_tbl('staff')->insert({
        name      => $n,
        email     => $e,
        role      => $r,
        title     => ($title // '') || 'Registered Nurse',
        dept_code => $d,
        max_hours => 40,
        skills    => $skills // '',
    });
    return $class->staff_snapshot;
}

our $_BOOTSTRAPPED;
if (!$_BOOTSTRAPPED++) {
    __PACKAGE__->init_db;
}

1;
