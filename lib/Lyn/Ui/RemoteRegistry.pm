package Lyn::Ui::RemoteRegistry;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use Cwd ();
use Digest::SHA qw(sha256_hex);
use Encode ();
use Fcntl qw(:DEFAULT :flock);
use File::Basename qw(dirname basename);
use File::Path qw(make_path);
use Lyn::SourceFile;
use File::Spec;
use File::Temp ();
use HTTP::Tiny;
use IO::Handle ();
use JSON::PP ();
use MIME::Base64 ();
use POSIX ();

use Lyn::Ui::UiKit;

# Components from a GitHub repository, lynjsx/perl-components unless another one is given: Studio's UI Kit tab.
#
# A repository lists them in a registry.json at its root (lyn-registry/v1), or by folder:
#
#   components/<Category>/<Name>/component/<Name>.lynp
#   components/<Category>/<Name>/{demo,docs,faq,preview}/...
#
# A branch moves, so what was looked at may not be what gets installed. Every call therefore turns the branch into a
# commit first (a commit given as the branch is used as it is) and reads each file at that commit. Installs are written
# down in lyn-ui.lock.json at the project's root: repository, branch, commit, and the sha256 of the source and of the
# installed file. The same commit must give the same bytes again.
#
# Only GitHub itself is asked, over HTTPS with its certificate checked, and redirects aren't followed.

use constant DEFAULT_REPO   => 'lynjsx/perl-components';
use constant DEFAULT_BRANCH => 'main';
use constant LOCK_FILE      => 'lyn-ui.lock.json';

my $MAX_BYTES  = 5 * 1024 * 1024;    # of one file or listing: a component is a few KB
my $CACHE_TTL  = 300;                # a listing in the project's cache folder
my $COMMIT_TTL = 60;                 # what a branch pointed to: a demo reads two files of one commit
my $TIMEOUT    = 8;

my %COMMITS;    # "repo@branch" => [commit, when]

# What fetches a URL, for tests: sub ($url) { return { status => 200, body => 'bytes' } }
our $FETCHER;

sub reset ($class) { %COMMITS = (); return }

# The components of a repository: { repo, branch, commit, source, empty, cached, categories, tags, items }
sub list ($class, $repo = DEFAULT_REPO, $branch = DEFAULT_BRANCH, %opts) {
    ($repo, $branch) = (_repo($repo), _branch($branch));
    my $cache = defined $opts{cache_dir} ? File::Spec->catfile($opts{cache_dir}, 'remote-ui-' . sha256_hex("$repo\@$branch") . '.json') : undef;
    if (defined $cache && !$opts{refresh}) {
        my $age = time - ((stat $cache)[9] // 0);
        my $old = $age >= 0 && $age < $CACHE_TTL ? eval { JSON::PP->new->utf8->decode(_read($cache)) } : undef;
        return { %$old, cached => JSON::PP::true } if ref($old) eq 'HASH' && ref($old->{items}) eq 'ARRAY';
    }

    my $commit = $class->resolve_commit($repo, $branch);
    my ($source, $items) = ('github', []);    # (no such branch, or a repository with nothing in it yet)
    if (defined $commit) {
        my $answer   = _fetch(_raw_url($repo, $commit, 'registry.json'));
        my $registry = $answer->{status} == 200 ? eval { JSON::PP->new->utf8->max_depth(32)->decode($answer->{body}) } : undef;
        if (ref $registry) {
            my $entries = ref($registry) eq 'ARRAY' ? $registry : ref($registry->{components}) eq 'ARRAY' ? $registry->{components} : [];
            ($source, $items) = ('registry.json', [ map { _registry_item($repo, $commit, $_) } @$entries ]);
        } else {
            my $paths = _tree($repo, $commit);
            ($source, $items) = ('github-tree', [ _tree_items($repo, $commit, $paths) ]) if $paths;
        }
    }

    my (%categories, %tags);
    for my $item (@$items) {
        $categories{ $item->{category} } = 1 if length $item->{category};
        $tags{ lc $_ } = 1 for grep { length } @{ $item->{tags} };
    }
    my $list = {
        repo       => $repo,
        branch     => $branch,
        commit     => $commit,
        source     => $source,
        empty      => @$items ? JSON::PP::false : JSON::PP::true,
        cached     => JSON::PP::false,
        categories => [ sort keys %categories ],
        tags       => [ sort keys %tags ],
        items      => $items,
    };
    eval { _replace($cache, JSON::PP->new->utf8->canonical->encode($list)) } if defined $cache;    # (a read-only folder only means asking again)
    return $list;
}

# One entry of registry.json as an item, or nothing when it has no component file. Whatever isn't text is as if it
# weren't there: anyone can write a registry.
sub _registry_item ($repo, $commit, $entry) {
    return unless ref($entry) eq 'HASH';
    my $path = sub ($key, $ok) {
        my $p = _text($entry->{$key}) =~ s{\A/+}{}r;
        return $ok->($p) ? $p : undef;
    };
    my $file = $path->(file => \&_is_component) // return;
    my $by   = ref($entry->{contributor}) eq 'HASH' ? $entry->{contributor} : {};
    my $image = $path->(image => \&_is_image);
    my $or = sub { for (@_) { my $t = _text($_); return $t if length $t } return '' };
    return {
        name          => $or->($entry->{name}, _name_of($file)),
        version       => $or->($entry->{version}, '1.0.0'),
        description   => $or->($entry->{description}),
        category      => $or->($entry->{category}, 'General'),
        author        => $or->($by->{name}, $entry->{author}, $repo =~ s{/.*}{}r),
        website       => _http_url($or->($by->{website}, $entry->{website})),
        contributedAt => $or->($by->{date}, $entry->{contributedAt}, $entry->{date}),
        tags          => [ grep { length } map { _text($_) } ref($entry->{tags}) eq 'ARRAY' ? @{ $entry->{tags} } : () ],
        file          => $file,
        demo          => $path->(demo => \&_is_asset),
        docs          => $path->(docs => \&_is_asset),
        faq           => $path->(faq => \&_is_asset),
        image         => $image,
        imageUrl      => defined $image ? _raw_url($repo, $commit, $image) : undef,
        kind          => _kind_of($file),
    };
}

# The paths of a commit's files, or undef when GitHub knows of none
sub _tree ($repo, $commit) {
    my $answer = _fetch("https://api.github.com/repos/$repo/git/trees/$commit?recursive=1");
    return undef if $answer->{status} == 404 || $answer->{status} == 409;
    die "Could not query GitHub repository $repo (" . _why($answer) . ")\n" unless $answer->{status} == 200;
    my $data = eval { JSON::PP->new->utf8->decode($answer->{body}) };
    die "GitHub's answer about $repo isn't a list of files\n" unless ref($data) eq 'HASH' && ref($data->{tree}) eq 'ARRAY';
    return [ map { $_->{path} } grep { ref eq 'HASH' && _text($_->{type}) eq 'blob' && length _text($_->{path}) } @{ $data->{tree} } ];
}

sub _tree_items ($repo, $commit, $paths) {
    my (%package, @order, @single);
    for my $path (@$paths) {
        my ($category, $name, $part) = $path =~ m{\Acomponents/([A-Za-z0-9_-]+)/([A-Za-z0-9_-]+)/(component|demo|docs|faq|preview)/.+\z}s;
        ($name, $part) = $path =~ m{\A(?:components/)?([A-Za-z0-9_-]+)/(component|demo|docs|faq|preview)/.+\z}s unless defined $category;
        if (!defined $part) {
            push @single, $path if _is_component($path);
            next;
        }
        $category = defined $category ? join(' ', map { ucfirst } split /[-_]+/, $category) : 'Components';
        my $p = $package{"$category/$name"} //= do { push @order, "$category/$name"; { name => $name, category => $category } };
        my $ok = $part eq 'component' ? _is_component($path) : $part eq 'preview' ? _is_image($path) : _is_asset($path);
        $p->{$part} //= $path if $ok;
    }
    my $owner = $repo =~ s{/.*}{}r;
    my $item  = sub ($p, $file, $description, @tags) {
        my %seen;
        return {
            name          => $p->{name},
            version       => '1.0.0',
            description   => $description,
            category      => $p->{category},
            author        => $owner,
            website       => "https://github.com/$owner",
            contributedAt => '',
            tags          => [ grep { !$seen{$_}++ } lc $p->{category}, _kind_of($file), @tags ],
            file          => $file,
            demo          => $p->{demo},
            docs          => $p->{docs},
            faq           => $p->{faq},
            image         => $p->{preview},
            imageUrl      => defined $p->{preview} ? _raw_url($repo, $commit, $p->{preview}) : undef,
            kind          => _kind_of($file),
        };
    };
    return (
        (map { my $p = $package{$_}; $item->($p, $p->{component}, "Component package from $repo", grep { defined $p->{$_} } qw(demo docs faq)) }
            grep { defined $package{$_}{component} } @order),
        (map { my $dir = $_ =~ m{([^/]+)/[^/]+\z} ? ucfirst $1 : 'General'; $item->({ name => _name_of($_), category => $dir }, $_, "Component from $repo ($_)") } @single),
    );
}

# One file as text: { file, kind, source, bundle, repo, branch, commit, url, sha256 }. sha256 is of the file's bytes.
sub preview ($class, $file, $repo = DEFAULT_REPO, $branch = DEFAULT_BRANCH) {
    my $read = $class->_file($file, $repo, $branch);
    delete $read->{bytes};
    return $read;
}

sub _file ($class, $file, $repo, $branch) {
    ($repo, $branch) = (_repo($repo), _branch($branch));
    $file = _text($file) =~ s{\A/+}{}r;
    die "Invalid remote component file path: '$file'\n" unless _is_asset($file);
    my $commit = $class->resolve_commit($repo, $branch) // die "$repo has no branch or commit '$branch'\n";

    my $url    = _raw_url($repo, $commit, $file);
    my $answer = _fetch($url);
    if ($answer->{status} >= 500) {
        # raw.githubusercontent.com has hiccups; GitHub's API has the same file
        my $api  = _fetch("https://api.github.com/repos/$repo/contents/" . _encode_path($file) . "?ref=$commit");
        my $data = $api->{status} == 200 ? eval { JSON::PP->new->utf8->decode($api->{body}) } : undef;
        $answer = { status => 200, body => MIME::Base64::decode_base64($data->{content}) }
            if ref($data) eq 'HASH' && length _text($data->{content}) && _text($data->{encoding}) eq 'base64';
    }
    die "Could not fetch $file from $repo (" . _why($answer) . ")\n" unless $answer->{status} == 200;

    my $kind   = $file =~ /\.md\z/ ? 'markdown' : _kind_of($file);
    my $source = Encode::decode('UTF-8', my $copy = $answer->{body});    # (what isn't UTF-8 is shown as U+FFFD)
    my $bundle = $kind eq 'bundle' ? eval { JSON::PP->new->utf8->max_depth(32)->decode($answer->{body}) } : undef;
    $bundle = undef unless ref($bundle) eq 'HASH';
    return {
        file   => $file,
        kind   => $kind,
        source => $bundle && defined $bundle->{source} && !ref $bundle->{source} ? "$bundle->{source}" : $source,
        bundle => $bundle,
        repo   => $repo,
        branch => $branch,
        commit => $commit,
        url    => $url,
        sha256 => sha256_hex($answer->{body}),
        bytes  => $answer->{body},
    };
}

# The commit $branch points to, or undef when there is no such branch. A commit is returned as it is, without asking.
sub resolve_commit ($class, $repo, $branch) {
    ($repo, $branch) = (_repo($repo), _branch($branch));
    return lc $branch if _is_commit($branch);
    my $known = $COMMITS{"$repo\@$branch"};
    return $known->[0] if $known && time - $known->[1] < $COMMIT_TTL;
    my $answer = _fetch("https://api.github.com/repos/$repo/commits/$branch");
    # 404: no such repository or branch, 409: nothing in it yet, 422: no commit of that name
    return undef if grep { $answer->{status} == $_ } 404, 409, 422;
    die "$repo has moved on GitHub: use its current owner/name\n" if grep { $answer->{status} == $_ } 301, 302, 307, 308;
    my $data = $answer->{status} == 200 ? eval { JSON::PP->new->utf8->decode($answer->{body}) } : undef;
    my $sha  = ref($data) eq 'HASH' ? _text($data->{sha}) : '';
    # (never the branch's name instead: then nothing would say which code this is)
    die "Could not resolve $repo\@$branch to a commit (" . _why($answer) . ")\n" unless _is_commit($sha);
    $COMMITS{"$repo\@$branch"} = [ lc $sha, time ];
    return lc $sha;
}

# Checks a remote component and writes it into $dir. Options: repo, branch, commit (install this commit of the branch,
# say the one that was looked at), overwrite, extension (for a new file), components (names the project has, for what a bundle requires), lock_file.
# Returns { path, repo, branch, commit, file, url, sourceSha256, sha256, installedAt, lock_file }.
sub install ($class, $file, $dir, %opts) {
    $file = _text($file) =~ s{\A/+}{}r;
    die "Only .lynp, .lpl or .lyn-ui.json component files can be installed: '$file'\n" unless _is_component($file);
    my $commit = length($opts{commit} // '') ? $opts{commit} : undef;
    die "Not a commit SHA: '$commit'\n" if defined $commit && !_is_commit($commit);
    my $branch = _branch($opts{branch} // DEFAULT_BRANCH);
    my $read   = $class->_file($file, $opts{repo} // DEFAULT_REPO, $commit // $branch);

    my $lock_file = $opts{lock_file} // File::Spec->catfile(_project_root($dir), LOCK_FILE);
    for my $entry (values %{ _lock($lock_file)->{components} }) {
        next unless ref($entry) eq 'HASH' && _text($entry->{repo}) eq $read->{repo} && _text($entry->{file}) eq $file && _text($entry->{commit}) eq $read->{commit};
        die "$file from $read->{repo}\@$read->{commit} doesn't match the sha256 in $lock_file: the download was changed on the way, nothing was installed\n"
            if _text($entry->{sourceSha256}) ne $read->{sha256};
    }

    my %how = (overwrite => $opts{overwrite}, components => $opts{components}, extension => $opts{extension});
    my $path = $read->{kind} eq 'bundle'
        ? Lyn::Ui::UiKit->install(Encode::decode('UTF-8', my $copy = $read->{bytes}), $dir, %how)
        : Lyn::Ui::UiKit->install_source(_name_of($file), $read->{source}, $dir, %how);

    my $entry = {
        repo         => $read->{repo},
        branch       => $branch,
        commit       => $read->{commit},
        file         => $file,
        url          => $read->{url},
        sourceSha256 => $read->{sha256},
        sha256       => sha256_hex(_read($path)),
        installedAt  => POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime),
    };
    _record($lock_file, _lock_key($lock_file, $path), $entry, "Installed $path, but could not write $lock_file");
    return { path => $path, %$entry, lock_file => $lock_file };
}

# The installed files a lock file lists that aren't as they were installed: { "ui/components/X.lynp" => 'missing' | 'modified' }
sub verify_lock ($class, $lock_file) {
    my $root = dirname($lock_file);
    my %problems;
    my $components = _lock($lock_file)->{components};
    for my $key (keys %$components) {
        utf8::encode(my $name = $key);
        my $path = File::Spec->catfile($root, $name);
        my $was  = ref($components->{$key}) eq 'HASH' ? _text($components->{$key}{sha256}) : '';
        $problems{$key} = 'missing'  if !-f $path;
        $problems{$key} = 'modified' if -f $path && sha256_hex(_read($path)) ne $was;
    }
    return \%problems;
}

# Adds one entry to the lock file as it is now: another install may have added its own since this one read it
sub _record ($lock_file, $key, $entry, $problem) {
    die "$lock_file is a symbolic link; not writing through it\n" if -l $lock_file;
    my $fh;
    sysopen($fh, $lock_file, O_RDWR | O_CREAT | O_NOFOLLOW, 0666) && flock($fh, LOCK_EX) or die "$problem: $!\n";
    my $lock = _parse_lock(do { local $/; <$fh> } // '', $lock_file);
    $lock->{components}{$key} = $entry;
    my $json = JSON::PP->new->utf8->canonical->pretty->encode($lock);
    (seek($fh, 0, 0) && print {$fh} $json) && $fh->flush && truncate($fh, length $json) && close $fh or die "$problem: $!\n";
    return;
}

sub _lock ($lock_file) {
    return _parse_lock('', $lock_file) unless -e $lock_file;
    open my $fh, '<:raw', $lock_file or die "Cannot read $lock_file: $!\n";
    flock $fh, LOCK_SH;    # (not while an install writes it)
    return _parse_lock(do { local $/; <$fh> } // '', $lock_file);
}

sub _parse_lock ($json, $lock_file) {
    my $lock = $json =~ /\S/ ? eval { JSON::PP->new->utf8->decode($json) } : { components => {} };
    # (never written over when it can't be read: it is the record of what was installed)
    die "$lock_file is not a Lyn UI lock file\n" unless ref($lock) eq 'HASH' && ref($lock->{components}) eq 'HASH';
    return { lockfileVersion => 1, components => $lock->{components} };
}

# The installed file relative to the lock file's folder, as text
sub _lock_key ($lock_file, $path) {
    my $root = Cwd::realpath(dirname($lock_file)) // dirname($lock_file);
    my $full = Cwd::realpath($path) // $path;
    my $key  = index($full, "$root/") == 0 ? substr($full, length($root) + 1) : $full;
    utf8::decode($key);
    return $key;
}

# The project $dir is in: the nearest folder at or above it with a lyn.json or app.psgi, else $dir
sub _project_root ($dir) {
    my $at = File::Spec->rel2abs($dir);
    while (1) {
        return $at if -f File::Spec->catfile($at, 'lyn.json') || -f File::Spec->catfile($at, 'app.psgi');
        my $up = dirname($at);
        return $dir if $up eq $at;
        $at = $up;
    }
}

sub _repo ($repo) {
    $repo = _text($repo) =~ s/\A\s+|\s+\z//gr;
    die "Invalid GitHub repository format '$repo' (expected owner/repo)\n"
        unless $repo =~ m{\A[A-Za-z0-9_-][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+\z} && $repo !~ m{/\.{1,2}\z};
    return $repo;
}

sub _branch ($branch) {
    $branch = _text($branch) =~ s/\A\s+|\s+\z//gr;
    die "Invalid branch name: '$branch'\n" if $branch !~ m{\A[A-Za-z0-9_./-]+\z} || $branch =~ /\.\./;
    return $branch;
}

sub _is_commit ($ref) { return $ref =~ /\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/i ? 1 : 0 }

sub _is_relative ($file) { return length($file) && $file !~ m{\A/|\.\.|\\|[\x00-\x1f]} ? 1 : 0 }

# (a file of either extension: the project's says how the installed one is called)
my $COMPONENT = do { my $any = join '|', Lyn::SourceFile->extensions; qr/\.(?:$any|lyn-ui\.json)/ };
sub _is_component ($file) { return _is_relative($file) && $file =~ /$COMPONENT\z/ ? 1 : 0 }

sub _is_asset ($file) { return _is_relative($file) && $file =~ /(?:$COMPONENT|\.md)\z/ ? 1 : 0 }

sub _is_image ($file) { return _is_relative($file) && $file =~ /\.(?:svg|png|jpe?g|webp)\z/i ? 1 : 0 }

sub _kind_of ($file) { return $file =~ /\.lyn-ui\.json\z/ ? 'bundle' : 'lyn' }

sub _name_of ($file) { return $file =~ s{.*/}{}sr =~ s/$COMPONENT\z//r }

sub _text ($value) { return defined $value && !ref $value ? "$value" : '' }

# A link for the page: http(s) only, or none
sub _http_url ($url) {
    $url =~ s/\A\s+|\s+\z//g;
    return $url =~ m{\Ahttps?://[^\s/?#"'<>\\]+(?:[/?#][^\s"'<>\\]*)?\z}i ? $url : undef;
}

# (a `?` or `#` in a name a registry lists would end the path: another file than the one shown would be read)
sub _encode_path ($file) {
    utf8::encode($file);
    return join '/', map { s/([^A-Za-z0-9_.~-])/sprintf '%%%02X', ord $1/ger } split m{/}, $file;
}

sub _raw_url ($repo, $commit, $file) { return "https://raw.githubusercontent.com/$repo/$commit/" . _encode_path($file) }

sub _why ($answer) {
    my $status = $answer->{status};
    return "HTTP $status: GitHub's limit for requests without an account is used up, try again in a while" if $status == 429 || ($status == 403 && $answer->{body} =~ /rate limit/i);
    return "HTTP $status";
}

# { status, body }: up to three tries, since a network or GitHub hiccup is over in a moment
sub _fetch ($url) {
    return $FETCHER->($url) if $FETCHER;
    my $answer;
    for my $try (1 .. 3) {
        $answer = HTTP::Tiny->can_ssl ? _fetch_perl($url) : _fetch_curl($url);
        last if $answer->{status} < 500;
        select undef, undef, undef, 0.15 * $try if $try < 3;
    }
    die 'Failed to fetch ' . $url . ($answer->{body} =~ /(\S[^\n]*)/ ? ": $1" : '') . "\n" if $answer->{status} == 599;
    return $answer;
}

my %HEADERS = ('User-Agent' => 'lyn-studio', Accept => 'application/vnd.github+json');

sub _fetch_perl ($url) {
    my $http = HTTP::Tiny->new(timeout => $TIMEOUT, verify_SSL => 1, max_redirect => 0, max_size => $MAX_BYTES, default_headers => \%HEADERS);
    my $res  = $http->get($url);
    return { status => $res->{status}, body => $res->{content} // '' };    # (599: it never got an answer; the content says why)
}

# IO::Socket::SSL isn't one of Perl's own modules; without it, curl (which nearly every system has) asks
sub _fetch_curl ($url) {
    my $out = File::Temp->new;
    my @command = ('curl', '-sS', '--proto', '=https', '--max-redirs', '0', '--max-time', $TIMEOUT, '--max-filesize', $MAX_BYTES,
        (map { ('-H', "$_: $HEADERS{$_}") } sort keys %HEADERS), '-o', "$out", '-w', '%{http_code}', '--', $url);
    my $status = '';
    if (open my $pipe, '-|', @command) {
        $status = do { local $/; <$pipe> } // '';
        $status = '' unless close $pipe;
    }
    return { status => 599, body => "Perl's IO::Socket::SSL isn't installed (cpanm IO::Socket::SSL) and curl got no answer" } unless $status =~ /\A[1-5]\d\d\z/;
    return { status => 0 + $status, body => _read("$out") };
}

sub _read ($path) {
    open my $fh, '<:raw', $path or die "Cannot read $path: $!\n";
    local $/;
    return <$fh> // '';
}

# Written beside it and moved into place, so nobody reads half a file
sub _replace ($path, $bytes) {
    make_path(dirname($path)) unless -d dirname($path);
    my $tmp = File::Temp->new(DIR => dirname($path), UNLINK => 1);
    binmode $tmp;
    print {$tmp} $bytes and close $tmp and rename "$tmp", $path or die "Cannot write $path: $!\n";
    return;
}

1;
