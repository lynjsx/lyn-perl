# Runs once when the app starts: opens the database and creates its tables and sample rows
use v5.34;
use Coop::Store;

Coop::Store->init_db;

1;
