package Lyn::Integration::Mojolicious;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Lyn::Auth;
use Lyn::Http::App;
use Lyn::Http::Request;
use Lyn::Runtime::ComponentContext;

=head1 NAME

Lyn::Integration::Mojolicious - Embed .lynp islands & /_lyn/* endpoints inside Mojolicious

=head1 SYNOPSIS

    # In Mojolicious / Mojolicious::Lite:
    use Lyn::Integration::Mojolicious;
    Lyn::Integration::Mojolicious->attach($app, dir => '.');

    # In any Mojolicious template (.html.ep):
    <%== lyn('Counter', initial => 5) %>
    <%== lyn_scripts %>

=cut

sub attach ($class, $mojo_app, %opts) {
    my $lyn_app = $opts{lyn_app} // Lyn::Http::App->from_dir($opts{dir} // '.', %opts);

    # Register Mojolicious template & controller helpers: `lyn`, `lyn_scripts`, `lyn_context`, `render_lyn`
    $mojo_app->helper(lyn_context => sub ($c) {
        Lyn::Auth->clear_cache unless $c->stash->{'lyn.ctx'};    # a new request: permissions are read again
        return $c->stash->{'lyn.ctx'} //= Lyn::Runtime::ComponentContext->new(
            live_hub => $lyn_app->project->live_hub,
            user     => $c->stash->{'lyn.user'},
        );
    });

    $mojo_app->helper(lyn => sub ($c, $comp_name, @rest) {
        $lyn_app->project->reload_if_changed if $lyn_app->config->dev;
        my $props = (@rest == 1 && ref($rest[0]) eq 'HASH') ? $rest[0] : { @rest };
        my $ctx = $c->lyn_context;
        my ($html) = $lyn_app->project->render_component_fragment($comp_name, $props, ctx => $ctx);
        return $html;
    });

    $mojo_app->helper(lyn_scripts => sub ($c, %script_opts) {
        my $ctx = $c->stash->{'lyn.ctx'};
        return '' unless $ctx;
        return $lyn_app->project->runtime_scripts_for_ctx($ctx, spa => 0, %script_opts);
    });

    $mojo_app->helper(render_lyn => sub ($c, $comp_name, $props = {}) {
        my $ctx = $c->lyn_context;
        my ($html) = $lyn_app->project->render_component_fragment($comp_name, $props, ctx => $ctx);
        my $scripts = $c->lyn_scripts;
        return $c->render(text => "$html\n$scripts", format => 'html');
    });

    # Mount /_lyn/* routes onto Mojolicious router
    if ($mojo_app->can('routes')) {
        $mojo_app->routes->any('/_lyn/*subpath' => { subpath => '' } => sub ($c) {
            my $req_headers = {};
            if ($c->req->headers->can('to_hash')) {
                $req_headers = $c->req->headers->to_hash;
            }
            my $path = $c->req->url->path->to_string;
            my $qs   = $c->req->url->query->to_string // '';
            my $lyn_req = Lyn::Http::Request->new(
                method       => $c->req->method,
                path         => $path,
                query_string => $qs,
                headers      => $req_headers,
                body         => $c->req->body // '',
                user         => $c->stash->{'lyn.user'},
                # Rate limits count by this address
                remote_addr  => _address($c, 'remote_address'),
                # (with MOJO_REVERSE_PROXY the one above comes from X-Forwarded-For)
                peer_addr    => _address($c, 'original_remote_address', 'remote_address'),
                secure       => ($c->req->can('is_secure') && $c->req->is_secure) ? 1 : 0,
            );
            my $lyn_res = $lyn_app->handle($lyn_req);
            my ($status, undef, $body) = @{ $lyn_res->to_psgi };    # (the body as bytes)
            for my $hk (keys %{ $lyn_res->headers }) {
                $c->res->headers->header($hk => $lyn_res->headers->{$hk});
            }
            my (undef, @more) = $lyn_res->cookies;
            $c->res->headers->add('Set-Cookie' => $_) for @more;
            $c->render(data => join('', @$body), status => $status);
        });
    }

    return $lyn_app;
}

# What the first of these methods that the transaction has says, or ''
sub _address ($c, @methods) {
    my $tx = $c->can('tx') ? $c->tx : undef;
    my ($method) = grep { $tx && $tx->can($_) } @methods;
    return defined $method ? $tx->$method // '' : '';
}

1;
