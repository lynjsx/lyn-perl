# Mailer & Component HTML Emails

`Lyn::Mail` sends transactional HTML or plain-text emails—including rendering any `.lynp` component directly as an email template—using only Perl core modules.

## Configure a Mail Driver

```perl
Lyn::Mail->default_from('hello@myapp.com');

# Development (logs to stdout)
Lyn::Mail->use_driver(Lyn::Mail::LogDriver->new);

# Testing (captures sent messages in memory)
Lyn::Mail->use_driver(Lyn::Mail::ArrayDriver->new);

# Mailpit / Mailhog on this machine (plain SMTP)
Lyn::Mail->use_driver(Lyn::Mail::SmtpDriver->new(host => '127.0.0.1', port => 1025, domain => 'myapp.com'));

# A provider: STARTTLS on 587 (or encryption => 'tls' on 465), then AUTH PLAIN or LOGIN
Lyn::Mail->use_driver(Lyn::Mail::SmtpDriver->new(
    host     => 'smtp.postmarkapp.com',
    port     => 587,
    username => Lyn::Env->require_key('SMTP_USER'),
    password => Lyn::Env->require_key('SMTP_PASS'),
    domain   => 'myapp.com',
));
```

TLS uses IO::Socket::SSL (a CPAN module; macOS and most Linux distributions ship it), loaded only when you ask for TLS: without it, `starttls` and `tls` die with a clear message. AUTH over a plain connection is refused, except to this machine. There is no HTTP API driver.

## Send Plain or HTML Email

```perl
Lyn::Mail->deliver(
    to      => 'ada@example.com',
    subject => 'Welcome to Lyn Perl!',
    html    => '<h1>Welcome, Ada!</h1><p>Your account is ready.</p>',
);
```

```perl
Lyn::Mail->deliver(
    to          => 'ada@example.com',
    subject     => 'Your report',
    text        => "Hi Ada,\nyour report is attached.",
    html        => '<p>Hi Ada,</p><p>your report is attached.</p>',   # both: multipart/alternative
    headers     => { 'Reply-To' => 'help@myapp.com' },
    attachments => [ { path => 'storage/report.pdf', type => 'application/pdf' },
                     { filename => 'rows.csv', content => $csv, type => 'text/csv' } ],
    queue       => 1,          # a `lyn.mail` job: `lynp queue:work` sends it, with retries
);
```

- **Who gets it** is in `to` (one address or a list), and in `cc` and `bcc`, or the headers `Cc` and `Bcc` (one address, a list, or a text with
  commas; `"B, C" <b@example.com>` works there). The SMTP driver sends the mail to all of them; who is in `Bcc` isn't named in it.
- **Attachments** are sent byte for byte. A `path` is read when you call `deliver`, also with `queue => 1`: the worker may run
  elsewhere, and later. The content of a queued one is kept in the job (base64) until it is sent.
- **Text** may be characters or UTF-8 bytes; it is sent as UTF-8.
- A server that hangs up after it accepted the message isn't an error, so a queued mail isn't sent twice for that.

In development, [Lyn Studio](studio-lsp-testing.md#activity) → **Activity → Sent Mail** shows the last 50 mails the app sent, or failed to send, also from `lynp queue:work`. To look at mail without sending it, use the `LogDriver` or `ArrayDriver`.

## Render `.lynp` Components as HTML Emails

Author responsive HTML emails using the exact same JSX-in-Perl syntax:

```perl
# ui/emails/welcome_email.lynp
sub WelcomeEmail($name = 'Friend', $verify_url = '#') {
    return (
        <div style="font-family:sans-serif;max-width:560px;margin:0 auto">
            <h1>Welcome, {$name}!</h1>
            <p>Click below to verify your email address:</p>
            <a href={$verify_url} style="display:inline-block;padding:10px 18px;background:#9333ea;color:#fff;border-radius:6px">
                Verify Account
            </a>
        </div>
    );
}
```

Deliver it directly or inside a background `Lyn::Queue` job:

```perl
Lyn::Mail->deliver_component(
    project   => $app->project,
    component => 'WelcomeEmail',
    props     => { name => 'Ada', verify_url => 'https://myapp.com/verify/tok123' },
    to        => 'ada@example.com',
    subject   => 'Verify your account',
);
```
