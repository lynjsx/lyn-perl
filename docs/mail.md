# Mailer & Component HTML Emails

`Lyn::Mail` sends transactional HTML or plain-text emails—including rendering any `.lynp` component directly as an email template—using only Perl core modules.

## Configure a Mail Driver

```perl
Lyn::Mail->default_from('hello@myapp.com');

# Development (logs to stdout)
Lyn::Mail->use_driver(Lyn::Mail::LogDriver->new);

# Testing (captures sent messages in memory)
Lyn::Mail->use_driver(Lyn::Mail::ArrayDriver->new);

# Production / Mailpit / Mailhog (pure-Perl IO::Socket::INET SMTP)
Lyn::Mail->use_driver(Lyn::Mail::SmtpDriver->new(
    host   => Lyn::Env->get('SMTP_HOST', '127.0.0.1'),
    port   => Lyn::Env->int('SMTP_PORT', 1025),
    domain => 'myapp.com',
));
```

## Send Plain or HTML Email

```perl
Lyn::Mail->deliver(
    to      => 'ada@example.com',
    subject => 'Welcome to Lyn Perl!',
    html    => '<h1>Welcome, Ada!</h1><p>Your account is ready.</p>',
);
```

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
