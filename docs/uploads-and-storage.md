# File Uploads, Local Disk & S3/R2 Storage

## 6-Slot `call()` Uploads with Live 0–100% Progress

Binding the 6th slot of `call()` enables `XMLHttpRequest` progress streaming automatically:

```perl
sub AssetUpload() {
    my ($data, $status, $err, $loading, $upload, $progress) =
        call('/api/upload', method => 'POST', lazy => 1);

    return (
        <div>
            <input type="file" onChange={sub ($e) {
                my $f = $e->target->files->[0];
                $upload->($f) if defined($f);
            }} />
            <div style={"width: $progress%; height: 6px; background: #10b981"}></div>
            <p>{$status} ({$progress}%)</p>
            {defined($err) ? <p class="err">{$err}</p> : ''}
        </div>
    );
}
```

## Handling Multipart Uploads in Perl

```perl
route('/api/upload', methods => ['POST']);
sub handle_upload($req) {
    my $file = $req->file('file');
    return Lyn::Http::Response->json({ error => 'No file uploaded' }, status => 400)
        unless $file;

    # A random name plus the type sniffed from the bytes (never the client's name or MIME type).
    # Dies with 422 when the content is not one of the allowed types.
    my $key = 'avatars/' . $file->safe_store_name(allow => [qw(png jpg gif webp)]);
    Lyn::Storage->disk('local')->put($key, $file);
    return {
        ok   => JSON::PP::true,
        key  => $key,
        url  => Lyn::Storage->disk('local')->url($key),
        size => $file->size,
    };
}
```

`$file->filename` is a sanitized basename (no directories, control characters or leading dots) to show to users; the raw client value is `$file->client_filename`. `$file->sniffed_extension` returns the type from the first bytes (`png`, `jpg`, `gif`, `webp`, `avif`, `pdf`, `zip`, `gz`, `mp4`, `mp3`, or `txt` for plain text without markup) or `undef`.

## Local Disk Storage (`Lyn::Storage::LocalDisk`)

Path-traversal protected local disk driver. Files are written with mode 0600 in 0700 directories; pass `file_mode => 0644, dir_mode => 0755` when a separate web server (nginx) must read them:

```perl
Lyn::Storage->register('local', Lyn::Storage::LocalDisk->new(
    root          => 'public/uploads',
    public_prefix => '/uploads',
));

my $disk = Lyn::Storage->disk('local');
$disk->put('reports/q1.csv', "id,total\n1,99\n");
$disk->exists_key('reports/q1.csv');   # 1
$disk->get('reports/q1.csv');          # "id,total\n1,99\n"
$disk->list('reports');                # ['reports/q1.csv']
$disk->delete_key('reports/q1.csv');
```

### Signed, expiring links

```perl
Lyn::Storage->register('private', Lyn::Storage::LocalDisk->new(root => 'storage/private'));
my $url = Lyn::Storage->disk('private')->signed_url('invoices/7.pdf', expires => 600, name => 'Invoice 7.pdf');
# /_lyn/files/eyJ...  (inline => 1 to show it in the browser)
```

The app serves the link until it expires, as a download; a changed or expired link is a 404. HTML, SVG and XML are always downloaded.

## Zero-Dep AWS S3 / Cloudflare R2 / MinIO (`S3Disk`)

Signed with Perl core **AWS Signature V4** (`Digest::SHA` + `HTTP::Tiny` — zero CPAN AWS SDK!):

```perl
Lyn::Storage->register('s3', Lyn::Storage::S3Disk->new(
    bucket     => Lyn::Env->require_key('S3_BUCKET'),
    region     => Lyn::Env->get('S3_REGION', 'auto'),
    endpoint   => Lyn::Env->get('S3_ENDPOINT'), # e.g. https://<acct>.r2.cloudflarestorage.com
    access_key => Lyn::Env->require_key('S3_ACCESS_KEY'),
    secret_key => Lyn::Env->require_key('S3_SECRET_KEY'),
));

# Generate presigned GET or direct-upload PUT URL (valid 15 min)
my $url = Lyn::Storage->disk('s3')->signed_url('exports/report.pdf', method => 'GET', expires => 900);

# Upload / download directly from Perl
Lyn::Storage->disk('s3')->put('exports/report.pdf', $pdf_bytes, content_type => 'application/pdf');
```
