package Lyn::Cli::NewApp;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# What `lynp new` writes: a small app in the layout every Lyn port uses (docs/project-structure.md)
use Cwd ();
use Encode ();
use Fcntl ();
use File::Basename ();
use File::Path ();
use File::Spec;
use Lyn::SourceFile;

# The standard folders. An empty one gets a .gitkeep, so that git has it too.
my @FOLDERS = ('app', 'ui/pages', 'ui/components', 'public', 'database/migrations');

# Writes the app into $dir and returns { root, name, created => [...], kept => [...] } (paths in the app). A file that
# is there already stays as it is.
sub create ($class, $dir, $ext = Lyn::SourceFile->default_extension) {
    die "Unknown extension '$ext': Lyn's source files end in " . join(' or ', map { ".$_" } Lyn::SourceFile->extensions) . "\n"
        unless Lyn::SourceFile->is_extension($ext);
    my $root = File::Spec->canonpath(File::Spec->rel2abs($dir));
    die "'$dir' is a file, not a folder\n" if -e $root && !-d _;
    my $name  = $class->app_name($root);
    my %files = $class->files($name, $ext);
    my $in    = sub ($path) { File::Spec->catfile($root, split m{/}, $path) };

    my (@created, @kept);
    for my $path (map { $in->($_) } @FOLDERS) {
        File::Path::make_path($path, { error => \my $errors });
        die "Can't make the folder $path: " . (values %{ $errors->[0] })[0] . "\n" if @$errors;
    }
    for my $path (sort keys %files) {
        # (a page that is there with the other extension is the same page)
        my @names = Lyn::SourceFile->is($path) ? map { Lyn::SourceFile->without_extension($path) . ".$_" } Lyn::SourceFile->extensions : $path;
        my $file  = $in->($path);
        if (my ($there) = grep { -e $in->($_) || -l $in->($_) } @names) {
            push @kept, $there;
            next;
        }
        # (.env has the app's key: for this user only)
        sysopen my $fh, $file, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL(), $path eq '.env' ? 0600 : 0666
            or die "Can't write $file: $!\n";
        binmode $fh, ':raw';
        print {$fh} Encode::encode('UTF-8', $files{$path}) and close $fh or die "Can't write $file: $!\n";
        push @created, $path;
    }
    for my $folder (@FOLDERS) {
        opendir my $dh, $in->($folder) or next;
        next if grep { !/\A\.\.?\z/ } readdir $dh;
        open my $fh, '>', $in->("$folder/.gitkeep") or die "Can't write " . $in->("$folder/.gitkeep") . ": $!\n";
        push @created, "$folder/.gitkeep";
    }
    return { root => $root, name => $name, created => \@created, kept => \@kept };
}

# The app's name from its folder: "my-shop" is "My Shop"
sub app_name ($class, $root) {
    my $folder = File::Basename::basename(Cwd::realpath($root) // $root);
    my $text   = eval { Encode::decode('UTF-8', $folder, Encode::FB_CROAK) } // $folder;
    my @words  = grep { length } split /[^\p{L}\p{M}\p{N}]+/, $text;
    return @words ? join(' ', map { ucfirst } @words) : 'Lyn App';
}

# Every file of the app: path => text
sub files ($class, $name, $ext = Lyn::SourceFile->default_extension) {
    require Lyn::Auth;
    my $key = unpack 'H*', Lyn::Auth::_random_bytes(32);
    (my $lyn_json = <<'JSON') =~ s/__(NAME|EXT)__/$1 eq 'NAME' ? $name : $ext/ge;
{
    "name": "__NAME__",
    "pages": "ui/pages",
    "components": "ui/components",
    "extension": "__EXT__",
    "public": "public",
    "cache": ".lyn-cache",
    "navigation": "spa",
    "bootstrap": "app/boot.pl",
    "database": "database/app.sqlite",
    "migrations": "database/migrations",
    "port": 8080
}
JSON
    (my $layout = <<'LYNP') =~ s/__NAME__/$name/;
# Wraps every page. With "navigation": "spa" it stays while the page inside it changes.
sub Layout($children = '') {
    return (
        <html lang="en">
        <head>
            <meta charset="utf-8" />
            <meta name="viewport" content="width=device-width, initial-scale=1" />
            <title>__NAME__</title>
            <link rel="stylesheet" href="/style.css" />
        </head>
        <body>
            <main>{$children}</main>
        </body>
        </html>
    );
}
LYNP

    return (
        'lyn.json' => $lyn_json,

        '.env' => <<"ENV",
APP_NAME='$name'
# "production" on a server: no hot reload, no Lyn Studio, no error details
APP_ENV=development
# Signs sessions. A server needs a key of its own: openssl rand -hex 32
APP_KEY=$key

# The database is the SQLite file that lyn.json names. For another one, install DBI and its driver, and set:
# DB_DSN=dbi:Pg:dbname=app;host=127.0.0.1
# DB_USER=app
# DB_PASSWORD=
ENV

        '.gitignore' => <<'GITIGNORE',
.env
.lyn-cache/
database/*.sqlite
database/*.sqlite-*
storage/
local/
GITIGNORE

        'app.psgi' => <<'PSGI',
# The app: `lynp serve` runs this file, as plackup, Starman or any PSGI server does. Middleware goes here.
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';
use Cwd qw(abs_path);
use File::Basename qw(dirname);
use Lyn::Http::App;

my $app = Lyn::Http::App->from_dir(dirname(abs_path(__FILE__)));

# $app->use(Lyn::Auth->session_middleware(...));
# $app->use(sub ($req, $next) { my $res = $next->($req); $res->set_header('X-Frame-Options', 'DENY'); $res });

$app->to_psgi;
PSGI

        'app/boot.pl' => <<'PERL',
# Runs once when the app starts, before any page: settings from .env, the key that signs sessions, the database.
# Jobs, schedules, gates and the Admin Console's tabs go here too. Your modules live in this folder: app/Shop/Cart.pm
# is `use Shop::Cart;`.
use v5.34;
use strict;
use warnings;
use File::Basename qw(dirname);
use Lyn::Auth;
use Lyn::Db;
use Lyn::Env;

Lyn::Env->load(dirname(dirname(__FILE__)) . '/.env');

if (my $key = Lyn::Env->get('APP_KEY')) {
    Lyn::Auth->secret($key);
}

# Without DB_DSN, Db uses the SQLite file that lyn.json names ("database"), opened on the first query
if (my $dsn = Lyn::Env->get('DB_DSN')) {
    require DBI;
    Lyn::Db->register(sub {
        Lyn::Db->connect(':dbi:', dbh => DBI->connect(
            $dsn, Lyn::Env->get('DB_USER'), Lyn::Env->get('DB_PASSWORD'), { RaiseError => 1, AutoCommit => 1 },
        ));
    });
}

1;
PERL

        'public/style.css' => <<'CSS',
body { font-family: system-ui, sans-serif; margin: 0; background: #0f172a; color: #e2e8f0; }
main { max-width: 720px; margin: 48px auto; padding: 0 20px; }
.card { background: #1e293b; border: 1px solid #334155; border-radius: 10px; padding: 20px; }
button { background: #6366f1; color: #fff; border: 0; border-radius: 6px; padding: 8px 14px; cursor: pointer; font-weight: 600; }
a { color: #93c5fd; }
CSS

        "ui/pages/layout.$ext" => $layout,

        "ui/pages/index.$ext" => <<'LYNP',
sub Home() {
    return (
        <section class="card">
            <h1>Hello from Lyn Perl</h1>
            <Counter start={1} />
            <p><a href="/_lyn/studio" data-reload>Open Lyn Studio &rarr;</a></p>
        </section>
    );
}
LYNP

        "ui/components/Counter.$ext" => <<'LYNP',
# Runs on the server: the browser calls it like any function
sub double_on_server($n) {
    return $n * 2;
}

sub Counter($start = 0) {
    my $count = state($start);

    return (
        <div>
            <p>Count: <strong>{$count}</strong></p>
            <button onClick={sub { $count++; }}>+1 (Client)</button>
            {" "}
            <button onClick={sub { $count = double_on_server($count); }}>x2 (Perl RPC)</button>
        </div>
    );
}
LYNP
    );
}

1;
