package LynTest::App;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# An app in a folder of its own, asked through its PSGI app as a server does it
use Exporter 'import';
use Encode ();
use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use IO::Handle;
use JSON::PP ();
use Lyn::Http::App;

our @EXPORT_OK = qw(app_dir spew slurp ask studio studio_page admin json have_sqlite quietly);

# Writes the files (path => text or bytes) into a new folder and returns it
sub app_dir (%files) {
    my $dir = tempdir(CLEANUP => 1);
    spew("$dir/$_", $files{$_}) for sort keys %files;
    return $dir;
}

sub spew ($path, $text) {
    make_path(dirname($path));
    open my $fh, '>:raw', $path or die "$path: $!";
    utf8::encode($text) if utf8::is_utf8($text);
    print {$fh} $text;
    close $fh;
    return $path;
}

sub slurp ($path) { open my $fh, '<:raw', $path or die "$path: $!"; local $/; return scalar <$fh> }

# { status, headers => { lowercase name => value }, body => bytes }. %o: peer, headers, body, query (text), env
sub ask ($app, $method, $path, %o) {
    my ($p, $query) = split /\?/, $path, 2;
    my $body = $o{body} // '';
    utf8::encode($body) if utf8::is_utf8($body);
    CORE::open my $in, '<', \$body;
    my %env = (
        REQUEST_METHOD => $method, PATH_INFO => $p, QUERY_STRING => $query // '', REMOTE_ADDR => $o{peer} // '127.0.0.1',
        SERVER_NAME => 'localhost', SERVER_PORT => 8080, 'psgi.input' => $in, 'psgi.url_scheme' => 'http',
        (length $body ? (CONTENT_LENGTH => length $body, CONTENT_TYPE => $o{type} // 'application/json') : ()),
    );
    my %h = (Host => 'localhost:8080', %{ $o{headers} // {} });
    for my $name (keys %h) { $env{ 'HTTP_' . (uc($name) =~ tr/-/_/r) } = $h{$name} if defined $h{$name} }
    my $res = (ref $app eq 'CODE' ? $app : $app->to_psgi)->({ %env, %{ $o{env} // {} } });
    my @list = @{ $res->[1] };
    my %got;
    while (my ($name, $value) = splice @list, 0, 2) { $got{ lc $name } = exists $got{ lc $name } ? "$got{ lc $name }\n$value" : $value }
    return { status => $res->[0], headers => \%got, body => join('', @{ $res->[2] }) };
}

sub json ($res) { return JSON::PP->new->utf8(1)->allow_nonref(1)->decode($res->{body}) }

# Calls a Studio action as its page does: a body makes it a POST. Gives [status, decoded answer, response].
sub studio ($app, $action, $body = undef, %o) {
    my $res = ask($app, $o{method} // (defined $body ? 'POST' : 'GET'), "/_lyn/studio/api/$action",
        %o, headers => { 'X-Lyn-Studio' => '1', 'Sec-Fetch-Site' => 'same-origin', %{ $o{headers} // {} } },
        body => ref $body ? JSON::PP->new->utf8(1)->encode($body) : $body // '');
    my $data = eval { json($res) };
    return wantarray ? ($res->{status}, $data, $res) : $data;
}

# The same for the Admin Console's API
sub admin ($app, $action, $body = undef, %o) {
    my $res = ask($app, $o{method} // (defined $body ? 'POST' : 'GET'), "/_lyn/admin/api/$action",
        %o, headers => { 'X-Lyn-Admin' => '1', 'Sec-Fetch-Site' => 'same-origin', %{ $o{headers} // {} } },
        body => ref $body ? JSON::PP->new->utf8(1)->encode($body) : $body // '');
    my $data = eval { json($res) };
    return wantarray ? ($res->{status}, $data, $res) : $data;
}

sub have_sqlite () { return system('sqlite3 -version >/dev/null 2>&1') == 0 ? 1 : 0 }

# Runs $cb and gives (what it returned, what it printed, what it warned). STDOUT is a file meanwhile, for programs it
# starts too.
sub quietly ($cb) {
    my $err  = '';
    my $file = File::Temp->new;
    my $old  = select STDOUT;
    STDOUT->flush;
    CORE::open my $saved, '>&', \*STDOUT or die $!;
    CORE::open STDOUT, '>', "$file" or die $!;
    my @got  = eval { local $SIG{__WARN__} = sub { $err .= join '', @_ }; $cb->() };
    my $died = $@;
    CORE::open STDOUT, '>&', $saved or die $!;
    select $old;
    die $died if $died;
    return ($got[0], slurp("$file"), $err);
}

1;
