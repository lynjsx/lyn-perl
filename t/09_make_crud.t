use v5.34;
use strict;
use warnings;
use utf8;
use feature "signatures";
no warnings "experimental::signatures";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Spec;

use Lyn::Db;
use Lyn::Ui::Scaffold;
use Lyn::Runtime::Helpers ();
use Lyn::Compiler::FileCompiler;
use Lyn::Testing::AppTester;
use JSON::PP ();

# The sqlite3 CLI driver talks to a child process, so run lynp as one too (not with STDOUT tied to a string)
sub run_cli (@args) {
    my $err_file = File::Temp->new;
    my $cmd = join ' ', map { quotemeta } $^X, '-Ilib', 'bin/lynp', @args;
    my $out = `$cmd 2>$err_file`;
    my $rc  = $? >> 8;
    my $err = do { local $/; open my $fh, '<', "$err_file" or die $!; <$fh> };
    return ($rc, $out, $err);
}

sub slurp ($path) {
    open my $fh, '<:encoding(UTF-8)', $path or die "$path: $!";
    local $/;
    return scalar <$fh>;
}

sub spew ($path, $content) {
    my ($v, $d) = File::Spec->splitpath($path);
    make_path($d) unless -d $d;
    open my $fh, '>:encoding(UTF-8)', $path or die $!;
    print $fh $content;
    close $fh;
}

# ---------------------------------------------------------------- --fields parsing
subtest 'parse_fields' => sub {
    my $f = Lyn::Ui::Scaffold->parse_fields(' title:string , price:float, notes:text:nullable,id:int,done:bool,title:int,bad-name!:email,weird, :int ');
    is_deeply([ map { $_->{name} } @$f ], [qw(title price notes done badname weird)], 'names kept in order; id, duplicates and blanks skipped');
    is($f->[0]{type}, 'string', 'string');
    is($f->[1]{type}, 'float',  'float');
    is($f->[2]{required}, 0,     ':nullable makes a field optional');
    is($f->[0]{required}, 1,     'fields are required by default');
    is($f->[4]{type}, 'email',   'punctuation is stripped from a name');
    is($f->[5]{type}, 'string',  'no type is string');
    ok(!eval { Lyn::Ui::Scaffold->parse_fields($_->[0]); 1 }, "refused: $_->[0]") && like($@, $_->[1], 'by name')
        for [ 'weird:blob', qr/\AUnknown field type 'blob' for weird\. There are string, .* and enum/ ],
            [ 'a:string:optional', qr/\AUnknown option 'optional' for a: only :nullable/ ], [ 'a:string:nullable:x', qr/Unknown option/ ];
    is(Lyn::Ui::Scaffold->parse_fields('created_at:string,first_name')->[0]{label}, 'First Name', 'timestamps skipped; labels are title case; type defaults to string');
    is_deeply(Lyn::Ui::Scaffold->parse_fields(''), [], 'empty spec');
};

subtest 'names and plurals' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my %cases = (Task => '/tasks', Category => '/categories', Box => '/boxes', News => '/news', BlogPost => '/blog-posts', 'App::Model::Invoice' => '/invoices');
    for my $model (sort keys %cases) {
        my $res = Lyn::Ui::Scaffold->generate_crud($model, pages_dir => $dir, fields => Lyn::Ui::Scaffold->parse_fields('name'));
        is($res->{route}, $cases{$model}, "$model -> $cases{$model}");
    }
    my $bp = Lyn::Ui::Scaffold->generate_crud('BlogPost', pages_dir => $dir, fields => Lyn::Ui::Scaffold->parse_fields('name'), overwrite => 1);
    is($bp->{table}, 'blog_posts', 'table is snake_case plural');
    my $src = slurp($bp->{path});
    like($src, qr/sub list_blog_posts\(/, 'list function');
    like($src, qr/sub save_blog_post\(/,  'save function');
    like($src, qr/sub delete_blog_post\(/, 'delete function');
    like($src, qr/sub BlogPosts\(\)/,      'page component');
    for my $bad ('Bad Name', '1Task', "Task;system('x')", 'Ta-sk', '') {
        ok(!eval { Lyn::Ui::Scaffold->generate_crud($bad, pages_dir => $dir, fields => []); 1 }, "invalid model rejected: '$bad'");
    }
};

subtest 'generated source' => sub {
    my $dir = tempdir(CLEANUP => 1);
    my $fields = Lyn::Ui::Scaffold->parse_fields('title,priority:int,done:bool,price:float,email:email:nullable,notes:text:nullable');
    my $res = Lyn::Ui::Scaffold->generate_crud('Task', pages_dir => $dir, fields => $fields);
    my $src = slurp($res->{path});
    like($src, qr/'title' => 'required',/,             'required rule');
    like($src, qr/'priority' => 'required\|int',/,      'int rule');
    like($src, qr/'done' => 'nullable\|bool',/,         'a checkbox is never required');
    like($src, qr/'price' => 'required\|numeric',/,     'float -> numeric');
    like($src, qr/'email' => 'nullable\|email',/,       'nullable email');
    like($src, qr/input => 'checkbox'/,                 'bool -> checkbox');
    like($src, qr/input => 'textarea'/,                 'text -> textarea');
    like($src, qr/input => 'number'/,                   'int -> number input');
    like($src, qr/for my \$f \('done'\)/,                'bool normalization');
    like($src, qr/for my \$f \('email', 'notes'\)/,      'empty optional fields become NULL');
    like($src, qr/ ▲/,                                    'UTF-8 written once (no double encoding)');
    unlike($src, qr/auth\(\);/,                            'no auth() unless asked');
    unlike($src, qr/__[A-Z_]+__/,                          'no placeholder left behind');
    my $c = Lyn::Compiler::FileCompiler->compile_source($src, file => $res->{path});
    ok(length $c->{perl_code}, 'compiles');

    ok(!eval { Lyn::Ui::Scaffold->generate_crud('Task', pages_dir => $dir, fields => $fields); 1 }, 'refuses to overwrite');
    like($@, qr/already exists.*--force/, 'tells you about --force');

    my $plain = Lyn::Ui::Scaffold->generate_crud('Note', pages_dir => $dir, fields => Lyn::Ui::Scaffold->parse_fields('title'));
    my $ps = slurp($plain->{path});
    unlike($ps, qr/for my \$f \(\)/, 'no empty loops when there are no bool or optional fields');

    my $v = Lyn::Ui::Scaffold->generate_crud('Item', pages_dir => $dir, fields => $fields, virtual => 1, auth => 1);
    my $vs = slurp($v->{path});
    like($vs, qr/slice\(\$items, max\(0, \$v_top - 5\), 22\)/, 'virtual mode windows the rows');
    like($vs, qr/\$v_top\s+= state\(0\)/, 'virtual scroll state');
    is(scalar(() = $vs =~ /^auth\(\);$/mg), 4, '--auth guards the three functions and the page');
};

# ---------------------------------------------------------------- new validate() rules
subtest 'validate numeric and bool' => sub {
    my $ok = Lyn::Runtime::Helpers::validate({ a => '3.5', b => '-2', c => '1e3', d => ' .5 ', t => 'yes', f => 'off', z => 0 },
        { a => 'numeric', b => 'numeric', c => 'numeric', d => 'numeric', t => 'bool', f => 'bool', z => 'bool' });
    is($ok->{a}, '3.5', 'numeric passes');
    for my $bad ('abc', '1.2.3', '', '0x10') {
        my $r = eval { Lyn::Runtime::Helpers::validate({ n => $bad }, { n => 'required|numeric' }); 1 };
        ok(!$r, "numeric rejects '$bad'");
    }
    eval { Lyn::Runtime::Helpers::validate({ n => 'abc' }, { n => 'numeric' }) };
    like($@->errors->{n}, qr/must be a number/, 'numeric message');
    eval { Lyn::Runtime::Helpers::validate({ n => 'maybe' }, { n => 'bool' }) };
    like($@->errors->{n}, qr/must be true or false/, 'bool message');
    ok(eval { Lyn::Runtime::Helpers::validate({}, { n => 'nullable|numeric' }); 1 }, 'nullable numeric may be missing');
    eval { Lyn::Runtime::Helpers::validate({ first_name => 'a' }, { first_name => 'required|min:2', email => 'required' }) };
    is($@->message, 'Email is required. First name must be at least 2 characters.', 'readable message, fields sorted, underscores as spaces');
    is($@->errors->{first_name}, 'first_name must be at least 2 characters', 'per-field errors unchanged');
};

# ---------------------------------------------------------------- Analyzer: `{}` defaults in signatures
subtest 'sub with hash/array defaults' => sub {
    my $src = <<'LYNP';
sub count_keys($opts = {}, $list = [1, 2]) {
    return scalar(keys %{$opts}) + scalar(@{$list});
}
sub DefaultsDemo() {
    return <p>{count_keys()}</p>;
}
LYNP
    my $c = eval { Lyn::Compiler::FileCompiler->compile_source($src, file => 'defaults.lynp') };
    ok($c, 'compiles') or diag $@;
    my ($pkg) = $c->{perl_code} =~ /^package ([\w:]+);/m;
    ok(eval "$c->{perl_code}; 1", 'generated Perl is valid') or diag $@;
    is(eval "${pkg}::count_keys()", 2, 'defaults applied');
    is(eval "${pkg}::count_keys({ a => 1 }, [])", 1, 'arguments override defaults');
};

# ---------------------------------------------------------------- Analyzer: a local that reads no state
# (it is computed on the server, whatever words its code has, and the browser gets its value with the props: its code,
# a real open() or system() call too, never reaches the page)
subtest 'string literals do not look like server calls' => sub {
    my $js = sub ($lit) {
        my $c = Lyn::Compiler::FileCompiler->compile_source(
            "sub Demo() {\n    my \$opts = $lit;\n    my \$n = state(0);\n    return <ul>{map { my \$o = \$_; <li>{\$o}{\$n}</li> } \@{\$opts}}</ul>;\n}\n",
            file => 'literals.lynp');
        return $c->{js_components}{Demo};
    };
    for my $lit (q{[ 'open', 'closed' ]}, q{[ "open", { system => "x" } ]}, q{[ open(my $fh, '<', 'f') ]}, q{[ "@{[ system('ls') ]}" ]}) {
        my $got = $js->($lit);
        like($got, qr/__pe\.pl\.map\(p\.opts,/, "$lit: the browser reads the value the server sends");
        unlike($got, qr/open|system/, '... and none of its code');
    }
};

subtest 'enum fields' => sub {
    my $f = Lyn::Ui::Scaffold->parse_fields('status:enum(open| in progress |closed|open),kind:enum(a):nullable');
    is($f->[0]{type}, 'enum', 'enum type');
    is_deeply($f->[0]{options}, [ 'open', 'in progress', 'closed' ], 'options trimmed and de-duplicated');
    is($f->[1]{required}, 0, 'enum can be nullable');
    ok(!eval { Lyn::Ui::Scaffold->parse_fields("s:enum(a';b)"); 1 }, 'unsafe option characters rejected');
    ok(!eval { Lyn::Ui::Scaffold->parse_fields('s:enum()'); 1 }, 'empty enum rejected');
    my $dir = tempdir(CLEANUP => 1);
    my $res = Lyn::Ui::Scaffold->generate_crud('Ticket', pages_dir => $dir, fields => $f);
    my $src = slurp($res->{path});
    like($src, qr/'status' => 'required\|in:open,in progress,closed',/, 'in: rule');
    like($src, qr/input => 'select', required => 1, options => \['open', 'in progress', 'closed'\]/, 'select with options');
    like($src, qr/my \$per_page = 15;/, 'one place to change the page size');
    like($src, qr/\$confirm_id/, 'delete asks for confirmation');
};

# ---------------------------------------------------------------- end to end against SQLite
SKIP: {
    skip 'sqlite3 CLI not available', 1 unless system('sqlite3 -version >/dev/null 2>&1') == 0;

    subtest 'make:crud end to end' => sub {
        my $dir = tempdir(CLEANUP => 1);
        my $db  = "$dir/app.sqlite3";
        system('sqlite3', $db, join(' ',
            'CREATE TABLE tasks (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, priority INTEGER NOT NULL DEFAULT 1,',
            'done BOOLEAN NOT NULL DEFAULT 0, notes TEXT, created_at TEXT DEFAULT CURRENT_TIMESTAMP);',
            (map { "INSERT INTO tasks (title, priority, done) VALUES ('Task $_', " . ($_ % 4) . ', ' . ($_ % 2) . ');' } 1 .. 23),
            'CREATE TABLE secrets (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL);',
            'CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL, email TEXT, password_hash TEXT NOT NULL, remember_token TEXT, otp_code TEXT,',
            "role TEXT NOT NULL DEFAULT 'member', is_admin BOOLEAN NOT NULL DEFAULT 0, permissions TEXT);",
            "INSERT INTO users VALUES (1, 'Ann', 'ann\@x.example', 'HASH-1', 'TOKEN-1', 'OTP-1', 'owner', 1, 'all.of.it');",
            'CREATE TABLE vaults (id INTEGER PRIMARY KEY, secret TEXT, salt TEXT);',
        )) == 0 or die 'sqlite3 failed';
        spew("$dir/bootstrap.pl", "use Lyn::Db;\nLyn::Db->register(sub { Lyn::Db->connect('$db') });\n1;\n");
        spew("$dir/ui/pages/index.lynp", "sub Home() { return <h1>Home</h1>; }\n");
        Lyn::Db->reset;

        my ($rc, $out, $err) = run_cli('make:crud', 'Task', $dir);
        is($rc, 0, 'make:crud Task') or diag $err;
        like($out, qr{Route:\s+/tasks}, 'prints the route');
        like($out, qr/title:string, priority:int, done:bool, notes:text \(optional\)/, 'columns read from the table (TEXT notes -> textarea)');
        ok(-f "$dir/ui/pages/tasks.lynp", 'page written');

        ($rc, $out, $err) = run_cli('make:crud', 'Task', $dir);
        is($rc, 1, 'second run refuses to overwrite');
        like($err, qr/--force/, 'mentions --force');
        ($rc) = run_cli('make:crud', 'Task', $dir, '--force', '--public');
        is($rc, 0, '--force overwrites');
        like($out = (run_cli('make:crud', 'Task', $dir, '--force', '--public'))[1], qr/^Everybody may open the page/m, '--public says so');

        ($rc, $out, $err) = run_cli('make:crud', 'Secret', $dir, '--auth', '--virtual');
        is($rc, 0, 'make:crud Secret --auth --virtual') or diag $err;
        like($out, qr/Whoever is signed in may open the page/, 'access line');

        ($rc, $out, $err) = run_cli('make:crud', 'User', $dir);
        is($rc, 0, 'make:crud User') or diag $err;
        like(slurp("$dir/ui/pages/users.lynp"), qr/# Left out, as they hold secrets or rights: password_hash \(can't be empty\), remember_token, otp_code, role, is_admin, permissions\.\n    # A new row needs .* save_user\(\)/, 'says what it leaves out');
        unlike($out =~ s/^Only an account with the role admin.*//msr, qr/password_hash|role/, 'and takes none of them as a field');
        ($rc, $out, $err) = run_cli('make:crud', 'Vault', $dir);
        is($rc, 1, 'a table of nothing else is refused');
        like($err, qr/hold secrets or rights by their names \(secret, salt\): name the ones/, 'with the way out');
        ok(!-e "$dir/ui/pages/vaults.lynp", 'and no page');
        ($rc, $out, $err) = run_cli('make:crud', 'Vault', $dir, '--fields=salt:string');
        is($rc, 0, 'what --fields names is taken') or diag $err;
        like(slurp("$dir/ui/pages/vaults.lynp"), qr/\@columns = \('id', 'salt'\);/, 'as named');

        ($rc, $out) = run_cli('check', $dir);
        is($rc, 0, 'lynp check passes on generated pages');

        spew("$dir/ui/pages/me.lynp", "sub whoami() { my \$u = Auth->user; return \$u ? \$u->{id} : 0; }\nsub Me() { my \$u = Auth->user; return <p onClick={sub { whoami(); }}>User {\$u ? \$u->{id} : 'none'}</p>; }\n");
        my $t = Lyn::Testing::AppTester->from_dir($dir, dev => 0);
        $t->get('/tasks')->assert_ok->assert_see('Task 23')->assert_see('Page')->assert_dont_see('Task 1<');

        my $r = $t->rpc('list_tasks', [ '', 'id', 'desc', 2, 10 ])->assert_ok->json_body->{result};
        is($r->{total}, 23, 'total');
        is($r->{last_page}, 3, 'last page');
        is($r->{page}, 2, 'page 2');
        is_deeply([ map { $_->{title} } @{ $r->{items} } ], [ map { "Task $_" } reverse 4 .. 13 ], 'page 2 newest first');

        $r = $t->rpc('list_tasks', [ 'Task 2', 'priority', 'asc', 1, 50 ])->assert_ok->json_body->{result};
        is($r->{total}, 5, 'search uses LIKE (Task 2, 20-23)');
        my @p = map { $_->{priority} } @{ $r->{items} };
        is_deeply(\@p, [ sort { $a <=> $b } @p ], 'sorted by priority');

        $r = $t->rpc('list_tasks', [ '', 'title; DROP TABLE tasks', 'asc', 99, 100000 ])->assert_ok->json_body->{result};
        is($r->{page}, 1, 'page clamped to the last page');
        is(scalar @{ $r->{items} }, 23, 'unknown sort column falls back to id; per_page capped');
        $r = $t->rpc('list_tasks', [ "' OR 1=1 --" ])->assert_ok->json_body->{result};
        is($r->{total}, 0, 'search text is a bound parameter');

        $t->rpc('save_task', [ { priority => 'high' } ])->assert_status(422)->assert_see('Title is required. Priority must be an integer.');
        my $new = $t->rpc('save_task', [ { title => 'Write docs', priority => 2, done => 'true', notes => '' } ])->assert_ok->json_body->{result};
        ok($new->{id} > 23, 'insert returns the new id');
        my $row = Lyn::Db->table('tasks')->where('id', $new->{id})->first;
        is($row->{done}, 1, 'checkbox "true" stored as 1');
        ok(!defined $row->{notes}, 'empty optional field stored as NULL');

        $t->rpc('save_task', [ { id => $new->{id}, title => 'Write more docs', priority => 3 } ])->assert_ok;
        $row = Lyn::Db->table('tasks')->where('id', $new->{id})->first;
        is($row->{title}, 'Write more docs', 'update');
        is($row->{done}, 0, 'a missing checkbox is 0');

        $t->rpc('delete_task', [ $new->{id} ])->assert_ok->assert_json_path('result', 1);
        ok(!Lyn::Db->table('tasks')->where('id', $new->{id})->first, 'deleted');
        $t->rpc('delete_task', [ 'abc' ])->assert_status(409)->assert_see('Not deleted: there is no #abc any more');

        # Secrets, and columns that decide who may do what, are neither shown nor sent nor written
        my $hidden = qr/HASH-1|TOKEN-1|OTP-1|owner|all\.of\.it/;
        $t->get('/users')->assert_status(401);    # (the page of the accounts: admins only, unless --public)
        run_cli('make:crud', 'User', $dir, '--force', '--public');
        $t = Lyn::Testing::AppTester->from_dir($dir, dev => 0);
        unlike($t->get('/users')->assert_ok->assert_see('Ann')->body, $hidden, 'not in the page');
        unlike($t->rpc('list_users', $_)->assert_ok->assert_see('Ann')->body, $hidden, 'nor in the answers') for [], [ '', 'password_hash', 'asc', 1, 500 ];
        is($t->rpc('list_users', ['HASH'])->assert_ok->json_body->{result}{total}, 0, 'nor found by a search');
        my $saved = $t->rpc('save_user', [ { id => 1, name => 'Ann B', role => 'admin', is_admin => 0, password_hash => 'mine', permissions => 'x' } ])->assert_ok;
        unlike($saved->body, $hidden, 'nor given back');
        $row = Lyn::Db->table('users')->where('id', 1)->first;
        is_deeply([ @$row{qw(name role is_admin password_hash permissions)} ], [ 'Ann B', 'owner', 1, 'HASH-1', 'all.of.it' ], 'only the page\'s own columns are written');

        $t->get('/secrets')->assert_status(401);
        $t->rpc('list_secrets', [])->assert_status(401);
        $t->rpc('whoami', [])->assert_ok->assert_json_path('result', 0);
        $t->rpc('save_secret', [ { name => 'x' } ])->assert_status(401);
        $t->acting_as({ id => 7 });
        $t->get('/secrets')->assert_ok;
        $t->rpc('save_secret', [ { name => 'x' } ])->assert_ok;
        is(Lyn::Db->table('secrets')->count, 1, 'signed-in user can save');
        $t->rpc('whoami', [])->assert_ok->assert_json_path('result', 7);
        $t->get('/me')->assert_ok->assert_see('User 7');
        Lyn::Db->reset;
    };
}

# ---------------------------------------------------------------- ids that JavaScript has no number for
# The page in the small DOM of t/js: Edit and Save, then Delete twice, on that row. Gives the calls it made.
sub click_through ($dir, $page) {
    my $json = JSON::PP->new->utf8(1);
    spew("$dir/click.cjs", 'const IN = ' . $json->encode({ lib => File::Spec->rel2abs('t/js/fake-browser.cjs'), dist => File::Spec->rel2abs('runtime/dist'), page => "$dir/page.html" })
        . ";\n" . <<'JS');
const fs = require('fs');
const { installBrowser, settle } = require(IN.lib);
const errors = [];
console.error = (...a) => errors.push(a.map(String).join(' '));
(async () => {
  const b = installBrowser({ '/': { status: 200, headers: { 'Content-Type': 'text/html; charset=utf-8' }, body: fs.readFileSync(IN.page, 'utf8') } }, '/');
  b.start(IN.dist);
  await settle();
  const calls = [];
  const rows = [{ id: '9007199254740993', name: ' odd ', stamp: '9223372036854775807' }];
  global.fetch = async (url, options) => {
    const { fn, args } = JSON.parse(options.body);
    if (!fn.startsWith('list_')) calls.push([fn, args]);
    const answer = fn.startsWith('delete_') ? { ok: false, error: 'Not deleted: gone' } : { ok: true, result: { items: rows, total: 1, page: 1, last_page: 1 } };
    return { ok: answer.ok, status: answer.ok ? 200 : 409, headers: { get: () => 'application/json' }, text: async () => JSON.stringify(answer), json: async () => answer };
  };
  const press = async (label) => {
    const all = b.$$('button').filter((e) => e.textContent.trim() === label);
    (all.find((e) => e.parentNode.parentNode.textContent.includes('9007199254740993')) || all[0]).click();
    await settle(20);
  };
  await press('Edit');
  const title = /Edit \w+ #9007199254740993/.test(document.body.textContent);
  await press('Save');
  await press('Delete');
  await press('Really delete?');
  fs.writeSync(1, JSON.stringify([title ? 1 : 0, calls, document.body.textContent.includes('Not deleted: gone') ? 1 : 0, errors]));
  process.exit(0);
})().catch((e) => { fs.writeSync(1, JSON.stringify(String(e.stack))); process.exit(1); });
JS
    spew("$dir/page.html", $page);
    my $out = `node "$dir/click.cjs" 2>&1`;
    return eval { $json->decode($out) } // $out;
}

for my $driver ('the sqlite3 program', 'DBD::SQLite') {
    subtest "an id that JavaScript has no number for, with $driver" => sub {
        my $native = $driver eq 'DBD::SQLite';
        plan skip_all => "$driver is not available" if $native ? !eval { require DBI; require DBD::SQLite; 1 } : system('sqlite3 -version >/dev/null 2>&1') != 0;
        my $dir = tempdir(CLEANUP => 1);
        spew("$dir/ui/pages/index.lynp", "sub Home() { return <h1>Home</h1>; }\n");
        for my $virtual (0, 1) {
            Lyn::Db->reset;
            my $file = "$dir/app-$virtual.sqlite3";
            my $db = $native
                ? Lyn::Db::Connection->new(driver => 'dbi', native => DBI->connect("dbi:SQLite:dbname=$file", '', '', { RaiseError => 1, PrintError => 0 }))
                : Lyn::Db->connect($file);
            Lyn::Db->register(sub { $db });
            $db->execute('CREATE TABLE "order" (id INTEGER PRIMARY KEY, name TEXT, stamp INTEGER)');
            $db->execute(q{INSERT INTO "order" VALUES (-3, 'below', NULL), (7, 'small', -9007199254740991), (9007199254740992, 'even', 5), (9007199254740993, ' odd ', 9223372036854775807)});
            my $rows = sub { return [ map { "$_->{id}|$_->{name}|" . ($_->{stamp} // 'null') } @{ $db->query('SELECT * FROM "order" ORDER BY id') } ] };
            my $made = Lyn::Ui::Scaffold->generate_crud('order', pages_dir => "$dir/ui/pages", virtual => $virtual, overwrite => 1);
            my $t = Lyn::Testing::AppTester->from_dir($dir, dev => 0);
            my $body = $t->get($made->{route})->assert_ok->body;
            unlike($body =~ s/&quot;/"/gr, qr/[:,\[]\s*900719925474099[23]\b/, 'never a number in the page');
            my $listed = $t->rpc('list_order', [ '', 'id', 'asc', 1, 15 ])->assert_ok;
            is_deeply($listed->json_body->{result}{items}, [
                { id => -3, name => 'below', stamp => undef }, { id => 7, name => 'small', stamp => '-9007199254740991' },
                { id => '9007199254740992', name => 'even', stamp => 5 }, { id => '9007199254740993', name => ' odd ', stamp => '9223372036854775807' },
            ], 'the rows');
            like($listed->body, qr/"id":$_\b/, "$_ stays a number") for -3, 7;
            like($listed->body, qr/"stamp":-9007199254740991\b/, 'the last whole number that fits too');
            like($listed->body, qr/"id":"$_"/, "$_ is text") for '9007199254740992', '9007199254740993';

            my $odd = { id => '9007199254740993', name => ' odd ', stamp => '9223372036854775807' };
            SKIP: {
                skip 'node is not available', 1 if system('node --version >/dev/null 2>&1') != 0;
                is_deeply(click_through($dir, $body), [ 1, [ [ 'save_order', [$odd] ], [ 'delete_order', ['9007199254740993'] ] ], 1, [] ], 'what Edit, Save and Delete send');
            }
            my $before = $rows->();
            $t->rpc('save_order', [$odd])->assert_ok;
            is_deeply($rows->(), $before, 'saved unchanged, the row is what it was');
            $t->rpc('save_order', [ { %$odd, name => 'changed' } ])->assert_ok->assert_see('changed');
            $t->rpc('save_order', [ { id => -3, name => 'below 0', stamp => 1 } ])->assert_ok;
            is_deeply($rows->(), [ '-3|below 0|1', '7|small|-9007199254740991', '9007199254740992|even|5', '9007199254740993|changed|9223372036854775807' ], 'the row that was meant, also below 0');
            $t->rpc('delete_order', ['9007199254740993'])->assert_ok->assert_json_path('result', 1);
            $t->rpc('delete_order', [7])->assert_ok->assert_json_path('result', 1);
            is_deeply($rows->(), [ '-3|below 0|1', '9007199254740992|even|5' ], 'its neighbour stays');

            # "Saved" and "deleted" only when a row was
            my $says = sub ($fn, $arg) { return $t->rpc($fn, [$arg])->json_body->{error} };
            is($says->('delete_order', 7), 'Not deleted: there is no #7 any more, or the database keeps it', 'Delete: the row is gone');
            is($says->('delete_order', undef), 'Not deleted: which row?', 'Delete: no id');
            is($says->('save_order', { id => 7, name => 'x', stamp => 1 }), 'Not saved: there is no #7 any more', 'Save: the row is gone');
            is($says->('save_order', { id => [7], name => 'x', stamp => 1 }), 'The id must be a number or text', 'Save: no id');
            for my $event (qw(INSERT UPDATE DELETE)) {
                my $row = $event eq 'DELETE' ? 'OLD' : 'NEW';
                $db->execute("CREATE TRIGGER keep_$event BEFORE $event ON \"order\" WHEN $row.name IN ('skip', 'even') BEGIN SELECT RAISE(IGNORE); END");
            }
            is($says->('save_order', { name => 'skip', stamp => 1 }), "Not saved: the database didn't take the new row", 'a trigger leaves the new row out');
            is($says->('save_order', { id => -3, name => 'skip', stamp => 1 }), 'Not saved: the database left #-3 as it was', '... or the change');
            like($says->('delete_order', '9007199254740992'), qr/Not deleted/, '... or keeps the row');
            ok($t->rpc('save_order', [ { name => 'new', stamp => 2 } ])->assert_ok->json_body->{result}{id}, 'a new row');
            is($db->table('order')->where('id', -3)->update_count({ name => 'n' }), 1, 'update_count');
            is($db->table('order')->where('id', 99)->delete_count, 0, 'delete_count');
        }
        Lyn::Db->reset;
    };
}

done_testing;
