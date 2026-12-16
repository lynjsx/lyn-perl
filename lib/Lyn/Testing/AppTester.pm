package Lyn::Testing::AppTester;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP qw(encode_json decode_json);
use Lyn::Http::App;
use Lyn::Http::Request;

sub new ($class, %opts) {
    my $app = $opts{app} // die("AppTester requires app => \$lyn_app");
    return bless {
        app      => $app,
        user     => undef,
        last_res => undef,
    }, $class;
}

sub from_dir ($class, $dir, %overrides) {
    return $class->new(app => Lyn::Http::App->from_dir($dir, %overrides));
}

sub app ($self)           { $self->{app} }
sub last_res ($self)      { $self->{last_res} }
sub status ($self)        { $self->{last_res} ? $self->{last_res}->status : undef }
sub body ($self)          { $self->{last_res} ? $self->{last_res}->body   : '' }
sub header ($self, $name) { $self->{last_res} ? $self->{last_res}->header($name) : undef }

sub acting_as ($self, $user) {
    $self->{user} = $user;
    return $self;
}

sub get ($self, $path, %opts) {
    my ($clean_path, $qs) = split(/\?/, $path, 2);
    my $req = Lyn::Http::Request->new(
        method       => 'GET',
        path         => $clean_path,
        query_string => $qs // '',
        headers      => $opts{headers} // {},
        user         => exists($opts{user}) ? $opts{user} : $self->{user},
    );
    $self->{last_res} = $self->{app}->handle($req);
    return $self;
}

sub post_json ($self, $path, $data = {}, %opts) {
    my ($clean_path, $qs) = split(/\?/, $path, 2);
    my $req = Lyn::Http::Request->new(
        method       => 'POST',
        path         => $clean_path,
        query_string => $qs // '',
        headers      => { 'Content-Type' => 'application/json', 'Accept' => 'application/json', %{ $opts{headers} // {} } },
        body         => encode_json($data),
        user         => exists($opts{user}) ? $opts{user} : $self->{user},
    );
    $self->{last_res} = $self->{app}->handle($req);
    return $self;
}

sub rpc ($self, $fn, $args = [], %opts) {
    my $extra = delete($opts{headers}) // {};
    return $self->post_json(
        $self->{app}->config->rpc_path,
        { fn => $fn, args => $args },
        %opts,
        headers => { 'X-Lyn-Rpc' => '1', %$extra },
    );
}

sub post_multipart ($self, $path, %opts) {
    my $boundary = '----LynPerlTestBoundary7MA4YWxkTrZu0gW';
    my $body = '';

    for my $k (sort keys %{ $opts{fields} // {} }) {
        $body .= "--$boundary\r\n";
        $body .= qq{Content-Disposition: form-data; name="$k"\r\n\r\n};
        $body .= ($opts{fields}{$k} // '') . "\r\n";
    }
    for my $f (@{ $opts{files} // [] }) {
        my $field = $f->{field}        // 'file';
        my $fname = $f->{filename}     // 'upload.txt';
        my $ct    = $f->{content_type} // 'application/octet-stream';
        my $bytes = $f->{bytes}        // '';
        $body .= "--$boundary\r\n";
        $body .= qq{Content-Disposition: form-data; name="$field"; filename="$fname"\r\n};
        $body .= "Content-Type: $ct\r\n\r\n";
        $body .= "$bytes\r\n";
    }
    $body .= "--$boundary--\r\n";

    my $req = Lyn::Http::Request->new(
        method  => 'POST',
        path    => $path,
        headers => { 'Content-Type' => "multipart/form-data; boundary=$boundary", %{ $opts{headers} // {} } },
        body    => $body,
        user    => exists($opts{user}) ? $opts{user} : $self->{user},
    );
    $self->{last_res} = $self->{app}->handle($req);
    return $self;
}

sub assert_status ($self, $expected, $res = undef) {
    $res //= $self->{last_res};
    die "No response recorded" unless $res;
    die "Expected HTTP $expected, got HTTP " . $res->status . " (body: " . substr($res->body, 0, 200) . ")"
        unless $res->status == $expected;
    return $self;
}

sub assert_ok ($self, $res = undef) {
    return $self->assert_status(200, $res);
}

sub assert_see ($self, $needle, $res = undef) {
    $res //= $self->{last_res};
    die "Expected body to contain '$needle'" unless index($res->body, $needle) >= 0;
    return $self;
}

sub assert_dont_see ($self, $needle, $res = undef) {
    $res //= $self->{last_res};
    die "Expected body NOT to contain '$needle'" if index($res->body, $needle) >= 0;
    return $self;
}

sub json_body ($self, $res = undef) {
    $res //= $self->{last_res};
    return decode_json($res->body);
}

sub assert_json_path ($self, $dotpath, $expected, $res = undef) {
    my $cur = $self->json_body($res);
    for my $seg (split /\./, $dotpath) {
        if (ref($cur) eq 'ARRAY' && $seg =~ /\A\d+\z/) {
            $cur = $cur->[$seg];
        } elsif (ref($cur) eq 'HASH') {
            $cur = $cur->{$seg};
        } else {
            die "JSON path '$dotpath' not found at '$seg'";
        }
    }
    my $actual = defined($cur) ? "$cur" : '<undef>';
    my $exp    = defined($expected) ? "$expected" : '<undef>';
    die "JSON path '$dotpath': expected '$exp', got '$actual'" unless $actual eq $exp;
    return $self;
}

1;
