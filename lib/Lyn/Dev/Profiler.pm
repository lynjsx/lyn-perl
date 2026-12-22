package Lyn::Dev::Profiler;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# Lyn Studio's request history: the last 80 requests with their parameters, headers, user, context, answer and SQL.
# They are kept in <cache>/studio-profiler.jsonl, readable by its owner only, and outlive a restart of the dev server.
#
# Secrets don't get into it. Values under a sensitive name (password, token, api_key, ...) are masked, and server
# function arguments, which are sent by position, by their parameter's name. SQL values are masked when they go to a
# sensitive column, look like a password hash, or repeat a value masked in the request. What can't be parsed (cut-off
# JSON, a form, a page) is masked as text, and a value masked in one place is masked wherever else the entry repeats it:
# the URL, a header, an error message.
use B ();
use Encode ();
use Fcntl ();
use File::Path ();
use File::Spec;
use JSON::PP ();
use POSIX ();
use Scalar::Util ();
use Time::HiRes ();
use Lyn::Json;
use Lyn::Runtime::Helpers ();
use Lyn::Runtime::ContextStore;

use constant {
    MAX_ENTRIES    => 80,
    MAX_TEXT       => 4096,      # of a body that isn't parsed
    MAX_PREVIEW    => 512,
    MAX_PARSED     => 65_536,    # JSON::PP reads about a megabyte per second: a longer body is shown as text
    MAX_QUERIES    => 50,
    MASK           => "\x{2022}" x 8,
};

my %REDACT_HEADERS = map { $_ => 1 } qw(cookie set-cookie authorization x-csrf-token x-api-key proxy-authorization
    x-lyn-service-sig x-lyn-service-nonce);
my $REDACT_KEYS = qr/password|passwd|pwd|passphrase|secret|token|apikey|privatekey|credential|authorization|creditcard|cardnumber|cvv|grants/;
my $HASHES = qr/\$(?:2[abxy]|argon2id?)\$[^\s"'<>&]+|\bpbkdf2\$[0-9]+\$[^\s"'<>&]+|\beyJ[\w-]+\.[\w-]+\.[\w-]*/;

sub new ($class, %opts) {
    return bless { dir => $opts{cache_dir}, project => $opts{project}, max => $opts{max} // MAX_ENTRIES, entries => [], lines => undef }, $class;
}

# A request and its answer. `queries`: what $Lyn::Db::ON_QUERY was given; `route`: { kind, pattern, handler, params }.
sub record ($self, %args) {
    my ($req, $res) = @args{qw(request response)};
    my @queries = @{ $args{queries} // [] };
    my $route   = $args{route};
    my $sql_ms  = 0;
    $sql_ms += $_->{ms} for @queries;

    local $self->{secrets} = {};
    my $query = eval { $req->query } // {};
    $self->_collect($query);
    $self->_collect(($route // {})->{params} // {});
    my $body = $self->_body($req);
    my $rpc;
    if (ref($body) eq 'HASH' && (exists $body->{fn} || exists $body->{batch})) {
        $rpc = $body = $self->_redact_rpc($body);
    }

    my $res_body = $res ? $res->body : '';
    my $size = do { my $b = $res_body; utf8::encode($b) if utf8::is_utf8($b); length $b };
    my %res_headers = $res ? %{ $res->headers } : ();
    my $status = $res ? $res->status : 500;
    my $now = Time::HiRes::time();
    my $uri = $req->path . (length($req->query_string // '') ? '?' . $req->query_string : '');
    require Lyn::Auth;
    my $entry = {
        id         => unpack('H*', Lyn::Auth->random_bytes(4)),
        time       => POSIX::strftime('%H:%M:%S', localtime $now),
        timestamp  => 0 + sprintf('%.3f', $now),
        method     => $req->method,
        uri        => $self->_redact_text(_chars($uri)),
        path       => $self->_forget(_chars($req->path)),
        ip         => $req->remote_addr,
        status     => $status,
        durationMs => _ms($args{duration_ms} // 0),
        memoryMb   => _memory_mb(),
        route      => $route ? _sanitize($route) : undef,
        params     => {
            query => _sanitize($query),
            route => _sanitize(($route // {})->{params} // {}),
            body  => $body,
            rpc   => $rpc,
        },
        headers    => $self->_redact_headers($req->headers),
        context    => {
            user            => _user($req->user),
            isImpersonating => $req->is_impersonating ? JSON::PP::true : JSON::PP::false,
            values          => _sanitize({ %{ $req->{_lyn_context} // {} }, %Lyn::Runtime::ContextStore::REQUEST }),
        },
        response   => {
            status  => $status,
            size    => $size,
            headers => $self->_redact_headers(\%res_headers),
            preview => $self->_preview($res_body, $res ? $res->header('Content-Type') // '' : ''),
        },
        queryCount => scalar @queries,
        totalSqlMs => _ms($sql_ms),
        queries    => [ map { $self->_query($_) } @queries[ 0 .. ($#queries < MAX_QUERIES - 1 ? $#queries : MAX_QUERIES - 1) ] ],
        error      => defined $args{error} ? $self->_forget(_chars("$args{error}")) : undef,
    };
    # (as text at once: nothing it refers to can change it later)
    $self->_keep(Lyn::Json->encoder->allow_blessed(1)->utf8(1)->encode($entry));
    return $self;
}

# The entries, newest first
sub entries ($self) {
    my @lines = reverse @{ $self->_lines };
    splice @lines, $self->{max} if @lines > $self->{max};
    return [ grep { ref eq 'HASH' } map { eval { JSON::PP->new->utf8(1)->decode($_) } } @lines ];
}

sub clear ($self) {
    $self->{entries} = [];
    my $path = $self->_path;
    unlink $path if defined $path && -f $path;
    return $self;
}

sub _path ($self) { return defined $self->{dir} ? File::Spec->catfile($self->{dir}, 'studio-profiler.jsonl') : undef }

# The lines of the file, or the ones in memory where no file can be written
sub _lines ($self) {
    my $path = $self->_path;
    if (defined $path && open my $fh, '<:raw', $path) {
        flock $fh, Fcntl::LOCK_SH();
        return [ grep { /\S/ } <$fh> ];
    }
    return $self->{entries};
}

sub _keep ($self, $line) {
    my $path = $self->_path;
    if (defined $path) {
        eval { File::Path::make_path($self->{dir}) } unless -d $self->{dir};
        if (sysopen my $fh, $path, Fcntl::O_RDWR() | Fcntl::O_CREAT() | Fcntl::O_NOFOLLOW(), 0600) {
            binmode $fh, ':raw';
            flock $fh, Fcntl::LOCK_EX();
            chmod 0600, $path;
            # (written again only when it holds twice what is kept: a request then costs one line)
            my @kept = <$fh>;
            if (@kept >= 2 * $self->{max}) {
                splice @kept, 0, @kept - $self->{max} + 1;
                seek $fh, 0, 0;
                truncate $fh, 0;
                print $fh @kept;
            }
            print $fh "$line\n";
            close $fh;
            return;
        }
    }
    push @{ $self->{entries} }, $line;
    shift @{ $self->{entries} } while @{ $self->{entries} } > $self->{max};
    return;
}

# ------------------------------------------------------------------------------------------------

sub _ms ($n) { return 0 + sprintf('%.2f', $n) }

# Bytes as characters
sub _chars ($text) {
    return $text if utf8::is_utf8($text) || $text !~ /[\x80-\xff]/;
    return Encode::decode('UTF-8', $text, Encode::FB_DEFAULT());
}

# The most memory this process has used so far, in MB; undef on a system that can't be asked without a CPAN module
sub _memory_mb () {
    if (open my $fh, '<', '/proc/self/status') {
        while (my $line = <$fh>) {
            return 0 + sprintf('%.2f', $1 / 1024) if $line =~ /\AVmHWM:\s*([0-9]+) kB/;
        }
    }
    if ($^O eq 'darwin') {    # (getrusage(RUSAGE_SELF): ru_maxrss, in bytes, after two struct timeval)
        my $usage = "\0" x 256;
        return 0 + sprintf('%.2f', unpack('q', substr $usage, 32, 8) / 1_048_576) if eval { syscall(117, 0, $usage) == 0 };
    }
    return undef;
}

sub _user ($user) {
    return undef unless (Scalar::Util::reftype($user) // '') eq 'HASH';
    my %out = map { $_ => $user->{$_} } grep { defined $user->{$_} && !ref $user->{$_} } qw(id name fullName email role status);
    return %out ? \%out : undef;
}

sub _is_sensitive ($key) {
    my $plain = lc($key =~ s/[^A-Za-z0-9]+//gr);    # apiKey, api_key, api-key
    return 1 if $plain =~ $REDACT_KEYS;
    return $key =~ /(?<![A-Za-z])ssn(?![a-z])/i ? 1 : 0;    # not className
}

# Remembers the values under sensitive names, to mask them wherever they come again
sub _collect ($self, $value, $key = undef, $depth = 0) {
    return if $depth > 6;
    if (ref($value) eq 'HASH') {
        $self->_collect($value->{$_}, $_, $depth + 1) for keys %$value;
    } elsif (ref($value) eq 'ARRAY') {
        $self->_collect($_, $key, $depth + 1) for @$value;
    } elsif (defined $key && _is_sensitive($key)) {
        $self->_remember($value);
    }
    return;
}

sub _remember ($self, $value) {
    return if !defined($value) || ref($value) || !length($value);
    $self->{secrets}{$value} = 1 if length($value) >= 4 || B::svref_2object(\$value)->FLAGS & B::SVf_POK();
    return;
}

# Takes out the values masked elsewhere in this request (not ones so short that they are in every text)
sub _forget ($self, $text) {
    my %forms;
    for my $secret (grep { length >= 4 } keys %{ $self->{secrets} }) {
        my $bytes = $secret;
        utf8::encode($bytes) if utf8::is_utf8($bytes);
        my $url  = $bytes =~ s/([^A-Za-z0-9\-_.~])/sprintf '%%%02X', ord $1/ger;
        my $json = substr(JSON::PP->new->allow_nonref(1)->encode($secret), 1, -1);
        $forms{$_} = 1 for $secret, $url, $url =~ s/%20/+/gr, $json, Lyn::Runtime::Helpers::_lyn_esc($secret);
    }
    return $text unless %forms;
    my $any = join '|', map { quotemeta } sort { length $b <=> length $a } keys %forms;
    return $text =~ s/$any/MASK/ger;
}

# Masks the values of sensitive names in text that isn't parsed: JSON that is cut off or broken, a form or a URL's
# query, the parts of a multipart body, the fields of a page; and tokens and password hashes anywhere
sub _redact_text ($self, $text) {
    $text = $self->_forget($text);
    my $masked = sub ($before, $key, $all) { return _is_sensitive($key =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ger) ? $before . MASK : $all };
    # "password": "abc, the end may be missing
    $text =~ s/("((?:[^"\\]|\\.)*+)"\s*:\s*)(?:"(?:[^"\\]|\\.)*+"?|[^\s,}\]"\[{]+)/$masked->($1, $2, $&)/gse;
    # "tokens": [... or "args": [...: where it ends isn't known, and arguments go by position. All that follows goes
    while ($text =~ /"((?:[^"\\]|\\.)*+)"\s*:\s*[\[{]/gs) {
        next unless $1 eq 'args' || _is_sensitive($1);
        $text = substr($text, 0, $+[0]) . MASK;
        last;
    }
    $text =~ s/((?:^|[?&;\s])([^=&?;\s"<>]{1,200})=)[^&;\s"<>]+/$masked->($1, $2, $&)/ge;
    $text =~ s/(\bname="([^"]*)"[^\r\n]*(?:\r?\n[^\r\n]+)*\r?\n\r?\n)(?:(?!\r?\n--).)+/$masked->($1, $2, $&)/gse;
    $text =~ s/(\bname="([^"]*)"[^<>]*?\s(?:value|content)=")[^"]+/$masked->($1, $2, $&)/ge;
    $text =~ s{(/_lyn/files/)[^\s"'?]+}{$1 . MASK}ge;    # (a signed link opens the file for whoever has it)
    return $text =~ s/$HASHES/MASK/ger;
}

# A value to keep: sensitive names masked, long texts and lists cut
sub _sanitize ($value, $depth = 0) {
    return "\x{2026}" if $depth > 6;
    if (ref($value) eq 'HASH') {
        my @keys = sort keys %$value;
        my %out  = map { _chars($_) => _is_sensitive($_) ? MASK : _sanitize($value->{$_}, $depth + 1) } @keys[ 0 .. ($#keys < 99 ? $#keys : 99) ];
        $out{"\x{2026}"} = '(' . (@keys - 100) . ' more)' if @keys > 100;
        return \%out;
    }
    if (ref($value) eq 'ARRAY') {
        my @out = map { _sanitize($_, $depth + 1) } @$value[ 0 .. ($#$value < 99 ? $#$value : 99) ];
        push @out, '(' . (@$value - 100) . ' more)' if @$value > 100;
        return \@out;
    }
    return $value if !defined $value || (Scalar::Util::blessed($value) && $value->isa('JSON::PP::Boolean'));
    return Scalar::Util::blessed($value) // ref $value if ref $value;
    return $value unless B::svref_2object(\$value)->FLAGS & B::SVf_POK();    # (a number)
    my $text = _chars($value);
    return MASK if $text =~ /\A$HASHES\z/;
    return length($text) > 1024 ? substr($text, 0, 1024) . "\x{2026}" : $text;
}

# The request's body: its fields, or text
sub _body ($self, $req) {
    my $raw = $req->raw_body // '';
    return undef unless $raw =~ /\S/;
    my $type = $req->content_type;
    if (length($raw) <= MAX_PARSED && ($type =~ /json/i || $raw =~ /\A\s*[\[{]/)) {
        my $data = eval { $req->json };
        if (ref $data) {
            $self->_collect($data);
            return _sanitize($data);
        }
    }
    if ($type =~ m{application/x-www-form-urlencoded}i && (my $form = eval { $req->form })) {
        $self->_collect($form);
        return _sanitize($form);
    }
    if ($type =~ m{multipart/form-data}i && (my $form = eval { $req->form })) {
        $self->_collect($form);
        my $files = $req->files;
        return _sanitize({ %$form, map { $_ => '(file) ' . $files->{$_}->filename } keys %$files });
    }
    return $self->_redact_text(length($raw) > MAX_TEXT ? _chars(substr $raw, 0, MAX_TEXT) . "\x{2026} (truncated)" : _chars($raw));
}

sub _preview ($self, $body, $type) {
    return undef unless length $body;
    my $text = _chars($body);
    if (length($body) <= MAX_PARSED && ($type =~ /json/i || $text =~ /\A\s*[\[{]/)) {
        my $data = eval { JSON::PP->new->max_depth(64)->decode($text) };
        return _sanitize($data) if ref $data;
    }
    return '(binary)' if $type !~ m{text|json|xml|javascript|x-www-form}i && $body =~ /\0/;
    $text = substr($text, 0, 65_536);
    $text = $self->_forget($text);    # before the cut, which could leave half a secret
    return $self->_redact_text(length($text) > MAX_PREVIEW ? substr($text, 0, MAX_PREVIEW) . "\x{2026}" : $text);
}

# Masks the arguments of {"fn": ..., "args": [...]} (and of each call of a batch) by the server function's parameter
# names: the browser sends them by position, so their keys say nothing
sub _redact_rpc ($self, $call) {
    if (ref($call->{batch}) eq 'ARRAY') {
        return { %$call, batch => [ map { ref($_) eq 'HASH' ? $self->_redact_rpc($_) : $_ } @{ $call->{batch} } ] };
    }
    return $call unless ref($call->{args}) eq 'ARRAY' && defined $call->{fn} && !ref $call->{fn};
    my $fn    = $self->{project} ? $self->{project}->server_registry->get($call->{fn}) : undef;
    my @names = map { $_->{name} } @{ ($fn // {})->{params} // [] };
    my @args  = @{ $call->{args} };
    for my $i (0 .. $#args) {
        # A function that isn't known can't be matched by name: nothing is kept that could be a secret
        my $name = $names[$i] // $names[-1];
        next unless $fn && @names ? _is_sensitive($name) : !ref($args[$i]) && defined($args[$i]) && $args[$i] !~ /\A-?[0-9.]*\z/;
        $self->_collect([ $args[$i] ], 'secret');
        $args[$i] = MASK;
    }
    return { %$call, args => \@args };
}

# One SQL statement: its values masked where they go to a sensitive column, look like a password hash, or repeat a
# value masked in the request
sub _query ($self, $query) {
    my $columns = _placeholder_columns($query->{sql});
    my @out;
    my $i = 0;
    for my $value (@{ $query->{bindings} // [] }) {
        my $column = $columns->[ $i++ ];
        my $plain  = defined $value && !ref $value;
        push @out, (defined $column && _is_sensitive($column)) || ($plain && $self->{secrets}{ _chars($value) })
            || ($plain && $value =~ $HASHES) ? MASK : _sanitize($value);
    }
    return {
        connection => $query->{connection} // 'default',
        time       => 0 + sprintf('%.3f', $query->{time} // 0),
        sql        => $self->_forget(_chars($query->{sql})) =~ s/$HASHES/MASK/ger,
        bindings   => \@out,
        rows       => 0 + ($query->{rows} // 0),
        durationMs => _ms($query->{ms}),
        ($query->{error} ? (error => $self->_forget(_chars("$query->{error}" =~ s/\s+\z//r))) : ()),
    };
}

# The column each `?` of $sql is compared with or inserted into, in order (undef when unknown)
sub _placeholder_columns ($sql) {
    # (a ?, a comma or a bracket in a text, a comment or a quoted name is none of the statement's)
    my $plain = $sql =~ s{'(?:[^']|'')*+'|--[^\n]*|/\*.*?(?:\*/|\z)|"(?:[^"]|"")*+"|`[^`]*+`}{
        my $part = $&;
        $part =~ /\A'/ ? "''" : $part =~ /\A["`]/ ? $part =~ tr/?(),/_/r : ' '
    }gser;
    my (@insert, $values_at, $list_at);
    # (a name in quotes may hold spaces)
    if ($plain =~ /\A\s*(?:INSERT|REPLACE)\b(?:\s+\w+)*?\s+INTO\s+(?:"[^"]*"|`[^`]*`|[^\s("`])+(?:\s+AS\s+\w+)?\s*\(([^)]*)\)\s*(?:OVERRIDING\s+\w+\s+VALUE\s*)?(VALUES|SELECT)\b/i) {
        $values_at = $+[0];
        $list_at   = uc $2 eq 'SELECT' ? 0 : 1;    # how many brackets deep the values are
        @insert = map { s/\A[\s"`\[]+|[\s"`\]]+\z//gr } split /,/, $1;
    }
    my @columns;
    my ($depth, $n) = (0, 0);    # brackets open, and the value of the row, where the walk through the values is
    while ($plain =~ /(\?)|([(])|([)])|(,)|\b(?:ON|RETURNING|FROM|WHERE|UNION|LIMIT)\b/gi) {
        my ($mark, $open, $close, $comma) = ($1, $2, $3, $4);
        my ($from, $to) = ($-[0], $+[0]);
        if (defined $values_at && $from >= $values_at) {
            # In VALUES (1, ?, LOWER(?)), (?, ?, ?): each goes to the column of the value it is in
            if    (defined $open)  { $depth++; $n = 0 if $depth == $list_at }
            elsif (defined $close) { $depth-- }
            elsif (defined $comma) { $n++ if $depth == $list_at }
            elsif (defined $mark)  { push @columns, $insert[$n]; next }
            else                   { undef $values_at if !$depth }    # ON CONFLICT ... DO UPDATE SET, RETURNING, FROM
        }
        next unless defined $mark;
        # name = ?, name IN (?, ?), name = LOWER(?)
        my $before = substr($plain, $from > 200 ? $from - 200 : 0, $from > 200 ? 200 : $from);
        push @columns, $before =~ /([A-Za-z_]\w*)["`\]]?\s*(?:=|<>|!=|<=|>=|<|>|\bLIKE|\bIN\s*\((?:\s*\?\s*,)*)\s*(?:\w+\s*\((?:[^()]*,)?\s*)*\z/i ? $1 : undef;
        pos($plain) = $to;
    }
    return \@columns;
}

sub _redact_headers ($self, $headers) {
    return { map {
        my $name = _chars($_);
        my $secret = $REDACT_HEADERS{ lc $name } || _is_sensitive($name);
        $name => $secret ? MASK : $self->_redact_text(_chars($headers->{$_} // '')) . '';    # (text, also a length; Referer and Location hold URLs)
    } keys %$headers };
}

1;
