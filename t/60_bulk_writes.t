use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
BEGIN { plan skip_all => 'needs the sqlite3 command-line tool' unless grep { -x "$_/sqlite3" } split /:/, $ENV{PATH} // '' }
use FindBin qw($RealBin);
use lib "$RealBin/lib";
use File::Temp qw(tempdir);
use Lyn::Db;

# update, update_count, delete_rows and delete_count refuse what they would leave out: limit, offset, join, group_by, having
package BulkRow { our @ISA = ('Lyn::Db::Model'); sub table_name { 'bulk_rows' } }

my $db = Lyn::Db->connect(tempdir(CLEANUP => 1) . '/bulk.sqlite');
$db->execute('CREATE TABLE bulk_rows (id INTEGER PRIMARY KEY, kind TEXT, n INTEGER DEFAULT 1)');
$db->execute('INSERT INTO bulk_rows (kind) VALUES (?), (?), (?), (?)', [qw(a a a b)]);

my %parts = (
    limit    => sub ($q) { $q->limit(1) },
    offset   => sub ($q) { $q->offset(1) },
    join     => sub ($q) { $q->join('bulk_rows', 'bulk_rows.id', '=', 'bulk_rows.id') },
    group_by => sub ($q) { $q->group_by('kind') },
    having   => sub ($q) { $q->having('kind', '=', 'a') },
);
my %writes = (
    update       => sub ($q) { $q->update({ n => 9 }) },
    update_count => sub ($q) { $q->update_count({ n => 9 }) },
    delete_rows  => sub ($q) { $q->delete_rows },
    delete_count => sub ($q) { $q->delete_count },
);
for my $from ([ table => sub { $db->table('bulk_rows') } ], [ model => sub { BulkRow->query } ]) {
    my ($what, $query) = @$from;
    for my $part (sort keys %parts) {
        for my $method (sort keys %writes) {
            my $said = eval { $writes{$method}->($parts{$part}->($query->()->where('kind', 'a'))); 1 } ? '' : $@;
            like($said, qr/\Q$method() can't follow $part()\E.*where_in/s, "$what: $method after $part is refused");
            is($db->table('bulk_rows')->where('kind', 'a')->where('n', 1)->count, 3, '... and the three rows are as they were');
        }
    }
}

sub rows { $db->table('bulk_rows')->where('kind', 'a') }
is(rows()->order_by('id')->update_count({ n => 5 }), 3, 'where and order_by still update');
my $q = rows()->order_by('id');
my $first = $q->first;
is($q->update_count({ n => 6 }), 3, 'a query that read its first row can still update');
is(scalar @{ $q->get }, 3, '... and still gives all its rows');
is($db->table('bulk_rows')->where_in('id', rows()->order_by('id')->limit(1)->pluck('id'))->delete_count, 1, 'the way the error names');
is(rows()->count, 2, 'one row went');
rows()->delete_rows;
is($db->table('bulk_rows')->count, 1, 'delete_rows with where leaves the others');

# An operator that isn't there is refused: read as "=", this delete took the one row that was to stay
$db->execute('DELETE FROM bulk_rows');
$db->execute('INSERT INTO bulk_rows (id, kind) VALUES (1, ?), (2, ?), (3, ?)', [qw(a b c)]);
my $all = sub { join ' ', map { $_->{kind} } @{ $db->table('bulk_rows')->order_by('id')->get } };
for my $op ('NOT', 'IS NOT', '==', 'ne', 'BETWEEN', '', undef, '= 1 OR 1 =', '=;', "=\0") {
    my $name = defined $op ? "'$op'" =~ s/\0/\\0/r : 'undef';
    for my $call (
        [ where    => sub { $db->table('bulk_rows')->where('id', $op, 2)->delete_rows } ],
        [ or_where => sub { $db->table('bulk_rows')->where('id', 9)->or_where('id', $op, 2)->delete_rows } ],
        [ having   => sub { $db->table('bulk_rows')->select('kind')->group_by('kind')->having('COUNT(*)', $op, 1)->get } ],
        [ join     => sub { $db->table('bulk_rows')->join('bulk_rows', 'bulk_rows.id', $op, 'bulk_rows.id')->get } ],
    ) {
        my ($method, $run) = @$call;
        like(eval { $run->(); 1 } ? '' : $@, qr/unknown operator/, "$method refuses $name");
    }
}
is($all->(), 'a b c', 'nothing was deleted');
is($db->table('bulk_rows')->where('id', 'not  in', [2, 3])->count, 1, 'NOT IN, in any case and spacing');
is($db->table('bulk_rows')->where('id', 'NOT IN', [])->count, 3, 'NOT IN of nothing is every row');
is($db->table('bulk_rows')->where('id', 'IN', [])->count, 0, 'IN of nothing is none');
is($db->table('bulk_rows')->where('id', ' in ', 2)->count, 1, 'IN with one value');
is($db->table('bulk_rows')->where('kind', 'NOT LIKE', 'a%')->count, 2, 'NOT LIKE');
$db->table('bulk_rows')->where('id', 'NOT IN', [2])->delete_rows;
is($all->(), 'b', 'only the one named stays');

done_testing;
