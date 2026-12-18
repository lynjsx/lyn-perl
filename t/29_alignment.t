use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Basename qw(dirname);
use JSON::PP ();

use Lyn::Config;
use Lyn::Project;
use Lyn::Http::App;
use Lyn::Http::Request;

# Bugs and gaps found by the feature alignment of the 13 Lyn ports (scratchpad align/audit/lyn-perl-gaps.md).

delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'alignment-test-secret-0123456789abcdef';
my $JSON = JSON::PP->new->utf8->canonical->allow_nonref;

sub app_dir ($files) {
    my $dir = tempdir(CLEANUP => 1);
    for my $path (keys %$files) {
        make_path(dirname("$dir/$path"));
        open my $fh, '>:encoding(UTF-8)', "$dir/$path" or die "$path: $!";
        print $fh $files->{$path};
        close $fh;
    }
    return $dir;
}
sub check_of (%files) { Lyn::Project->new(Lyn::Config->load(app_dir(\%files)))->check_all }
sub app_of (%files)   { my $d = app_dir(\%files); eval { Lyn::Http::App->new(root => $d, dev => 0) } // "$@" }
sub rpc ($app, $fn, $args = [], %o) {
    my $res = $app->handle(Lyn::Http::Request->new(method => 'POST', path => '/_lyn/rpc', remote_addr => '9.9.9.9',
        headers => { 'x-lyn-rpc' => 1, 'content-type' => 'application/json' }, body => $JSON->encode({ fn => $fn, args => $args }), %o));
    return ($res->status, eval { $JSON->decode($res->body) } // $res->body);
}

subtest 'two .lynp files with one server function or component name are a compile error' => sub {
    my %guarded = (
        'ui/api/server.lynp' => "permission('notes.delete');\nsub delete_note(\$id) {\n    return 1;\n}\n",
        'ui/pages/notes.lynp' => "sub delete_note(\$id) {\n    return 2;\n}\n\nsub Notes() {\n    return (<button onClick={sub { delete_note(1); }}>x</button>);\n}\n",
    );
    my $check = check_of(%guarded);
    is($check->{ok}, 0, 'check fails');
    my ($d) = @{ $check->{diagnostics} };
    like($d->{file}, qr{ui/pages/notes\.lynp\z}, 'at the second file');
    is($d->{line}, 1, 'at its sub');
    like($d->{message}, qr{delete_note\(\) is also defined at \S+ui/api/server\.lynp:2}, 'names the other file and line');
    like(app_of(%guarded), qr{delete_note\(\) is also defined at}, 'the app does not start');

    my $comp = check_of(
        'ui/pages/a.lynp' => "sub Counter() {\n    return (<p>a</p>);\n}\n",
        'ui/pages/b.lynp' => "\nsub Counter() {\n    return (<p>b</p>);\n}\n",
    );
    like($comp->{diagnostics}[0]{message}, qr{<Counter> is also defined at \S+ui/pages/a\.lynp:1}, 'components too');
    is($comp->{diagnostics}[0]{line}, 2, 'at the second one');

    is(check_of(
        'ui/a.lynp' => "route('/a');\nsub show(\$req) { return {}; }\nsub _helper { 1 }\n",
        'ui/b.lynp' => "route('/b');\nsub show(\$req) { return {}; }\nsub _helper { 2 }\n",
    )->{ok}, 1, 'endpoints and _private subs may share a name');
};

done_testing;
