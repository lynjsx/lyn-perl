package Lyn::Runtime::ComponentContext;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP ();
my $JSON = JSON::PP->new->utf8(0)->allow_nonref(1)->convert_blessed(1);
use Lyn::Runtime::ContextStore;
use Lyn::Runtime::LiveHub;

our $CURRENT;

sub new ($class, %opts) {
    return bless {
        id_seq       => 0,
        islands      => [],
        used_comps   => {},
        used_modules => {},
        used_pl      => {},
        context      => $opts{context}  // Lyn::Runtime::ContextStore->new,
        live_hub     => $opts{live_hub} // Lyn::Runtime::LiveHub->global,
        user         => $opts{user},
        request      => $opts{request},
    }, $class;
}

sub current ($class) { $CURRENT }

sub with_context ($class, $ctx, $code) {
    local $CURRENT = $ctx;
    return $code->($ctx);
}

sub next_island_id ($self) {
    $self->{id_seq}++;
    return 'i' . $self->{id_seq};
}

sub context_store ($self) { $self->{context} }
sub live_hub ($self)      { $self->{live_hub} }
sub user ($self)          { $self->{user} }
sub request ($self)       { $self->{request} }

sub register_island ($self, %spec) {
    my $id   = $spec{id}   // $self->next_island_id;
    my $comp = $spec{comp} // 'Component';
    $self->{used_comps}{$comp} = 1;
    for my $m (@{ $spec{modules} // [] }) {
        $self->{used_modules}{$m} = 1;
    }
    for my $p (@{ $spec{pl} // [] }) {
        $self->{used_pl}{$p} = 1;
    }
    push @{ $self->{islands} }, {
        id    => $id,
        comp  => $comp,
        state => $spec{state} // {},
        props => $spec{props} // {},
        live  => $spec{live},
    };
    return $id;
}

sub has_islands ($self) {
    return scalar(@{ $self->{islands} }) > 0 ? 1 : 0;
}

sub used_components ($self) { [ sort keys %{ $self->{used_comps} } ] }
sub used_modules ($self)    { [ sort keys %{ $self->{used_modules} } ] }
sub used_pl ($self)         { [ sort keys %{ $self->{used_pl} } ] }
sub islands ($self)         { $self->{islands} }

sub render_state_scripts ($self) {
    my $out = '';
    for my $isl (@{ $self->{islands} }) {
        my %payload = (
            state => $isl->{state},
            props => $isl->{props},
        );
        $payload{live} = $isl->{live} if $isl->{live} && %{ $isl->{live} };
        my $json = $JSON->encode(\%payload);
        $json =~ s{</}{<\\/}g;
        $out .= qq{<script type="application/json" data-pe-state="$isl->{id}">$json</script>\n};
    }
    return $out;
}

1;
