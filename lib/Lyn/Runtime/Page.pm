package Lyn::Runtime::Page;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

our $CURRENT;

sub reset ($class, %opts) {
    $CURRENT = {
        title        => $opts{title},
        head         => [],
        status       => 200,
        headers      => {},
        redirect_url => undef,
        redirect_st  => 302,
        path         => $opts{path}   // '/',
        query        => $opts{query}  // {},
        params       => $opts{params} // {},
    };
    return $CURRENT;
}

sub _cur () {
    $CURRENT //= {
        title => undef, head => [], status => 200, headers => {},
        redirect_url => undef, redirect_st => 302, path => '/', query => {}, params => {},
    };
    return $CURRENT;
}

sub title ($class, $val = undef) {
    my $c = _cur();
    if (defined $val) {
        $c->{title} = "$val";
    }
    return $c->{title};
}

sub head ($class, $html = undef) {
    my $c = _cur();
    if (defined $html && length("$html")) {
        push @{ $c->{head} }, "$html";
    }
    return $c->{head};
}

sub status ($class, $code = undef) {
    my $c = _cur();
    $c->{status} = int($code) if defined $code;
    return $c->{status};
}

sub header ($class, $name, $value = undef) {
    my $c = _cur();
    $c->{headers}{$name} = "$value" if defined $value;
    return $c->{headers}{$name};
}

sub headers ($class) { _cur()->{headers} }

# `Page->redirect('/path')`; another origin needs `Page->redirect($url, 302, allow_external => 1)`.
sub redirect ($class, $url, $status = 302, %opts) {
    require Lyn::Http::Response;
    die "Page->redirect: the URL has a control character\n" if ($url // '') =~ /[\x00-\x1f\x7f]/;
    die "Page->redirect: refusing external URL; pass allow_external => 1 to allow it\n"
        unless $opts{allow_external} || Lyn::Http::Response->is_local_url($url);
    my $c = _cur();
    $c->{redirect_url} = "$url";
    $c->{redirect_st}  = int($status // 302);
    return $url;
}

sub redirect_url ($class)    { _cur()->{redirect_url} }
sub redirect_status ($class) { _cur()->{redirect_st} }

sub path ($class, $val = undef) {
    my $c = _cur();
    $c->{path} = "$val" if defined $val;
    return $c->{path};
}

sub query ($class, $key = undef) {
    my $q = _cur()->{query};
    return defined($key) ? $q->{$key} : $q;
}

sub param ($class, $key) {
    my $c = _cur();
    return $c->{params}{$key} // $c->{query}{$key};
}

sub snapshot ($class) {
    my $c = _cur();
    return {
        title           => $c->{title},
        head            => [ @{ $c->{head} } ],
        status          => $c->{status},
        headers         => { %{ $c->{headers} } },
        redirect_url    => $c->{redirect_url},
        redirect_status => $c->{redirect_st},
        path            => $c->{path},
    };
}

1;
