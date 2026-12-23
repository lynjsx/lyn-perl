package Lyn::Runtime::ComponentContext;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP ();
use Lyn::Json;
my $JSON = Lyn::Json->encoder;
use Lyn::Runtime::ContextStore;
use Lyn::Runtime::LiveHub;

our $CURRENT;

sub new ($class, %opts) {
    my $hub = $opts{live_hub} // Lyn::Runtime::LiveHub->global;
    return bless {
        id_seq       => 0,
        islands      => [],
        used_comps   => {},
        used_modules => {},
        used_pl      => {},
        context      => $opts{context}  // Lyn::Runtime::ContextStore->new,
        live_hub     => $hub,
        # What a page's live values start from: the last event before any of its code ran, for all of them. A change that
        # comes while a value is read (here, or by a component that passes it on) is then in the first answer.
        live_from    => $hub->cursor,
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
sub live_from ($self)     { $self->{live_from} }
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

# JSON for an inline `<script type="application/json">`: escape every character that could end the script
# element or switch the HTML tokenizer state (`</script>`, `<!--`), plus U+2028/2029 for older JS parsers.
sub safe_json_for_script ($class_or_self, $data) {
    my $json = $JSON->encode($data);
    $json =~ s/</\\u003c/g;
    $json =~ s/>/\\u003e/g;
    $json =~ s/&/\\u0026/g;
    $json =~ s/\x{2028}/\\u2028/g;
    $json =~ s/\x{2029}/\\u2029/g;
    return $json;
}

sub render_state_scripts ($self) {
    my $out = '';
    for my $isl (@{ $self->{islands} }) {
        my %payload = (
            state => $isl->{state},
            props => $isl->{props},
        );
        if (ref($isl->{live}) eq 'HASH' && %{ $isl->{live} }) {
            # Each live() binding carries a signed grant for exactly the channels this render subscribed to,
            # so /_lyn/live can serve them without making the channel public.
            my %live;
            for my $var (keys %{ $isl->{live} }) {
                my $spec = $isl->{live}{$var};
                if (ref($spec) eq 'HASH') {
                    my %copy = %$spec;
                    # (a framework embedding islands may poll without the user it rendered them for)
                    my $grant = Lyn::Runtime::LiveHub->sign_grant($spec->{channels},
                        $self->{request} ? (user => $self->{user}, page => $self->{page}) : ());
                    $copy{grant} = $grant if defined $grant;
                    $live{$var} = \%copy;
                } else {
                    $live{$var} = $spec;
                }
            }
            $payload{live} = \%live;
        }
        my $json = $self->safe_json_for_script(\%payload);
        my $id = "$isl->{id}";
        $id =~ s/[^A-Za-z0-9_:.-]//g;
        $out .= qq{<script type="application/json" data-pe-state="$id">$json</script>\n};
    }
    return $out;
}

1;
