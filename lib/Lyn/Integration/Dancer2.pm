package Lyn::Integration::Dancer2;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Exporter 'import';
use Lyn::Http::App;
use Lyn::Http::Request;
use Lyn::Runtime::ComponentContext;

our @EXPORT_OK = qw(lyn_psgi_middleware lyn_helper_bundle);

=head1 NAME

Lyn::Integration::Dancer2 - Embed .lynp islands & PSGI middleware inside Dancer2 / Plack

=head1 SYNOPSIS

    # In app.psgi (with Plack::Builder or bare PSGI):
    use Lyn::Integration::Dancer2 qw(lyn_psgi_middleware);
    my $dancer_app = MyDancerApp->to_app;
    my $psgi = lyn_psgi_middleware($dancer_app, dir => '.');

    # In Dancer2 route handlers:
    my $helpers = lyn_helper_bundle(dir => '.');
    get '/dashboard' => sub {
        my $ctx  = $helpers->{new_context}->();
        my $html = $helpers->{lyn}->($ctx, 'Counter', initial => 3);
        my $js   = $helpers->{lyn_scripts}->($ctx);
        return "<html><body>$html$js</body></html>";
    };

=cut

# Pure-PSGI middleware (zero Plack dependency!) intercepting /_lyn/* before delegating to Dancer2/Plack app
sub lyn_psgi_middleware ($inner_psgi, %opts) {
    my $lyn_app = $opts{lyn_app} // Lyn::Http::App->from_dir($opts{dir} // '.', %opts);
    my $lyn_psgi = $lyn_app->to_psgi;

    return sub ($env) {
        my $path = $env->{PATH_INFO} // '/';
        if ($path =~ m{\A/_lyn(?:/|\z)}) {
            return $lyn_psgi->($env);
        }
        return $inner_psgi->($env);
    };
}

sub lyn_helper_bundle (%opts) {
    my $lyn_app = $opts{lyn_app} // Lyn::Http::App->from_dir($opts{dir} // '.', %opts);

    return {
        app         => $lyn_app,
        new_context => sub (%c_opts) {
            Lyn::Auth->clear_cache;    # a new request: permissions are read again
            return Lyn::Runtime::ComponentContext->new(
                live_hub => $lyn_app->project->live_hub,
                %c_opts,
            );
        },
        lyn => sub ($ctx, $comp_name, @rest) {
            $lyn_app->project->reload_if_changed if $lyn_app->config->dev;
            my $props = (@rest == 1 && ref($rest[0]) eq 'HASH') ? $rest[0] : { @rest };
            my ($html) = $lyn_app->project->render_component_fragment($comp_name, $props, ctx => $ctx);
            return $html;
        },
        lyn_scripts => sub ($ctx, %script_opts) {
            return '' unless $ctx;
            return $lyn_app->project->runtime_scripts_for_ctx($ctx, spa => 0, %script_opts);
        },
    };
}

1;
