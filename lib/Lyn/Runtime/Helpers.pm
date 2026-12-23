package Lyn::Runtime::Helpers;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Exporter 'import';
use Scalar::Util qw(blessed);

use Lyn::Errors;
use Lyn::Env;
use Lyn::Db;
use Lyn::Cache;
use Lyn::Queue;
use Lyn::Schedule;
use Lyn::Storage;
use Lyn::Mail;
use Lyn::Auth;
use Lyn::Events;
use Lyn::Service;
use Lyn::Permissions;
use Lyn::Admin;
use Lyn::Runtime::RawHtml;
use Lyn::Runtime::Page;
use Lyn::Runtime::ZIndex;
use Lyn::Runtime::LiveHub;
use Lyn::Runtime::ComponentContext;
use Lyn::Context;

our @EXPORT = qw(
    Page Env Db Cache Queue Schedule Storage Mail Auth Events Service Permissions Admin
    env dispatch_job job_progress emit_event
    raw_html csrf_token csrf_field z_index z_index_next z_index_release live_notify navigate
    is_allowed isAllowed
    trim validate min max sum sort_by slice
    route auth rate_limit admin permission
    _lyn_html _lyn_esc _lyn_attr _lyn_render_child _lyn_render_attr _lyn_bool _lyn_safe_url
);

sub Page ()        { 'Lyn::Runtime::Page' }
sub Env ()         { 'Lyn::Env' }
sub Db ()          { 'Lyn::Db' }
sub Cache ()       { 'Lyn::Cache' }
sub Queue ()       { 'Lyn::Queue' }
sub Schedule ()    { 'Lyn::Schedule' }
sub Storage ()     { 'Lyn::Storage' }
sub Mail ()        { 'Lyn::Mail' }
sub Auth ()        { 'Lyn::Auth' }
sub Events ()      { 'Lyn::Events' }
sub Service ()     { 'Lyn::Service' }
sub Permissions () { 'Lyn::Permissions' }
sub Admin ()       { 'Lyn::Admin' }

sub is_allowed ($key, @rest) {
    return Lyn::Permissions::allowed($key, @rest);
}

sub isAllowed ($key, @rest) {
    return Lyn::Permissions::allowed($key, @rest);
}

sub env ($key, $default = undef)            { Lyn::Env->get($key, $default) }
sub dispatch_job ($name, $p = {}, %opts)    { Lyn::Queue->dispatch($name, $p, %opts) }
sub job_progress ($id)                      { Lyn::Queue->progress($id) }
sub emit_event ($name, $payload = {})       { Lyn::Events->emit($name, $payload) }

# Trusted HTML as it is, except for the markers the browser finds islands, their elements and their text by:
# sanitizers keep data-* attributes, so HTML somebody wrote could otherwise put a component or one of the page's
# handlers where they like. No element holds only this HTML, so it can't be marked as html={...} content is
# (data-pe-html). `&#45;` reads as `-` in text and in attribute values, but not in an attribute's name.
# Markup of the page itself (a component's, a page's children) is a RawHtml already and keeps its markers.
sub raw_html ($html = '') {
    return $html if blessed($html) && $html->isa('Lyn::Runtime::RawHtml');
    my $s = defined($html) ? "$html" : '';
    $s =~ s/(data-pe)-/$1&#45;/gi;
    $s =~ s{<(!(?:--)?(?=/?pe:)|/(?=/pe:))}{<$1 }g;
    return Lyn::Runtime::RawHtml->new($s);
}

# The CSRF token of this request (Lyn::Auth->csrf_middleware), '' without the middleware. A server-rendered
# <form method="post"> sends it as `_token`: write {csrf_field()} inside the form.
sub csrf_token () {
    my $ctx = Lyn::Runtime::ComponentContext->current;
    my $req = $ctx ? $ctx->request : undef;
    return ref($req) ? ($req->{lyn_csrf_token} // '') : '';
}

sub csrf_field () {
    my $tok = csrf_token();
    return Lyn::Runtime::RawHtml->new(length($tok) ? '<input type="hidden" name="_token" value="' . _lyn_esc($tok) . '">' : '');
}

# Markup the compiler wrote
sub _lyn_html ($html = '') {
    return Lyn::Runtime::RawHtml->new($html);
}

sub z_index ($layer = 'base', $offset = 0) {
    return Lyn::Runtime::ZIndex->layer($layer, $offset);
}

sub z_index_next ($layer = 'modal') {
    return Lyn::Runtime::ZIndex->next_for($layer);
}

sub z_index_release ($layer = 'modal', $val = 0) {
    return Lyn::Runtime::ZIndex->release($layer, $val);
}

sub live_notify ($channel, $payload = undef) {
    my $ctx = Lyn::Runtime::ComponentContext->current;
    my $hub = $ctx ? $ctx->live_hub : Lyn::Runtime::LiveHub->global;
    return $hub->notify($channel, $payload);
}

sub navigate ($url, %opts) {
    # During SSR, navigate() acts as a no-op unless redirect is requested
    return $url;
}

sub trim ($s = '') {
    return '' unless defined $s;
    my $t = "$s";
    $t =~ s/\A\s+//;
    $t =~ s/\s+\z//;    # (as one `^\s+|\s+$` the time grows with the square of a run of spaces inside the text)
    return $t;
}

sub min (@vals) {
    my @list = (@vals == 1 && ref($vals[0]) eq 'ARRAY') ? @{ $vals[0] } : @vals;
    return undef unless @list;
    my $m = $list[0];
    for my $v (@list[1..$#list]) { $m = $v if $v < $m; }
    return $m;
}

sub max (@vals) {
    my @list = (@vals == 1 && ref($vals[0]) eq 'ARRAY') ? @{ $vals[0] } : @vals;
    return undef unless @list;
    my $m = $list[0];
    for my $v (@list[1..$#list]) { $m = $v if $v > $m; }
    return $m;
}

sub sum (@vals) {
    my @list = (@vals == 1 && ref($vals[0]) eq 'ARRAY') ? @{ $vals[0] } : @vals;
    my $acc = 0;
    $acc += ($_ // 0) for @list;
    return $acc;
}

# `slice($arrayref, $offset, $length)` returns a new arrayref (like JavaScript's / PHP's array slice; a negative offset
# counts from the end, a missing length takes the rest). Available in the browser too, e.g. for paging a list.
sub slice ($arr, $offset = 0, $len = undef) {
    return [] unless ref($arr) eq 'ARRAY';
    my $n     = scalar(@$arr);
    my $start = int($offset // 0);
    $start = $n + $start if $start < 0;
    $start = 0 if $start < 0;
    return [] if $start >= $n;
    my $end = !defined($len) ? $n : int($len) < 0 ? $n + int($len) : $start + int($len);
    $end = $n if $end > $n;
    return [] if $end <= $start;
    return [ @{$arr}[ $start .. $end - 1 ] ];
}

# (`\d+(?:\.\d*)?`, not `\d+\.?\d*`, which tries every way to split a long run of digits before it gives up)
my $NUM_RE = qr/\A\s*-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*\z/;

# `sort_by($rows, $key, $dir)` returns a new arrayref of hashrefs ordered by `$key` ('asc' or 'desc'). Numbers compare
# numerically, everything else as case-insensitive strings; the sort is stable. The browser runtime has the same helper
# (runtime/perl.js), so server-rendered and client-updated orderings agree.
sub sort_by ($rows, $key = '', $dir = 'asc') {
    return [] unless ref($rows) eq 'ARRAY';
    return [@$rows] if !defined($key) || $key eq '';
    my $sign = lc($dir // '') eq 'desc' ? -1 : 1;
    my $val  = sub ($r) { ref($r) eq 'HASH' ? $r->{$key} : undef };
    return [ sort {
        my ($x, $y) = ($val->($a), $val->($b));
        my $c = (defined($x) && defined($y) && !ref($x) && !ref($y) && $x =~ $NUM_RE && $y =~ $NUM_RE)
            ? ($x <=> $y)
            : (lc($x // '') cmp lc($y // ''));
        $sign * $c;
    } @$rows ];
}

my %KNOWN_RULE = map { $_ => 1 } qw(required nullable email int integer numeric bool boolean);
my $NUM_VAL_RE  = qr/\A\s*-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\s*\z/;

sub validate ($data, $rules) {
    my %errors;
    my %clean;
    $data = {} unless ref($data) eq 'HASH';

    for my $field (keys %$rules) {
        my $raw_rule = $rules->{$field};
        my @checks   = grep { defined && length } ref($raw_rule) eq 'ARRAY' ? @$raw_rule : split(/\|/, $raw_rule // '');
        # A misspelt rule must fail loudly, never pass silently
        for my $chk (@checks) {
            die "validate(): unknown rule '$chk' for field '$field'\n"
                unless $KNOWN_RULE{$chk} || $chk =~ /\A(?:min|max):-?\d+(?:\.\d+)?\z/ || $chk =~ /\Ain:.+\z/s;
        }
        # With int/numeric, min:/max: bound the number itself; otherwise they bound the string length
        my $is_num   = grep { /\A(?:int|integer|numeric)\z/ } @checks;
        my $val      = $data->{$field};
        my $present  = defined($val) && "$val" ne '';

        for my $chk (@checks) {
            if ($chk eq 'required' && !$present) {
                $errors{$field} = "$field is required";
                last;
            }
            next unless $present;
            if ($chk =~ /\A(min|max):(-?\d+(?:\.\d+)?)\z/) {
                my ($kind, $n) = ($1, $2);
                if ($is_num) {
                    next unless !ref($val) && "$val" =~ $NUM_VAL_RE;   # the int/numeric rule reports it
                    if ($kind eq 'min' ? $val < $n : $val > $n) {
                        $errors{$field} = "$field must be " . ($kind eq 'min' ? 'at least' : 'at most') . " $n";
                        last;
                    }
                } elsif ($kind eq 'min' ? length("$val") < $n : length("$val") > $n) {
                    $errors{$field} = "$field must be " . ($kind eq 'min' ? 'at least' : 'at most') . " $n characters";
                    last;
                }
            } elsif ($chk eq 'email' && !("$val" =~ /\A[^@\s]+\@([^@\s]+)\z/ && $1 =~ /.\../s)) {
                $errors{$field} = "$field must be a valid email";
                last;
            } elsif (($chk eq 'int' || $chk eq 'integer') && "$val" !~ /\A-?\d+\z/) {
                $errors{$field} = "$field must be an integer";
                last;
            } elsif ($chk eq 'numeric' && "$val" !~ $NUM_VAL_RE) {
                $errors{$field} = "$field must be a number";
                last;
            } elsif (($chk eq 'bool' || $chk eq 'boolean') && "$val" !~ /\A(?:0|1|true|false|on|off|yes|no)\z/i) {
                $errors{$field} = "$field must be true or false";
                last;
            } elsif ($chk =~ /\Ain:(.+)\z/s) {
                my %ok = map { $_ => 1 } split(/,/, $1);
                unless ($ok{"$val"}) {
                    $errors{$field} = "$field must be one of: $1";
                    last;
                }
            }
        }
        $clean{$field} = $val if exists $data->{$field};
    }

    if (%errors) {
        # A readable message for `$@` in the browser: "Name is required. First name must be at least 2 characters."
        my $message = join(' ', map {
            my ($field, $m) = ($_, $errors{$_});
            (my $label = $field) =~ tr/_/ /;
            substr($m, 0, length($field)) = $label if index($m, $field) == 0;
            ucfirst($m) . '.';
        } sort keys %errors);
        die Lyn::ValidationError->new($message, errors => \%errors);
    }
    return \%clean;
}

# Whether the visitor passes the `auth(...)` of a component inside a page
sub _lyn_authorized ($ability) {
    my $ctx  = Lyn::Runtime::ComponentContext->current;
    my $user = ($ctx ? $ctx->user : undef) // Lyn::Auth->user;
    my $proj = $Lyn::Project::ACTIVE_PROJECT;
    my $reg  = $proj ? $proj->server_registry : Lyn::Runtime::ServerRegistry->new;
    return eval { $reg->authorize({ ability => $ability }, $user, $ctx ? $ctx->request : undef); 1 } ? 1 : 0;
}

# Lyn::Compiler::Analyzer reads the annotations above a sub and takes them out of the code. One that runs was
# somewhere else (in a sub's body, say) and guards nothing: going on would serve what it was meant to protect.
sub _misplaced ($kw) {
    die "$kw(...) has no effect here: it must stand directly above the sub it is for, in a .lynp file\n";
}
sub route      (@) { _misplaced('route') }
sub auth       (@) { _misplaced('auth') }
sub rate_limit (@) { _misplaced('rate_limit') }
sub admin      (@) { _misplaced('admin') }
sub permission (@) { _misplaced('permission') }

sub _lyn_bool ($v) {
    return 0 unless defined $v;
    return 0 if ref($v) eq 'JSON::PP::Boolean' && !$v;
    return $v ? 1 : 0;
}

sub _lyn_esc ($val) {
    return '' unless defined $val;
    return $val->html if blessed($val) && $val->isa('Lyn::Runtime::RawHtml');
    if (ref($val) eq 'JSON::PP::Boolean') {
        return '';
    }
    if (ref($val) eq 'ARRAY') {
        return join('', map { _lyn_render_child($_) } @$val);
    }
    my $s = "$val";
    $s =~ s/&/&amp;/g;
    $s =~ s/</&lt;/g;
    $s =~ s/>/&gt;/g;
    $s =~ s/"/&quot;/g;
    $s =~ s/'/&#39;/g;
    return $s;
}

sub _lyn_attr ($val) {
    return '' unless defined $val;
    my $s = "$val";
    $s =~ s/&/&amp;/g;
    $s =~ s/"/&quot;/g;
    $s =~ s/</&lt;/g;
    $s =~ s/>/&gt;/g;
    return $s;
}

# URL-bearing attributes never render script-capable schemes (`javascript:`, `vbscript:`, non-image `data:`).
my %URL_ATTRS = map { $_ => 1 } qw(href src action formaction xlink:href poster cite background data codebase manifest ping);

sub _lyn_safe_url ($val) {
    my $s = "$val";
    (my $probe = lc $s) =~ s/[\x00-\x20\x7f-\xa0]+//g;
    return 'about:blank#blocked' if $probe =~ /\A(?:javascript|vbscript|livescript):/;
    return 'about:blank#blocked'
        if $probe =~ /\Adata:/ && $probe !~ m{\Adata:image/(?:png|gif|jpe?g|webp|avif|bmp|x-icon);};
    return $s;
}

# srcset is a list of "url [descriptor]" candidates: each URL gets the same scheme check. Split as browsers do: a URL
# runs to the next space (a `data:` URL has commas of its own) unless it ends in a comma.
sub _lyn_safe_srcset ($val) {
    my ($s, @out) = ("$val");
    while ($s =~ /\G[\s,]*([^\s,]\S*)/gc) {
        my $url = $1;
        my $d   = '';
        # `a.png,b.png 2x`: browsers read one URL there, people mean two. Only a data: URL keeps its commas.
        if ($url !~ /\Adata:/i && $url =~ /\A([^,]+),/) {
            pos($s) = $-[0] + pos($s) - length($url) + length($1);
            $url = $1;
        } elsif ($url =~ s/,+\z//) {
            # (no descriptor)
        } elsif ($s =~ /\G\s+([^,\s][^,]*)/gc) {
            $d = ' ' . trim($1);
        }
        push @out, _lyn_safe_url($url) . $d;
    }
    return join(', ', @out);
}

my %BOOL_ATTRS = map { $_ => 1 } qw(
    disabled checked selected readonly required multiple hidden open autofocus novalidate
);

# Puts a backslash before ; { } in a style map's property or value, and before a backslash that ends it: "red; position:
# fixed" stays one (invalid) value and adds no declaration. A string or url(...) with an escaped `;` reads the same.
# cssEscape in runtime/lyn.js writes the same text.
sub _lyn_css_escape ($css) {
    $css =~ s/(\\.?|[;{}])/length($1) == 2 ? $1 : "\\$1"/gse;
    return $css;
}

sub _lyn_render_attr ($name, $val) {
    return '' if !defined($val) || $name eq 'html' || $name eq 'permission';
    my $attr = $name eq 'className' ? 'class' : ($name eq 'htmlFor' ? 'for' : $name);
    if ($BOOL_ATTRS{ lc($attr) }) {
        return _lyn_bool($val) ? " $attr" : '';
    }
    if (ref($val) eq 'JSON::PP::Boolean') {
        return $val ? qq{ $attr="true"} : '';
    }
    if ($attr eq 'style' && ref($val) eq 'HASH') {
        my @css;
        for my $k (sort keys %$val) {
            my $v = $val->{$k};
            next if !defined($v) || (ref($v) eq 'JSON::PP::Boolean' && !$v);
            my $prop = $k;
            $prop =~ s/([A-Z])/-\L$1/g;
            push @css, _lyn_css_escape($prop) . ': ' . _lyn_css_escape("$v");
        }
        return @css ? ' style="' . _lyn_attr(join('; ', @css)) . '"' : '';
    }
    return '' unless $attr =~ /\A[A-Za-z_:][-A-Za-z0-9_:.]*\z/;
    # Inline event handlers and srcdoc run or render markup: never bound from data (`onClick={sub {...}}`
    # handlers are compiled separately and never reach here)
    return '' if $attr =~ /\Aon/i || lc($attr) eq 'srcdoc';
    if (lc($attr) eq 'srcset' || lc($attr) eq 'imagesrcset') {
        return qq{ $attr="} . _lyn_attr(_lyn_safe_srcset($val)) . '"';
    }
    return qq{ $attr="} . _lyn_attr($URL_ATTRS{ lc($attr) } ? _lyn_safe_url($val) : $val) . '"';
}

# The value of a <textarea>, as its text. Browsers leave out a line break right after the tag, so one that the value
# starts with is written twice.
sub _lyn_textarea_text ($val) {
    return '' if !defined($val) || (ref($val) eq 'JSON::PP::Boolean' && !$val);
    my $s = "$val";
    return ($s =~ /\A[\r\n]/ ? "\n" : '') . _lyn_esc($s);
}

# The options of a <select value={...}>: the one with that value gets `selected` (of a list of values, each), and no
# other has it. An option without a value attribute has its text as its value.
sub _lyn_select_options ($val, $html) {
    my $many   = ref($val) eq 'ARRAY';
    my %wanted = map { (ref($_) eq 'JSON::PP::Boolean' ? ($_ ? '1' : '') : $_ // '') => 1 } $many ? @$val : $val;
    my $found  = 0;
    return "$html" =~ s{<option((?:[^>"]|"[^"]*")*)>(.*?)(?=</option>)}{
        my ($all, $text, $attrs, $value) = ($1, $2, '');
        while ($all =~ /\s+([^\s="]+)(?:="([^"]*)")?/g) {
            my ($name, $is, $attr) = (lc $1, $2, $&);
            next if $name eq 'selected';
            $attrs .= $attr;
            $value = _lyn_unescape($is // '') if $name eq 'value';
        }
        $value //= trim(_lyn_unescape($text =~ s/<[^>]*>//gr) =~ s/[ \t\r\n\f]+/ /gr);
        $attrs .= ' selected' if $wanted{$value} && ($many || !$found++);
        "<option$attrs>$text";
    }gesir;
}

# The text that escaped HTML stands for
sub _lyn_unescape ($html) {
    my %named = (amp => '&', lt => '<', gt => '>', quot => '"', apos => "'", nbsp => "\x{A0}");
    return $html =~ s{&(?:#([0-9]{1,7})|#x([0-9a-f]{1,6})|([a-z]+));}{defined $1 ? chr $1 : defined $2 ? chr hex $2 : $named{ lc $3 } // $&}gier;
}

# The text of a <script> or <style> element: not escaped (entities aren't read there), but it can't end the element
# or open a comment: "</" is written "<\/" (the same character in JS, JSON and CSS strings) and "<!--" "<\!--"
sub _lyn_raw_text ($val) {
    return '' unless defined $val;
    return join('', map { _lyn_raw_text($_) } @$val) if ref($val) eq 'ARRAY';
    return '' if ref($val) eq 'JSON::PP::Boolean';
    my $s = blessed($val) && $val->isa('Lyn::Runtime::RawHtml') ? $val->html : "$val";
    $s =~ s{</}{<\\/}g;
    $s =~ s{<!--}{<\\!--}g;
    return $s;
}

sub _lyn_render_child (@vals) {
    return '' unless @vals;
    if (@vals > 1) {
        return join('', map { _lyn_render_child($_) } @vals);
    }
    my $val = $vals[0];
    return '' unless defined $val;
    return $val->html if blessed($val) && $val->isa('Lyn::Runtime::RawHtml');
    return '' if ref($val) eq 'JSON::PP::Boolean';
    if (ref($val) eq 'ARRAY') {
        return join('', map { _lyn_render_child($_) } @$val);
    }
    return _lyn_esc($val);
}

1;
