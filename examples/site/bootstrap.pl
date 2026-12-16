package Site::Catalog;
use v5.34;
use strict;
use warnings;
use feature 'signatures';
no warnings 'experimental::signatures';

use POSIX qw(strftime);
use Lyn::Errors;

our @PRODUCTS = (
    {
        sku         => 'sencha-shizuoka',
        name        => 'Shizuoka First-Flush Sencha',
        category    => 'tea',
        category_label => 'Loose Leaf Tea',
        price_cents => 1850,
        origin      => 'Shizuoka, Japan',
        spec        => '100g tin - Spring harvest',
        badge       => 'Bestseller',
        featured    => 1,
        tone        => 'sage',
        summary     => 'Bright grassy umami with sweet steamed spinach notes and a crisp jade liquor.',
        notes       => 'Steep 4g in 200ml at 75C for 60 seconds. Good for three clean infusions.',
    },
    {
        sku         => 'uji-matcha',
        name        => 'Uji Ceremonial Matcha',
        category    => 'tea',
        category_label => 'Loose Leaf Tea',
        price_cents => 3200,
        origin      => 'Uji, Kyoto',
        spec        => '40g airtight caddy - Stone-milled',
        badge       => 'Limited',
        featured    => 1,
        tone        => 'emerald',
        summary     => 'Shade-grown tencha ground slowly on granite wheels for a creamy, zero-bitterness bowl.',
        notes       => 'Whisk 2g with 70ml water at 80C using a bamboo chasen until velvety microfoam forms.',
    },
    {
        sku         => 'assam-gold',
        name        => 'Assam Single-Estate Gold',
        category    => 'tea',
        category_label => 'Loose Leaf Tea',
        price_cents => 1500,
        origin      => 'Upper Assam, India',
        spec        => '120g pouch - Second flush',
        badge       => 'Morning',
        featured    => 0,
        tone        => 'amber',
        summary     => 'Full-bodied malty black tea studded with golden tips, hints of raw honey and cocoa.',
        notes       => 'Steep 3g in 240ml at 95C for 3 minutes. Delicious plain or with oat milk.',
    },
    {
        sku         => 'oolong-alishan',
        name        => 'Alishan High-Mountain Oolong',
        category    => 'tea',
        category_label => 'Loose Leaf Tea',
        price_cents => 2600,
        origin      => 'Chiayi, Taiwan',
        spec        => '75g vacuum pack - 1,400m elevation',
        badge       => 'Aromatic',
        featured    => 0,
        tone        => 'olive',
        summary     => 'Tightly rolled jade pearls unfurling into orchid fragrance and a butter-smooth finish.',
        notes       => 'Brew gongfu style: 5g in a 120ml gaiwan at 90C, starting at 45 seconds.',
    },
    {
        sku         => 'stoneware-mug',
        name        => 'Kiln-Speckled Stoneware Mug',
        category    => 'ceramics',
        category_label => 'Handcrafted Ceramics',
        price_cents => 3400,
        origin      => 'Mashiko Kiln',
        spec        => '350ml - Wheel-thrown stoneware',
        badge       => 'Handmade',
        featured    => 1,
        tone        => 'clay',
        summary     => 'Raw iron-flecked clay base glazed in warm matte oatmeal with a balanced thumb-rest handle.',
        notes       => 'Dishwasher safe; slight glaze variations make every vessel one of a kind.',
    },
    {
        sku         => 'kyusu-teapot',
        name        => 'Tokoname Clay Kyusu Teapot',
        category    => 'ceramics',
        category_label => 'Handcrafted Ceramics',
        price_cents => 6800,
        origin      => 'Tokoname, Aichi',
        spec        => '320ml - Built-in ceramic mesh',
        badge       => 'Artisan',
        featured    => 1,
        tone        => 'slate',
        summary     => 'Unglazed red-black clay rich in natural minerals that softly rounds the astringency of green tea.',
        notes       => 'Rinse with hot water only; never use dish soap on unglazed interior clay.',
    },
    {
        sku         => 'cast-iron-tetsubin',
        name        => 'Nambu Cast-Iron Tetsubin',
        category    => 'teaware',
        category_label => 'Brewing Teaware',
        price_cents => 9400,
        origin      => 'Morioka, Iwate',
        spec        => '800ml - Enamel-lined with infuser',
        badge       => 'Heirloom',
        featured    => 0,
        tone        => 'charcoal',
        summary     => 'Traditional hobnail texture cast in heavy iron for unmatched heat retention at the table.',
        notes       => 'Wipe dry while still warm after pouring to preserve the natural patina.',
    },
    {
        sku         => 'chawan-bowl',
        name        => 'Kuro-Raku Matcha Chawan',
        category    => 'ceramics',
        category_label => 'Handcrafted Ceramics',
        price_cents => 5200,
        origin      => 'Kyoto Studio',
        spec        => '420ml - Hand-pinched tea bowl',
        badge       => 'Craft',
        featured    => 0,
        tone        => 'earth',
        summary     => 'Deep obsidian glaze that frames emerald matcha foam in striking contrast and warms the palms.',
        notes       => 'Wide flat whisking floor designed specifically for ceremonial usucha preparation.',
    },
);

our %BY_SKU = map { $_->{sku} => $_ } @PRODUCTS;
our @ORDERS;
our $ORDER_SEQ = 1000;

sub all ($class = __PACKAGE__) {
    return [ map { { %$_ } } @PRODUCTS ];
}

sub featured ($class = __PACKAGE__) {
    return [ map { { %$_ } } grep { $_->{featured} } @PRODUCTS ];
}

sub find ($class, $sku = '') {
    my $key = lc($sku // '');
    $key =~ s/^\s+|\s+$//g;
    return undef unless exists $BY_SKU{$key};
    return { %{ $BY_SKU{$key} } };
}

sub related ($class, $sku = '') {
    my $cur = $BY_SKU{ lc($sku // '') };
    my $cat = $cur ? $cur->{category} : '';
    my @matches = grep { $_->{sku} ne ($sku // '') && (!$cat || $_->{category} eq $cat) } @PRODUCTS;
    if (@matches < 3) {
        my %seen = map { $_->{sku} => 1 } @matches;
        for my $p (@PRODUCTS) {
            next if $p->{sku} eq ($sku // '') || $seen{ $p->{sku} };
            push @matches, $p;
            last if @matches >= 3;
        }
    }
    return [ map { { %$_ } } @matches[0 .. ($#matches > 2 ? 2 : $#matches)] ];
}

sub checkout ($class, $items) {
    die Lyn::ValidationError->new('Your cart is empty.')
        unless ref($items) eq 'ARRAY' && @$items > 0;

    my @clean_lines;
    my $subtotal_cents = 0;
    my $total_qty      = 0;

    for my $it (@$items) {
        next unless ref($it) eq 'HASH';
        my $sku = lc($it->{sku} // '');
        my $qty = int($it->{qty} // 0);
        next if $qty <= 0;
        my $prod = $BY_SKU{$sku}
            or die Lyn::ValidationError->new("Unknown product SKU: $sku");
        $qty = 99 if $qty > 99;
        my $line_cents = $prod->{price_cents} * $qty;
        $subtotal_cents += $line_cents;
        $total_qty      += $qty;
        push @clean_lines, {
            sku         => $prod->{sku},
            name        => $prod->{name},
            qty         => $qty,
            price_cents => $prod->{price_cents},
            line_cents  => $line_cents,
        };
    }

    die Lyn::ValidationError->new('Add at least one valid item before checking out.')
        unless @clean_lines;

    my $shipping_cents = $subtotal_cents >= 6000 ? 0 : 650;
    my $total_cents    = $subtotal_cents + $shipping_cents;

    $ORDER_SEQ++;
    my $order = {
        order_id       => "TC-$ORDER_SEQ",
        placed_at      => strftime('%Y-%m-%d %H:%M UTC', gmtime()),
        item_count     => $total_qty,
        subtotal_cents => $subtotal_cents,
        shipping_cents => $shipping_cents,
        total_cents    => $total_cents,
        lines          => \@clean_lines,
    };
    unshift @ORDERS, $order;
    pop @ORDERS while @ORDERS > 50;
    return $order;
}

sub recent_orders ($class = __PACKAGE__) {
    return [ map { { %$_ } } @ORDERS ];
}

1;
