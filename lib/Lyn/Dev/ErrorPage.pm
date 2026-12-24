package Lyn::Dev::ErrorPage;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# What an error tells beyond "something went wrong" (its message, class, file, line and code) goes only to a visitor at
# the developer's own computer: `lynp serve --host 0.0.0.0` and tunnels let others in too. They get a plain answer, as in
# production, and the terminal has the details. Passwords are masked for everybody.
use Scalar::Util qw(blessed);
use Lyn::Dev::Mask;
use Lyn::Env;
use Lyn::Errors ();
use Lyn::Http::LocalVisitor;
use Lyn::Text;

use constant AROUND => 8;    # lines of code before and after the one that failed

# Whether this visitor may read what an error says: in development, on this computer. (Studio's guard doesn't count: it
# lets somebody into Studio.)
sub is_allowed ($class, $config, $req) {
    return $config->dev && !Lyn::Env->is_production && Lyn::Http::LocalVisitor->is_local($req) ? 1 : 0;
}

# An error in the terminal, or the server's log: one line
sub log ($class, $what, $err) {
    warn "[lyn] $what: " . Lyn::Text->bytes(Lyn::Errors::log_line(Lyn::Dev::Mask->secrets(_text($err)))) . "\n";
    return;
}

sub _text ($err) { return blessed($err) && $err->can('message') ? $err->message : "$err" }

# For the developer, as fields of a JSON answer: { error, exception, file, line }
sub details ($class, $err, $config) {
    my ($file, $line) = _place($err, $config->root);
    return {
        error     => Lyn::Dev::Mask->secrets(_text($err)) =~ s/\s+\z//r,
        exception => blessed($err) // 'die',
        (defined $file ? (file => _shown($file, $config->root), line => $line) : ()),
    };
}

# For the developer, as a page. (Hot reload shows the text of its first <pre> over an open page.)
sub html ($class, $err, $config) {
    my $is   = $class->details($err, $config);
    my $kind = $is->{exception} eq 'die' ? '' : "$is->{exception}\n\n";
    my ($file, $line) = _place($err, $config->root);
    my $code = defined $file ? _code($file, $line) : '';
    my $style = 'background:#111;padding:16px;border-radius:6px;overflow:auto';
    return _page("<h1>500 Error</h1>\n<pre style=\"$style;white-space:pre-wrap\">" . _esc($kind . $is->{error}) . '</pre>'
        . (length $code ? "\n<p>" . _esc("$is->{file}:$line") . "</p>\n<pre style=\"$style\">$code</pre>" : ''));
}

# For everybody else
sub plain ($class) {
    return _page("<h1>Something went wrong</h1>\n<p>The details are in the terminal of the development server, and in a browser on the developer's own computer.</p>");
}

sub _page ($body) {
    return "<!doctype html>\n<html lang=\"en\">\n<head><meta charset=\"utf-8\"><title>Lyn error</title></head>\n"
        . "<body style=\"font-family:system-ui;padding:32px;background:#1e1e1e;color:#f4f4f4\">\n$body\n</body>\n</html>\n";
}

sub _esc ($text) {
    my %name = ('&' => '&amp;', '<' => '&lt;', '>' => '&gt;', '"' => '&quot;', "'" => '&#39;');
    return $text =~ s/([&<>"'])/$name{$1}/gr;
}

# The file and line of the app's own code that an error names, or nothing. (The code that Lyn generates carries the names
# and lines of the source file.)
sub _place ($err, $root) {
    my $in_app = sub ($file) { index(_real($file), _real($root) . '/') == 0 && -f $file };
    return ($err->file, 0 + $err->line) if blessed($err) && $err->can('file') && $err->can('line') && $in_app->($err->file);
    my $text = _text($err);
    while ($text =~ / at (?=\S)([^\n]{1,1000}?) line ([0-9]{1,9})\b/g) {
        my ($file, $line) = ($1, 0 + $2);
        return ($file, $line) if $in_app->($file);
    }
    return;
}

sub _real ($path) { require Cwd; return Cwd::realpath($path) // $path }

sub _shown ($file, $root) {
    my ($real, $base) = (_real($file), _real($root) . '/');
    return Lyn::Text->chars(index($real, $base) == 0 ? substr($real, length $base) : $file);
}

# The lines around one, as HTML
sub _code ($file, $line) {
    open my $fh, '<:raw', $file or return '';
    my @out;
    while (my $text = <$fh>) {
        next if $. < $line - AROUND;
        last if $. > $line + AROUND;
        my $row = sprintf '%5d  %s', $., Lyn::Text->chars($text =~ s/\r?\n\z//r);
        push @out, $. == $line ? '<b style="background:#5b1a24">' . _esc($row) . '</b>' : _esc($row);
    }
    return join "\n", @out;
}

1;
