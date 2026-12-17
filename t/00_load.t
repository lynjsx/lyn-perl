use v5.34;
use strict;
use warnings;
use Test::More;

my @modules = qw(
    Lyn
    Lyn::Admin
    Lyn::AdminPanel
    Lyn::Auth
    Lyn::Cache
    Lyn::Cli
    Lyn::Compiler::Analyzer
    Lyn::Compiler::FileCompiler
    Lyn::Compiler::Flow
    Lyn::Compiler::JsEmitter
    Lyn::Compiler::JsxParser
    Lyn::Compiler::PerlEmitter
    Lyn::Compiler::PerlToJs
    Lyn::Config
    Lyn::Db
    Lyn::Env
    Lyn::Errors
    Lyn::Events
    Lyn::Http::App
    Lyn::Http::DevServer
    Lyn::Http::Request
    Lyn::Http::Response
    Lyn::Http::UploadedFile
    Lyn::Integration::Dancer2
    Lyn::Integration::Mojolicious
    Lyn::Lsp::Server
    Lyn::Mail
    Lyn::Permissions
    Lyn::Project
    Lyn::Queue
    Lyn::Runtime::BrowserRuntime
    Lyn::Runtime::ComponentContext
    Lyn::Runtime::ContextStore
    Lyn::Runtime::Helpers
    Lyn::Runtime::LiveHub
    Lyn::Runtime::Page
    Lyn::Runtime::RawHtml
    Lyn::Runtime::ServerRegistry
    Lyn::Runtime::ZIndex
    Lyn::Schedule
    Lyn::Service
    Lyn::Storage
    Lyn::Studio
    Lyn::Testing::AppTester
    Lyn::Ui::Scaffold
    Lyn::Ui::UiKit
);

for my $mod (@modules) {
    use_ok($mod);
}

ok(defined $Lyn::VERSION && length($Lyn::VERSION), 'Lyn::VERSION is defined');

done_testing;
