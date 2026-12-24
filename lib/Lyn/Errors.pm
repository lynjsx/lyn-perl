package Lyn::Errors;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# Text as one log line: an error message may hold what a visitor sent, and a line break or terminal escape in it
# would forge log entries or drive the terminal of whoever reads them.
sub log_line ($text) {
    my $t = substr("$text", 0, 4000);
    $t =~ s/[\r\n]+\z//;
    $t =~ s/\r?\n/ | /g;
    $t =~ s/([\x00-\x08\x0b-\x1f\x7f-\x9f\x{2028}\x{2029}])/sprintf('\\x{%x}', ord($1))/ge;
    return $t;
}

# Why IO::Socket::INET->new($sock's address, Timeout => ...) didn't connect, or undef when it did. (With a Timeout, some
# systems, macOS among them, give a socket for a refused connection too, and $! says something else then.)
sub connect_problem ($sock) {
    return ($! ? "$!" : 'no answer') unless $sock;
    return undef if $sock->connected;
    require Socket;
    my $why = $sock->sockopt(Socket::SO_ERROR());
    return $why ? do { local $! = $why; "$!" } : 'no answer';
}

package Lyn::Error {
    use overload '""' => sub ($self, @) { $self->{message} // 'Lyn Error' }, fallback => 1;
    sub new ($class, $message, %extra) {
        return bless { message => "$message", %extra }, $class;
    }
    sub message ($self) { $self->{message} }
}

package Lyn::CompileError {
    our @ISA = ('Lyn::Error');
    sub new ($class, $raw_message, %opts) {
        my $file = $opts{file} // '<eval>';
        my $line = $opts{line} // 1;
        my $col  = $opts{col}  // 1;
        return bless {
            file        => $file,
            line        => $line,
            col         => $col,
            raw_message => "$raw_message",
            message     => "$file:$line:$col: $raw_message",
        }, $class;
    }
    sub file ($self)        { $self->{file} }
    sub line ($self)        { $self->{line} }
    sub col ($self)         { $self->{col} }
    sub raw_message ($self) { $self->{raw_message} }
}

package Lyn::RpcError {
    our @ISA = ('Lyn::Error');
    sub new ($class, $message, $status = 400, %opts) {
        return bless {
            message => "$message",
            status  => int($status),
            data    => $opts{data},
        }, $class;
    }
    sub status ($self) { $self->{status} }
    sub data ($self)   { $self->{data} }
}

package Lyn::HttpError {
    our @ISA = ('Lyn::RpcError');
    sub new ($class, $message, %opts) {
        return bless {
            message => "$message",
            status  => int($opts{status} // 500),
            data    => $opts{data},
        }, $class;
    }
}

package Lyn::ValidationError {
    our @ISA = ('Lyn::RpcError');
    sub new ($class, $first, @rest) {
        my ($errors, $message);
        if (ref($first) eq 'HASH') {
            $errors  = $first;
            $message = $rest[0] // 'Validation failed';
        } else {
            my %opts = @rest;
            $message = "$first";
            $errors  = $opts{errors} // {};
        }
        return bless {
            message => "$message",
            status  => 422,
            errors  => $errors,
            data    => { errors => $errors },
        }, $class;
    }
    sub errors ($self) { $self->{errors} }
}

package Lyn::AuthError {
    our @ISA = ('Lyn::RpcError');
    sub new ($class, $message = 'Authentication required', $status = 401) {
        return $class->SUPER::new($message, $status);
    }
}

package Lyn::RateLimitError {
    our @ISA = ('Lyn::RpcError');
    sub new ($class, $message = 'Too many requests', $retry_after = 60) {
        return $class->SUPER::new($message, 429, data => { retry_after => int($retry_after) });
    }
}

1;
