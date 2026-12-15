use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use FindBin qw($RealBin);
use JSON::PP qw(decode_json);

use Lyn::Integration::Mojolicious;
use Lyn::Integration::Dancer2 qw(lyn_psgi_middleware lyn_helper_bundle);

my $taskboard_dir = "$RealBin/../examples/taskboard";

# 1. Mojolicious integration (mocking Mojolicious app/controller contract with zero CPAN deps)
{
    package MockMojoHeaders;
    sub new ($class, %h) { bless \%h, $class }
    sub to_hash ($self)  { +{ %$self } }
    sub header ($self, $k, $v = undef) { $self->{$k} = $v if defined $v; $self->{$k} }

    package MockMojoUrl;
    sub new ($class, $p, $q = '') { bless { p => $p, q => $q }, $class }
    sub path ($self)  { bless { s => $self->{p} }, 'MockMojoStr' }
    sub query ($self) { bless { s => $self->{q} }, 'MockMojoStr' }

    package MockMojoStr;
    sub to_string ($self) { $self->{s} }

    package MockMojoReq;
    sub new ($class, %o) {
        bless {
            method  => $o{method} // 'GET',
            url     => MockMojoUrl->new($o{path} // '/', $o{qs} // ''),
            headers => MockMojoHeaders->new(%{ $o{headers} // {} }),
            body    => $o{body} // '',
        }, $class;
    }
    sub method ($self)  { $self->{method} }
    sub url ($self)     { $self->{url} }
    sub headers ($self) { $self->{headers} }
    sub body ($self)    { $self->{body} }

    package MockMojoRes;
    sub new ($class) { bless { headers => MockMojoHeaders->new }, $class }
    sub headers ($self) { $self->{headers} }

    package MockMojoController;
    sub new ($class, $app, $req = undef) {
        bless { app => $app, stash => {}, req => $req // MockMojoReq->new, res => MockMojoRes->new, rendered => undef }, $class;
    }
    sub stash ($self) { $self->{stash} }
    sub req ($self)   { $self->{req} }
    sub res ($self)   { $self->{res} }
    sub render ($self, %args) { $self->{rendered} = \%args; return $self }
    sub lyn_context ($self) { $self->{app}{helpers}{lyn_context}->($self) }
    sub lyn ($self, @a)     { $self->{app}{helpers}{lyn}->($self, @a) }
    sub lyn_scripts ($self, @a) { $self->{app}{helpers}{lyn_scripts}->($self, @a) }
    sub render_lyn ($self, @a)  { $self->{app}{helpers}{render_lyn}->($self, @a) }

    package MockMojoRouter;
    sub new ($class) { bless { routes => [] }, $class }
    sub any ($self, $pat, $defaults, $cb) { push @{ $self->{routes} }, { pattern => $pat, cb => $cb }; return $self }

    package MockMojoApp;
    sub new ($class) { bless { helpers => {}, router => MockMojoRouter->new }, $class }
    sub helper ($self, $name, $cb) { $self->{helpers}{$name} = $cb }
    sub routes ($self) { $self->{router} }
}

{
    my $mojo = MockMojoApp->new;
    Lyn::Integration::Mojolicious->attach($mojo, dir => $taskboard_dir, dev => 0);

    ok($mojo->{helpers}{lyn},         'Mojolicious registered lyn helper');
    ok($mojo->{helpers}{lyn_scripts}, 'Mojolicious registered lyn_scripts helper');
    ok($mojo->{helpers}{render_lyn},  'Mojolicious registered render_lyn helper');

    # Render static About component -> 0 JS from lyn_scripts!
    my $c_static = MockMojoController->new($mojo);
    my $about_html = $c_static->lyn('About');
    like($about_html, qr/About TaskBoard/, 'Mojo lyn("About") rendered static component');
    is($c_static->lyn_scripts, '', 'Mojo lyn_scripts emits 0 bytes for static component');

    # Render interactive TaskBoard island -> HTML + scripts
    my $c_int = MockMojoController->new($mojo);
    my $board_html = $c_int->lyn('TaskBoard');
    my $board_js   = $c_int->lyn_scripts;
    like($board_html, qr/data-pe-comp="TaskBoard"/, 'Mojo lyn("TaskBoard") rendered island');
    like($board_js, qr/\/_lyn\/assets\/lyn\.js/, 'Mojo lyn_scripts emitted runtime tags');
    like($board_js, qr/data-pe-state="i1"/, 'Mojo lyn_scripts serialized island state');

    # Dispatch /_lyn/health through mounted Mojo route
    my $cb = $mojo->routes->{routes}[0]{cb};
    my $c_rpc = MockMojoController->new($mojo, MockMojoReq->new(method => 'GET', path => '/_lyn/health'));
    $cb->($c_rpc);
    is($c_rpc->{rendered}{status}, 200, 'Mounted Mojo /_lyn/* route returned 200');
    my $hdata = decode_json($c_rpc->{rendered}{data});
    is($hdata->{framework}, 'lyn-perl', 'Mounted Mojo /_lyn/health JSON valid');
}

# 2. Dancer2 / Plack PSGI middleware & helper bundle
{
    my $dancer_inner = sub ($env) {
        return [ 200, [ 'Content-Type' => 'text/plain' ], [ 'From Dancer2: ' . $env->{PATH_INFO} ] ];
    };
    my $wrapped = lyn_psgi_middleware($dancer_inner, dir => $taskboard_dir, dev => 0);

    # Non-/_lyn path passes straight through to Dancer2
    my $res1 = $wrapped->({ REQUEST_METHOD => 'GET', PATH_INFO => '/dancer-home', QUERY_STRING => '' });
    is($res1->[0], 200, 'Dancer2 passthrough status 200');
    is($res1->[2][0], 'From Dancer2: /dancer-home', 'Dancer2 passthrough body intact');

    # /_lyn/assets/lyn.js intercepted by middleware
    my $res2 = $wrapped->({ REQUEST_METHOD => 'GET', PATH_INFO => '/_lyn/assets/lyn.js', QUERY_STRING => '' });
    is($res2->[0], 200, 'Dancer2 middleware serves /_lyn/assets/lyn.js');
    like($res2->[2][0], qr/__lyn/, 'Asset body served cleanly');

    # Helper bundle renders component + scripts cleanly
    my $helpers = lyn_helper_bundle(dir => $taskboard_dir, dev => 0);
    my $ctx = $helpers->{new_context}->();
    my $html = $helpers->{lyn}->($ctx, 'TaskBoard');
    my $js   = $helpers->{lyn_scripts}->($ctx);
    like($html, qr/data-pe-comp="TaskBoard"/, 'Dancer2 helper rendered island');
    like($js,   qr/__lyn\.register\("TaskBoard"/, 'Dancer2 helper emitted island JS');
}

done_testing;
