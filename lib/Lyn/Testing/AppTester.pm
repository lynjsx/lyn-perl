package Lyn::Testing::AppTester;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use JSON::PP qw(encode_json decode_json);
use Lyn::Http::App;
use Lyn::Http::Request;

# Each assert_* is a test: under Test::More (Test::Builder loaded) it prints an `ok` line when it holds and a
# `not ok` line with the reason when it doesn't, then dies so the rest of that chain is skipped (done_testing counts
# them). Set $TAP to 0 (or run without Test::More) to have assertions only die on failure.
our $TAP;

sub _tap_on () {
    return $TAP if defined $TAP;
    return $INC{'Test/Builder.pm'} ? 1 : 0;
}

# Records an assertion: $error is undef when it holds
sub _check ($self, $name, $error) {
    if (_tap_on()) {
        require Test::Builder;
        my $tb = Test::Builder->new;
        local $Test::Builder::Level = $Test::Builder::Level + 2;
        $tb->ok(!defined($error), $name);
        $tb->diag($error) if defined $error;
    }
    die "$error\n" if defined $error;
    return $self;
}

sub _desc ($self) {
    my $r = $self->{last_req} // return '';
    return ' (' . $r->[0] . ' ' . $r->[1] . ')';
}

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
        remote_addr  => $opts{remote_addr} // '127.0.0.1',
        user         => exists($opts{user}) ? $opts{user} : $self->{user},
    );
    $self->{last_req} = [ 'GET', $path ];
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
        remote_addr  => $opts{remote_addr} // '127.0.0.1',
        user         => exists($opts{user}) ? $opts{user} : $self->{user},
    );
    $self->{last_req} = [ 'POST', $path ];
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
        remote_addr => $opts{remote_addr} // '127.0.0.1',
        user    => exists($opts{user}) ? $opts{user} : $self->{user},
    );
    $self->{last_req} = [ 'POST', $path ];
    $self->{last_res} = $self->{app}->handle($req);
    return $self;
}

sub assert_status ($self, $expected, $res = undef) {
    $res //= $self->{last_res};
    my $name = "HTTP $expected" . $self->_desc;
    return $self->_check($name, 'No response recorded') unless $res;
    return $self->_check($name, $res->status == $expected ? undef
        : "Expected HTTP $expected, got HTTP " . $res->status . " (body: " . substr(_text($res->body), 0, 200) . ")");
}

sub assert_ok ($self, $res = undef) {
    return $self->assert_status(200, $res);
}

sub assert_see ($self, $needle, $res = undef) {
    $res //= $self->{last_res};
    return $self->_check("sees '$needle'" . $self->_desc,
        index($res->body, $needle) >= 0 ? undef : "Expected body to contain '$needle'");
}

sub assert_dont_see ($self, $needle, $res = undef) {
    $res //= $self->{last_res};
    return $self->_check("doesn't see '$needle'" . $self->_desc,
        index($res->body, $needle) >= 0 ? "Expected body NOT to contain '$needle'" : undef);
}

# The body as characters (a response body may be characters or UTF-8 bytes)
sub _text ($body) {
    return $body if utf8::is_utf8($body);
    my $copy = $body;
    utf8::decode($copy);
    return $copy;
}

sub json_body ($self, $res = undef) {
    $res //= $self->{last_res};
    return JSON::PP->new->utf8(0)->allow_nonref(1)->decode(_text($res->body));
}

sub assert_json_path ($self, $dotpath, $expected, $res = undef) {
    my $exp  = defined($expected) ? "$expected" : '<undef>';
    my $name = "JSON $dotpath is '$exp'" . $self->_desc;
    my $cur = eval { $self->json_body($res) };
    return $self->_check($name, "Response is not JSON: $@") unless defined($cur) || !$@;
    for my $seg (split /\./, $dotpath) {
        if (ref($cur) eq 'ARRAY' && $seg =~ /\A\d+\z/) {
            $cur = $cur->[$seg];
        } elsif (ref($cur) eq 'HASH') {
            $cur = $cur->{$seg};
        } else {
            return $self->_check($name, "JSON path '$dotpath' not found at '$seg'");
        }
    }
    my $actual = defined($cur) ? "$cur" : '<undef>';
    return $self->_check($name, $actual eq $exp ? undef : "JSON path '$dotpath': expected '$exp', got '$actual'");
}

1;
