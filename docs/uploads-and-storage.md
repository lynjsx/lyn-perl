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

    # `filename` is a sanitized basename; the raw client value is `$file->client_filename`
    my $key = 'avatars/' . time() . '-' . $file->filename;
    Lyn::Storage->disk('local')->put($key, $file);
    return {
        ok   => JSON::PP::true,
        key  => $key,
        url  => Lyn::Storage->disk('local')->url($key),
        size => $file->size,
    };
}
```

## Local Disk Storage (`Lyn::Storage::LocalDisk`)

Path-traversal protected local disk driver:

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
