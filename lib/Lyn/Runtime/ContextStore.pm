package Lyn::Runtime::ContextStore;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# The values of context('key', $default) while a page renders: shared by its components, and sent to the browser in the
# islands' state, where context.js shares them between islands. Lyn::Context defines keys for the whole app: a value
# per request (resolve), and who may see it in the browser (server_only, allow, guard).

our %POLICIES;    # key => { default, resolve, server_only, allow, guard }
our $STRICT = 0;
our %REQUEST;     # key => value set for this request (Lyn::Context->set), local to Lyn::Http::App->handle

sub new ($class, %initial) {
    return bless { values => { %initial } }, $class;
}

sub set ($self, $key, $value) {
    $self->{values}{$key} = $value;
    return $value;
}

sub get ($self, $key, $default = undef) {
    return $self->{values}{$key} if exists $self->{values}{$key};
    return $REQUEST{$key} if exists $REQUEST{$key};
    my $pol = $POLICIES{$key};
    die "context('$key') is not defined: Lyn::Context->define('$key', ...) in bootstrap.pl (Lyn::Context->strict is on)\n"
        if $STRICT && !$pol;
    return $default unless $pol;
    if ($pol->{resolve}) {    # (once per page: the store is the page's)
        require Lyn::Auth;
        my $ctx = Lyn::Runtime::ComponentContext->current;
        my $req = $ctx ? $ctx->request : undef;
        return $self->{values}{$key} = $pol->{resolve}->($req, $req ? $req->user : Lyn::Auth->user);
    }
    return defined($pol->{default}) ? $pol->{default} : $default;
}

sub exists_key ($self, $key) {
    return exists $self->{values}{$key} ? 1 : 0;
}

sub all ($self) {
    return { %{ $self->{values} } };
}

# Whether the browser may get the value of $key for $user: not when it is server_only, nor when its guard or allow
# (abilities, as auth() reads them, or a sub ($user)) says no. A guard or allow that dies says no.
sub exposed ($class, $key, $user) {
    my $pol = $POLICIES{$key} or return 1;
    return 0 if $pol->{server_only};
    my $ok = eval {
        return 0 if $pol->{guard} && !$pol->{guard}->($user);
        if (defined(my $allow = $pol->{allow})) {
            return $allow->($user) ? 1 : 0 if ref($allow) eq 'CODE';
            require Lyn::Auth;
            return (grep { defined($user) && Lyn::Auth->allows($_, $user) } ref($allow) eq 'ARRAY' ? @$allow : ($allow)) ? 1 : 0;
        }
        1;
    };
    return $ok ? 1 : 0;
}

# The value an island's state carries to the browser: the value, or undef for a user the policy keeps it from
sub client_value ($class, $key, $value, $user) {
    return $class->exposed($key, $user) ? $value : undef;
}

1;
