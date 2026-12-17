package Lyn::Runtime::BrowserRuntime;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use File::Basename qw(dirname);
use File::Spec;
use JSON::PP qw(decode_json);
use Lyn::Env;

my ($DIST_DIR, $MANIFEST, $PERL_SPEC, %JS_CACHE);

sub dist_dir ($class) {
    return $DIST_DIR if defined $DIST_DIR;
    my $here = dirname(File::Spec->rel2abs(__FILE__));
    # lib/Lyn/Runtime -> ../../.. -> repo root -> runtime/dist
    for my $cand (
        File::Spec->catdir($here, '..', '..', '..', 'runtime', 'dist'),
        File::Spec->catdir($here, '..', '..', 'runtime', 'dist'),
        File::Spec->catdir($here, 'dist'),
    ) {
        if (-d $cand && -f File::Spec->catfile($cand, 'lyn.js')) {
            $DIST_DIR = File::Spec->canonpath($cand);
            return $DIST_DIR;
        }
    }
    die "Lyn runtime/dist directory not found near $here";
}

sub _slurp ($path) {
    open my $fh, '<:raw', $path or die "Cannot read $path: $!";
    local $/;
    my $data = <$fh>;
    close $fh;
    return $data // '';
}

sub manifest ($class) {
    return $MANIFEST if defined $MANIFEST;
    my $path = File::Spec->catfile($class->dist_dir, 'manifest.json');
    $MANIFEST = -f $path ? decode_json(_slurp($path)) : { version => 'dev', files => {} };
    return $MANIFEST;
}

# The runtime's version in asset URLs (`lyn.js?v=...`): production serves assets as immutable for a year, so it
# changes whenever any runtime file does (a hash of runtime/dist/manifest.json, which lists their sources' hashes)
my $VERSION;
sub version ($class) {
    return $VERSION if defined $VERSION;
    my $m = $class->manifest;
    return $VERSION = $m->{version} if defined $m->{version};
    my $path = File::Spec->catfile($class->dist_dir, 'manifest.json');
    require Digest::SHA;
    my $id = -f $path ? Digest::SHA::sha256_hex(_slurp($path)) : '';
    require Lyn;
    return $VERSION = length($id) ? substr($id, 0, 12) : Lyn->version;
}

sub asset_js ($class, $name) {
    $name =~ s/[^a-zA-Z0-9_-]//g;
    return $JS_CACHE{$name} if exists $JS_CACHE{$name};
    my $path = File::Spec->catfile($class->dist_dir, "$name.js");
    return undef unless -f $path;
    $JS_CACHE{$name} = _slurp($path);
    return $JS_CACHE{$name};
}

sub perl_spec ($class) {
    return $PERL_SPEC if defined $PERL_SPEC;
    my $path = File::Spec->catfile($class->dist_dir, 'perl.json');
    $PERL_SPEC = -f $path ? decode_json(_slurp($path)) : { helpers => {}, functions => {} };
    return $PERL_SPEC;
}

# Build minimal tree-shaken __pe.pl helper bundle for the exact Perl functions used on a page
sub emit_perl_helpers ($class, $used_pl = []) {
    return '' unless $used_pl && @$used_pl;
    my $spec    = $class->perl_spec;
    my $funcs   = $spec->{functions} // {};
    my $helpers = $spec->{helpers}   // {};
    my $needs   = $spec->{needs}     // {};

    my (%need_fn, %need_helper);
    my @queue = @$used_pl;
    while (my $fn = shift @queue) {
        next if $need_fn{$fn}++;
        next unless exists $funcs->{$fn};
        for my $dep (@{ $needs->{$fn} // [] }) {
            if (exists $helpers->{$dep}) {
                $need_helper{$dep} = 1;
            } elsif (exists $funcs->{$dep} && !$need_fn{$dep}) {
                push @queue, $dep;
            }
        }
    }

    my @fn_keys = grep { exists $funcs->{$_} } sort keys %need_fn;
    return '' unless @fn_keys;

    # Transitive closure for helpers
    my @h_queue = keys %need_helper;
    my %seen_h;
    while (my $h = shift @h_queue) {
        next if $seen_h{$h}++;
        for my $dep (@{ $needs->{$h} // [] }) {
            if (exists $helpers->{$dep} && !$seen_h{$dep}) {
                $need_helper{$dep} = 1;
                push @h_queue, $dep;
            }
        }
    }

    my $helper_code = join("\n", map { $helpers->{$_} } grep { exists $helpers->{$_} } sort keys %need_helper);
    my $fn_code     = join(",", map { $funcs->{$_} } @fn_keys);
    return "__pe.pl=Object.assign(__pe.pl||{},(({php,global})=>{$helper_code\nconst pl={$fn_code};return pl;})({php:__pe.php,global:window}));\n";
}

sub runtime_tags ($class, %opts) {
    my $modules     = $opts{modules}     // [];
    my $used_pl     = $opts{used_pl}     // [];
    my $comp_js     = $opts{comp_js}     // '';
    # (a list: one script each, so a component whose code fails leaves the others working)
    my @comp_chunks = grep { length } (ref($comp_js) eq 'ARRAY' ? @$comp_js : ($comp_js));
    $comp_js = join('', @comp_chunks);
    my $asset_base  = $opts{asset_base}  // '/_lyn/assets';
    my $dev         = ($opts{dev} && !Lyn::Env->is_production) ? 1 : 0;
    my $spa         = $opts{spa}         ? 1 : 0;
    my $has_islands = $opts{has_islands} ? 1 : 0;
    my $state_html  = $opts{state_html}  // '';

    # Zero-JS guarantee: static page with no islands, no SPA nav, no dev HMR -> 0 bytes JS!
    if (!$has_islands && !$spa && !$dev && !length($comp_js)) {
        return '';
    }

    my $v = $class->version;
    my @tags;
    push @tags, qq{<script src="$asset_base/lyn.js?v=$v" data-lyn-runtime></script>};
    if ($dev) {
        # DevServer serves JSON on /_lyn/hmr (single-threaded); enable poll mode directly so browsers
        # don't log an EventSource MIME-type warning before falling back to polling.
        push @tags, qq{<script data-lyn-runtime>window.__lyn&&(window.__lyn.hmrPoll=true);</script>};
    } else {
        # Hydration keeps the text the server wrote until its value changes, also inside blocks, where the browser
        # would write a number another way (an integer past 2^53 as 9.00719925474099e+15). Not with hot reload: it
        # keeps an island's state, which the server's new HTML doesn't show.
        push @tags, qq{<script data-lyn-runtime>window.__lyn&&(window.__lyn.keepServerText=true);</script>};
    }

    my %mod_set = map { $_ => 1 } @$modules;
    if ($dev) {
        # In dev mode load all runtime modules with data-lyn-runtime so adding live()/call()/blocks
        # during an HMR edit works immediately without a full reload. Production stays 100% tree-shaken.
        $mod_set{$_} = 1 for qw(blocks components context server live call nav hmr);
    } elsif ($spa) {
        $mod_set{nav} = 1;
    }

    # Deterministic load order
    for my $m (qw(blocks components context server live call nav hmr)) {
        next unless $mod_set{$m};
        push @tags, qq{<script src="$asset_base/$m.js?v=$v" data-lyn-runtime></script>};
    }

    my $pl_bundle = $class->emit_perl_helpers($used_pl);
    for my $inline (grep { length } $pl_bundle, @comp_chunks) {
        $inline =~ s{</(script)}{<\\/$1}gi;    # (`</script ` and `</script/` end the element too)
        $inline =~ s{<!--}{<\\!--}g;           # with a <script> after it, this would keep the element open
        push @tags, qq{<script data-lyn-components>\n$inline\n</script>};
    }

    push @tags, $state_html if length($state_html);
    return join("\n", @tags) . "\n";
}

1;
