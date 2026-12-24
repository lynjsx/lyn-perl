package Lyn::Cli::NewApp;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

# What `lynp new` writes: an app in the layout every Lyn port uses (docs/project-structure.md). The starters:
#   default  a first page, sign-up, sign-in and a dashboard
#   minimal  a first page
#   api      JSON endpoints and no pages
#   saas     the default one, with projects that belong to who made them, and settings
use Cwd ();
use Encode ();
use Fcntl ();
use File::Basename ();
use File::Path ();
use File::Spec;
use Lyn::Db::NewMigration;
use Lyn::SourceFile;

our @PRESETS = qw(default minimal api saas);

# The standard folders. An empty one gets a .gitkeep, so that git has it too.
my @FOLDERS = ('app', 'ui/pages', 'ui/components', 'public', 'database/migrations');

# Writes the app into $dir and returns { root, name, preset, created => [...], migrates } (created: paths in the app;
# migrates: whether it has a migration to run). A folder with files in it is refused; an empty one, or one with nothing but
# .git, is fine. %opts: preset, extension
sub create ($class, $dir, %opts) {
    my $ext    = $opts{extension} // Lyn::SourceFile->default_extension;
    my $preset = $opts{preset} // 'default';
    die "Unknown starter '" . ($preset =~ s/[^\w-]/?/gr) . "'. There are " . join(', ', @PRESETS) . "\n" unless grep { $_ eq $preset } @PRESETS;
    die "Unknown extension '$ext': Lyn's source files end in " . join(' or ', map { ".$_" } Lyn::SourceFile->extensions) . "\n"
        unless Lyn::SourceFile->is_extension($ext);
    my $root = File::Spec->canonpath(File::Spec->rel2abs($dir));
    die "'$dir' is a file, not a folder\n" if -e $root && !-d _;
    if (opendir my $dh, $root) {
        my ($first) = sort grep { !/\A(?:\.\.?|\.git|\.DS_Store)\z/ } readdir $dh;
        die "'$dir' holds files already ($first): lynp new needs a new or empty folder\n" if defined $first;
    }
    my $name  = $class->app_name($root);
    my %files = $class->files($name, $ext, $preset);
    my @folders = grep { $preset ne 'api' || !/\Aui|public/ } @FOLDERS;
    my $in    = sub ($path) { File::Spec->catfile($root, split m{/}, $path) };

    my @created;
    for my $path (map { $in->($_) } @folders, map { File::Basename::dirname($_) } sort keys %files) {
        File::Path::make_path($path, { error => \my $errors });
        die "Can't make the folder $path: " . (values %{ $errors->[0] })[0] . "\n" if @$errors;
    }
    for my $path (sort keys %files) {
        my $file = $in->($path);
        # (.env has the app's key: for this user only)
        sysopen my $fh, $file, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL(), $path eq '.env' ? 0600 : 0666
            or die "Can't write $file: $!\n";
        binmode $fh, ':raw';
        print {$fh} Encode::encode('UTF-8', $files{$path}) and close $fh or die "Can't write $file: $!\n";
        push @created, $path;
    }
    for my $folder (@folders) {
        opendir my $dh, $in->($folder) or next;
        next if grep { !/\A\.\.?\z/ } readdir $dh;
        open my $fh, '>', $in->("$folder/.gitkeep") or die "Can't write " . $in->("$folder/.gitkeep") . ": $!\n";
        push @created, "$folder/.gitkeep";
    }
    return { root => $root, name => $name, preset => $preset, created => \@created, migrates => (grep { m{\Adatabase/migrations/.*\.pl\z} } @created) ? 1 : 0 };
}

my $SESSIONS = <<'PSGI';
use Lyn::Auth;
$app->use(Lyn::Auth->session_middleware);
# The session has the account's id: its row is read again for each request, so that a new role, or an account that is gone,
# counts at once
$app->use(sub ($req, $next) {
    $req->user(Lyn::Auth->find_account(id => $req->user->{id})) if $req->user;
    return $next->($req);
});
PSGI

# The pages of the default starter (and of saas) for accounts
my %ACCOUNT = (
    register => <<'LYNP',
# Sign-up. The password is hashed before anything is looked up: the answer takes as long for an address that has an account.
route('/register', methods => ['POST']);
rate_limit(max => 10, per => 60);
sub register_post($req) {
    my $back = sub ($why) { return Lyn::Http::Response->redirect("/register?error=$why") };
    my $clean = eval {
        validate({ name => trim($req->param('name') // ''), email => lc(trim($req->param('email') // '')), password => $req->param('password') },
            { name => 'required|max:100', email => 'required|email|max:255', password => 'required|min:8|max:200' });
    } or return $back->('invalid');
    my $hash = Auth->hash_password($clean->{password});
    my $id = eval {
        Db->table('users')->where('email', $clean->{email})->first ? undef
            : Db->table('users')->insert({ name => $clean->{name}, email => $clean->{email}, password => $hash });
    };
    my $failed = $@;
    # (a second request for the same address, at the same time, meets the table's unique index)
    die $failed if $failed && $failed !~ /unique|duplicate/i;
    return $back->('taken') unless $id;
    return Auth->sign_in(Lyn::Http::Response->redirect('/dashboard'), { id => $id });
}

sub Register($error = '') {
    Page->title('Sign up');
    my %says = (
        invalid => 'Please give your name, an e-mail address, and a password of 8 characters or more.',
        taken   => 'There is an account with this e-mail address already.',
    );
    my $problem = $says{$error};

    return (
        <section class="card">
            <h1>Sign up</h1>
            {$problem ? <p class="error" role="alert">{$problem}</p> : ''}
            <form method="post" action="/register">
                <label>Name <input name="name" required maxlength="100" autocomplete="name" /></label>
                <label>E-mail <input name="email" type="email" required autocomplete="email" /></label>
                <label>Password, 8 characters or more <input name="password" type="password" required minlength="8" autocomplete="new-password" /></label>
                <button>Sign up</button>
            </form>
            <p>You have an account? <a href="/login">Sign in</a></p>
        </section>
    );
}
LYNP
    login => <<'LYNP',
# Sign-in and sign-out. attempt() takes as long for an unknown address as for a wrong password.
route('/login', methods => ['POST']);
rate_limit(max => 10, per => 60);
sub login_post($req) {
    my $next = $req->param('next') // '';
    $next = '/dashboard' unless $next =~ m{\A/(?:[A-Za-z0-9_~%.?=&-][^\\\s]*)?\z};    # (a page of this app, never another site)
    my $user = Auth->attempt(lc(trim($req->param('email') // '')), $req->param('password'))
        or return Lyn::Http::Response->redirect('/login?failed=1');
    return Auth->sign_in(Lyn::Http::Response->redirect($next), $user);
}

route('/logout', methods => ['POST']);
sub logout_post($req) {
    return Auth->sign_out($req, Lyn::Http::Response->redirect('/'));
}

sub Login($failed = '', $next = '') {
    Page->title('Sign in');

    return (
        <section class="card">
            <h1>Sign in</h1>
            {$failed ? <p class="error" role="alert">Wrong e-mail address or password.</p> : ''}
            <form method="post" action="/login">
                <input type="hidden" name="next" value={$next} />
                <label>E-mail <input name="email" type="email" required autocomplete="email" /></label>
                <label>Password <input name="password" type="password" required autocomplete="current-password" /></label>
                <button>Sign in</button>
            </form>
            <p>New here? <a href="/register">Sign up</a></p>
        </section>
    );
}
LYNP
    dashboard => <<'LYNP',
# For who is signed in: anybody else is sent to /login
auth();
sub Dashboard() {
    my $user = Auth->user;
    Page->title('Dashboard');

    return (
        <section class="card">
            <h1>Hello, {$user->{name}}</h1>
            <p>You are signed in as {$user->{email}}, with the role {$user->{role}}.</p>
            <form method="post" action="/logout"><button>Sign out</button></form>
        </section>
    );
}
LYNP
);

# What the saas starter has besides
my %SAAS = (
    projects => <<'LYNP',
# Projects, each of the person who made it. auth() is above the page and above each function that the browser can call, and
# every query asks for this person's rows only.
auth();
sub my_projects() {
    return Db->table('projects')->select('id', 'name', 'plan')->where('user_id', Auth->user->{id})->order_by('id', 'DESC')->get;
}

auth();
rate_limit(max => 60, per => 60);
sub add_project($name = '', $plan = '') {
    my $clean = validate({ name => trim("$name"), plan => $plan }, { name => 'required|max:100', plan => 'required|in:free,pro' });
    Db->table('projects')->insert({ %{$clean}, user_id => Auth->user->{id} });
    return my_projects();
}

auth();
rate_limit(max => 60, per => 60);
sub delete_project($id = 0) {
    Db->table('projects')->where('id', "$id")->where('user_id', Auth->user->{id})->delete_count;
    return my_projects();
}

auth();
sub Projects() {
    my $projects = state(my_projects());
    my $name     = state('');
    my $plan     = state('free');
    my $error    = state('');
    Page->title('Projects');

    return (
        <section class="card">
            <h1>Your projects</h1>
            {length($error) ? <p class="error" role="alert">{$error}</p> : ''}
            <label>Name <input value={$name} maxlength="100" onInput={sub ($e) { $name = $e->target->value; }} /></label>
            <label>Plan <select onChange={sub ($e) { $plan = $e->target->value; }}>
                <option value="free" selected={$plan eq 'free'}>Free</option>
                <option value="pro" selected={$plan eq 'pro'}>Pro</option>
            </select></label>
            <button onClick={sub {
                $error = '';
                eval { $projects = add_project($name, $plan); $name = ''; };
                if ($@) { $error = $@; }
            }}>Add project</button>
            <ul>
                {map {
                    my $p = $_;
                    <li key={$p->{id}}>{$p->{name}} ({$p->{plan}}) <button onClick={sub { $projects = delete_project($p->{id}); }}>Delete</button></li>
                } @{$projects}}
            </ul>
        </section>
    );
}
LYNP
    settings => <<'LYNP',
auth();
rate_limit(max => 20, per => 60);
sub save_name($name = '') {
    my $clean = validate({ name => trim("$name") }, { name => 'required|max:100' });
    Db->table('users')->where('id', Auth->user->{id})->update({ name => $clean->{name} });
    return $clean->{name};
}

auth();
sub Settings() {
    my $name = state(Auth->user->{name});
    my $said = state('');
    Page->title('Settings');

    return (
        <section class="card">
            <h1>Settings</h1>
            <label>Your name <input value={$name} maxlength="100" onInput={sub ($e) { $name = $e->target->value; }} /></label>
            <button onClick={sub {
                eval { $name = save_name($name); $said = 'Saved.'; };
                if ($@) { $said = $@; }
            }}>Save</button>
            <p role="status">{$said}</p>
        </section>
    );
}
LYNP
);

my $API = <<'LYNP';
# JSON endpoints: `curl http://127.0.0.1:8080/api/items`. Anybody can call them: `auth();` above one asks for a sign-in
# (docs/auth-and-middleware.md has tokens for API clients).
route('/api/health', methods => ['GET']);
sub api_health() {
    return { ok => JSON::PP::true };
}

route('/api/items', methods => ['GET']);
sub api_items() {
    return { items => Db->table('items')->select('id', 'title')->order_by('id', 'DESC')->limit(100)->get };
}

route('/api/items', methods => ['POST']);
rate_limit(max => 60, per => 60);
sub api_add_item($req) {
    my $clean = validate($req->json // {}, { title => 'required|min:2|max:200' });
    return Lyn::Http::Response->json({ id => Db->table('items')->insert($clean), title => $clean->{title} }, status => 201);
}

route('/api/items/:id', methods => ['DELETE']);
rate_limit(max => 60, per => 60);
params(id => 'int');
sub api_delete_item($id) {
    return { deleted => Db->table('items')->where('id', $id)->delete_count };
}
LYNP

# The app's name from its folder: "my-shop" is "My Shop"
sub app_name ($class, $root) {
    my $folder = File::Basename::basename(Cwd::realpath($root) // $root);
    my $text   = eval { Encode::decode('UTF-8', $folder, Encode::FB_CROAK) } // $folder;
    my @words  = grep { length } split /[^\p{L}\p{M}\p{N}]+/, $text;
    return @words ? join(' ', map { ucfirst } @words) : 'Lyn App';
}

# Every file of the app: path => text
sub files ($class, $name, $ext = Lyn::SourceFile->default_extension, $preset = 'minimal') {
    require Lyn::Auth;
    my $key = unpack 'H*', Lyn::Auth::_random_bytes(32);
    my $signs_in = $preset eq 'default' || $preset eq 'saas';
    my $pages    = $preset eq 'api' ? 'false' : '"ui/pages"' . ($signs_in ? ",\n    \"login_path\": \"/login\"" : '');
    (my $lyn_json = <<'JSON') =~ s/__(NAME|EXT|PAGES)__/$1 eq 'NAME' ? $name : $1 eq 'EXT' ? $ext : $pages/ge;
{
    "name": "__NAME__",
    "pages": __PAGES__,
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
__NAV__            <main>{$children}</main>
        </body>
        </html>
    );
}
LYNP
    my $nav = !$signs_in ? '' : join '', "            <nav>\n                <a href=\"/\">Home</a>\n", (map { "                <a href=\"/\L$_\E\">$_</a>\n" } 'Dashboard',
        $preset eq 'saas' ? qw(Projects Settings) : ()), "            </nav>\n";
    $layout =~ s/__NAV__/$nav/;

    my %files = (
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
database/*.sqlite*
storage/
local/
dist/
build/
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

__SESSIONS__# $app->use(sub ($req, $next) { my $res = $next->($req); $res->set_header('X-Frame-Options', 'DENY'); $res });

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
nav { max-width: 720px; margin: 20px auto 0; padding: 0 20px; display: flex; gap: 16px; }
label { display: block; margin: 12px 0; }
input, select { display: block; width: 100%; box-sizing: border-box; margin-top: 4px; padding: 8px 10px; border: 1px solid #475569; border-radius: 6px; background: #0f172a; color: inherit; font: inherit; }
.error { color: #fca5a5; }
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
__LINKS__            <p><a href="/_lyn/studio" data-reload>Open Lyn Studio &rarr;</a></p>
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
    $files{'app.psgi'} =~ s/__SESSIONS__/$signs_in ? $SESSIONS : "# \$app->use(Lyn::Auth->session_middleware(...));\n"/e;
    $files{"ui/pages/index.$ext"} =~ s{__LINKS__}{$signs_in ? qq(            <p><a href="/register">Sign up</a> or <a href="/login">sign in</a></p>\n) : ''}e;
    return %files if $preset eq 'minimal';

    if ($preset eq 'api') {
        delete @files{ 'public/style.css', "ui/pages/layout.$ext", "ui/pages/index.$ext", "ui/components/Counter.$ext" };
        return (%files, _table('items', '$t->string(\'title\');'), "ui/api/items.$ext" => $API);
    }
    %files = (%files, _table('users', '$t->string(\'name\');', '$t->string(\'email\')->unique;', '$t->string(\'password\');',
        '$t->string(\'role\')->default(\'member\');'), map { ("ui/pages/$_.$ext" => $ACCOUNT{$_}) } keys %ACCOUNT);
    return %files if $preset eq 'default';
    return (%files, _table('projects', '$t->integer(\'user_id\');', '$t->string(\'name\');', '$t->string(\'plan\');'),
        map { ("ui/pages/$_.$ext" => $SAAS{$_}) } keys %SAAS);
}

# (path, text) of the migration that makes a table. Later ones sort after them: these names end in 000000 and 000001.
my %AT = (users => 0, items => 0, projects => 1);
sub _table ($table, @columns) {
    my $columns = join '', map { "            $_\n" } '$t->id;', @columns, ($table eq 'projects' ? '$t->index(\'user_id\');' : ()), '$t->timestamps;';
    my $name    = sprintf '%s_%06d_create_%s', Lyn::Db::NewMigration->day, $AT{$table}, $table;
    return ("database/migrations/$name.pl" => <<"MIGRATION");
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

return {
    up => sub (\$schema, \$db) {
        \$schema->create('$table', sub (\$t) {
$columns        });
    },
    down => sub (\$schema, \$db) {
        \$schema->drop_if_exists('$table');
    },
};
MIGRATION
}

1;
