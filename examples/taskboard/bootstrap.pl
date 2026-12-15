package TaskBoard::Store;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

our $SEQ = 4;
our @TASKS = (
    { id => 't1', title => 'Ship .lynp JSX parser',          col => 'done',  priority => 'high',   assignee => 'Larry' },
    { id => 't2', title => 'Wire PSGI & Mojolicious helper', col => 'doing', priority => 'high',   assignee => 'Randal' },
    { id => 't3', title => 'Build Drag-and-Drop Kanban',     col => 'doing', priority => 'medium', assignee => 'Damian' },
    { id => 't4', title => 'Publish CPAN-ready Makefile.PL', col => 'todo',  priority => 'low',    assignee => 'Audrey' },
);
our @UPLOADS = ();

sub list ($class = __PACKAGE__) {
    return [ map { { %$_ } } @TASKS ];
}

sub create ($class, $title, $priority = 'medium', $assignee = 'Team') {
    $SEQ++;
    my $task = {
        id       => "t$SEQ",
        title    => $title,
        col      => 'todo',
        priority => $priority || 'medium',
        assignee => $assignee || 'Team',
    };
    push @TASKS, $task;
    return $class->list;
}

sub move ($class, $id, $col) {
    for my $t (@TASKS) {
        if ($t->{id} eq "$id") {
            $t->{col} = $col;
            last;
        }
    }
    return $class->list;
}

sub remove ($class, $id) {
    @TASKS = grep { $_->{id} ne "$id" } @TASKS;
    return $class->list;
}

sub record_upload ($class, $meta) {
    unshift @UPLOADS, $meta;
    pop @UPLOADS while @UPLOADS > 20;
    return $meta;
}

sub stats ($class = __PACKAGE__) {
    my %by_col = (todo => 0, doing => 0, done => 0);
    $by_col{ $_->{col} }++ for @TASKS;
    return {
        total   => scalar(@TASKS),
        by_col  => \%by_col,
        uploads => scalar(@UPLOADS),
    };
}

1;
