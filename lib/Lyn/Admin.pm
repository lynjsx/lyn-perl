package Lyn::Admin;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use constant {
    TABLE  => 'table',
    STATS  => 'stats',
    FORM   => 'form',
    ACTION => 'action',
    LOG    => 'log',
    DETAIL => 'detail',
    CHART  => 'chart',
    IMPORT => 'import',
    CUSTOM => 'custom',
};

our @TYPES = (TABLE, STATS, FORM, ACTION, LOG, DETAIL, CHART, IMPORT, CUSTOM);
my %VALID_TYPE = map { $_ => 1 } @TYPES;

my %GROUPS;
my %REGISTERED;

sub TYPES ($class = __PACKAGE__) { [@TYPES] }

sub _strip_class ($args) {
    if (@$args && defined($args->[0]) && !ref($args->[0]) && $args->[0] eq __PACKAGE__) {
        shift @$args;
    }
}

sub new ($class, %opts) {
    my $raw_group = defined($opts{group}) ? "$opts{group}" : 'General';
    $raw_group =~ s/^\s+|\s+$//g;
    my $group = length($raw_group) ? $raw_group : 'General';

    my $raw_type = defined($opts{type}) ? "$opts{type}" : ACTION;
    my $norm_type = lc($raw_type);
    $norm_type =~ s/^\s+|\s+$//g;
    unless ($VALID_TYPE{$norm_type}) {
        die "Invalid admin type '$raw_type'. Expected one of: " . join(', ', @TYPES) . "\n";
    }

    my $group_order = exists($opts{group_order}) ? $opts{group_order} : $opts{groupOrder};
    my $auto_load   = exists($opts{auto_load})   ? $opts{auto_load}   : $opts{autoLoad};
    my $submit_lbl  = exists($opts{submit_label}) ? $opts{submit_label} : $opts{submitLabel};

    return bless {
        group        => $group,
        type         => $norm_type,
        title        => $opts{title},
        description  => defined($opts{description}) ? "$opts{description}" : '',
        icon         => defined($opts{icon})        ? "$opts{icon}"        : '',
        order        => defined($opts{order})       ? int($opts{order})    : 100,
        group_order  => defined($group_order)       ? int($group_order)    : undef,
        ability      => $opts{ability},
        fields       => ref($opts{fields})  eq 'HASH'  ? $opts{fields}  : {},
        columns      => ref($opts{columns}) eq 'ARRAY' ? $opts{columns} : [],
        confirm      => $opts{confirm},
        danger       => $opts{danger} ? 1 : 0,
        auto_load    => defined($auto_load) ? ($auto_load ? 1 : 0) : undef,
        submit_label => $submit_lbl,
        hidden       => $opts{hidden} ? 1 : 0,
    }, $class;
}

sub group_name ($self)   { $self->{group} }
sub type ($self)         { $self->{type} }
sub title ($self)        { $self->{title} }
sub description ($self)  { $self->{description} }
sub icon ($self)         { $self->{icon} }
sub order ($self)        { $self->{order} }
sub group_order ($self)  { $self->{group_order} }
sub ability ($self)      { $self->{ability} }
sub fields ($self)       { $self->{fields} }
sub columns ($self)      { $self->{columns} }
sub confirm ($self)      { $self->{confirm} }
sub danger ($self)       { $self->{danger} }
sub auto_load ($self)    { $self->{auto_load} }
sub submit_label ($self) { $self->{submit_label} }
sub hidden ($self)       { $self->{hidden} }

sub group {
    my @args = @_;
    _strip_class(\@args);
    my ($name, %opts);
    if (@args && ($args[0] // '') eq 'name' && @args % 2 == 0) {
        %opts = @args;
        $name = delete $opts{name};
    } else {
        $name = shift @args;
        %opts = @args;
    }
    my $clean = defined($name) ? "$name" : '';
    $clean =~ s/^\s+|\s+$//g;
    die "Admin group name cannot be empty\n" unless length($clean);

    $GROUPS{ lc($clean) } = {
        name        => $clean,
        icon        => defined($opts{icon})        ? "$opts{icon}"        : '',
        order       => defined($opts{order})       ? int($opts{order})    : 100,
        description => defined($opts{description}) ? "$opts{description}" : '',
    };
    return $GROUPS{ lc($clean) };
}

sub register {
    my @args = @_;
    _strip_class(\@args);
    my ($id, $handler, %opts);
    if (@args >= 2 && ($args[0] // '') =~ /\A(?:id|handler)\z/ && @args % 2 == 0) {
        %opts    = @args;
        $id      = delete $opts{id};
        $handler = delete $opts{handler};
    } else {
        $id      = shift @args;
        $handler = shift @args;
        %opts    = @args;
    }

    my $clean_id = defined($id) ? "$id" : '';
    $clean_id =~ s/^\s+|\s+$//g;
    die "Admin item id cannot be empty\n" unless length($clean_id);
    die "Admin item '$clean_id' requires a CODE handler\n" unless ref($handler) eq 'CODE';

    my $params = delete $opts{params};
    my ($pkg, $file, $line) = caller;
    my $meta = __PACKAGE__->new(%opts);

    $REGISTERED{$clean_id} = {
        id      => $clean_id,
        handler => $handler,
        meta    => $meta,
        params  => ref($params) eq 'ARRAY' ? $params : undef,
        file    => $file // '',
        line    => $line // 0,
    };
    return $REGISTERED{$clean_id};
}

sub groups ($class = __PACKAGE__)     { return { %GROUPS } }
sub registered ($class = __PACKAGE__) { return { %REGISTERED } }

sub reset ($class = __PACKAGE__) {
    %GROUPS     = ();
    %REGISTERED = ();
    return 1;
}

sub default_auto_load ($class_or_type, $maybe_type = undef) {
    my $t = defined($maybe_type) ? $maybe_type : $class_or_type;
    $t = lc($t // '');
    return ($t eq TABLE || $t eq STATS || $t eq LOG || $t eq DETAIL || $t eq CHART) ? 1 : 0;
}

1;
