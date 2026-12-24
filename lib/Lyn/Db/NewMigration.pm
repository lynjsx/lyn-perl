package Lyn::Db::NewMigration;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Path ();
use File::Spec;
use POSIX ();
use Time::Local ();

# Writes the files of database/migrations: for `lynp make:migration`, make:model, make:crud and Studio.

# What a field's type is called in a migration
my %COLUMN = (string => 'string', email => 'string', enum => 'string', text => 'text', int => 'integer', integer => 'integer',
    float => 'float', number => 'float', bool => 'boolean', boolean => 'boolean');

# The time a new file's name begins with, in UTC. Migrations run in the order of their names, so it is always later than
# that of the newest one there: of two in the same second, the later one gets the next.
sub stamp ($class, $dir, $now = time) {
    my $stamp = _text($now);
    my ($newest) = sort { $b cmp $a } map { /\A(\d{4}_\d\d_\d\d_\d{6})_/ ? $1 : () } _files($dir);
    return $stamp if !defined $newest || $newest lt $stamp;
    my ($y, $m, $d, $h, $i, $s) = $newest =~ /\A(\d{4})_(\d\d)_(\d\d)_(\d\d)(\d\d)(\d\d)\z/;
    my $at = eval { Time::Local::timegm_modern($s, $i, $h, $d, $m - 1, $y) } // return $stamp;    # (no time: 2026_99_99)
    return _text($at + 1);
}

# Today, in UTC, as a file's name begins
sub day ($class) { return substr _text(time), 0, 10 }

sub _text ($time) { return POSIX::strftime('%Y_%m_%d_%H%M%S', gmtime $time) }

sub _files ($dir) {
    opendir my $dh, $dir or return;
    return grep { /\.pl\z/ } readdir $dh;
}

# The file that makes this table, or undef. (`create_notes` and `create_notes_table` are the same)
sub making ($class, $dir, $table) {
    my ($file) = sort grep { /\A[\d_]*create_\Q$table\E(?:_table)?\.pl\z/ } _files($dir);
    return defined $file ? File::Spec->catfile($dir, $file) : undef;
}

# Writes `<time>_<name>.pl` and returns its path. $fields: those of the new table ({ name, type, required }).
sub write ($class, $dir, $name, $fields = undef) {
    my ($up, $down) = _steps($name, $fields);
    File::Path::make_path($dir, { error => \my $errors });
    die "Can't make the folder $dir: " . (values %{ $errors->[0] })[0] . "\n" if @$errors;
    my $path = File::Spec->catfile($dir, $class->stamp($dir) . "_$name.pl");
    open my $fh, '>:raw', $path or die "Cannot write $path: $!\n";
    print {$fh} <<"MIGRATION" and close $fh or die "Cannot write $path: $!\n";
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

return {
    up => sub (\$schema, \$db) {
        $up
    },
    down => sub (\$schema, \$db) {
        $down
    },
};
MIGRATION
    return $path;
}

sub _steps ($name, $fields) {
    if ($name =~ /\Acreate_(\w+?)(?:_table)?\z/i) {
        my $table   = $1;
        my @columns = map { "\$t->$COLUMN{ $_->{type} }('$_->{name}')" . ($_->{required} ? '' : '->nullable') . ';' }
            @{ $fields // [ { name => 'title', type => 'string', required => 1 } ] };
        return (join("\n            ", "\$schema->create('$table', sub (\$t) {", '$t->id;', @columns, '$t->timestamps;') . "\n        });",
            "\$schema->drop_if_exists('$table');");
    }
    if ($name =~ /\Aadd_(\w+)_to_(\w+?)(?:_table)?\z/i) {
        return ("\$schema->table('$2', sub (\$t) { \$t->string('$1')->nullable; });", "\$schema->table('$2', sub (\$t) { \$t->drop_column('$1'); });");
    }
    return ("\$schema->raw('...');", "\$schema->raw('...');");
}

1;
