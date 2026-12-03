#!/usr/bin/env perl
BEGIN {
    push @INC, '.';

    # no debug pages (source, stash, routes) for errors
    $ENV{MOJO_MODE} ||= 'production';
}

use Mojolicious::Lite;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw(secure_compare);
use DBIx::Simple;
use Data::Dumper;
use Config::Tiny;
use SL::Form;

plugin 'JSONConfig' => { file => 'api.json' };

my $dbhost   = app->config->{dbhost};
my $dbuser   = app->config->{dbuser};
my $dbpasswd = app->config->{dbpasswd};

# Shared secret of the API, taken from the SL_API_TOKEN environment variable
# (e.g. SetEnv in the Apache config) or "apitoken" in api.json. Clients send
# it as "X-API-Key: <token>" or "Authorization: Bearer <token>". Without a
# token of at least 32 characters every request is rejected.
my $apitoken = $ENV{SL_API_TOKEN} || app->config->{apitoken} || '';
app->log->error('api.pl: no API token configured (SL_API_TOKEN), all requests are rejected')
  if length $apitoken < 32;

# request values which end up in the DSN or in SQL statements
my %pattern = (
    dbname => qr/^[A-Za-z0-9_][A-Za-z0-9_.-]{0,62}\z/,
    id     => qr/^\d{1,10}\z/,
    number => qr/^[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\z/,
    date   => qr/^\d{4}-\d{2}-\d{2}\z/,
    arap   => qr/^(?:ar|ap)\z/,
);

sub valid {
    my ( $type, $value ) = @_;
    return defined $value && !ref $value && $value =~ $pattern{$type};
}

sub optional {
    my ( $type, $value ) = @_;
    return !defined $value || ( !ref $value && $value eq '' ) || valid( $type, $value );
}

sub valid_invoices {
    my ($json) = @_;

    return 0 unless ref $json eq 'HASH' && valid( dbname => $json->{clientName} );
    return 0 unless ref $json->{invoices} eq 'ARRAY';

    for my $invoice ( @{ $json->{invoices} } ) {
        return 0 unless ref $invoice eq 'HASH';
        return 0 unless valid( arap => lc( $invoice->{invoiceType} // '' ) ) && valid( id => $invoice->{invoiceId} );
        return 0 unless optional( number => $invoice->{exchangeRate} ) && optional( id => $invoice->{importedTransactionId} );
        return 0 unless !defined $invoice->{payments} || ref $invoice->{payments} eq 'ARRAY';

        for my $payment ( @{ $invoice->{payments} // [] } ) {
            return 0 unless ref $payment eq 'HASH';
            return 0 unless valid( date => $payment->{date} ) && valid( number => $payment->{amount} );
            return 0 unless optional( number => $payment->{exchangeRate} ) && optional( id => $payment->{importedTransactionId} );

            # the account number is put into SQL in quotes by CP->post_payment
            return 0 unless defined $payment->{account} && !ref $payment->{account} && $payment->{account} !~ /['\\[:cntrl:]]/;
            return 0 unless ( ( split /--/, $payment->{account} )[0] // '' ) =~ /\S/;
            return 0 if ref $payment->{source} || ref $payment->{memo};
        }
    }

    return 1;
}

under sub {
    my $c = shift;

    my $token = $c->req->headers->header('X-API-Key') // '';
    if ( $token eq '' && ( $c->req->headers->authorization // '' ) =~ /^Bearer\s+(\S+)\s*$/ ) {
        $token = $1;
    }

    return 1 if length $apitoken >= 32 && $token ne '' && secure_compare( $token, $apitoken );

    $c->render( json => { error => 'Unauthorized' }, status => 401 );
    return undef;
};

helper db => sub {
    my ( $c, $dbname ) = @_;

    my $dbh = DBI->connect( "dbi:Pg:dbname=$dbname;host=$dbhost", $dbuser, $dbpasswd, { AutoCommit => 0, RaiseError => 1 } );

    return DBIx::Simple->connect($dbh);
};

helper myconfig => sub {
    my ( $c, $dbname ) = @_;

    my %myconfig = (
        dbconnect    => "dbi:Pg:dbname=$dbname;host=$dbhost",
        dateformat   => 'yyyy-mm-dd',
        dbdriver     => 'Pg',
        dbhost       => $dbhost,
        dbname       => $dbname,
        dbpasswd     => $dbpasswd,
        dbport       => '',
        dbuser       => $dbuser,
        numberformat => '1,000.00',
    );

    return \%myconfig;    # Return a reference to the hash
};

post '/post_payment' => sub {
    my $c    = shift;
    my $json = $c->req->json;

    return $c->render( json => { error => 'Invalid request' }, status => 400 ) unless valid_invoices($json);

    my $db = $c->db( $json->{clientName} );

    my $rc;
    my $precision = $db->query("SELECT fldvalue FROM defaults WHERE fldname='precision'")->list;
    $precision *= 1;

    # Loop through each invoice in the JSON array
    foreach my $invoice ( @{ $json->{invoices} } ) {
        my $arap = lc( $invoice->{invoiceType} );
        my $vc   = $arap eq 'ar' ? 'customer' : 'vendor';
        my $type = $arap eq 'ar' ? 'receipt'  : 'payment';

        my $query = qq|SELECT customer_id, curr FROM $arap WHERE id = ?|;
        my ( $customer_id, $currency ) = $db->query( $query, $invoice->{invoiceId} )->list;

        my $total_amount = 0;
        my $rowcount     = 0;
        my %hash         = (
            'formname'    => $type,
            'AR_paid'     => '',                        # We'll set this later
            'arap'        => $arap,
            'vc'          => $vc,
            'type'        => $type,
            'currency'    => $currency,
            'customer_id' => $customer_id,
            'ARAP'        => uc $arap,
            'datepaid'    => '',                        # We'll set this later
            'source'      => '',                        # We'll set this later
            'memo'        => '',                        # We'll set this later
        );

        # Loop through each payment for the current invoice
        foreach my $i ( 0 .. $#{ $invoice->{payments} } ) {
            my $payment = $invoice->{payments}->[$i];
            my $index   = $i + 1;

            $hash{"id_$index"}                      = $invoice->{invoiceId} * 1;                # Convert to number
            $hash{"transdate_$index"}               = $payment->{date};
            $hash{"paid_$index"}                    = $payment->{amount} * 1;                   # Convert to number
            $hash{"discount_$index"}                = '0';
            $hash{"checked_$index"}                 = '1';
            $hash{'AR_paid'}                        = $payment->{account};
            $hash{'datepaid'}                       = $payment->{date};
            $hash{'source'}                         = $payment->{source};
            $hash{'memo'}                           = $payment->{memo};
            $hash{'exchangerate'}                   = $payment->{exchangeRate} * 1;             # Convert to number
            $hash{"imported_transaction_id_$index"} = $payment->{importedTransactionId} * 1;    # Convert to integer

            $total_amount += $payment->{amount} * 1;                                            # Convert to number
            $rowcount++;
        }

        $hash{'amount'}   = $total_amount;
        $hash{'rowcount'} = $rowcount;

        # the form must only contain the validated values, not the query string
        my $form = do {
            local $ENV{QUERY_STRING}   = '';
            local $ENV{CONTENT_LENGTH} = 0;
            local $ENV{CONTENT_TYPE}   = '';
            local @ARGV                = ();
            new Form;
        };
        $form->{precision} = $precision;
        foreach my $key ( keys %hash ) {
            $form->{$key} = $hash{$key};
        }

        use SL::OP;
        use SL::CP;
        $rc += CP->post_payment( $c->myconfig( $json->{clientName} ), $form );
    }

    if ( !$rc ) {
        return $c->render(
            json   => { error => 'Failed to post payments' },
            status => 400
        );
    } else {
        return $c->render(
            json   => { message => "Payments are posted for $rc invoices." },
            status => 200
        );
    }
};

post '/delete_payment' => sub {
    my $c    = shift;
    my $json = $c->req->json;

    return $c->render( json => { error => 'Invalid request' }, status => 400 ) unless valid_invoices($json);

    my $db = $c->db( $json->{clientName} );

    my $rc;

    foreach my $invoice ( @{ $json->{invoices} } ) {
        my $arap = lc( $invoice->{invoiceType} );

        my $acc_trans_deleted = $db->query( 'DELETE FROM acc_trans WHERE imported_transaction_id = ?',     $invoice->{importedTransactionId} );
        my $payment_deleted   = $db->query( 'DELETE FROM payment WHERE trans_id = ? AND exchangerate = ?', $invoice->{invoiceId}, $invoice->{exchangeRate} );

        my $datepaid = $db->query("
            SELECT MAX(transdate)
            FROM acc_trans
            WHERE trans_id = ? 
            AND chart_id IN (SELECT id FROM chart WHERE link LIKE '%_paid%')", $invoice->{invoiceId}
        )->list;

        my $paid = $db->query("
            SELECT SUM(amount)
            FROM acc_trans
            WHERE trans_id = ? 
            AND NOT fx_transaction
            AND chart_id IN (SELECT id FROM chart WHERE link LIKE '%_paid%')", $invoice->{invoiceId}
        )->list;
        $paid *= -1; 

        my $exchangerate = $db->query("SELECT exchangerate FROM ar WHERE id = ?", $invoice->{invoiceId})->list;
        $exchangerate ||= 1;

        my $fxpaid = $paid * $exchangerate;

        my $arap_updated      = $db->query( "
            UPDATE $arap
            SET paid = ?, fxpaid = ?, datepaid = ?
            WHERE id = ?", $paid, $fxpaid, $datepaid, $invoice->{invoiceId} 
        );

        $rc++ if $acc_trans_deleted && $payment_deleted && $arap_updated;
    }

    if ( !$rc ) {
        $db->rollback;
        return $c->render(
            json   => { error => 'Failed to post payments' },
            status => 400
        );
    } else {
        $db->commit;
        return $c->render(
            json   => { message => "Payments are posted for $rc invoices." },
            status => 200
        );
    }
};

app->start;

__DATA__

@@ endpoint_testing.txt
curl -X POST https://app.ledger123.com/rma/api.pl/post_payment \
    -H "Content-Type: application/json" \
    -H "X-API-Key: $SL_API_TOKEN" \
    -d '{
          "clientName": "ledger28",
          "invoices": [
            {
              "invoiceId": 10148,
              "invoiceType": "AR",
              "payments": [
                {
                  "account": "1200--Bank Account GBP",
                  "source": "testsource",
                  "memo": "testmemo",
                  "exchangeRate": 1,
                  "date": "2007-07-06",
                  "amount": 225.37,
                  "importedTransactionId": 123
                }
              ]
            },
            {
              "invoiceId": 10148,
              "invoiceType": "AR",
              "payments": [
                {
                  "account": "1200--Bank Account GBP",
                  "source": "testsource",
                  "memo": "testmemo",
                  "exchangeRate": 1,
                  "date": "2007-07-06",
                  "amount": 225.37,
                  "importedTransactionId": 124
                },
                {
                  "account": "1200--Bank Account GBP",
                  "source": "testsource",
                  "memo": "testmemo",
                  "exchangeRate": 1,
                  "date": "2007-07-07",
                  "amount": 300.50,
                  "importedTransactionId": 125
                }
              ]
            }
          ]
        }' > error.html

# Single invoice payment posting call
curl -X POST https://app.ledger123.com/rma/api.pl/post_payment \
    -H "Content-Type: application/json" \
    -H "X-API-Key: $SL_API_TOKEN" \
    -d '{
          "clientName": "ledger28",
          "invoices": [
            {
              "invoiceId": 10148,
              "invoiceType": "AR",
              "payments": [
                {
                  "account": "1200--Bank Account GBP",
                  "source": "testsource",
                  "memo": "testmemo",
                  "exchangeRate": 1.3,
                  "date": "2007-07-06",
                  "amount": 225.37,
                  "importedTransactionId": 123
                }
              ]
            }
          ]
        }' > error.html


# Single invoice delete payment
curl -X POST https://app.ledger123.com/rma/api.pl/delete_payment \
    -H "Content-Type: application/json" \
    -H "X-API-Key: $SL_API_TOKEN" \
    -d '{
          "clientName": "ledger28",
          "invoices": [
            {
              "invoiceId": 10148,
              "invoiceType": "AR",
              "exchangeRate": 1.3,
              "importedTransactionId": 123
            }
          ]
        }' > error.html


# Multiple invoices delete payment
curl -X POST https://app.ledger123.com/rma/api.pl/delete_payment \
    -H "Content-Type: application/json" \
    -H "X-API-Key: $SL_API_TOKEN" \
    -d '{
          "clientName": "ledger28",
          "invoices": [
            {
              "invoiceId": 10148,
              "invoiceType": "AR",
              "exchangeRate": 1,
              "importedTransactionId": 123
            },
            {
              "invoiceId": 10148,
              "invoiceType": "AR",
              "exchangeRate": 1,
              "importedTransactionId": 124
            },
            {
              "invoiceId": 10148,
              "invoiceType": "AR",
              "exchangeRate": 1,
              "importedTransactionId": 125
            }
          ]
        }' > error.html

