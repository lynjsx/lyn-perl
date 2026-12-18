use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Basename qw(dirname);

use Lyn::Http::App;
use Lyn::Http::Request;
use Lyn::Compiler::FileCompiler;

# `package Shop::Ui::Pages;` at the top of a .lynp file is the file's namespace.

delete @ENV{qw(LYN_ENV APP_ENV PLACK_ENV MOJO_MODE)};
$ENV{LYN_APP_SECRET} = 'namespace-test-secret-0123456789abcdef';

sub app ($files) {
    my $dir = tempdir(CLEANUP => 1);
    for my $path (keys %$files) {
        make_path(dirname("$dir/$path"));
        open my $fh, '>:encoding(UTF-8)', "$dir/$path" or die "$path: $!";
        print $fh $files->{$path};
        close $fh;
    }
    return Lyn::Http::App->new(root => $dir, dev => 0);
}

sub error_of ($source) {
    return eval { Lyn::Compiler::FileCompiler->compile_source($source, file => 'a.lynp'); 1 } ? '' : "$@";
}

my $CARD = "sub Card(\$title) {\n    return (<b class=\"card\">{\$title}</b>);\n}\n";
my $API  = "sub save_note(\$text) {\n    return \"saved \$text\";\n}\n";
my $HOME = <<'LYN';
sub Home() {
    my $open = state(0);
    my $msg = state('');
    return (<main><Card title="Tea" /><button onClick={sub { $msg = save_note('x'); $open = 1; }}>Save</button>{$msg}{$open ? <p class="open">open</p> : ''}</main>);
}
LYN

subtest 'a page, a component and a server function, each in a file with its own package' => sub {
    my $app = app({
        'ui/pages/index.lynp'     => "# The home page\npackage Shop::Ui::Pages;\n\n$HOME",
        'ui/components/card.lynp' => "package Shop::Ui::Components;\n\n$CARD",
        'ui/api/notes.lynp'       => "package Shop::Ui::Api;\n\n$API",
    });
    my $res = $app->handle(Lyn::Http::Request->new(path => '/'));
    is($res->status, 200, 'the page renders');
    like($res->body, qr{<b class="card">Tea</b>}, 'with the component of another package');
};

subtest 'line numbers stay those of the file' => sub {
    my $bad = "sub Home() {\n    return (<p><b>x</p>);\n}\n";
    my $plain = eval { Lyn::Compiler::FileCompiler->compile_source("\n\n$bad", file => 'a.lynp'); 1 } ? undef : $@;
    my $named = eval { Lyn::Compiler::FileCompiler->compile_source("package Shop::Ui;\n\n$bad", file => 'a.lynp'); 1 } ? undef : $@;
    ok(ref $plain && ref $named, 'both are refused');
    is($named->{line}, $plain->{line}, 'on the same line');
};

subtest 'what is not a namespace is a compile error, not a page that fails later' => sub {
    like(error_of("$CARD\npackage Shop::Ui;\n"), qr/package goes first/, 'after a sub');
    like(error_of("use POSIX;\npackage Shop::Ui;\n$CARD"), qr/package goes first/, 'after another statement');
    like(error_of("auth('admin');\npackage Shop::Ui;\n$CARD"), qr/package goes first/, 'between a guard and its sub');
    like(error_of("package Shop::Ui;\npackage Shop::Api;\n$CARD"), qr/in Shop::Ui already/, 'two of them');
    like(error_of("package Shop::Ui {\n$CARD}\n"), qr/Write the namespace as package/, 'a block');
    like(error_of("package Lyn::Project;\n$CARD"), qr/give the package your own name/, "the framework's own");
    is(error_of("package Shop;\n$CARD"), '', 'one name is enough');
};

done_testing;
